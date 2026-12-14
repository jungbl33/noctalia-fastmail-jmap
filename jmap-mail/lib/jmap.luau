--!nonstrict

local M = {}

local STATE_VERSION = 1
local MAX_NOTIFIED_IDS = 500
local MAX_SCAN_PAGES = 20
local EMAIL_GET_BATCH_SIZE = 100
local MAX_BODY_CACHE = 12
local MAX_FOLLOW_UP_SYNCS = 10
local HTTP_TIMEOUT_MS = 60000
local SSE_PING_SECONDS = 300
local SSE_IDLE_MS = (SSE_PING_SECONDS + 60) * 1000
local BACKOFF_SECONDS = { 2, 5, 15, 30, 60 }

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

	function store.bindAccount(accountId)
		local changed = state.accountId ~= nil and state.accountId ~= accountId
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

	function store.hasNotified(id)
		return state.notifiedSet[id] == true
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

	function store.suppressHistory(initialIds, created)
		local arrivals = {}
		for _, email in ipairs(created) do
			arrivals[email.id] = true
		end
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

local function createBodyReader(host, protocol, ensureSession, postJmap, runtime)
	local cache = {}
	local cacheOrder = {}
	local reqSeq = 0
	local inFlightId = nil
	local deadlineMs = 0

	local function publishBody(payload)
		local sequence = reqSeq
		payload.generation = runtime.inbox.generation
		host.state.set("email_body", payload)
		if sequence == reqSeq and payload.status ~= "loading" then
			inFlightId = nil
		end
	end

	local function publishBodyError(emailId, errMsg)
		publishBody({
			id = emailId,
			status = "error",
			error = tostring(errMsg),
		})
	end

	local function cacheBody(emailId, entry)
		if cache[emailId] == nil then
			table.insert(cacheOrder, emailId)
		end
		cache[emailId] = entry
		while #cacheOrder > MAX_BODY_CACHE do
			local evicted = table.remove(cacheOrder, 1)
			if evicted ~= nil then
				cache[evicted] = nil
			end
		end
	end

	local reader = {}

	function reader.cancelPending(reason)
		reqSeq = reqSeq + 1
		if inFlightId ~= nil then
			publishBodyError(inFlightId, reason or "cancelled")
		end
	end

	function reader.reset(reason)
		cache = {}
		cacheOrder = {}
		local hadInFlight = inFlightId ~= nil
		reader.cancelPending(reason)
		if not hadInFlight then
			publishBody({ id = "", status = "idle" })
		end
	end

	function reader.checkTimeout(now)
		if inFlightId and now >= deadlineMs then
			reader.cancelPending("message request timed out")
		end
	end

	function reader.request(req)
		if not protocol.isId(req.id) or req.generation ~= runtime.inbox.generation then
			return
		end
		local emailId = req.id
		-- Incrementing reqSeq on every request invalidates older responses even if
		-- the user navigates A -> B -> A while A's earlier HTTP call is still in flight.
		reqSeq = reqSeq + 1
		local mySeq = reqSeq

		inFlightId = emailId
		deadlineMs = host.nowMs() + HTTP_TIMEOUT_MS
		if runtime.phase == "suspended" then
			publishBodyError(emailId, "service suspended")
			return
		end
		if runtime.configStatus ~= nil then
			publishBodyError(emailId, runtime.configDetail or "plugin not configured")
			return
		end

		if cache[emailId] ~= nil then
			publishBody(cache[emailId])
			return
		end

		publishBody({ id = emailId, status = "loading" })

		local function isCurrent()
			return mySeq == reqSeq and req.generation == runtime.inbox.generation
		end

		ensureSession(function()
			if not isCurrent() then
				return
			end
			postJmap({
				protocol.emailBodyGetCall(runtime.session.accountId, emailId),
			}, function(ok, responses, err)
				if not isCurrent() then
					return
				end
				if not ok then
					publishBodyError(emailId, err or "request failed")
					return
				end
				local entry, parseErr = protocol.parseEmailBodyResponse(responses, emailId)
				if entry == nil then
					publishBodyError(emailId, parseErr)
					return
				end
				cacheBody(emailId, entry)
				publishBody(entry)
			end, isCurrent)
		end, function(err)
			if not isCurrent() then
				return
			end
			publishBodyError(emailId, err)
		end, isCurrent)
	end

	return reader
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
		if activeStream ~= nil or type(auth) ~= "table" or type(auth.token) ~= "string" or auth.token == "" then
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
			if sawActivity then
				conn.lastActivity = host.nowMs()
				callbacks.onHealthy()
			end
			if frame ~= nil then
				local nextEmailState =
					protocol.parseSseStateChange(frame.eventType, frame.rawData, accountId, host.json.decode)
				if nextEmailState ~= nil then
					callbacks.onStateChange(nextEmailState)
				end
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

	local runtime = {
		token = nil,
		session = nil,
		configStatus = nil,
		configDetail = "",
		lastError = "",
		sseUnsupported = false,
		-- phase: "active" | "suspended" | "resuming"
		phase = "active",
		-- syncState: "idle" | "running" | "running_with_pending"
		syncState = "idle",
		followUpCount = 0,
		opEpoch = 0,
		syncRetry = { step = 0, nextAtMs = 0 },
		sseRetry = { step = 0, nextAtMs = 0 },
		lastSyncAtMs = 0,
		inbox = { generation = 1, emails = {} },
		syncDeadlineMs = 0,
		sessionWaiters = nil,
		continueSync = nil,
		lastOpenRequestAt = 0,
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
		if runtime.syncRetry.step > 0 or runtime.sseRetry.step > 0 then
			return "retrying"
		end
		if runtime.phase == "resuming" then
			return "resuming"
		end
		if runtime.lastSyncAtMs > 0 and runtime.token ~= nil and runtime.session ~= nil then
			return "connected"
		end
		return "starting"
	end

	local function setPublished(key, val)
		if val ~= nil and lastPublished[key] ~= val then
			lastPublished[key] = val
			h.state.set(key, val)
		end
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
		cfg.authMode = rawAuthMode == "basic" and "basic" or "bearer"
		cfg.username = protocol.trim(h.getConfig("username"))
		cfg.apiToken = protocol.trim(h.getConfig("api_token"))
		cfg.tokenFile = protocol.trim(h.getConfig("token_file"))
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

		if cfg.sessionUrl == "" then
			runtime.configStatus = "unconfigured"
			runtime.configDetail = "Set JMAP session URL in settings"
		elseif not protocol.isHttpsUrl(cfg.sessionUrl) then
			runtime.configStatus = "invalid_config"
			runtime.configDetail = "JMAP session URL must be a valid https:// URL"
		elseif cfg.authMode == "basic" and cfg.username == "" then
			runtime.configStatus = "unconfigured"
			runtime.configDetail = "Set username for HTTP Basic authentication"
		elseif cfg.tokenFile == "" and cfg.apiToken == "" then
			runtime.configStatus = "unconfigured"
			runtime.configDetail = "Set API token or token file in settings"
		else
			runtime.configStatus = nil
			runtime.configDetail = ""
		end
	end

	local function currentAuth()
		return { mode = cfg.authMode, username = cfg.username, token = runtime.token }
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
	local bodyReader
	local requestSync

	local function bumpOpEpoch(cancelReason)
		runtime.opEpoch = runtime.opEpoch + 1
		runtime.sessionWaiters = nil
		runtime.continueSync = nil
		runtime.syncState = "idle"
		runtime.followUpCount = 0
		if cancelReason ~= nil and bodyReader ~= nil then
			bodyReader.cancelPending(cancelReason)
		end
	end

	local function resetAccountView(reason)
		runtime.inbox = { generation = runtime.inbox.generation + 1, count = 0, emails = {} }
		runtime.lastSyncAtMs = 0
		publishUiState()
		bodyReader.reset(reason)
	end

	local function invalidateAuth(reason)
		sseStream.stop()
		bumpOpEpoch(nil)
		runtime.token = nil
		runtime.session = nil
		runtime.sseUnsupported = false
		resetRetry(runtime.sseRetry)
		resetAccountView(reason)
	end

	local function handleAuthRejected(reason)
		invalidateAuth(reason)
		if runtime.phase ~= "suspended" and runtime.configStatus == nil then
			scheduleSyncRetry(reason)
		end
	end

	sseStream = createSseStream(h, protocol, {
		onHealthy = function()
			if runtime.sseRetry.step > 0 or runtime.sseRetry.nextAtMs > 0 then
				resetRetry(runtime.sseRetry)
				publishUiState()
			end
		end,
		onStateChange = function(nextEmailState)
			if nextEmailState ~= stateStore.getEmailState() then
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
			scheduleSseRetry(reason)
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
		local epoch = runtime.opEpoch
		if
			runtime.phase ~= "suspended"
			and runtime.configStatus == nil
			and not runtime.sseUnsupported
			and runtime.token
			and runtime.session
			and runtime.session.eventSourceUrl ~= nil
			and not sseStream.isActive()
			and runtime.sseRetry.nextAtMs == 0
		then
			sseStream.open(runtime.session.eventSourceUrl, currentAuth(), runtime.session.accountId)
		end
		-- Stream startup can synchronously reject auth or suspend the service.
		return runtime.opEpoch == epoch and runtime.phase ~= "suspended"
	end

	local function finishSyncSuccess()
		local wantFollowUp = runtime.syncState == "running_with_pending"
		runtime.syncState = "idle"
		runtime.lastError = ""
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

	local function requestJson(req, onDone, isCurrent)
		local epoch = runtime.opEpoch
		if not isCurrent then
			-- Give each sequential sync request its own deadline, including
			-- pages in a long scan. Body reads have a separate deadline.
			runtime.syncDeadlineMs = h.nowMs() + HTTP_TIMEOUT_MS
		end
		local completed = false
		local function checkCurrent()
			return not completed and epoch == runtime.opEpoch and (isCurrent == nil or isCurrent())
		end
		local accepted = h.http(req, function(res)
			if not checkCurrent() then
				return
			end
			completed = true
			if type(res) ~= "table" or not res.ok or type(res.status) ~= "number" then
				onDone(false, nil, "network error")
				return
			end
			if res.status == 401 or res.status == 403 then
				-- Auth rejection handles invalidation, body error publishing, and retry scheduling once.
				handleAuthRejected("Authentication rejected (" .. tostring(res.status) .. ") — check credentials in settings")
				return
			end
			if res.status == 301 or res.status == 302 or res.status == 303 or res.status == 307 or res.status == 308 then
				onDone(false, nil, "Server redirected (" .. tostring(res.status) .. ") — use the direct JMAP session URL")
				return
			end
			if res.status == 404 then
				onDone(false, nil, "Endpoint not found (404) — check JMAP session URL")
				return
			end
			if res.status < 200 or res.status >= 300 then
				onDone(false, nil, "HTTP " .. tostring(res.status))
				return
			end
			local decoded, decErr = h.json.decode(res.body)
			if type(decoded) ~= "table" then
				onDone(false, nil, "invalid json: " .. tostring(decErr))
				return
			end
			onDone(true, decoded, nil)
		end)
		if not accepted and checkCurrent() then
			completed = true
			onDone(false, nil, "http queue busy")
		end
	end

	local function postJmap(methodCalls, onResult, isCurrent)
		if runtime.token == nil or runtime.session == nil then
			onResult(false, nil, "auth unavailable")
			return
		end
		local accountId = runtime.session.accountId
		local body, err = h.json.encode(protocol.buildJmapRequest(methodCalls))
		if body == nil then
			onResult(false, nil, "encode error: " .. tostring(err))
			return
		end
		local req = applyAuth({
			url = runtime.session.apiUrl,
			method = "POST",
			body = body,
		}, {
			"Accept: application/json",
			"Content-Type: application/json",
		}, currentAuth())
		requestJson(req, function(ok, decoded, reqErr)
			if not ok then
				onResult(false, nil, reqErr)
				return
			end
			if type(decoded.methodResponses) ~= "table" then
				onResult(false, nil, "missing jmap methodResponses")
				return
			end
			for _, response in ipairs(decoded.methodResponses) do
				local data = type(response) == "table" and response[2]
				if type(data) == "table" and data.accountId ~= nil and data.accountId ~= accountId then
					onResult(false, nil, "unexpected JMAP response account")
					return
				end
			end
			onResult(true, decoded.methodResponses, nil)
		end, isCurrent)
	end

	local function enqueueAndCommit(accountId, inboxId, emails, newState)
		local pending = stateStore.filterUnnotified(emails, inboxId)
		local queue = protocol.buildNotificationQueue(pending, cfg.maxNotificationsPerSync, displayAccount())
		local hasExternalOpener = protocol.hasOpenCommand(h)
		for _, item in ipairs(queue) do
			local single = #item.ids == 1
			local target = single and ("email:" .. item.ids[1]) or "inbox"
			local actionLabel = if not single
				then "Open inbox"
				elseif hasExternalOpener then "Open mail"
				else "Read message"
			h.notify(item.summary, item.body, {
				actions = {
					{ id = "default", label = actionLabel },
				},
				onAction = "onNotificationAction",
				context = tostring(runtime.inbox.generation) .. ":" .. target,
			})
			stateStore.recordEnqueued(accountId, item.ids)
		end
		stateStore.commitSyncState(newState)
		finishSyncSuccess()
	end

	-- Query unread IDs first, then fetch Email/get only for the subset actually
	-- needed (top preview items on bootstrap; preview items + unnotified IDs on fallback).
	local function runCatchUp(accountId, inboxId)
		local emails = {}
		local scanned = false
		local initialIds = nil
		local visitedStates = {}
		local fetchChanges

		local function runFullScan(bootstrap)
			scanned = true
			emails = {}
			local firstQuery, before
			local ids, seen = {}, {}
			local pageCount = 0

			local function fetchNeededMetadata()
				local neededIds, neededSet = {}, {}
				local previewLimit = math.min(#ids, protocol.MAX_INBOX_ITEMS)
				for i = 1, previewLimit do
					local id = ids[i]
					neededSet[id] = true
					table.insert(neededIds, id)
				end
				if not bootstrap then
					for i = previewLimit + 1, #ids do
						local id = ids[i]
						if not stateStore.hasNotified(id) and not neededSet[id] then
							neededSet[id] = true
							table.insert(neededIds, id)
						end
					end
				end

				if #neededIds == 0 then
					updateUnreadSnapshot({ ids = ids, total = firstQuery.total }, {}, inboxId)
					if bootstrap then
						stateStore.suppressHistory(ids, {})
						stateStore.commitBootstrap(inboxId, before)
						finishSyncSuccess()
						return
					end
					emails = {}
					fetchChanges(before, 0)
					return
				end

				local fetchedList = {}
				local lastGetState = nil
				local batchSize = EMAIL_GET_BATCH_SIZE
				if runtime.session and type(runtime.session.maxObjectsInGet) == "number" then
					batchSize = math.max(1, math.min(EMAIL_GET_BATCH_SIZE, runtime.session.maxObjectsInGet))
				end

				local function fetchBatch(offset)
					local batch = {}
					local lastIdx = math.min(offset + batchSize - 1, #neededIds)
					for i = offset, lastIdx do
						table.insert(batch, neededIds[i])
					end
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
						lastGetState = result.state
						for _, email in ipairs(result.list) do
							table.insert(fetchedList, email)
						end
						if lastIdx < #neededIds then
							fetchBatch(lastIdx + 1)
							return
						end

						updateUnreadSnapshot({ ids = ids, total = firstQuery.total }, fetchedList, inboxId)
						if bootstrap then
							-- Historical mail is silent. Only changes since the
							-- pre-scan state may generate a first-run notification.
							if lastGetState == before then
								stateStore.suppressHistory(ids, {})
								stateStore.commitBootstrap(inboxId, before)
								finishSyncSuccess()
								return
							end
							initialIds = ids
						else
							emails = fetchedList
						end
						fetchChanges(before, 0)
					end)
				end

				fetchBatch(1)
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
					local query, parseErr, anchor = protocol.parseUnreadQueryResponse(responses, position)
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

		fetchChanges = function(sinceState, page)
			visitedStates[sinceState] = true
			local calls = protocol.emailChangesFetchCalls(accountId, inboxId, sinceState, 100)
			postJmap(calls, function(ok, responses, err)
				if not ok then
					finishSyncFailure("changes: " .. tostring(err))
					return
				end
				local parsed, parseErr, fallbackUnread = protocol.parseEmailChangesResponse(responses)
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
						runFullScan(false)
					end
					return
				end
				for _, email in ipairs(parsed.createdEmails) do
					table.insert(emails, email)
				end
				if not parsed.hasMoreChanges then
					if initialIds then
						stateStore.suppressHistory(initialIds, emails)
						stateStore.setInboxId(inboxId)
					end
					enqueueAndCommit(accountId, inboxId, emails, parsed.newState)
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
			runFullScan(true)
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
				return nil
			end
			local raw = h.readFile(cfg.tokenFile)
			if type(raw) ~= "string" then
				return nil
			end
			return protocol.nonEmptyString(protocol.trim(raw))
		end
		return protocol.nonEmptyString(cfg.apiToken)
	end

	local function ensureSession(onReady, onError, isCurrent)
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
		runtime.token = runtime.token or loadToken()
		if not runtime.token then
			onError("token file unavailable")
			return
		end

		local waiter = { ready = onReady, failed = onError, current = isCurrent }
		if runtime.sessionWaiters then
			table.insert(runtime.sessionWaiters, waiter)
			return
		end
		local waiters = { waiter }
		runtime.sessionWaiters = waiters
		local epoch = runtime.opEpoch
		local req = applyAuth({
			url = cfg.sessionUrl,
			method = "GET",
		}, {
			"Accept: application/json",
		}, currentAuth())
		requestJson(req, function(ok, decoded, err)
			local session = ok and protocol.parseSession(decoded, SSE_PING_SECONDS)
			runtime.sessionWaiters = nil
			if session then
				runtime.session = session
				runtime.sseUnsupported = false
				if stateStore.bindAccount(session.accountId) then
					resetAccountView("account changed")
				else
					publishUiState()
				end
			end
			for _, consumer in ipairs(waiters) do
				if epoch == runtime.opEpoch and (not consumer.current or consumer.current()) then
					if session then
						consumer.ready()
					else
						consumer.failed(err or "invalid jmap session payload")
					end
				end
			end
		end)
	end

	bodyReader = createBodyReader(h, protocol, ensureSession, postJmap, runtime)

	requestSync = function()
		-- A retry from the saved cursor covers every intervening SSE change.
		if runtime.phase == "suspended" or runtime.configStatus ~= nil or h.nowMs() < runtime.syncRetry.nextAtMs then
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
			local lastSyncRequestToken = h.state.get and h.state.get("sync_requested_at") or nil
			h.state.watch("sync_requested_at", function(val)
				if val ~= nil and val ~= lastSyncRequestToken then
					lastSyncRequestToken = val
					resetRetry(runtime.syncRetry)
					requestSync()
				end
			end)

			local lastBodyRequest = h.state.get and h.state.get("body_request") or nil
			h.state.watch("body_request", function(val)
				if type(val) ~= "table" then
					return
				end
				local lastTs = type(lastBodyRequest) == "table" and lastBodyRequest.requestedAt or nil
				local lastId = type(lastBodyRequest) == "table" and lastBodyRequest.id or nil
				if
					val.requestedAt ~= nil
					and val.requestedAt == lastTs
					and val.id == lastId
					and val.generation == lastBodyRequest.generation
				then
					return
				end
				lastBodyRequest = val
				bodyReader.request(val)
			end)
		end
		requestSync()
	end

	function controller.update()
		if runtime.phase == "suspended" or runtime.configStatus ~= nil then
			return
		end
		local now = h.nowMs()
		if (runtime.syncState ~= "idle" or runtime.sessionWaiters) and now >= runtime.syncDeadlineMs then
			bumpOpEpoch("sync timed out")
			finishSyncFailure("sync timed out")
		end
		bodyReader.checkTimeout(now)
		sseStream.checkTimeout(now)
		if runtime.syncRetry.nextAtMs > 0 then
			if now >= runtime.syncRetry.nextAtMs then
				runtime.syncRetry.nextAtMs = 0
				requestSync()
			end
			return
		end
		if runtime.token ~= nil and runtime.session ~= nil then
			if now >= runtime.sseRetry.nextAtMs then
				runtime.sseRetry.nextAtMs = 0
				openStreamIfReady()
			end
			-- Re-check phase/auth/retry/idle because sseStream.open() may synchronously
			-- reject auth (401/403) or suspend, and a slow sync must not queue poll-fallback.
			if
				runtime.phase ~= "suspended"
				and runtime.configStatus == nil
				and runtime.token ~= nil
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
		sseStream.stop()
		bumpOpEpoch("service suspended")
		publishUiState()
	end

	function controller.onResume()
		runtime.phase = "resuming"
		sseStream.stop()
		bumpOpEpoch("service resuming")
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
			invalidateAuth("configuration changed")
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

	function controller.onNotificationAction(_actionId, context)
		if type(context) ~= "string" then
			return
		end
		local generation, target = string.match(context, "^(%d+):(.+)$")
		if generation ~= tostring(runtime.inbox.generation) then
			return
		end
		if target == "inbox" then
			if type(h.togglePanel) == "function" then
				h.togglePanel(protocol.PANEL_ID)
			elseif protocol.hasOpenCommand(h) then
				protocol.openInClient(h, nil)
			end
			return
		end
		local id = string.match(target, "^email:(.+)$")
		if not protocol.isId(id) then
			return
		end
		if protocol.hasOpenCommand(h) then
			if not protocol.openInClient(h, id) then
				log("external open command failed")
			end
			return
		end
		if h.state and h.state.set then
			runtime.lastOpenRequestAt = math.max(runtime.lastOpenRequestAt + 1, h.nowMs())
			h.state.set("open_email_request", {
				id = id,
				generation = runtime.inbox.generation,
				requestedAt = runtime.lastOpenRequestAt,
			})
		end
		if type(h.togglePanel) == "function" then
			h.togglePanel(protocol.PANEL_ID)
		end
	end

	function controller.onExit()
		runtime.phase = "suspended"
		sseStream.stop()
		bumpOpEpoch("service exiting")
	end

	return controller
end

return M
