--!nonstrict

local M = {}

local STATE_VERSION = 1
local MAX_NOTIFIED_IDS = 500
local MAX_SCAN_PAGES = 20
local MAX_FOLLOW_UP_SYNCS = 10
local HTTP_TIMEOUT_MS = 60000
local SSE_PING_SECONDS = 300
local SSE_IDLE_MS = (SSE_PING_SECONDS + 60) * 1000
local BACKOFF_SECONDS = { 2, 5, 15, 30, 60 }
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
	local state = {
		server = nil,
		accountId = nil,
		inboxId = nil,
		emailState = nil,
		notifiedIds = {},
		notifiedSet = {},
	}
	local dirty = false
	local loaded = false

	local store = {}

	local function stateFilePath()
		local dir = host.pluginDataDir()
		if type(dir) ~= "string" or dir == "" then
			return nil
		end
		return dir .. "/state.json"
	end

	local function rememberNotified(id)
		if not protocol.isId(id) or state.notifiedSet[id] then
			return false
		end
		state.notifiedSet[id] = true
		table.insert(state.notifiedIds, id)
		while #state.notifiedIds > MAX_NOTIFIED_IDS do
			local evicted = table.remove(state.notifiedIds, 1)
			if evicted ~= nil then
				state.notifiedSet[evicted] = nil
			end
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
			server = state.server,
			accountId = state.accountId,
			inboxId = state.inboxId,
			emailState = state.emailState,
		}
		-- Omit an empty list so Noctalia's JSON encoder never serializes `{}` as a JSON object.
		if #state.notifiedIds > 0 then
			payload.notifiedIds = state.notifiedIds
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
		state.server = protocol.nonEmptyString(decoded.server)
		state.accountId = decoded.accountId
		state.inboxId = protocol.isId(decoded.inboxId) and decoded.inboxId or nil
		state.emailState = protocol.nonEmptyString(decoded.emailState)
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
		local changed = (state.server ~= nil and state.server ~= server)
			or (state.accountId ~= nil and state.accountId ~= accountId)
		if state.server == nil and state.accountId ~= nil then
			dirty = true -- Migrate existing v1 state even if its cursor is unchanged.
		end
		state.server = server
		state.accountId = accountId
		if changed then
			state.inboxId = nil
			state.emailState = nil
			state.notifiedIds = {}
			state.notifiedSet = {}
			dirty = false
		end
		return changed
	end

	function store.getInboxId()
		return state.inboxId
	end

	function store.setInboxId(inboxId)
		if state.inboxId ~= inboxId then
			state.inboxId = inboxId
			dirty = true
		end
	end

	function store.getEmailState()
		return state.emailState
	end

	function store.filterUnnotified(emails, inboxId)
		return protocol.filterNotifiableEmails(emails, inboxId, state.notifiedSet)
	end

	function store.recordEnqueued(accountIdSnapshot, ids)
		if state.accountId ~= accountIdSnapshot then
			return
		end
		for _, id in ipairs(ids) do
			if rememberNotified(id) then
				dirty = true
			end
		end
	end

	function store.commitSyncState(newEmailState)
		if newEmailState ~= nil and newEmailState ~= state.emailState then
			state.emailState = newEmailState
			dirty = true
		end
		if dirty and save() then
			dirty = false
		end
	end

	function store.suppressHistory(initialIds, arrivals)
		-- Unread queries are newest first. Retain the most recent ids on eviction.
		for i = math.min(#initialIds, MAX_NOTIFIED_IDS), 1, -1 do
			local id = initialIds[i]
			if not arrivals[id] and rememberNotified(id) then
				dirty = true
			end
		end
	end

	function store.commitBootstrap(inboxId, emailState)
		store.setInboxId(inboxId)
		store.commitSyncState(emailState)
	end

	return store
end

local function createSseStream(host, protocol, callbacks)
	local activeStream = nil
	local stream = {}

	function stream.isActive()
		return activeStream ~= nil
	end

	function stream.stop()
		local conn = activeStream
		if conn == nil then
			return
		end
		activeStream = nil
		if conn.handle ~= nil and type(conn.handle.stop) == "function" then
			conn.handle.stop()
		end
	end

	function stream.checkTimeout(now)
		if activeStream and now - activeStream.lastActivity >= SSE_IDLE_MS then
			stream.stop()
			callbacks.onClosed("SSE heartbeat timed out")
		end
	end

	function stream.open(url, auth, accountId)
		if activeStream ~= nil then
			return
		end
		local conn = { handle = nil, lastActivity = host.nowMs() }
		activeStream = conn
		local feedSseLine = protocol.createSseFrameParser()

		local req = applyAuth({ url = url }, { "Accept: text/event-stream" }, auth)
		local handle = host.httpStream(req, function(rawLine)
			if activeStream ~= conn then
				return
			end
			local frame, sawActivity = feedSseLine(rawLine)
			local nextEmailState = nil
			if frame ~= nil then
				nextEmailState =
					protocol.parseSseStateChange(frame.eventType, frame.rawData, accountId, host.json.decode)
			end
			if sawActivity then
				conn.lastActivity = host.nowMs()
				callbacks.onActivity(nextEmailState)
			end
		end, function(result)
			if activeStream ~= conn then
				return
			end
			activeStream = nil
			local status = (type(result) == "table" and result.status) or 0
			if status == 401 or status == 403 then
				callbacks.onAuthRejected(status)
			elseif status == 404 or status == 405 or status == 501 then
				callbacks.onUnsupported(status)
			else
				callbacks.onClosed("sse closed (status=" .. tostring(status) .. ")")
			end
		end)

		if activeStream ~= conn then
			if handle ~= nil and type(handle.stop) == "function" then
				handle.stop()
			end
			return
		end
		if handle == nil then
			activeStream = nil
			callbacks.onClosed("httpStream refused")
		else
			conn.handle = handle
		end
	end

	return stream
end

function M.createService(host, protocol)
	assert(type(host) == "table", "host adapter is required")
	assert(type(protocol) == "table", "protocol module is required")
	local h = host

	local cfg = {
		sessionUrl = "",
		authMode = "bearer",
		username = "",
		apiToken = "",
		tokenFile = "",
		accountLabel = "",
		pollFallbackMs = protocol.DEFAULT_POLL_FALLBACK_SECONDS * 1000,
		maxNotificationsPerSync = protocol.DEFAULT_MAX_NOTIFICATIONS_PER_SYNC,
	}

	-- Noctalia preserves shared state across service reloads and still routes
	-- clicks on earlier desktop toasts to the reloaded service.
	local previousInbox = h.state and h.state.get and h.state.get("inbox")
	local initialGeneration = type(previousInbox) == "table" and type(previousInbox.generation) == "number"
			and previousInbox.generation
		or 0

	local runtime = {
		session = nil,
		configStatus = nil,
		configDetail = "",
		offline = false,
		lastError = "",
		sseUnsupported = false,
		writeError = "",
		markingIds = {},
		markingSnapshot = {},
		-- phase: "active" | "suspended" | "resuming"
		phase = "active",
		-- syncState: "idle" | "running" | "running_with_pending"
		syncState = "idle",
		followUpCount = 0,
		syncEpoch = 0,
		syncRetry = { step = 0, nextAtMs = 0 },
		sseRetry = { step = 0, nextAtMs = 0 },
		lastSyncAtMs = 0,
		inbox = { generation = initialGeneration + 1, emails = {} },
		syncDeadlineMs = 0,
		continueSync = nil,
	}

	local lastPublished = {}

	local function log(msg)
		h.log(protocol.LOG_PREFIX .. msg)
	end

	local stateStore = createStateStore(h, log, protocol)

	local function displayAccount()
		if cfg.accountLabel ~= "" then
			return cfg.accountLabel
		end
		if runtime.session ~= nil and type(runtime.session.accountName) == "string" and runtime.session.accountName ~= "" then
			return runtime.session.accountName
		end
		if cfg.authMode == "basic" and cfg.username ~= "" then
			return cfg.username
		end
		return ""
	end

	local function computeStatus()
		if runtime.phase == "suspended" then
			return "suspended"
		end
		if runtime.configStatus ~= nil then
			return runtime.configStatus
		end
		if runtime.offline then
			return "offline"
		end
		if runtime.syncRetry.step > 0 or runtime.sseRetry.step > 0 then
			return "retrying"
		end
		if runtime.phase == "resuming" then
			return "resuming"
		end
		if runtime.lastSyncAtMs > 0 and runtime.session ~= nil then
			return "connected"
		end
		return "starting"
	end

	local function isOfflineMode()
		return type(h.getSetting) == "function" and h.getSetting("shell.offline_mode") == true
	end

	local function setPublished(key, val)
		if val ~= nil and lastPublished[key] ~= val then
			lastPublished[key] = val
			h.state.set(key, val)
		end
	end

	local function canWrite()
		local session = runtime.session
		return not runtime.offline and session ~= nil and not session.isReadOnly and session.readOnlyNotice == nil
	end

	local function publishUiState()
		if not h.state or not h.state.set then
			return
		end
		local detail = runtime.configDetail ~= "" and runtime.configDetail or runtime.lastError
		setPublished("status", computeStatus())
		setPublished("status_detail", detail)
		setPublished("account", displayAccount())
		setPublished("inbox", runtime.inbox)
		setPublished("can_write", canWrite())
		setPublished("marking_ids", runtime.markingSnapshot)
		setPublished("write_notice", (runtime.session and runtime.session.readOnlyNotice) or runtime.writeError)
	end

	local function readConfig()
		local function intVal(raw, fallback, minVal, maxVal)
			if type(raw) == "number" then
				local n = math.floor(raw)
				if n < minVal then
					return minVal
				end
				if n > maxVal then
					return maxVal
				end
				return n
			end
			return fallback
		end

		cfg.sessionUrl = protocol.trim(h.getConfig("session_url"))
		local rawAuthMode = string.lower(protocol.trim(h.getConfig("auth_mode")))
		cfg.authMode = rawAuthMode ~= "" and rawAuthMode or "bearer"
		cfg.username = if cfg.authMode == "basic" then protocol.trim(h.getConfig("username")) else ""
		cfg.tokenFile = protocol.trim(h.getConfig("token_file"))
		cfg.apiToken = if cfg.tokenFile == "" then protocol.trim(h.getConfig("api_token")) else ""
		cfg.accountLabel = protocol.trim(h.getConfig("account_label"))
		cfg.pollFallbackMs = intVal(
			h.getConfig("poll_fallback_seconds"),
			protocol.DEFAULT_POLL_FALLBACK_SECONDS,
			30,
			3600
		) * 1000
		cfg.maxNotificationsPerSync = intVal(
			h.getConfig("max_notifications_per_sync"),
			protocol.DEFAULT_MAX_NOTIFICATIONS_PER_SYNC,
			1,
			100
		)
		-- Read on every config check so Noctalia tracks shell.offline_mode changes.
		runtime.offline = isOfflineMode()

		if cfg.sessionUrl == "" then
			runtime.configStatus = "unconfigured"
			runtime.configDetail = "Set JMAP session URL in settings"
		elseif not protocol.isHttpsUrl(cfg.sessionUrl) then
			runtime.configStatus = "invalid_config"
			runtime.configDetail = "JMAP session URL must be a valid https:// URL"
		elseif cfg.authMode ~= "basic" and cfg.authMode ~= "bearer" then
			runtime.configStatus = "invalid_config"
			runtime.configDetail = "Choose Bearer or HTTP Basic authentication"
		elseif cfg.authMode == "basic" and cfg.username == "" then
			runtime.configStatus = "unconfigured"
			runtime.configDetail = "Set username for HTTP Basic authentication"
		elseif string.find(cfg.username, "[:%c]") ~= nil then
			runtime.configStatus = "invalid_config"
			runtime.configDetail = "HTTP Basic username cannot contain ':' or control characters"
		elseif cfg.tokenFile == "" and cfg.apiToken == "" then
			runtime.configStatus = "unconfigured"
			runtime.configDetail = "Set API token or token file in settings"
		elseif cfg.tokenFile == "" and not validSecret(cfg.authMode, cfg.apiToken) then
			runtime.configStatus = "invalid_config"
			runtime.configDetail = if cfg.authMode == "basic"
				then "Password cannot contain control characters"
				else "API token cannot contain spaces or control characters"
		else
			runtime.configStatus = nil
			runtime.configDetail = ""
		end
	end

	local function resetRetry(retryState)
		retryState.step = 0
		retryState.nextAtMs = 0
	end

	local function advanceBackoff(retryState)
		retryState.step = math.min(retryState.step + 1, #BACKOFF_SECONDS)
		local delaySec = BACKOFF_SECONDS[retryState.step]
		retryState.nextAtMs = h.nowMs() + delaySec * 1000
		return delaySec
	end

	local function scheduleSyncRetry(reason)
		local delaySec = advanceBackoff(runtime.syncRetry)
		runtime.lastError = tostring(reason or "sync failed")
		if runtime.phase == "resuming" then
			runtime.phase = "active"
		end
		publishUiState()
		log("retry scheduled in " .. tostring(delaySec) .. "s (" .. reason .. ")")
	end

	local function scheduleSseRetry(reason)
		local delaySec = advanceBackoff(runtime.sseRetry)
		publishUiState()
		log("sse retry scheduled in " .. tostring(delaySec) .. "s (" .. reason .. ")")
	end

	local sseStream
	local requestSync

	local function rebuildMarkingSnapshot()
		local snap = {}
		for id in pairs(runtime.markingIds) do
			snap[id] = true
		end
		runtime.markingSnapshot = snap
	end

	local function clearMarkingIds()
		if next(runtime.markingIds) ~= nil then
			runtime.markingIds = {}
			runtime.markingSnapshot = {}
		end
	end

	local function cancelSync()
		runtime.syncEpoch += 1
		runtime.continueSync = nil
		runtime.syncState = "idle"
		runtime.followUpCount = 0
	end

	local function stopOperations()
		sseStream.stop()
		cancelSync()
		clearMarkingIds()
	end

	local function resetAccountView()
		-- Leave count nil (unknown) until the new account syncs; 0 would claim "caught up".
		runtime.inbox = { generation = runtime.inbox.generation + 1, emails = {} }
		runtime.lastSyncAtMs = 0
		clearMarkingIds()
		publishUiState()
	end

	local function invalidateAuth()
		stopOperations()
		runtime.session = nil
		runtime.sseUnsupported = false
		runtime.writeError = ""
		resetRetry(runtime.sseRetry)
		resetAccountView()
	end

	local function handleAuthRejected(reason)
		invalidateAuth()
		if runtime.phase ~= "suspended" and not runtime.offline and runtime.configStatus == nil then
			scheduleSyncRetry(reason)
		end
	end

	sseStream = createSseStream(h, protocol, {
		onActivity = function(nextEmailState)
			local recovered = runtime.sseRetry.step > 0 or runtime.sseRetry.nextAtMs > 0
			if recovered then
				resetRetry(runtime.sseRetry)
				publishUiState()
			end
			-- JMAP EventSource has no sinceState parameter, so catch up once on stream recovery.
			if recovered or (nextEmailState ~= nil and nextEmailState ~= stateStore.getEmailState()) then
				requestSync()
			end
		end,
		onAuthRejected = function(status)
			handleAuthRejected("Authentication rejected (" .. tostring(status) .. ") — check credentials in settings")
		end,
		onUnsupported = function(status)
			runtime.sseUnsupported = true
			resetRetry(runtime.sseRetry)
			publishUiState()
			log("SSE push unsupported by server (" .. tostring(status) .. "); using polling")
		end,
		onClosed = function(reason)
			if runtime.phase ~= "suspended" and not runtime.offline then
				scheduleSseRetry(reason)
			end
		end,
	})

	local function updateUnreadSnapshot(query, list, inboxId)
		runtime.inbox = {
			generation = runtime.inbox.generation,
			count = query.total,
			emails = protocol.buildUnreadEmailList(query.ids, list, inboxId),
		}
	end

	local function finishSyncFailure(reason)
		runtime.syncState = "idle"
		runtime.followUpCount = 0
		scheduleSyncRetry(reason or "sync failed")
	end

	local function openStreamIfReady()
		local epoch = runtime.syncEpoch
		if
			runtime.phase ~= "suspended"
			and not runtime.offline
			and runtime.configStatus == nil
			and not runtime.sseUnsupported
			and runtime.session
			and runtime.session.eventSourceUrl ~= nil
			and not sseStream.isActive()
			and runtime.sseRetry.nextAtMs == 0
		then
			sseStream.open(runtime.session.eventSourceUrl, runtime.session.auth, runtime.session.accountId)
		end
		-- Stream startup can synchronously reject auth or suspend the service.
		return runtime.syncEpoch == epoch and runtime.phase ~= "suspended" and not runtime.offline
	end

	local function finishSyncSuccess()
		local wantFollowUp = runtime.syncState == "running_with_pending"
		runtime.syncState = "idle"
		runtime.lastError = ""
		runtime.writeError = ""
		if runtime.phase == "resuming" then
			runtime.phase = "active"
		end
		runtime.lastSyncAtMs = h.nowMs()
		resetRetry(runtime.syncRetry)
		publishUiState()

		if not openStreamIfReady() or not wantFollowUp then
			runtime.followUpCount = 0
			return
		end

		if runtime.followUpCount >= MAX_FOLLOW_UP_SYNCS then
			runtime.followUpCount = 0
			scheduleSyncRetry("follow-up sync cap reached (" .. tostring(MAX_FOLLOW_UP_SYNCS) .. ")")
			return
		end

		runtime.followUpCount = runtime.followUpCount + 1
		requestSync()
	end

	local function requestJson(req, onDone, mark)
		local epoch = runtime.syncEpoch
		if not mark then
			-- Give each sequential sync request its own deadline, including
			-- pages in a long scan. Write actions track their own deadlines.
			runtime.syncDeadlineMs = h.nowMs() + HTTP_TIMEOUT_MS
		end
		local completed = false
		local function isCurrent()
			if completed then
				return false
			end
			if mark then
				return runtime.markingIds[mark.id] == mark
			end
			return epoch == runtime.syncEpoch
		end
		local accepted = h.http(req, function(res)
			-- A stale response (including a timed-out write's 401) must not affect current state.
			if not isCurrent() then
				return
			end
			completed = true
			if type(res) ~= "table" or not res.ok or type(res.status) ~= "number" then
				-- Status 0 indicates an accepted request that failed in transit.
				onDone(false, nil, "network error", 0)
				return
			end
			if res.status == 401 or (res.status == 403 and not mark) then
				handleAuthRejected("Authentication rejected (" .. tostring(res.status) .. ") — check credentials in settings")
				return
			end
			if res.status == 403 and mark then
				onDone(false, nil, "HTTP 403", 403)
				return
			end
			if res.status == 301 or res.status == 302 or res.status == 303 or res.status == 307 or res.status == 308 then
				onDone(
					false,
					nil,
					"Server redirected (" .. tostring(res.status) .. ") — use the direct JMAP session URL",
					res.status
				)
				return
			end
			if res.status == 404 then
				onDone(false, nil, "Endpoint not found (404) — check JMAP session URL", 404)
				return
			end
			if res.status < 200 or res.status >= 300 then
				onDone(false, nil, "HTTP " .. tostring(res.status), res.status)
				return
			end
			local decoded = h.json.decode(res.body)
			if type(decoded) ~= "table" then
				onDone(false, nil, "invalid JSON response", res.status)
				return
			end
			onDone(true, decoded, nil, res.status)
		end)
		if not accepted and isCurrent() then
			completed = true
			onDone(false, nil, "http queue busy", nil)
		end
	end

	local function postJmap(methodCalls, onResult, mark)
		if runtime.session == nil then
			onResult(false, nil, "auth unavailable", nil)
			return
		end
		local accountId = runtime.session.accountId
		local body, err = h.json.encode(protocol.buildJmapRequest(methodCalls))
		if body == nil then
			onResult(false, nil, "encode error: " .. tostring(err), nil)
			return
		end
		local req = applyAuth({
			url = runtime.session.apiUrl,
			method = "POST",
			body = body,
		}, {
			"Accept: application/json",
			"Content-Type: application/json",
		}, runtime.session.auth)
		requestJson(req, function(ok, decoded, reqErr, status)
			if not ok then
				onResult(false, nil, reqErr, status)
				return
			end
			if type(decoded.methodResponses) ~= "table" then
				onResult(false, nil, "missing jmap methodResponses", status)
				return
			end
			for _, response in ipairs(decoded.methodResponses) do
				local data = type(response) == "table" and response[2]
				if type(data) == "table" and data.accountId ~= nil and data.accountId ~= accountId then
					onResult(false, nil, "unexpected JMAP response account", status)
					return
				end
			end
			onResult(true, decoded.methodResponses, nil, status)
		end, mark)
	end

	local function latchReadOnly(reason, source)
		local alreadyLatched = runtime.session ~= nil and runtime.session.readOnlyNotice ~= nil
		if runtime.session ~= nil then
			runtime.session.readOnlyNotice = READ_ONLY_NOTICE
		end
		publishUiState()
		if alreadyLatched then
			return
		end
		log("mark-as-read disabled (" .. tostring(reason) .. ")")
		if source == "toast" and type(h.notify) == "function" then
			local title = displayAccount()
			h.notify(title ~= "" and title or protocol.DEFAULT_TITLE, READ_ONLY_NOTICE)
		end
	end

	local function markEmailRead(emailId, source)
		if
			not protocol.isId(emailId)
			or runtime.phase == "suspended"
			or runtime.configStatus ~= nil
			or not canWrite()
			or runtime.markingIds[emailId] ~= nil
		then
			return
		end

		local mark = { id = emailId, deadline = h.nowMs() + HTTP_TIMEOUT_MS }
		runtime.markingIds[emailId] = mark
		runtime.writeError = ""
		rebuildMarkingSnapshot()
		publishUiState()

		local accountId = runtime.session.accountId
		postJmap({ protocol.emailMarkReadCall(accountId, emailId) }, function(ok, responses, err, status)
			runtime.markingIds[emailId] = nil
			rebuildMarkingSnapshot()

			local result = if ok
				then protocol.parseEmailMarkReadResponse(responses, emailId)
				else { ok = false, readOnly = status == 403, uncertain = status == 0, reason = tostring(err or "request failed") }
			if not result.ok then
				if result.readOnly then
					latchReadOnly(result.reason, source)
					return
				end
				-- A lost reply (status 0) or serverPartialFail (RFC 8620 §3.6.2) can leave
				-- the write applied on the server; reconcile without repeating the write.
				runtime.writeError = if result.uncertain
					then "Could not confirm read status"
					else "Could not mark as read: " .. tostring(result.reason or "failed")
				publishUiState()
				log("mark-as-read failed: " .. tostring(result.reason))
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

	local function enqueueAndCommit(accountId, inboxId, emails, newState, snapshotFresh)
		local pending = stateStore.filterUnnotified(emails, inboxId)
		local queue = protocol.buildNotificationQueue(pending, cfg.maxNotificationsPerSync, displayAccount())
		local hasExternalOpener = protocol.hasOpenCommand(h)
		for _, item in ipairs(queue) do
			local single = #item.ids == 1
			local target = single and ("email:" .. item.ids[1]) or "inbox"
			local actionLabel = if single and hasExternalOpener then "Open mail" else "Open inbox"
			local actions = {
				{ id = "default", label = actionLabel },
			}
			if single and canWrite() then
				table.insert(actions, { id = "mark-read", label = "Mark read" })
			end
			h.notify(item.summary, item.body, {
				actions = actions,
				onAction = "onNotificationAction",
				context = tostring(runtime.inbox.generation) .. ":" .. target,
			})
			stateStore.recordEnqueued(accountId, item.ids)
		end
		stateStore.commitSyncState(newState)
		if not snapshotFresh then
			runtime.writeError = ""
			if not openStreamIfReady() then
				return
			end
			finishSyncFailure("unread snapshot incomplete")
			return
		end
		finishSyncSuccess()
	end

	-- Query unread IDs first, then fetch Email/get only for the top preview items.
	local function runCatchUp(accountId, inboxId)
		local batchSize = runtime.session.emailGetLimit
		local candidates, refresh = {}, {}
		local scanned = false
		local initialIds = nil
		local visitedStates = {}
		local fetchChanges

		local function fetchMetadata(ids, done)
			local list = {}
			if #ids == 0 then
				done(list)
				return
			end
			local function fetchBatch(offset)
				local lastIdx = math.min(offset + batchSize - 1, #ids)
				local batch = table.move(ids, offset, lastIdx, 1, {})
				postJmap({ protocol.emailsGetCall(accountId, batch) }, function(ok, responses, err)
					if not ok then
						finishSyncFailure("unread metadata: " .. tostring(err))
						return
					end
					local result, parseErr = protocol.parseEmailsGetResponse(responses, batch)
					if parseErr then
						finishSyncFailure(parseErr)
						return
					end
					table.move(result.list, 1, #result.list, #list + 1, list)
					if lastIdx < #ids then
						fetchBatch(lastIdx + 1)
					else
						done(list, result.state)
					end
				end)
			end
			fetchBatch(1)
		end

		local function runFullScan(isRecovery)
			scanned = true
			candidates, refresh = {}, {}
			local firstQuery, before
			local ids, seen = {}, {}
			local pageCount = 0

			local function fetchNeededMetadata()
				local neededIds = {}
				for i, id in ipairs(ids) do
					if i <= protocol.MAX_INBOX_ITEMS then
						table.insert(neededIds, id)
					end
				end
				fetchMetadata(neededIds, function(fetchedList, lastGetState)
					updateUnreadSnapshot({ ids = ids, total = firstQuery.total }, fetchedList, inboxId)
					if isRecovery then
						log("change history expired; resynced unread snapshot")
					end
					-- Historical and change-gap unread mail is silent so sliding windows
					-- (>500 unread) and state pruning never emit false new-mail toasts.
					-- Only proven creations since the pre-scan state may notify.
					if #neededIds == 0 or lastGetState == before then
						stateStore.suppressHistory(ids, {})
						stateStore.commitBootstrap(inboxId, before)
						finishSyncSuccess()
						return
					end
					initialIds = ids
					fetchChanges(before, 0)
				end)
			end

			local function fetchQueryPage()
				local position = #ids
				local limit = MAX_NOTIFIED_IDS - position
				pageCount = pageCount + 1
				local calls = protocol.unreadQueryCalls(accountId, inboxId, limit, position)
				postJmap(calls, function(ok, responses, err)
					if not ok then
						finishSyncFailure("unread scan: " .. tostring(err))
						return
					end
					local query, parseErr, anchor = protocol.parseUnreadQueryResponse(responses, position, limit)
					if parseErr then
						finishSyncFailure(parseErr)
						return
					end
					if position == 0 then
						firstQuery, before = query, anchor
					elseif query.queryState ~= firstQuery.queryState or query.total ~= firstQuery.total then
						finishSyncFailure("unread query changed during pagination")
						return
					end
					for _, id in ipairs(query.ids) do
						if seen[id] then
							finishSyncFailure("repeated id in unread scan")
							return
						end
						seen[id] = true
						table.insert(ids, id)
					end
					local targetCount = math.min(query.total, MAX_NOTIFIED_IDS)
					if #ids < targetCount then
						if pageCount >= MAX_SCAN_PAGES then
							finishSyncFailure("unread scan page cap reached")
							return
						end
						fetchQueryPage()
						return
					end
					fetchNeededMetadata()
				end)
			end

			fetchQueryPage()
		end

		-- Changes for one email can span pages (RFC 8620 §5.2). Retain only the latest
		-- metadata and re-fetch an updated candidate only if still needed at catch-up end.
		local function mergeGet(result, includeNew)
			for _, email in ipairs(result.list) do
				local id = email.id
				if includeNew or candidates[id] or refresh[id] then
					candidates[id], refresh[id] = email, nil
				end
			end
			for _, id in ipairs(result.notFound or {}) do
				candidates[id], refresh[id] = nil, nil
			end
		end

		local function reconcile(page)
			for _, id in ipairs(page.updated) do
				if candidates[id] then
					candidates[id], refresh[id] = nil, true
				end
			end
			mergeGet(page.created, true)
			if page.unread then
				mergeGet(page.unread, false)
			end
			for _, id in ipairs(page.destroyed) do
				candidates[id], refresh[id] = nil, nil
			end
		end

		local function finishCatchUp(newState, snapshotFresh)
			local refreshIds = {}
			for id in pairs(refresh) do
				table.insert(refreshIds, id)
			end
			fetchMetadata(refreshIds, function(list)
				for _, email in ipairs(list) do
					candidates[email.id] = email
				end
				if initialIds then
					stateStore.suppressHistory(initialIds, candidates)
					stateStore.setInboxId(inboxId)
				end
				enqueueAndCommit(accountId, inboxId, candidates, newState, snapshotFresh)
			end)
		end

		fetchChanges = function(sinceState, page)
			visitedStates[sinceState] = true
			local calls = protocol.emailChangesFetchCalls(accountId, inboxId, sinceState, batchSize)
			postJmap(calls, function(ok, responses, err)
				if not ok then
					finishSyncFailure("changes: " .. tostring(err))
					return
				end
				local parsed, parseErr, fallbackUnread = protocol.parseEmailChangesResponse(responses, sinceState)
				local unread = (parsed and parsed.unread) or fallbackUnread
				if unread then
					updateUnreadSnapshot(unread.query, unread.list, inboxId)
				end
				if parseErr then
					finishSyncFailure(parseErr)
					return
				end
				if parsed.kind == "cannotCalculateChanges" then
					if scanned then
						finishSyncFailure("pre-scan state expired during reconciliation")
					else
						runFullScan(true)
					end
					return
				end
				reconcile(parsed)
				if not parsed.hasMoreChanges then
					finishCatchUp(parsed.newState, parsed.unread ~= nil)
					return
				end
				if visitedStates[parsed.newState] then
					finishSyncFailure("server returned hasMoreChanges without advancing state")
					return
				end
				if not openStreamIfReady() then
					return
				end
				if page >= MAX_FOLLOW_UP_SYNCS then
					-- Yield through the retry timer without resetting the notification budget.
					runtime.continueSync = function()
						fetchChanges(parsed.newState, 0)
					end
					finishSyncFailure("follow-up sync cap reached")
					return
				end
				fetchChanges(parsed.newState, page + 1)
			end)
		end

		local sinceState = stateStore.getEmailState()
		if sinceState then
			fetchChanges(sinceState, 0)
		else
			runFullScan(false)
		end
	end

	local function runJmapSync()
		local accountId = runtime.session.accountId
		local inboxId = stateStore.getInboxId()
		if inboxId then
			runCatchUp(accountId, inboxId)
			return
		end
		postJmap({ protocol.mailboxGetCall(accountId) }, function(ok, responses, err)
			if not ok then
				finishSyncFailure("mailbox lookup: " .. tostring(err))
				return
			end
			local discovered, mbErr = protocol.parseMailboxInboxResponse(responses)
			if discovered == nil then
				finishSyncFailure(mbErr)
				return
			end
			if stateStore.getEmailState() then
				stateStore.commitBootstrap(discovered, stateStore.getEmailState())
			end
			runCatchUp(accountId, discovered)
		end)
	end

	local function loadToken()
		if cfg.tokenFile ~= "" then
			if not h.fileExists(cfg.tokenFile) then
				return nil, "token file unavailable"
			end
			local token = protocol.parseSecretLine(h.readFile(cfg.tokenFile))
			if token == nil then
				return nil, "token file unavailable"
			end
			if not validSecret(cfg.authMode, token) then
				return nil, "token file contains invalid characters"
			end
			return token, nil
		end
		if not validSecret(cfg.authMode, cfg.apiToken) then
			return nil, "invalid credentials"
		end
		return cfg.apiToken, nil
	end

	local function ensureSession(onReady, onError)
		if runtime.session then
			onReady()
			return
		end
		if runtime.configStatus ~= nil then
			onError(runtime.configDetail or "plugin not configured")
			return
		end
		if not stateStore.load() then
			onError("cannot read persisted state")
			return
		end
		local token, tokenErr = loadToken()
		if not token then
			onError(tokenErr or "token file unavailable")
			return
		end

		local auth = { mode = cfg.authMode, username = cfg.username, token = token }
		local req = applyAuth({
			url = cfg.sessionUrl,
			method = "GET",
		}, {
			"Accept: application/json",
		}, auth)
		requestJson(req, function(ok, decoded, err)
			local session = ok and protocol.parseSession(decoded, SSE_PING_SECONDS)
			if not session then
				onError(err or "invalid jmap session payload")
				return
			end
			session.auth = auth
			runtime.session = session
			runtime.sseUnsupported = false
			runtime.writeError = ""
			if stateStore.bindAccount(cfg.sessionUrl, session.accountId) then
				resetAccountView()
			else
				publishUiState()
			end
			onReady()
		end)
	end

	requestSync = function()
		-- A retry from the saved cursor covers every intervening SSE change.
		if
			runtime.phase == "suspended"
			or runtime.offline
			or runtime.configStatus ~= nil
			or h.nowMs() < runtime.syncRetry.nextAtMs
		then
			return
		end
		if runtime.syncState ~= "idle" then
			runtime.syncState = "running_with_pending"
			return
		end
		runtime.syncRetry.nextAtMs = 0
		runtime.syncState = "running"
		local resume = runtime.continueSync
		runtime.continueSync = nil
		ensureSession(resume or runJmapSync, finishSyncFailure)
	end

	local controller = {}

	function controller.init()
		readConfig()
		publishUiState()
		if h.setUpdateInterval then
			h.setUpdateInterval(5000)
		end
		if h.state and h.state.watch then
			h.state.watch("sync_requested_at", function(val)
				if val ~= nil then
					resetRetry(runtime.syncRetry)
					requestSync()
				end
			end)

			h.state.watch("mark_read_request", function(val)
				if type(val) == "table" and val.generation == runtime.inbox.generation then
					markEmailRead(val.id, "panel")
				end
			end)
		end
		requestSync()
	end

	function controller.update()
		if runtime.phase == "suspended" or runtime.offline or runtime.configStatus ~= nil then
			return
		end
		local now = h.nowMs()
		if runtime.syncState ~= "idle" and now >= runtime.syncDeadlineMs then
			cancelSync()
			finishSyncFailure("sync timed out")
		end
		local markTimedOut = false
		for id, entry in pairs(runtime.markingIds) do
			if now >= entry.deadline then
				runtime.markingIds[id] = nil
				markTimedOut = true
			end
		end
		if markTimedOut then
			rebuildMarkingSnapshot()
			runtime.writeError = "Mark as read timed out"
			publishUiState()
			-- Timeout does not prove the write failed on the server; reconcile via sync.
			requestSync()
		end
		sseStream.checkTimeout(now)
		if runtime.syncRetry.nextAtMs > 0 then
			if now >= runtime.syncRetry.nextAtMs then
				runtime.syncRetry.nextAtMs = 0
				requestSync()
			end
			return
		end
		if runtime.session ~= nil then
			if now >= runtime.sseRetry.nextAtMs then
				runtime.sseRetry.nextAtMs = 0
				openStreamIfReady()
			end
			-- Re-check phase/auth/retry/idle because sseStream.open() may synchronously
			-- reject auth (401/403) or suspend, and a slow sync must not queue poll-fallback.
			if
				runtime.phase ~= "suspended"
				and not runtime.offline
				and runtime.configStatus == nil
				and runtime.session ~= nil
				and runtime.syncRetry.nextAtMs == 0
				and runtime.syncState == "idle"
				and runtime.lastSyncAtMs > 0
				and (now - runtime.lastSyncAtMs) >= cfg.pollFallbackMs
			then
				requestSync()
			end
		end
	end

	function controller.onSuspend()
		runtime.phase = "suspended"
		runtime.lastError = ""
		stopOperations()
		publishUiState()
	end

	function controller.onResume()
		runtime.offline = isOfflineMode()
		runtime.phase = runtime.offline and "active" or "resuming"
		stopOperations()
		resetRetry(runtime.syncRetry)
		resetRetry(runtime.sseRetry)
		publishUiState()
		requestSync()
	end

	function controller.onConfigChanged()
		local prevSessionUrl = cfg.sessionUrl
		local prevAuthMode = cfg.authMode
		local prevUsername = cfg.username
		local prevApiToken = cfg.apiToken
		local prevTokenFile = cfg.tokenFile
		readConfig()
		runtime.lastError = ""
		if
			prevSessionUrl ~= cfg.sessionUrl
			or prevAuthMode ~= cfg.authMode
			or prevUsername ~= cfg.username
			or prevApiToken ~= cfg.apiToken
			or prevTokenFile ~= cfg.tokenFile
			or runtime.configStatus ~= nil
		then
			invalidateAuth()
		elseif runtime.offline then
			stopOperations()
			runtime.writeError = ""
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
		if target == "inbox" then
			if actionId ~= nil and actionId ~= "" and actionId ~= "default" then
				return
			end
			if type(h.togglePanel) == "function" then
				h.togglePanel(protocol.PANEL_ID)
			elseif protocol.canOpenInbox(h) then
				protocol.openInClient(h, nil)
			end
			return
		end
		local id = string.match(target, "^email:(.+)$")
		if not protocol.isId(id) then
			return
		end
		if actionId == "mark-read" then
			markEmailRead(id, "toast")
			return
		end
		if actionId ~= nil and actionId ~= "" and actionId ~= "default" then
			return
		end
		if protocol.hasOpenCommand(h) then
			if not protocol.openInClient(h, id) then
				log("external open command failed")
			end
			return
		end
		if type(h.togglePanel) == "function" then
			h.togglePanel(protocol.PANEL_ID)
		end
	end

	function controller.onExit()
		runtime.phase = "suspended"
		stopOperations()
	end

	return controller
end

return M
