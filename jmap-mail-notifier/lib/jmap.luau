--!nonstrict

local M = {}

local STATE_VERSION = 1
local MAX_NOTIFIED_IDS = 500
local MAX_FOLLOW_UP_SYNCS = 10
local HTTP_TIMEOUT_MS = 60000
local SSE_PING_SECONDS = 300
local SSE_IDLE_MS = (SSE_PING_SECONDS + 60) * 1000
-- The final delay must exceed 118 s. Noctalia shares one HTTP/2 connection per
-- host, and a 30 s request timeout only closes the stream while resetting the
-- connection's idle age. If NAT dropped the session during suspend, libcurl
-- replaces the dead connection only after 118 s idle (otherwise every retry
-- keeps reusing it until the kernel's ~15 min tcp_retries2 limit).
local BACKOFF_SECONDS = { 2, 5, 15, 30, 120 }
local READ_ONLY_NOTICE = "Read-only credentials — Mark as read is unavailable"

local function validSecret(mode, token)
	-- Noctalia forwards custom headers verbatim to libcurl. Basic passwords
	-- may contain spaces, but neither credential may contain control bytes.
	return type(token) == "string"
		and token ~= ""
		and string.find(token, "%c") == nil
		and (mode == "basic" or string.find(token, "%s") == nil)
end

local function applyAuth(req, headers, auth)
	if auth.mode == "basic" then
		req.basic_username = auth.username
		req.basic_password = auth.token
	else
		table.insert(headers, "Authorization: Bearer " .. auth.token)
	end
	req.headers = headers
	return req
end

local function createStateStore(host, log, protocol)
	local store = {
		notifiedIds = {},
		notifiedSet = {},
		-- A failed initial read retries from the pre-query state. Only the
		-- committed emailState belongs in state.json.
		anchor = nil,
	}
	local dirty, loaded = false, false

	local function stateFilePath()
		local dir = host.pluginDataDir()
		if type(dir) ~= "string" or dir == "" then
			return nil
		end
		return dir .. "/state.json"
	end

	local function rememberNotified(id)
		if not protocol.isId(id) or store.notifiedSet[id] then
			return false
		end
		store.notifiedSet[id] = true
		table.insert(store.notifiedIds, id)
		if #store.notifiedIds > MAX_NOTIFIED_IDS then
			store.notifiedSet[table.remove(store.notifiedIds, 1)] = nil
		end
		return true
	end

	local function save()
		local path = stateFilePath()
		if path == nil then
			log("state directory unavailable")
			return false
		end
		local payload = {
			version = STATE_VERSION,
			server = store.server,
			accountId = store.accountId,
			inboxId = store.inboxId,
			emailState = store.emailState,
		}
		-- Omit an empty list so Noctalia's JSON encoder never serializes `{}` as a JSON object.
		if #store.notifiedIds > 0 then
			payload.notifiedIds = store.notifiedIds
		end
		local encoded, err = host.json.encode(payload)
		if encoded == nil then
			log("failed to encode state: " .. tostring(err))
			return false
		end
		local tmpPath = path .. ".tmp"
		local ok, writeErr = host.writeFile(tmpPath, encoded)
		if not ok then
			log("failed to write temp state: " .. tostring(writeErr))
			return false
		end
		local renamed, renameErr = host.renameFile(tmpPath, path)
		if not renamed then
			log("failed to atomically replace state: " .. tostring(renameErr))
			return false
		end
		return true
	end

	function store.load()
		if loaded then
			return true
		end
		local path = stateFilePath()
		if path == nil then
			return false
		end
		if not host.fileExists(path) then
			loaded = true
			return true
		end
		local raw = host.readFile(path)
		if type(raw) ~= "string" then
			return false
		end
		local decoded = host.json.decode(raw)
		loaded = true
		if type(decoded) ~= "table" or decoded.version ~= STATE_VERSION or not protocol.isId(decoded.accountId) then
			log("ignoring invalid or unsupported persisted state")
			return true
		end
		store.server = protocol.nonEmptyString(decoded.server)
		store.accountId = decoded.accountId
		store.inboxId = protocol.isId(decoded.inboxId) and decoded.inboxId or nil
		store.emailState = protocol.nonEmptyString(decoded.emailState)
		if type(decoded.notifiedIds) == "table" then
			for _, id in ipairs(decoded.notifiedIds) do
				rememberNotified(id)
			end
		end
		return true
	end

	function store.bindAccount(sessionUrl, accountId)
		-- Scope server-assigned IDs without persisting URL paths or query strings.
		local server = string.lower(string.match(sessionUrl, "^https://([^/?]+)") or "")
		local changed = (store.server ~= nil and store.server ~= server)
			or (store.accountId ~= nil and store.accountId ~= accountId)
		if changed then
			store.inboxId = nil
			store.emailState = nil
			store.anchor = nil
			store.notifiedIds = {}
			store.notifiedSet = {}
		end
		-- Migrate v1 files that predate the server field even on a no-op sync.
		dirty = dirty or changed or store.server == nil
		store.server = server
		store.accountId = accountId
	end

	function store.setInboxId(inboxId)
		store.inboxId = inboxId
		dirty = true
	end

	function store.recordNotified(id)
		if rememberNotified(id) then
			dirty = true
		end
	end

	function store.commit(newEmailState)
		store.anchor = nil
		if newEmailState ~= store.emailState then
			store.emailState = newEmailState
			dirty = true
		end
		if dirty and save() then
			dirty = false
		end
	end

	return store
end

local function validateConfig(cfg, protocol)
	if cfg.sessionUrl == "" then
		return "unconfigured", "Set JMAP session URL in settings"
	elseif not protocol.isHttpsUrl(cfg.sessionUrl) then
		return "invalid_config", "JMAP session URL must be a valid https:// URL"
	elseif cfg.authMode ~= "basic" and cfg.authMode ~= "bearer" then
		return "invalid_config", "Choose Bearer or HTTP Basic authentication"
	elseif cfg.authMode == "basic" and cfg.username == "" then
		return "unconfigured", "Set username for HTTP Basic authentication"
	elseif string.find(cfg.username, "[:%c]") then
		return "invalid_config", "HTTP Basic username cannot contain ':' or control characters"
	elseif cfg.tokenFile == "" and cfg.apiToken == "" then
		return "unconfigured", "Set API token or token file in settings"
	elseif cfg.tokenFile == "" and not validSecret(cfg.authMode, cfg.apiToken) then
		return "invalid_config", if cfg.authMode == "basic"
			then "Password cannot contain control characters"
			else "API token cannot contain spaces or control characters"
	end
	return nil, nil
end

local function readConfig(host, protocol)
	local function clampInt(value: unknown, default, low, high)
		return if type(value) == "number" then math.clamp(math.floor(value), low, high) else default
	end

	local mode = string.lower(protocol.trim(host.getConfig("auth_mode")))
	local tokenFile = protocol.trim(host.getConfig("token_file"))
	local cfg = {
		sessionUrl = protocol.trim(host.getConfig("session_url")),
		authMode = mode ~= "" and mode or "bearer",
		username = if mode == "basic" then protocol.trim(host.getConfig("username")) else "",
		tokenFile = tokenFile,
		apiToken = if tokenFile == "" then protocol.trim(host.getConfig("api_token")) else "",
		accountLabel = protocol.trim(host.getConfig("account_label")),
		pollFallbackMs = clampInt(host.getConfig("poll_fallback_seconds"), 300, 30, 3600) * 1000,
		maxNotificationsPerSync = clampInt(host.getConfig("max_notifications_per_sync"), 25, 1, 100),
		-- Reading this setting subscribes the service to shell offline changes.
		offline = host.getSetting("shell.offline_mode") == true,
	}
	cfg.status, cfg.detail = validateConfig(cfg, protocol)
	return cfg
end

-- nowMs must be monotonic: if the wall clock steps backward while a retry is
-- pending, wall-clock deadlines would stall automatic syncing until it caught up.
function M.createService(host, protocol, nowMs)
	local readNowMs = nowMs or host.nowMs
	local cfg

	-- Noctalia preserves shared state across service reloads and still routes
	-- clicks on earlier desktop toasts to the reloaded service.
	local previousInbox = host.state.get("inbox")
	local initialGeneration = type(previousInbox) == "table" and type(previousInbox.generation) == "number"
			and previousInbox.generation
		or 0

	local runtime = {
		session = nil,
		lastError = "",
		stream = nil,
		writeError = "",
		markingIds = {},
		-- phase: "active" | "suspended" | "resuming"
		phase = "active",
		sync = nil,
		followUpCount = 0,
		syncRetry = { step = 0, nextAtMs = nil },
		sseRetry = { step = 0, nextAtMs = nil },
		lastSyncAtMs = nil,
		inbox = { generation = initialGeneration + 1, emails = {} },
		continueSync = nil,
	}

	local function log(msg)
		host.log(protocol.LOG_PREFIX .. msg)
	end

	local stateStore = createStateStore(host, log, protocol)

	local function displayAccount()
		if cfg.accountLabel ~= "" then
			return cfg.accountLabel
		end
		return (runtime.session and runtime.session.accountName) or cfg.username
	end

	local function computeStatus()
		if runtime.phase == "suspended" then
			return "suspended"
		end
		if cfg.status ~= nil then
			return cfg.status
		end
		if cfg.offline then
			return "offline"
		end
		if runtime.lastError ~= "" or runtime.sseRetry.step > 0 then
			return "retrying"
		end
		if runtime.phase == "resuming" then
			return "resuming"
		end
		if runtime.lastSyncAtMs ~= nil and runtime.session ~= nil then
			return "connected"
		end
		return "starting"
	end

	local function canSync()
		return runtime.phase ~= "suspended" and not cfg.offline and cfg.status == nil
	end

	local function canWrite()
		local session = runtime.session
		return canSync() and session ~= nil and not session.isReadOnly and session.readOnlyNotice == nil
	end

	local function publishUiState()
		-- Each state.set is a separate event in the other entries. Publish the
		-- account, rows and permitted actions together, including during a switch.
		local view = table.clone(runtime.inbox)
		view.account = displayAccount()
		view.status = computeStatus()
		view.statusDetail = cfg.detail or runtime.lastError
		view.canWrite = canWrite()
		view.writeNotice = (runtime.session and runtime.session.readOnlyNotice) or runtime.writeError
		view.markingIds = {}
		for id in pairs(runtime.markingIds) do
			view.markingIds[id] = true
		end
		host.state.set("inbox", view)
	end

	local function resetRetry(retryState)
		retryState.step = 0
		retryState.nextAtMs = nil
	end

	local function advanceBackoff(retryState)
		retryState.step = math.min(retryState.step + 1, #BACKOFF_SECONDS)
		local delaySec = BACKOFF_SECONDS[retryState.step]
		retryState.nextAtMs = readNowMs() + delaySec * 1000
		return delaySec
	end

	local function scheduleSyncRetry(reason)
		local delaySec = advanceBackoff(runtime.syncRetry)
		runtime.lastError = (reason ~= nil and reason ~= "") and tostring(reason) or "sync failed"
		if runtime.phase == "resuming" then
			runtime.phase = "active"
		end
		publishUiState()
		log("retry scheduled in " .. tostring(delaySec) .. "s (" .. runtime.lastError .. ")")
	end

	local function scheduleSseRetry(reason)
		local delaySec = advanceBackoff(runtime.sseRetry)
		publishUiState()
		log("sse retry scheduled in " .. tostring(delaySec) .. "s (" .. reason .. ")")
	end

	local requestSync

	local function stopStream()
		local stream = runtime.stream
		if stream then
			runtime.stream = nil
			if stream.handle then
				stream.handle.stop()
			end
		end
	end

	local function stopOperations()
		stopStream()
		runtime.sync = nil
		runtime.continueSync = nil
		runtime.followUpCount = 0
		runtime.markingIds = {}
		runtime.writeError = ""
	end

	local function invalidateAuth()
		stopOperations()
		runtime.session = nil
		resetRetry(runtime.sseRetry)
		-- A new generation invalidates old clicks. Omit the unknown count until sync.
		runtime.inbox = { generation = runtime.inbox.generation + 1, emails = {} }
		runtime.lastSyncAtMs = nil
	end

	local function handleAuthRejected(status)
		invalidateAuth()
		scheduleSyncRetry("Authentication rejected (" .. status .. ") — check credentials in settings")
	end

	local function openStreamIfReady()
		local session = runtime.session
		if runtime.stream or not session or not session.eventSourceUrl or runtime.sseRetry.nextAtMs ~= nil then
			return
		end
		local conn = { lastActivity = readNowMs(), handle = nil }
		runtime.stream = conn
		local feedLine = protocol.createSseFrameParser()
		local req = applyAuth({ url = session.eventSourceUrl }, { "Accept: text/event-stream" }, session.auth)
		local handle = host.httpStream(req, function(line)
			if runtime.stream ~= conn then
				return
			end
			local frame, active = feedLine(line)
			if not active then
				return
			end
			conn.lastActivity = readNowMs()
			local recovered = runtime.sseRetry.step > 0
			if recovered then
				resetRetry(runtime.sseRetry)
				publishUiState()
			end
			-- EventSource has no sinceState parameter. Catch up once on recovery,
			-- even if the first activity was just a heartbeat.
			local state = frame and protocol.parseSseStateChange(frame.eventType, frame.rawData, session.accountId, host.json.decode)
			if recovered or (state and state ~= stateStore.emailState) then
				requestSync()
			end
		end, function(result)
			if runtime.stream ~= conn then
				return
			end
			runtime.stream = nil
			local status = result.status
			if status == 401 or status == 403 then
				handleAuthRejected(status)
			elseif status == 404 or status == 405 or status == 501 then
				session.eventSourceUrl = nil
				resetRetry(runtime.sseRetry)
				publishUiState()
				log("SSE push unsupported by server (" .. status .. "); using polling")
			else
				scheduleSseRetry("sse closed (status=" .. status .. ")")
			end
		end)
		if not handle then
			if runtime.stream == conn then
				runtime.stream = nil
				scheduleSseRetry("httpStream refused")
			end
			return
		end
		if runtime.stream ~= conn then
			handle.stop()
			return
		end
		conn.handle = handle
	end

	local function updateUnreadSnapshot(query, list, inboxId)
		runtime.inbox = {
			generation = runtime.inbox.generation,
			count = query.total,
			emails = protocol.buildUnreadEmailList(query.ids, list, inboxId),
		}
	end

	local function finishSyncFailure(reason, continuation)
		runtime.sync = nil
		runtime.continueSync = continuation
		runtime.followUpCount = 0
		scheduleSyncRetry(reason)
	end

	local function finishCommittedSync(snapshotFresh)
		runtime.lastError = snapshotFresh and "" or "unread snapshot incomplete"
		runtime.writeError = ""
		if runtime.phase == "resuming" then
			runtime.phase = "active"
		end
		if snapshotFresh then
			runtime.lastSyncAtMs = readNowMs()
			resetRetry(runtime.syncRetry)
		end

		local sync = runtime.sync
		openStreamIfReady()
		if runtime.sync ~= sync then
			return
		end
		local wantFollowUp = sync.pending
		runtime.sync = nil
		if wantFollowUp and runtime.followUpCount < MAX_FOLLOW_UP_SYNCS then
			runtime.followUpCount += 1
			publishUiState()
			requestSync()
			return
		end
		runtime.followUpCount = 0
		if not snapshotFresh then
			scheduleSyncRetry(runtime.lastError)
		elseif wantFollowUp then
			scheduleSyncRetry("follow-up sync cap reached (" .. tostring(MAX_FOLLOW_UP_SYNCS) .. ")")
		else
			publishUiState()
		end
	end

	local function requestJson(req, onDone, mark)
		-- Each sequential sync request gets a fresh deadline. A timed-out sync
		-- and each independent write lose ownership of their late response.
		local operation = mark or runtime.sync
		local startedAt = readNowMs()
		operation.deadline = startedAt + HTTP_TIMEOUT_MS
		local accepted = host.http(req, function(res)
			local current = if mark then runtime.markingIds[mark.id] else runtime.sync
			if current ~= operation then
				return
			end
			local status = res.status
			if not res.ok then
				-- Status 0 indicates an accepted request that failed in transit.
				-- Noctalia omits the curl error code, so elapsed time distinguishes
				-- instant DNS/TLS errors from ~30 s dead-socket timeouts.
				local elapsed = math.max(0, readNowMs() - startedAt) / 1000
				onDone(nil, string.format("network error after %.1fs", elapsed), 0)
			elseif status == 401 or (status == 403 and not mark) then
				handleAuthRejected(status)
			elseif status == 301 or status == 302 or status == 303 or status == 307 or status == 308 then
				onDone(nil, "Server redirected (" .. status .. ") — use the direct JMAP session URL", status)
			elseif status == 404 then
				onDone(nil, "Endpoint not found (404) — check JMAP session URL", status)
			elseif status < 200 or status >= 300 then
				onDone(nil, "HTTP " .. status, status)
			else
				local decoded = host.json.decode(res.body)
				if type(decoded) == "table" then
					onDone(decoded)
				else
					onDone(nil, "invalid JSON response", status)
				end
			end
		end)
		if not accepted then
			onDone(nil, "http queue busy")
		end
	end

	local function postJmap(methodCalls, onResult, mark)
		local session = runtime.session
		local body, err = host.json.encode(protocol.buildJmapRequest(methodCalls))
		if body == nil then
			onResult(nil, "encode error: " .. tostring(err))
			return
		end
		local req = applyAuth({
			url = session.apiUrl,
			method = "POST",
			body = body,
		}, {
			"Accept: application/json",
			"Content-Type: application/json",
		}, session.auth)
		requestJson(req, function(decoded, reqErr, status)
			if not decoded then
				onResult(nil, reqErr, status)
				return
			end
			local responses = decoded.methodResponses
			if type(responses) ~= "table" then
				onResult(nil, "missing jmap methodResponses")
				return
			end
			for _, response in ipairs(responses) do
				local data = type(response) == "table" and response[2]
				if type(data) == "table" and data.accountId ~= nil and data.accountId ~= session.accountId then
					onResult(nil, "unexpected JMAP response account")
					return
				end
			end
			onResult(responses)
		end, mark)
	end

	local function notificationTitle()
		return protocol.nonEmptyString(displayAccount()) or protocol.DEFAULT_TITLE
	end

	local function latchReadOnly(reason, source)
		local alreadyLatched = runtime.session.readOnlyNotice ~= nil
		runtime.session.readOnlyNotice = READ_ONLY_NOTICE
		publishUiState()
		if alreadyLatched then
			return
		end
		log("mark-as-read disabled (" .. tostring(reason) .. ")")
		if source == "toast" then
			host.notify(notificationTitle(), READ_ONLY_NOTICE)
		end
	end

	local function markEmailRead(emailId, source)
		if not protocol.isId(emailId) or not canWrite() or runtime.markingIds[emailId] ~= nil then
			return
		end

		local mark = { id = emailId }
		runtime.markingIds[emailId] = mark
		runtime.writeError = ""
		publishUiState()

		local accountId = runtime.session.accountId
		postJmap({ protocol.emailMarkReadCall(accountId, emailId) }, function(responses, err, status)
			runtime.markingIds[emailId] = nil

			local result = if responses
				then protocol.parseEmailMarkReadResponse(responses, emailId)
				else { ok = false, readOnly = status == 403, uncertain = status == 0, reason = err }
			if not result.ok then
				if result.readOnly then
					latchReadOnly(result.reason, source)
					return
				end
				-- A lost reply (status 0) or serverPartialFail (RFC 8620 §3.6.2) can leave
				-- the write applied on the server; reconcile without repeating the write.
				runtime.writeError = if result.uncertain
					then "Could not confirm read status"
					else "Could not mark as read: " .. result.reason
				publishUiState()
				log("mark-as-read failed: " .. result.reason)
				if result.uncertain then
					requestSync()
				end
				return
			end

			-- Never overwrite stateStore's emailState cursor with Email/set.newState:
			-- concurrent arrivals would be skipped. Refresh badge and list via normal sync.
			publishUiState()
			resetRetry(runtime.syncRetry)
			requestSync()
		end, mark)
	end

	local function notifyNewMail(emails)
		local total, cap = #emails, cfg.maxNotificationsPerSync
		-- Reserve the last notification for a summary only when the batch overflows.
		local singles = if total <= cap then total else cap - 1
		local prefix = tostring(runtime.inbox.generation) .. ":"
		if singles > 0 then
			local actions = {
				{ id = "default", label = if protocol.hasOpenCommand(host) then "Open mail" else "Open inbox" },
			}
			if canWrite() then
				table.insert(actions, { id = "mark-read", label = "Mark read" })
			end
			for i = 1, singles do
				local email = emails[i]
				local title, body = protocol.formatNotification(email)
				host.notify(title, body, {
					actions = actions,
					onAction = "onNotificationAction",
					context = prefix .. "email:" .. email.id,
				})
				-- Record immediately after each delivered toast so an aborted callback
				-- does not repeat delivered toasts when the timed-out sync retries.
				stateStore.recordNotified(email.id)
			end
		end
		if total > singles then
			local suffix = if singles == 0 then " unread emails in Inbox" else " more unread emails in Inbox"
			host.notify(notificationTitle(), tostring(total - singles) .. suffix, {
				actions = { { id = "default", label = "Open inbox" } },
				onAction = "onNotificationAction",
				context = prefix .. "inbox",
			})
			for i = singles + 1, total do
				stateStore.recordNotified(emails[i].id)
			end
		end
	end

	-- Each Email/get references the preceding call, so a pair must stay in
	-- one request. Only split the two independent pairs on constrained servers.
	local function postInbox(calls, onResult)
		local maxCalls = runtime.session.maxCalls
		if maxCalls < 2 then
			onResult(nil, "JMAP result references require maxCallsInRequest of at least 2")
			return
		end
		local split = #calls > maxCalls
		local primary = if split then { calls[1], calls[2] } else calls
		postJmap(primary, function(responses, err)
			if not responses then
				onResult(nil, err)
				return
			end
			-- Record the account's pre-query state before a separate preview
			-- can fail or trigger reauthentication.
			local anchor = protocol.initialEmailState(primary, responses)
			if anchor then
				stateStore.anchor = anchor
			end
			if not split then
				onResult(responses)
				return
			end
			postJmap({ calls[3], calls[4] }, function(unread)
				-- A failed preview must not discard a valid change set.
				if unread then
					table.move(unread, 1, #unread, #responses + 1, responses)
				end
				onResult(responses)
			end)
		end)
	end

	local function loadInitialInbox(accountId, inboxId, onChanged)
		local batchSize = runtime.session.emailGetLimit
		local ids, emails, seen = {}, {}, {}
		local firstQuery

		local function fetchPage()
			local position = #ids
			local limit = math.min(batchSize, protocol.MAX_INBOX_ITEMS - position)
			local calls = protocol.initialInboxCalls(accountId, inboxId, position, limit)
			postInbox(calls, function(responses, err)
				if not responses then
					finishSyncFailure("unread preview: " .. err)
					return
				end
				if not stateStore.anchor then
					finishSyncFailure("missing pre-query Email state")
					return
				end
				local page = protocol.parseUnreadPair(responses, position, limit)
				if
					not page
					or page.query.position ~= position
					or not protocol.nonEmptyString(page.state)
					or not protocol.nonEmptyString(page.query.queryState)
				then
					finishSyncFailure("invalid unread query page")
					return
				end
				local query = page.query
				firstQuery = firstQuery or query
				if query.queryState ~= firstQuery.queryState or query.total ~= firstQuery.total then
					finishSyncFailure("unread query changed during pagination")
					return
				end
				for _, id in ipairs(query.ids) do
					if seen[id] then
						finishSyncFailure("repeated ID in unread preview")
						return
					end
					seen[id] = true
					table.insert(ids, id)
				end
				table.move(page.list, 1, #page.list, #emails + 1, emails)
				-- Each non-final page must add at least one ID, up to the preview limit.
				if #ids < math.min(query.total, protocol.MAX_INBOX_ITEMS) then
					fetchPage()
					return
				end
				updateUnreadSnapshot({ ids = ids, total = query.total }, emails, inboxId)
				-- Only creations since the anchor can notify. Historical unread IDs
				-- never enter the notification history or evict real notifications.
				if page.state == stateStore.anchor then
					stateStore.commit(page.state)
					finishCommittedSync(true)
				else
					onChanged(accountId, inboxId)
				end
			end)
		end

		fetchPage()
	end

	local function runCatchUp(accountId, inboxId)
		local initialState = stateStore.anchor or stateStore.emailState
		if not initialState then
			loadInitialInbox(accountId, inboxId, runCatchUp)
			return
		end

		local batchSize = runtime.session.emailGetLimit
		local visitedStates = {}
		-- Changes for one email can span pages (RFC 8620 §5.2). A created ID
		-- maps to its latest metadata, or false until a later update is resolved.
		local candidates = {}
		local function mergeGet(result, includeNew)
			for _, email in ipairs(result.list) do
				local id = email.id
				if includeNew or candidates[id] ~= nil then
					candidates[id] = email
				end
			end
			for _, id in ipairs(result.notFound or {}) do
				candidates[id] = nil
			end
		end

		local function reconcile(page, unread)
			for _, id in ipairs(page.updated) do
				if candidates[id] then
					candidates[id] = false
				end
			end
			mergeGet(page.created, true)
			if unread then
				mergeGet(unread, false)
			end
			for _, id in ipairs(page.destroyed) do
				candidates[id] = nil
			end
		end

		local function finishCatchUp(newState, snapshotFresh)
			local refreshIds = {}
			for id, email in pairs(candidates) do
				if not email then
					table.insert(refreshIds, id)
				end
			end
			local function refreshBatch(offset)
				if offset > #refreshIds then
					local pending = protocol.filterNotifiableEmails(candidates, inboxId, stateStore.notifiedSet)
					notifyNewMail(pending)
					stateStore.commit(newState)
					finishCommittedSync(snapshotFresh)
					return
				end
				local last = math.min(offset + batchSize - 1, #refreshIds)
				local batch = table.move(refreshIds, offset, last, 1, {})
				postJmap({ protocol.emailsGetCall(accountId, batch) }, function(responses, err)
					if not responses then
						finishSyncFailure("unread metadata: " .. err)
						return
					end
					local result, parseErr = protocol.parseEmailsGetResponse(responses, batch)
					if not result then
						finishSyncFailure(parseErr)
						return
					end
					mergeGet(result, false)
					refreshBatch(last + 1)
				end)
			end
			refreshBatch(1)
		end

		local function fetchChanges(sinceState, page)
			visitedStates[sinceState] = true
			local calls = protocol.emailChangesFetchCalls(accountId, inboxId, sinceState, batchSize)
			postInbox(calls, function(responses, err)
				if not responses then
					finishSyncFailure("changes: " .. err)
					return
				end
				local parsed, parseErr = protocol.parseEmailChangesResponse(responses, sinceState)
				local unread = protocol.parseUnreadPair(responses, 0, math.min(batchSize, protocol.MAX_INBOX_ITEMS))
				if unread then
					updateUnreadSnapshot(unread.query, unread.list, inboxId)
				end
				if parseErr then
					finishSyncFailure(parseErr)
					return
				end
				if parsed.kind == "cannotCalculateChanges" then
					if stateStore.anchor then
						stateStore.anchor = nil
						finishSyncFailure("pre-query state expired during reconciliation")
					else
						log("change history expired; refreshing unread snapshot")
						loadInitialInbox(accountId, inboxId, runCatchUp)
					end
					return
				end
				reconcile(parsed, unread)
				if not parsed.hasMoreChanges then
					finishCatchUp(parsed.newState, unread ~= nil)
					return
				end
				if visitedStates[parsed.newState] then
					finishSyncFailure("server returned hasMoreChanges without advancing state")
					return
				end
				openStreamIfReady()
				if page >= MAX_FOLLOW_UP_SYNCS then
					-- Yield through the retry timer without resetting the notification budget.
					finishSyncFailure("follow-up sync cap reached", function()
						fetchChanges(parsed.newState, 0)
					end)
					return
				end
				fetchChanges(parsed.newState, page + 1)
			end)
		end

		fetchChanges(initialState, 0)
	end

	local function runJmapSync()
		local accountId = runtime.session.accountId
		local inboxId = stateStore.inboxId
		if inboxId then
			runCatchUp(accountId, inboxId)
			return
		end
		postJmap({ protocol.mailboxGetCall(accountId) }, function(responses, err)
			if not responses then
				finishSyncFailure("mailbox lookup: " .. err)
				return
			end
			local discovered, mbErr = protocol.parseMailboxInboxResponse(responses)
			if discovered == nil then
				finishSyncFailure(mbErr)
				return
			end
			stateStore.setInboxId(discovered)
			runCatchUp(accountId, discovered)
		end)
	end

	local function ensureSession(onReady)
		if runtime.session then
			onReady()
			return
		end
		if not stateStore.load() then
			finishSyncFailure("cannot read persisted state")
			return
		end
		local token = cfg.apiToken
		if cfg.tokenFile ~= "" then
			token = protocol.parseSecretLine(host.readFile(cfg.tokenFile))
			if not token then
				finishSyncFailure("token file unavailable")
				return
			end
			if not validSecret(cfg.authMode, token) then
				finishSyncFailure("token file contains invalid characters")
				return
			end
		end

		local auth = { mode = cfg.authMode, username = cfg.username, token = token }
		local req = applyAuth({
			url = cfg.sessionUrl,
			method = "GET",
		}, {
			"Accept: application/json",
		}, auth)
		requestJson(req, function(decoded, err)
			local session = protocol.parseSession(decoded, SSE_PING_SECONDS)
			if not session then
				finishSyncFailure(err or "invalid jmap session payload")
				return
			end
			session.auth = auth
			runtime.session = session
			runtime.writeError = ""
			stateStore.bindAccount(cfg.sessionUrl, session.accountId)
			publishUiState()
			onReady()
		end)
	end

	requestSync = function()
		-- A retry from the saved cursor covers every intervening SSE change.
		if not canSync() or (runtime.syncRetry.nextAtMs ~= nil and readNowMs() < runtime.syncRetry.nextAtMs) then
			return
		end
		if runtime.sync then
			runtime.sync.pending = true
			return
		end
		runtime.syncRetry.nextAtMs = nil
		runtime.sync = { pending = false }
		local resume = runtime.continueSync
		runtime.continueSync = nil
		ensureSession(resume or runJmapSync)
	end

	local controller = {}

	function controller.init()
		cfg = readConfig(host, protocol)
		publishUiState()
		host.setUpdateInterval(5000)
		host.state.watch("sync_requested_at", function()
			resetRetry(runtime.syncRetry)
			requestSync()
		end)
		host.state.watch("mark_read_request", function(val)
			if type(val) == "table" and val.generation == runtime.inbox.generation then
				markEmailRead(val.id, "panel")
			end
		end)
		requestSync()
	end

	function controller.update()
		if not canSync() then
			return
		end
		local now = readNowMs()
		if runtime.sync and runtime.sync.deadline and now >= runtime.sync.deadline then
			finishSyncFailure("sync timed out")
		end
		local markTimedOut = false
		for id, entry in pairs(runtime.markingIds) do
			if entry.deadline and now >= entry.deadline then
				runtime.markingIds[id] = nil
				markTimedOut = true
			end
		end
		if markTimedOut then
			runtime.writeError = "Mark as read timed out"
			publishUiState()
			-- Timeout does not prove the write failed on the server; reconcile via sync.
			requestSync()
		end
		if runtime.stream and now - runtime.stream.lastActivity >= SSE_IDLE_MS then
			stopStream()
			scheduleSseRetry("SSE heartbeat timed out")
		end
		-- A failing unread query can keep the sync retry timer armed indefinitely.
		if runtime.sseRetry.nextAtMs ~= nil and now >= runtime.sseRetry.nextAtMs then
			runtime.sseRetry.nextAtMs = nil
			openStreamIfReady()
		end
		if runtime.syncRetry.nextAtMs ~= nil then
			if now >= runtime.syncRetry.nextAtMs then
				requestSync()
			end
		elseif
			not runtime.sync
			and runtime.lastSyncAtMs ~= nil
			and (now - runtime.lastSyncAtMs) >= cfg.pollFallbackMs
		then
			requestSync()
		end
	end

	function controller.onSuspend()
		runtime.phase = "suspended"
		runtime.lastError = ""
		stopOperations()
		publishUiState()
	end

	function controller.onResume()
		cfg.offline = host.getSetting("shell.offline_mode") == true
		runtime.phase = cfg.offline and "active" or "resuming"
		runtime.lastError = ""
		stopOperations()
		resetRetry(runtime.syncRetry)
		resetRetry(runtime.sseRetry)
		publishUiState()
		requestSync()
	end

	function controller.onConfigChanged()
		local previous = cfg
		cfg = readConfig(host, protocol)
		local authChanged = previous.sessionUrl ~= cfg.sessionUrl
			or previous.authMode ~= cfg.authMode
			or previous.username ~= cfg.username
			or previous.apiToken ~= cfg.apiToken
			or previous.tokenFile ~= cfg.tokenFile
		if not authChanged and previous.offline == cfg.offline then
			-- Display and opener edits must not clear a retry or queue another sync.
			publishUiState()
			return
		end
		runtime.lastError = ""
		if runtime.phase ~= "suspended" then
			runtime.phase = if not authChanged and not cfg.offline and runtime.lastSyncAtMs ~= nil
				then "resuming" else "active"
		end
		if authChanged then
			invalidateAuth()
		elseif cfg.offline then
			stopOperations()
		end
		resetRetry(runtime.syncRetry)
		resetRetry(runtime.sseRetry)
		publishUiState()
		requestSync()
	end

	function controller.onIpc(event)
		if event == "sync" or event == "refresh" then
			resetRetry(runtime.syncRetry)
			requestSync()
		end
	end

	function controller.onNotificationAction(actionId, context)
		if type(context) ~= "string" then
			return
		end
		local generation, target = string.match(context, "^(%d+):(.+)$")
		if generation ~= tostring(runtime.inbox.generation) then
			return
		end
		local id = string.match(target, "^email:(.+)$")
		if actionId == "mark-read" then
			markEmailRead(id, "toast")
		elseif actionId == "default" or actionId == nil or actionId == "" then
			if target == "inbox" or (protocol.isId(id) and not protocol.openInClient(host, id)) then
				host.togglePanel(protocol.PANEL_ID)
			end
		end
	end

	function controller.onExit()
		runtime.phase = "suspended"
		stopOperations()
	end

	return controller
end

return M
