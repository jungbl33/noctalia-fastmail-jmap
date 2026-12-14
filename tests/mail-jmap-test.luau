--!nonstrict

local json = require("./test_json")
local protocol = require("./lib/protocol")
local jmap = require("./lib/jmap")
local panelLib = require("./lib/panel")

local function createService(host)
	return jmap.createService(host, protocol)
end

local function assertEq(actual, expected, msg)
	if actual ~= expected then
		error((msg or "assertion failed") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual))
	end
end

local function findAuthHeader(headers)
	for _, hdr in ipairs(headers or {}) do
		if string.sub(hdr, 1, 15) == "Authorization: " then
			return hdr
		end
	end
	return nil
end

local DEFAULT_SESSION_URL = "https://mail.example.com/jmap/session"
local DEFAULT_TOKEN_PATH = "/mock-secrets/jmap-token"

local DEFAULT_SESSION_JSON = json.encode({
	username = "alice@example.com",
	accounts = {
		u1234 = { name = "alice@example.com" },
	},
	apiUrl = "https://mail.example.com/jmap/api/",
	eventSourceUrl = "https://mail.example.com/jmap/event/?types={types}&closeafter={closeafter}&ping={ping}",
	primaryAccounts = {
		["urn:ietf:params:jmap:mail"] = "u1234",
	},
})

local function jmapOk(methodResponses)
	return {
		ok = true,
		status = 200,
		body = json.encode({ methodResponses = methodResponses }),
	}
end

local function emptyChangesOk(state)
	return jmapOk({
		{ "Email/changes", { newState = state, hasMoreChanges = false, created = {} }, "c" },
		{ "Email/get", { list = {} }, "g" },
		{ "Email/query", { ids = {}, total = 0 }, "u" },
		{ "Email/get", { list = {} }, "ug" },
	})
end

local function makePersistedState(emailState, notifiedIds)
	return json.encode({
		version = 1,
		accountId = "u1234",
		inboxId = "mb-inbox",
		emailState = emailState,
		notifiedIds = notifiedIds,
	})
end

local function makeEmail(fields)
	return {
		id = fields.id,
		subject = fields.subject,
		from = fields.from,
		preview = fields.preview or "",
		receivedAt = fields.receivedAt or "2026-12-01T00:00:00Z",
		mailboxIds = fields.mailboxIds or { ["mb-inbox"] = true },
		keywords = fields.keywords or {},
	}
end

local function makeMockHost(initialFiles, opts)
	local clockMs = 100000
	local files = {}
	for k, v in pairs(initialFiles or {}) do
		files[k] = v
	end
	if files[DEFAULT_TOKEN_PATH] == nil and (opts == nil or opts.tokenFileContent ~= false) then
		files[DEFAULT_TOKEN_PATH] = (opts and opts.tokenFileContent) or "jmap-secret-token\n"
	end

	local cfg = {
		session_url = DEFAULT_SESSION_URL,
		auth_mode = "bearer",
		username = "",
		api_token = "",
		token_file = DEFAULT_TOKEN_PATH,
		account_label = "",
		poll_fallback_seconds = 300,
		max_notifications_per_sync = 25,
		open_command = "",
	}
	if opts and opts.config then
		for k, v in pairs(opts.config) do
			cfg[k] = v
		end
	end

	local sharedState = {}
	local watchers = {}
	local logs = {}
	local notifications = {}
	local ranAsync = {}
	local toggledPanels = {}
	local openedSettings = 0
	local pendingHttp = {}
	local activeStream = nil
	local httpHandler = nil
	local streamFactory = nil
	local writeFileBehavior = nil
	local streamOpens = 0
	local streamStops = 0
	local httpCount = 0

	local function dispatchHttp(req)
		local res = httpHandler ~= nil and httpHandler(req) or nil
		if res == nil and req.method == "GET" then
			return { ok = true, status = 200, body = DEFAULT_SESSION_JSON }
		end
		return res
	end

	local host = {
		json = json,
		state = {
			set = function(k, v)
				sharedState[k] = v
				if watchers[k] then
					for _, fn in ipairs(watchers[k]) do
						fn(v)
					end
				end
			end,
			get = function(k)
				return sharedState[k]
			end,
			watch = function(k, fn)
				watchers[k] = watchers[k] or {}
				table.insert(watchers[k], fn)
			end,
		},
		nowMs = function()
			return clockMs
		end,
		setUpdateInterval = function(_ms) end,
		log = function(msg)
			table.insert(logs, msg)
		end,
		getConfig = function(key)
			return cfg[key]
		end,
		pluginDataDir = function()
			return "/mock-data"
		end,
		fileExists = function(p)
			return files[p] ~= nil
		end,
		readFile = function(p)
			return files[p]
		end,
		writeFile = function(p, content)
			if writeFileBehavior ~= nil then
				local ok, err = writeFileBehavior(p, content)
				if not ok then
					return false, err
				end
			end
			files[p] = content
			return true
		end,
		renameFile = function(from, to)
			files[to] = files[from]
			files[from] = nil
			return true
		end,
		notify = function(title, body, options)
			table.insert(notifications, {
				summary = title,
				body = body,
				options = options,
			})
		end,
		togglePanel = function(panelId)
			table.insert(toggledPanels, panelId)
		end,
		openSettings = function()
			openedSettings += 1
		end,
		runAsync = function(argv)
			table.insert(ranAsync, argv)
			return true
		end,
		http = function(req, cb)
			httpCount = httpCount + 1
			if opts and opts.deferHttp then
				table.insert(pendingHttp, { req = req, cb = cb })
				return true
			end
			cb(dispatchHttp(req))
			return true
		end,
		httpStream = function(req, onLine, onClose)
			streamOpens = streamOpens + 1
			local stopped = false
			local stream = {
				req = req,
				emitLine = function(line)
					if not stopped then
						onLine(line)
					end
				end,
				close = function(res)
					if not stopped then
						stopped = true
						if activeStream ~= nil and activeStream.req == req then
							activeStream = nil
						end
						onClose(res)
					end
				end,
			}
			activeStream = stream
			if streamFactory ~= nil then
				streamFactory(stream)
			end
			return {
				stop = function()
					if not stopped then
						stopped = true
						streamStops = streamStops + 1
						if activeStream == stream then
							activeStream = nil
						end
					end
				end,
			}
		end,
	}

	return {
		host = host,
		files = files,
		sharedState = sharedState,
		logs = logs,
		notifications = notifications,
		ranAsync = ranAsync,
		toggledPanels = toggledPanels,
		openedSettingsCount = function()
			return openedSettings
		end,
		advanceMs = function(ms)
			clockMs = clockMs + ms
		end,
		setConfigValue = function(k, v)
			cfg[k] = v
		end,
		setTokenFileContent = function(content)
			files[cfg.token_file] = content
		end,
		setHttpHandler = function(fn)
			httpHandler = fn
		end,
		setJmapHandler = function(fn)
			httpHandler = function(req)
				if req.method == "GET" then
					return nil
				end
				local payload = json.decode(req.body)
				local firstMethod = payload and payload.methodCalls and payload.methodCalls[1] and payload.methodCalls[1][1]
				return fn(firstMethod, payload, req)
			end
		end,
		setStreamFactory = function(fn)
			streamFactory = fn
		end,
		setWriteFileBehavior = function(fn)
			writeFileBehavior = fn
		end,
		flushNextHttp = function(overrideRes)
			local item = table.remove(pendingHttp, 1)
			assert(item ~= nil, "expected pending http request")
			local res = overrideRes or dispatchHttp(item.req)
			item.cb(res)
		end,
		pendingHttpCount = function()
			return #pendingHttp
		end,
		getStream = function()
			return activeStream
		end,
		streamStats = function()
			return streamOpens, streamStops
		end,
		httpCalls = function()
			return httpCount
		end,
	}
end

local function clickNotification(svc, notification)
	local options = notification.options
	assertEq(options.actions[1].id, "default", "clickable toast default action")
	assertEq(options.onAction, "onNotificationAction", "toast action callback")
	svc.onNotificationAction("default", options.context)
end

local function mountPanel(host)
	local screen = { closes = 0 }
	local ui = setmetatable({}, {
		__index = function()
			return function(props, children)
				return { props = props, children = children or {} }
			end
		end,
	})
	host.formatTime = function()
		return "12:00"
	end
	local view = panelLib.createPanel(host, ui, {
		close = function()
			screen.closes += 1
		end,
		render = function(tree)
			screen.clicks = {}
			screen.namedClicks = {}
			screen.text = {}
			local function visit(node)
				local props = node.props
				if props.text then
					screen.text[props.text] = true
				end
				if type(props.onClick) == "function" then
					screen.clicks[props.key or props.text] = props.onClick
				elseif type(props.onClick) == "string" then
					screen.namedClicks[props.onClick] = true
				end
				for _, child in ipairs(node.children) do
					visit(child)
				end
			end
			visit(tree)
		end,
	}, protocol)
	screen.view = view
	view.onOpen()
	return screen
end

local function scanQueryPage(query, before)
	local responses = {
		{ "Email/query", query, "q" },
	}
	if before ~= nil then
		table.insert(responses, { "Email/get", { state = before, list = {} }, "before" })
	end
	return jmapOk(responses)
end

local function scanGetResult(ids, state, builder)
	local list = {}
	for _, id in ipairs(ids) do
		table.insert(list, builder and builder(id) or makeEmail({ id = id, subject = id }))
	end
	return jmapOk({
		{ "Email/get", { state = state, list = list }, "g" },
	})
end

local function runTest(name, fn)
	local ok, err = pcall(fn)
	if not ok then
		error("[" .. name .. "] " .. tostring(err))
	end
end

-- Pure protocol tests (UTF-8 truncation, RFC 6570 eventSourceUrl templates, and SSE frame byte cap)
runTest("protocol-utilities-and-sse-cap", function()
	local koSender = protocol.truncate(string.rep("가", 90), 80)
	assertEq(utf8.len(koSender), 80, "Korean text capped at 80 codepoints")

	local badUtf8 = protocol.truncate("ok \xff invalid utf8 byte tail " .. string.rep("🔥", 200), 180)
	assert(utf8.len(badUtf8) ~= nil, "sanitized + truncated text with emoji is valid UTF-8")
	assert(string.find(badUtf8, "?", 1, true) ~= nil, "malformed UTF-8 byte replaced with ?")

	assertEq(
		protocol.expandEventSourceUrl("https://mail.example.com/jmap/event/?types={types}&closeafter={closeafter}&ping={ping}", 300),
		"https://mail.example.com/jmap/event/?types=Email&closeafter=no&ping=300",
		"expands simple eventSourceUrl placeholders"
	)
	assertEq(
		protocol.expandEventSourceUrl("https://mail.example.com/jmap/event/{?types,closeafter,ping}", 300),
		"https://mail.example.com/jmap/event/?types=Email&closeafter=no&ping=300",
		"expands RFC 6570 query template"
	)
	assertEq(
		protocol.expandEventSourceUrl("https://mail.example.com/jmap/event{?ping,types,closeafter}", 120),
		"https://mail.example.com/jmap/event?ping=120&types=Email&closeafter=no",
		"expands reordered RFC 6570 query template"
	)
	assertEq(
		protocol.expandEventSourceUrl("https://mail.example.com/jmap/event?v=1{&types,ping}", 60),
		"https://mail.example.com/jmap/event?v=1&types=Email&ping=60",
		"expands RFC 6570 continuation template"
	)

	-- The newline joining two data lines counts toward the 64 KiB limit.
	local parseSse = protocol.createSseFrameParser()
	local half = string.rep("x", 32768)
	parseSse("data: " .. half)
	parseSse("data: " .. string.rep("y", 32767))
	local atLimit = parseSse("")
	assertEq(atLimit and #atLimit.rawData, 65536, "SSE accepts exactly 64 KiB")

	parseSse("event: state")
	parseSse("data: " .. half)
	parseSse("data: " .. half)
	local droppedFrame, sawDropped = parseSse("")
	assertEq(droppedFrame, nil, "oversized SSE event is dropped instead of emitted")
	assertEq(sawDropped, true, "blank line after dropped oversized frame still counts as stream activity")

	parseSse("event: state")
	parseSse('data: {"ok":true}')
	local nextFrame, sawNext = parseSse("")
	assertEq(sawNext, true, "next small frame after oversized drop reports activity")
	assert(nextFrame ~= nil, "parser recovers cleanly for subsequent frames")
	assertEq(nextFrame.eventType, "state", "subsequent frame eventType preserved")
	assertEq(nextFrame.rawData, '{"ok":true}', "subsequent frame payload preserved")

	-- ISO-8601 timestamp parsing accepts UTC/offsets and rejects malformed suffixes.
	local utcTs = protocol.parseIsoTimestamp("2026-12-01T10:00:00Z")
	local plusNineTs = protocol.parseIsoTimestamp("2026-12-01T19:00:00+09:00")
	local minusFiveTs = protocol.parseIsoTimestamp("2026-12-01T05:00:00.250-0500")
	assert(utcTs ~= nil, "parses UTC timestamp")
	assertEq(plusNineTs, utcTs, "+09:00 converts to same UTC epoch")
	assertEq(minusFiveTs, utcTs, "fractional -0500 converts to same UTC epoch")
	assertEq(protocol.parseIsoTimestamp("2026-12-01T10:00:00BOGUS"), nil, "rejects unrecognized timezone suffix")
	assertEq(protocol.parseIsoTimestamp("2026-12-01T10:00:00+25:00"), nil, "rejects out-of-range hour offset")

	-- Surrogate HTML entities must not emit invalid UTF-8.
	local strippedSurrogate = protocol.stripHtmlToText("ok &#55296; &#xDFFF; end")
	assertEq(strippedSurrogate, "ok &#55296; &#xDFFF; end", "surrogate entities stay literal instead of invalid UTF-8")
end)

-- Quote-aware external command parsing without invoking a shell
runTest("open-command-parsing-and-quoting", function()
	assertEq(protocol.parseOpenCommand("", "M1"), nil, "empty command returns nil")
	assertEq(protocol.parseOpenCommand("   ", nil), nil, "whitespace command returns nil")
	assertEq(protocol.parseOpenCommand('"unclosed', nil), nil, "unclosed double quote rejected")
	assertEq(protocol.parseOpenCommand("'unclosed", nil), nil, "unclosed single quote rejected")
	assertEq(protocol.parseOpenCommand("cmd\nnewline", nil), nil, "control character rejected")

	assertEq(json.encode(protocol.parseOpenCommand("thunderbird", "M1")), '["thunderbird"]')
	assertEq(
		json.encode(protocol.parseOpenCommand("xdg-open https://webmail.example/inbox/{id}", "M123")),
		'["xdg-open","https://webmail.example/inbox/M123"]'
	)
	assertEq(
		json.encode(protocol.parseOpenCommand("xdg-open https://webmail.example/inbox/{id}", nil)),
		'["xdg-open","https://webmail.example/inbox/"]'
	)
	assertEq(
		json.encode(protocol.parseOpenCommand("mail-opener -- {id}", "-p")),
		'["mail-opener","--","-p"]'
	)
	assertEq(
		json.encode(protocol.parseOpenCommand("mail-opener -- {id}", nil)),
		'["mail-opener"]'
	)
	assertEq(
		json.encode(protocol.parseOpenCommand('"/opt/My Mail/open" \'--flag\' "{id}"', "M42")),
		'["/opt/My Mail/open","--flag","M42"]'
	)
	assertEq(protocol.parseOpenCommand("mail-opener -- {id}", "bad id"), nil, "rejects invalid JMAP id")
end)

-- Fresh install without config enters unconfigured state and opens settings cleanly
runTest("unconfigured-and-invalid-config-states", function()
	local env = makeMockHost({}, {
		tokenFileContent = false,
		config = { session_url = "", token_file = "", api_token = "" },
	})
	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.status, "unconfigured", "fresh install reports unconfigured")
	assertEq(env.httpCalls(), 0, "unconfigured makes zero HTTP calls")

	env.advanceMs(60000)
	svc.update()
	assertEq(env.httpCalls(), 0, "unconfigured does not poll or retry")

	local screen = mountPanel(env.host)
	assert(screen.text["Configure JMAP Mail"], "panel prompts user to configure plugin")
	assert(screen.namedClicks["onOpenSettingsClicked"], "panel exposes Open settings action")
	screen.view.onOpenSettingsClicked()
	assertEq(env.openedSettingsCount(), 1, "Open settings button invokes noctalia.openSettings()")
	assertEq(screen.closes, 1, "Open settings closes the panel")

	-- Invalid non-HTTPS session URL enters invalid_config without making HTTP requests.
	env.setConfigValue("session_url", "http://mail.example.com/jmap/session")
	env.setConfigValue("api_token", "tok-123")
	svc.onConfigChanged()
	assertEq(env.sharedState.status, "invalid_config", "non-HTTPS URL reports invalid_config")
	assertEq(env.httpCalls(), 0, "non-HTTPS URL never sends credentials")

	-- Providing valid HTTPS session_url + api_token connects immediately.
	env.setJmapHandler(function(method)
		if method == "Mailbox/get" then
			return jmapOk({ { "Mailbox/get", { list = { { id = "mb-inbox", name = "Inbox", role = "inbox" } } }, "mb" } })
		end
		return scanQueryPage({ ids = {}, total = 0, position = 0, queryState = "q0" }, "s0")
	end)
	env.setConfigValue("session_url", DEFAULT_SESSION_URL)
	svc.onConfigChanged()
	assertEq(env.sharedState.status, "connected", "valid config connects cleanly")
	assertEq(env.sharedState.account, "alice@example.com", "derives account name from JMAP session")
end)

-- First-run bootstrap without spamming old mail, SSE notifications, and default in-panel click
runTest("bootstrap-and-sse-realtime-notifications", function()
	local env = makeMockHost({})

	env.setJmapHandler(function(firstMethod, payload)
		if firstMethod == "Mailbox/get" then
			return jmapOk({
				{
					"Mailbox/get",
					{
						list = {
							{ id = "mb-sent", name = "Sent", role = "sent" },
							{ id = "mb-inbox", name = "Inbox", role = "inbox" },
						},
					},
					"mb",
				},
			})
		elseif firstMethod == "Email/query" then
			return scanQueryPage({ position = 0, queryState = "q1", ids = { "old-1" }, total = 1 }, "s10")
		elseif firstMethod == "Email/get" then
			return scanGetResult(payload.methodCalls[1][2].ids, "s10")
		elseif firstMethod == "Email/changes" then
			assertEq(payload.methodCalls[1][2].sinceState, "s10", "changes sinceState")
			return jmapOk({
				{
					"Email/changes",
					{ newState = "s11", hasMoreChanges = false, created = { "m-seen", "m-sent", "m-new" } },
					"c",
				},
				{
					"Email/get",
					{
						list = {
							makeEmail({
								id = "m-seen",
								subject = "Already read elsewhere",
								from = { { name = "Bob", email = "bob@example.com" } },
								preview = "seen",
								receivedAt = "2026-12-01T01:00:00Z",
								keywords = { ["$seen"] = true },
							}),
							makeEmail({
								id = "m-sent",
								subject = "My own sent mail",
								from = { { name = "Alice", email = "alice@example.com" } },
								preview = "sent",
								receivedAt = "2026-12-01T01:01:00Z",
								mailboxIds = { ["mb-sent"] = true },
							}),
							makeEmail({
								id = "m-new",
								subject = "Welcome to JMAP",
								from = { { name = "Carol", email = "carol@example.com" } },
								preview = "Hello from JMAP",
								receivedAt = "2026-12-01T01:02:00Z",
							}),
						},
					},
					"g",
				},
				{ "Email/query", { ids = { "m-new" }, total = 2 }, "u" },
				{
					"Email/get",
					{
						list = {
							makeEmail({
								id = "m-new",
								subject = "Welcome to JMAP",
								from = { { name = "Carol", email = "carol@example.com" } },
								preview = "Hello from JMAP",
							}),
						},
					},
					"ug",
				},
			})
		end
		error("unexpected method: " .. tostring(firstMethod))
	end)

	local svc = createService(env.host)
	svc.init()

	assertEq(#env.notifications, 0, "bootstrap should not spam historical mail")
	assertEq(env.sharedState.inbox.count, 1, "bootstrap unread count")
	assertEq(env.sharedState.account, "alice@example.com", "account name derived from session")
	local savedAfterBoot = json.decode(env.files["/mock-data/state.json"])
	assertEq(savedAfterBoot.emailState, "s10", "persisted bootstrap emailState")
	assert(env.getStream() ~= nil, "SSE stream opened after bootstrap")
	assertEq(
		env.getStream().req.url,
		"https://mail.example.com/jmap/event/?types=Email&closeafter=no&ping=300",
		"eventSourceUrl expansion"
	)

	env.getStream().emitLine("event: state")
	env.getStream().emitLine('data: {"@type":"StateChange","changed":{"u1234":{"Email":"s11"}}}')
	env.getStream().emitLine("")

	assertEq(#env.notifications, 1, "only unread Inbox mail notified")
	assertEq(env.notifications[1].summary, "Carol", "sender summary")
	assertEq(env.notifications[1].body, "Welcome to JMAP\nHello from JMAP", "subject + preview body")
	assertEq(env.notifications[1].options.actions[1].label, "Read message", "default toast label when open_command empty")

	-- Default behavior (open_command empty): clicking toast toggles panel and queues message selection.
	clickNotification(svc, env.notifications[1])
	assertEq(#env.ranAsync, 0, "no external process spawned when open_command empty")
	assertEq(#env.toggledPanels, 1, "toast opens inbox panel directly")
	assertEq(env.toggledPanels[1], "jungbl33/jmap-mail:inbox-panel", "targets exact panel id")
	assertEq(env.sharedState.open_email_request.id, "m-new", "queues notified email for panel selection")

	-- Opening panel consumes open_email_request and selects m-new immediately.
	local screen = mountPanel(env.host)
	assert(screen.text["Welcome to JMAP"], "panel opened directly to the notified email detail")

	-- When open_command IS configured, clicking runs it directly without shell.
	env.setConfigValue("open_command", "my-mail-client -- {id}")
	clickNotification(svc, env.notifications[1])
	assertEq(#env.ranAsync, 1, "configured open_command executed once")
	assertEq(json.encode(env.ranAsync[1]), '["my-mail-client","--","m-new"]', "passes validated email id via argv")

	assertEq(env.sharedState.inbox.count, 2, "updated unread count")
	local savedAfterSse = json.decode(env.files["/mock-data/state.json"])
	assertEq(savedAfterSse.emailState, "s11", "persisted emailState after notify")
end)

-- HTTP Basic auth via explicit auth_mode = "basic", and Bearer ignores stale username
runTest("basic-auth-mode-and-api-token-setting", function()
	-- Bearer mode ignores any leftover username instead of switching to Basic auth.
	local bearerEnv = makeMockHost({}, {
		tokenFileContent = false,
		config = {
			session_url = DEFAULT_SESSION_URL,
			auth_mode = "bearer",
			username = "alice@fastmail.example",
			api_token = "bearer-tok-123",
			token_file = "",
		},
	})
	local bearerReq = nil
	bearerEnv.setHttpHandler(function(req)
		if req.method == "GET" then
			bearerReq = req
			return { ok = true, status = 200, body = DEFAULT_SESSION_JSON }
		end
		local payload = json.decode(req.body)
		if payload.methodCalls[1][1] == "Mailbox/get" then
			return jmapOk({ { "Mailbox/get", { list = { { id = "mb-inbox", role = "inbox" } } }, "mb" } })
		end
		return scanQueryPage({ ids = {}, total = 0, position = 0, queryState = "q0" }, "s0")
	end)
	createService(bearerEnv.host).init()
	assertEq(bearerEnv.sharedState.status, "connected", "Bearer mode connects even if username is filled")
	assertEq(findAuthHeader(bearerReq.headers), "Authorization: Bearer bearer-tok-123", "Bearer header sent")
	assertEq(bearerReq.basic_username, nil, "no Basic username in Bearer mode")

	-- Basic mode with empty username stays unconfigured instead of sending blank Basic credentials.
	local missingUserEnv = makeMockHost({}, {
		tokenFileContent = false,
		config = {
			session_url = DEFAULT_SESSION_URL,
			auth_mode = "basic",
			username = "",
			api_token = "app-password-xyz",
			token_file = "",
		},
	})
	createService(missingUserEnv.host).init()
	assertEq(missingUserEnv.sharedState.status, "unconfigured", "Basic auth without username reports unconfigured")
	assertEq(missingUserEnv.httpCalls(), 0, "no HTTP calls when Basic username missing")

	-- Basic mode with username + api_token applies across session GET, JMAP POST, and SSE stream.
	local env = makeMockHost({}, {
		tokenFileContent = false,
		config = {
			session_url = DEFAULT_SESSION_URL,
			auth_mode = "basic",
			username = "bob@selfhosted.example",
			api_token = "app-password-xyz",
			token_file = "",
			account_label = "Work Mail",
		},
	})
	local seenReqs = {}
	env.setHttpHandler(function(req)
		table.insert(seenReqs, req)
		if req.method == "GET" then
			return { ok = true, status = 200, body = DEFAULT_SESSION_JSON }
		end
		local payload = json.decode(req.body)
		if payload.methodCalls[1][1] == "Mailbox/get" then
			return jmapOk({ { "Mailbox/get", { list = { { id = "mb-inbox", role = "inbox" } } }, "mb" } })
		end
		return scanQueryPage({ ids = {}, total = 0, position = 0, queryState = "q0" }, "s0")
	end)

	local svc = createService(env.host)
	svc.init()

	assertEq(env.sharedState.status, "connected", "Basic auth connects cleanly")
	assertEq(env.sharedState.account, "Work Mail", "account_label overrides session name")
	assert(#seenReqs >= 3, "session + mailbox + unread scan executed")
	for _, req in ipairs(seenReqs) do
		assertEq(req.basic_username, "bob@selfhosted.example", "basic_username attached to HTTP req")
		assertEq(req.basic_password, "app-password-xyz", "basic_password attached to HTTP req")
		assertEq(findAuthHeader(req.headers), nil, "no Bearer header in Basic auth mode")
	end
	local stream = env.getStream()
	assert(stream ~= nil, "SSE stream opened in Basic auth mode")
	assertEq(stream.req.basic_username, "bob@selfhosted.example", "basic_username attached to SSE stream")
	assertEq(stream.req.basic_password, "app-password-xyz", "basic_password attached to SSE stream")
	assertEq(findAuthHeader(stream.req.headers), nil, "no Bearer header on Basic auth SSE stream")
end)

-- Onboarding errors (302 redirect, 401 auth) surface clear status_detail and Open settings in panel
runTest("onboarding-errors-surface-reason-and-settings-action", function()
	local env = makeMockHost({})
	env.setHttpHandler(function()
		return { ok = true, status = 302, body = "" }
	end)
	createService(env.host).init()
	assertEq(env.sharedState.status, "retrying", "302 enters retrying")
	assert(string.find(env.sharedState.status_detail, "302", 1, true) ~= nil, "surfaces 302 redirect hint")
	local screen = mountPanel(env.host)
	assert(screen.text["Connection failed"], "panel surfaces Connection failed on onboarding error")
	assert(screen.text[env.sharedState.status_detail], "panel displays exact status_detail reason")
	assert(screen.namedClicks["onOpenSettingsClicked"], "panel offers Open settings on connection error")

	local authEnv = makeMockHost({})
	authEnv.setHttpHandler(function()
		return { ok = true, status = 401, body = "" }
	end)
	createService(authEnv.host).init()
	assertEq(authEnv.sharedState.status, "retrying", "401 enters retrying")
	assert(
		string.find(authEnv.sharedState.status_detail, "Authentication rejected (401)", 1, true) ~= nil,
		"surfaces 401 credential hint"
	)
end)

-- Polling fallback when server omits eventSourceUrl or returns 501, and respects maxObjectsInGet
runTest("sse-optional-polling-fallback-and-max-objects-in-get", function()
	-- Case 1: Session omits eventSourceUrl (polling-only JMAP server).
	local noSseSession = json.encode({
		username = "cyrus@example.com",
		apiUrl = "https://cyrus.example.com/jmap/",
		primaryAccounts = { ["urn:ietf:params:jmap:mail"] = "u1" },
		capabilities = { ["urn:ietf:params:jmap:core"] = { maxObjectsInGet = 10 } },
	})
	local getBatchSizes = {}
	local pollEnv = makeMockHost({})
	pollEnv.setHttpHandler(function(req)
		if req.method == "GET" then
			return { ok = true, status = 200, body = noSseSession }
		end
		local payload = json.decode(req.body)
		local first = payload.methodCalls[1]
		if first[1] == "Mailbox/get" then
			return jmapOk({ { "Mailbox/get", { list = { { id = "mb-inbox", role = "inbox" } } }, "mb" } })
		elseif first[1] == "Email/query" then
			local ids = {}
			for i = 1, 25 do
				table.insert(ids, "m-" .. tostring(i))
			end
			return scanQueryPage({ ids = ids, total = 25, position = 0, queryState = "q1" }, "s0")
		elseif first[1] == "Email/get" then
			table.insert(getBatchSizes, #first[2].ids)
			return scanGetResult(first[2].ids, "s0")
		end
		return emptyChangesOk("s0")
	end)
	local pollSvc = createService(pollEnv.host)
	pollSvc.init()
	assertEq(pollEnv.sharedState.status, "connected", "connects cleanly without eventSourceUrl")
	assertEq(pollEnv.streamStats(), 0, "never opens SSE when eventSourceUrl absent")
	assertEq(json.encode(getBatchSizes), "[10,10,5]", "respects server maxObjectsInGet = 10 during batching")

	-- Case 2: Server returns 501 Not Implemented on SSE; stops retrying SSE and stays connected on polling.
	local env501 = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") })
	local syncs = 0
	env501.setJmapHandler(function()
		syncs += 1
		return emptyChangesOk("s0")
	end)
	env501.setStreamFactory(function(stream)
		stream.close({ ok = true, status = 501 })
	end)
	local svc501 = createService(env501.host)
	svc501.init()
	assertEq(env501.sharedState.status, "connected", "501 on SSE falls back to connected polling mode")
	assertEq(env501.streamStats(), 1, "tried SSE once")
	env501.advanceMs(310000)
	svc501.update()
	assertEq(env501.streamStats(), 1, "does not retry unsupported SSE")
	assertEq(syncs, 2, "polling fallback continues syncing normally")
end)

-- Suspend/resume + cannotCalculateChanges fallback catches up missed mail chronologically
runTest("suspend-resume-and-fallback-full-sync", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s-stale", { "already-notified" }),
	})
	local phase = "startup"
	env.setJmapHandler(function(firstMethod, payload)
		if firstMethod == "Email/changes" then
			if payload.methodCalls[1][2].sinceState == "s-before" then
				return emptyChangesOk("s-recovered")
			elseif phase == "startup" then
				return emptyChangesOk("s-stale")
			else
				return jmapOk({
					{ "error", { type = "cannotCalculateChanges" }, "c" },
					{ "Email/query", { ids = { "sleep-2" }, total = 3 }, "u" },
				})
			end
		elseif firstMethod == "Email/query" then
			return scanQueryPage(
				{ position = 0, queryState = "q1", ids = { "sleep-2", "sleep-1", "already-notified" }, total = 3 },
				"s-before"
			)
		elseif firstMethod == "Email/get" then
			return jmapOk({
				{
					"Email/get",
					{
						state = "s-recovered",
						list = {
							makeEmail({
								id = "sleep-2",
								subject = "Newer missed during suspend",
								from = { { name = "Later" } },
								preview = "two",
								receivedAt = "2026-12-01T05:00:00Z",
							}),
							makeEmail({
								id = "already-notified",
								subject = "Old unread",
								from = { { name = "Dup" } },
								preview = "dup",
								receivedAt = "2026-12-01T01:00:00Z",
							}),
							makeEmail({
								id = "sleep-1",
								subject = "Earlier missed during suspend",
								from = { { name = "Earlier" } },
								preview = "one",
								receivedAt = "2026-12-01T04:00:00Z",
							}),
						},
					},
					"g",
				},
			})
		end
		error("unexpected method in suspend test: " .. tostring(firstMethod))
	end)

	local svc = createService(env.host)
	svc.init()
	local opens1, stops1 = env.streamStats()
	assertEq(opens1, 1, "initial SSE opened")
	assertEq(stops1, 0, "initial SSE active")

	svc.onSuspend()
	local _, stops2 = env.streamStats()
	assertEq(stops2, 1, "SSE closed on suspend")
	assertEq(env.sharedState.status, "suspended", "suspended status")

	phase = "resume"
	svc.onResume()

	assertEq(#env.notifications, 2, "fallback notifies both missed emails and skips already-notified")
	assertEq(env.notifications[1].summary, "Earlier", "chronological order 1st")
	assertEq(env.notifications[2].summary, "Later", "chronological order 2nd")
	local saved = json.decode(env.files["/mock-data/state.json"])
	assertEq(saved.emailState, "s-recovered", "fallback persisted recovered emailState")
	local opens2, _ = env.streamStats()
	assertEq(opens2, 2, "SSE reopened after resume")
end)

-- Configured token_file that is missing or whitespace retries cleanly without falling back to api_token
runTest("missing-or-whitespace-token-file-retries", function()
	local env = makeMockHost({}, { tokenFileContent = false, config = { api_token = "ignored-fallback" } })
	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.status, "retrying", "retries when configured token_file missing")
	assertEq(env.httpCalls(), 0, "missing token_file does not fall back to api_token")

	local blankEnv = makeMockHost({ [DEFAULT_TOKEN_PATH] = "  \t\n" })
	local blankSvc = createService(blankEnv.host)
	blankSvc.init()
	assertEq(blankEnv.sharedState.status, "retrying", "retries when token_file whitespace")
	assertEq(blankEnv.httpCalls(), 0, "whitespace-only token_file prevents HTTP requests")
end)

-- Token rotation re-reads token_file after 401 without restarting service or logging secrets
runTest("token-rotation-reloads-after-401", function()
	local env = makeMockHost({}, { tokenFileContent = "jmap-secret-token\n" })
	local seenAuth = {}

	env.setHttpHandler(function(req)
		local authHdr = findAuthHeader(req.headers)
		table.insert(seenAuth, authHdr)
		if authHdr == "Authorization: Bearer jmap-secret-token" then
			return { ok = true, status = 401, body = "" }
		end
		assertEq(authHdr, "Authorization: Bearer jmap-rotated-token", "uses rotated bearer token")
		if req.method == "GET" then
			return nil
		end
		local payload = json.decode(req.body)
		local firstMethod = payload.methodCalls[1][1]
		if firstMethod == "Mailbox/get" then
			return jmapOk({
				{ "Mailbox/get", { list = { { id = "mb-inbox", name = "Inbox", role = "inbox" } } }, "mb" },
			})
		end
		return scanQueryPage({ position = 0, queryState = "q1", ids = {}, total = 0 }, "s-rot")
	end)

	local svc = createService(env.host)
	svc.init()
	assertEq(seenAuth[1], "Authorization: Bearer jmap-secret-token", "initial bearer token sent")
	assertEq(env.sharedState.status, "retrying", "schedules retry after 401")

	env.setTokenFileContent("jmap-rotated-token\n")
	env.advanceMs(5000)
	svc.update()

	assertEq(seenAuth[2], "Authorization: Bearer jmap-rotated-token", "reloads rotated token after backoff")
	assertEq(env.sharedState.status, "connected", "reconnects with rotated token")
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "s-rot", "persists the recovered cursor")
	for _, entry in ipairs(env.logs) do
		assert(not string.find(entry, "jmap-secret-token", 1, true), "old secret must never appear in logs")
		assert(not string.find(entry, "jmap-rotated-token", 1, true), "new secret must never appear in logs")
	end
end)

-- Email/get error inside Email/changes fails sync without advancing emailState
runTest("email-get-error-preserves-state", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s30"),
	})
	env.setJmapHandler(function()
		return jmapOk({
			{ "Email/changes", { newState = "s31", hasMoreChanges = false, created = { "m-lost" } }, "c" },
			{ "error", { type = "serverUnavailable" }, "g" },
			{ "Email/query", { ids = { "m-lost" }, total = 1 }, "u" },
		})
	end)

	local svc = createService(env.host)
	svc.init()

	assertEq(env.sharedState.status, "retrying", "Email/get error must enter retrying")
	local saved = json.decode(env.files["/mock-data/state.json"])
	assertEq(saved.emailState, "s30", "Email/get error must NOT advance emailState")
	assertEq(#env.notifications, 0, "no spurious notification on Email/get error")
end)

-- poll-fallback respects active syncRetry backoff after a failure
runTest("poll-fallback-respects-sync-retry-backoff", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s40"),
	})
	local mode = "ok"
	env.setJmapHandler(function()
		if mode == "fail" then
			return { ok = false, status = 0, body = "" }
		end
		return emptyChangesOk("s40")
	end)

	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.status, "connected", "initial sync connected")

	mode = "fail"
	env.advanceMs(310000)
	svc.update()
	local callsAfterFirstFail = env.httpCalls()

	env.advanceMs(2500)
	svc.update()
	local callsAfterSecondFail = env.httpCalls()
	assertEq(callsAfterSecondFail, callsAfterFirstFail + 1, "second attempt ran after 2s backoff")

	env.advanceMs(3000)
	svc.update()
	assertEq(env.httpCalls(), callsAfterSecondFail, "poll-fallback must not fire while syncRetry backoff is active")
end)

-- SSE 503 failure backs off independently without re-running full JMAP sync every 2s
runTest("sse-503-backoff-independent-of-jmap-sync", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s50"),
	})
	local syncRequests = 0
	env.setJmapHandler(function()
		syncRequests = syncRequests + 1
		return emptyChangesOk("s50")
	end)
	env.setStreamFactory(function(stream)
		stream.close({ ok = true, status = 503 })
	end)

	local svc = createService(env.host)
	svc.init()
	local opens1, _ = env.streamStats()
	assertEq(opens1, 1, "first SSE open triggered synchronous 503 -> step 1 (2s)")
	assertEq(syncRequests, 1, "only 1 JMAP sync executed")

	env.advanceMs(1000)
	svc.update()
	local opensStill, _ = env.streamStats()
	assertEq(opensStill, 1, "SSE remains backed off before 2s")
	assertEq(syncRequests, 1, "no extra JMAP sync during SSE backoff")

	env.advanceMs(1500)
	svc.update()
	local opens2, _ = env.streamStats()
	assertEq(opens2, 2, "SSE retried at 2s")
	assertEq(syncRequests, 1, "SSE retry did not force JMAP sync")

	env.advanceMs(3000)
	svc.update()
	local opensAt3s, _ = env.streamStats()
	assertEq(opensAt3s, 2, "SSE backoff grew to 5s rather than resetting to 2s")
end)

-- Deferred HTTP across onSuspend/onResume & onConfigChanged rejects stale callbacks cleanly
runTest("deferred-http-epoch-invalidation", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s60"),
	}, { deferHttp = true })

	env.setJmapHandler(function()
		return jmapOk({
			{ "Email/changes", { newState = "s61", hasMoreChanges = false, created = { "m-race" } }, "c" },
			{
				"Email/get",
				{
					list = {
						makeEmail({
							id = "m-race",
							subject = "Async race",
							from = { { name = "Race" } },
						}),
					},
				},
				"g",
			},
			{ "Email/query", { ids = { "m-race" }, total = 1 }, "u" },
		})
	end)

	local svc = createService(env.host)
	svc.init()
	assertEq(env.pendingHttpCount(), 1, "deferred session GET queued")

	svc.onSuspend()
	env.flushNextHttp({
		ok = true,
		status = 200,
		body = json.encode({
			apiUrl = "https://stale.example/api",
			eventSourceUrl = "https://stale.example/event",
			primaryAccounts = { ["urn:ietf:params:jmap:mail"] = "stale-acct" },
		}),
	})
	assertEq(env.sharedState.status, "suspended", "stale session response ignored while suspended")
	assertEq(env.pendingHttpCount(), 0, "stale session response did not start sync")

	svc.onResume()
	env.flushNextHttp()
	assertEq(env.pendingHttpCount(), 1, "Email/changes #2 queued")

	local filesUpdated = "/mock-secrets/jmap-token-v2"
	env.files[filesUpdated] = "jmap-new-cfg-token\n"
	env.setConfigValue("token_file", filesUpdated)
	svc.onConfigChanged()
	assertEq(env.pendingHttpCount(), 2, "onConfigChanged queued fresh session fetch alongside in-flight changes")

	env.flushNextHttp()
	local savedAfterRace = json.decode(env.files["/mock-data/state.json"])
	assertEq(savedAfterRace.emailState, "s60", "stale Email/changes response rejected after epoch change")
	assertEq(#env.notifications, 0, "stale response did not emit notifications")

	env.flushNextHttp()
	env.flushNextHttp()
	local savedFinal = json.decode(env.files["/mock-data/state.json"])
	assertEq(savedFinal.emailState, "s61", "new config sync completed cleanly without duplicate notification")
	assertEq(#env.notifications, 1, "m-race notified once under current epoch")
end)

-- max_notifications_per_sync = 1 emits 1 summary targeting the plugin panel
runTest("max-notifications-per-sync-summary", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s70"),
	}, {
		config = { max_notifications_per_sync = 1 },
	})
	env.setJmapHandler(function()
		return jmapOk({
			{ "Email/changes", { newState = "s71", hasMoreChanges = false, created = { "e1", "e2" } }, "c" },
			{
				"Email/get",
				{
					list = {
						makeEmail({ id = "e1", subject = "One" }),
						makeEmail({ id = "e2", subject = "Two" }),
					},
				},
				"g",
			},
			{ "Email/query", { ids = { "e1", "e2" }, total = 2 }, "u" },
		})
	end)

	local svc = createService(env.host)
	svc.init()

	assertEq(#env.notifications, 1, "maxPerSync = 1 emits 1 summary notification, not 2")
	assertEq(env.notifications[1].summary, "alice@example.com", "summary uses session account name")
	assertEq(env.notifications[1].body, "2 unread emails in Inbox", "maxPerSync = 1 summary text")
	clickNotification(svc, env.notifications[1])
	assertEq(#env.toggledPanels, 1, "summary toast opens inbox panel")
	assertEq(env.toggledPanels[1], "jungbl33/jmap-mail:inbox-panel", "targets exact inbox-panel ID")
	local saved = json.decode(env.files["/mock-data/state.json"])
	assertEq(#saved.notifiedIds, 2, "summary marks all email ids")
end)

-- Oversized notifiedIds on state.json load normalize without eviction drift
runTest("oversized-notified-ids-normalization", function()
	local loadedIds = {}
	for i = 1, 505 do
		table.insert(loadedIds, "id-" .. tostring(i))
	end

	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s70", loadedIds),
	})
	env.setJmapHandler(function()
		return emptyChangesOk("s71")
	end)

	local svc = createService(env.host)
	svc.init()

	local saved = json.decode(env.files["/mock-data/state.json"])
	assertEq(#saved.notifiedIds, 500, "oversized loaded list normalized to MAX_NOTIFIED_IDS")
	local seen = {}
	for _, id in ipairs(saved.notifiedIds) do
		seen[id] = true
	end
	assert(seen["id-1"] == nil and seen["id-5"] == nil, "oldest 5 entries evicted")
	assert(seen["id-6"] == true and seen["id-505"] == true, "most recent 500 entries retained")
end)

-- CRLF-terminated SSE frames trigger a real follow-up sync and advance emailState
runTest("crlf-sse-frames-trigger-sync", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s70"),
	})
	local nextSyncState = "s70"
	env.setJmapHandler(function()
		return emptyChangesOk(nextSyncState)
	end)

	local svc = createService(env.host)
	svc.init()
	local callsBeforeSse = env.httpCalls()

	nextSyncState = "s71"
	env.getStream().emitLine("event: state\r")
	env.getStream().emitLine('data: {"changed":{"u1234":{"Email":"s71"}}}\r')
	env.getStream().emitLine("\r")

	assertEq(env.httpCalls(), callsBeforeSse + 1, "CRLF SSE triggered a real delta sync")
	local saved = json.decode(env.files["/mock-data/state.json"])
	assertEq(saved.emailState, "s71", "CRLF SSE advanced emailState from s70 to s71")
end)

-- Loading duplicate-heavy notifiedIds deduplicates before appending new notifications
runTest("duplicate-notified-ids-deduplication", function()
	local dupIds = {}
	for _ = 1, 600 do
		table.insert(dupIds, "same-id")
	end
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s80", dupIds),
	})
	env.setJmapHandler(function()
		return jmapOk({
			{ "Email/changes", { newState = "s81", hasMoreChanges = false, created = { "m-after" } }, "c" },
			{
				"Email/get",
				{
					list = {
						makeEmail({ id = "m-after", subject = "After dup", from = { { name = "Tester" } } }),
					},
				},
				"g",
			},
			{ "Email/query", { ids = { "m-after" }, total = 1 }, "u" },
		})
	end)

	local svc = createService(env.host)
	svc.init()
	local saved = json.decode(env.files["/mock-data/state.json"])
	assertEq(#saved.notifiedIds, 2, "600 duplicate ids normalized to 1 before appending m-after")
	assertEq(saved.notifiedIds[1], "same-id", "deduplicated existing id preserved")
	assertEq(saved.notifiedIds[2], "m-after", "new notified id appended")
end)

-- finishSyncSuccess preserves "retrying" status while sseRetry backoff is pending
runTest("sync-success-preserves-sse-retrying-status", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s90"),
	})
	local nextState = "s90"
	env.setJmapHandler(function()
		return emptyChangesOk(nextState)
	end)
	local failSse = true
	env.setStreamFactory(function(stream)
		if failSse then
			stream.close({ ok = true, status = 503 })
		end
	end)

	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.status, "retrying", "SSE failure sets status to retrying")

	env.advanceMs(500)
	nextState = "s91"
	svc.onIpc("sync")
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "s91", "manual sync saves the new cursor")
	assertEq(env.sharedState.status, "retrying", "successful JMAP sync keeps retrying while SSE backoff is pending")

	failSse = false
	env.advanceMs(2000)
	svc.update()
	assert(env.getStream() ~= nil, "SSE reopens after backoff")
	env.getStream().emitLine(": heartbeat")
	assertEq(env.sharedState.status, "connected", "healthy SSE traffic clears retrying to connected")
end)

-- Reentrant suspend during httpStream startup stops the returned handle cleanly
runTest("reentrant-suspend-during-sse-open", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s95"),
	})
	env.setJmapHandler(function()
		return emptyChangesOk("s95")
	end)
	local svc = createService(env.host)
	env.setStreamFactory(function(_stream)
		svc.onSuspend()
	end)

	svc.init()
	local opens, stops = env.streamStats()
	assertEq(opens, 1, "one stream open attempted")
	assertEq(stops, 1, "returned handle stopped immediately after synchronous suspend")
	assert(env.getStream() == nil, "no active stream left after reentrant suspend")
	assertEq(env.sharedState.status, "suspended", "status remains suspended")
end)

-- unread_emails populates newest-first across bootstrap, delta (u+ug), and clears at 0
runTest("unread-emails-ordering-and-clear", function()
	local env = makeMockHost({})
	local phase = "bootstrap"
	env.setJmapHandler(function(firstMethod)
		if firstMethod == "Mailbox/get" then
			return jmapOk({
				{ "Mailbox/get", { list = { { id = "mb-inbox", name = "Inbox", role = "inbox" } } }, "mb" },
			})
		elseif firstMethod == "Email/query" and phase == "bootstrap" then
			return scanQueryPage({ position = 0, queryState = "q1", ids = { "b-new", "b-old" }, total = 2 }, "s100")
		elseif firstMethod == "Email/get" and phase == "bootstrap" then
			return jmapOk({
				{
					"Email/get",
					{
						state = "s100",
						list = {
							makeEmail({
								id = "b-old",
								subject = "Older Boot",
								from = { { name = "Older" } },
								preview = "p-old",
								receivedAt = "2026-12-01T01:00:00Z",
							}),
							makeEmail({
								id = "b-new",
								subject = "Newer Boot",
								from = { { name = "Newer" } },
								preview = "p-new",
								receivedAt = "2026-12-01T02:00:00Z",
							}),
						},
					},
					"g",
				},
			})
		elseif firstMethod == "Email/changes" and phase == "delta" then
			return jmapOk({
				{ "Email/changes", { newState = "s101", hasMoreChanges = false, created = { "b-top" } }, "c" },
				{
					"Email/get",
					{
						list = {
							makeEmail({
								id = "b-top",
								subject = "Top Mail",
								from = { { name = "Top" } },
								preview = "p-top",
								receivedAt = "2026-12-01T03:00:00Z",
							}),
						},
					},
					"g",
				},
				{ "Email/query", { ids = { "b-top", "b-new" }, total = 2 }, "u" },
				{
					"Email/get",
					{
						list = {
							makeEmail({
								id = "b-new",
								subject = "Newer Boot",
								from = { { name = "Newer" } },
								preview = "p-new",
								receivedAt = "2026-12-01T02:00:00Z",
							}),
							makeEmail({
								id = "b-top",
								subject = "Top Mail",
								from = { { name = "Top" } },
								preview = "p-top",
								receivedAt = "2026-12-01T03:00:00Z",
							}),
						},
					},
					"ug",
				},
			})
		elseif firstMethod == "Email/changes" and phase == "clear" then
			return emptyChangesOk("s102")
		end
		error("unexpected method in ordering test: " .. tostring(firstMethod))
	end)

	local svc = createService(env.host)
	svc.init()

	assertEq(#env.sharedState.inbox.emails, 2, "bootstrap populated unread_emails")
	assertEq(env.sharedState.inbox.emails[1].id, "b-new", "bootstrap preserves Email/query newest-first order")
	assertEq(env.sharedState.inbox.emails[1].sender, "Newer", "formatted sender in unread_emails")
	assertEq(env.sharedState.inbox.emails[2].id, "b-old", "second unread item matches query order")

	phase = "delta"
	svc.onIpc("sync")
	assertEq(#env.sharedState.inbox.emails, 2, "delta u+ug updated unread_emails")
	assertEq(env.sharedState.inbox.emails[1].id, "b-top", "newest delta email placed first")
	assertEq(env.sharedState.inbox.emails[2].id, "b-new", "remaining unread item kept in query order")

	phase = "clear"
	svc.onIpc("sync")
	assertEq(#env.sharedState.inbox.emails, 0, "unread_emails cleared when unread total drops to 0")
end)

-- body_request plain/HTML extraction and client-side caching
runTest("body-request-extraction-and-cache", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s200"),
	}, { deferHttp = true })

	env.setJmapHandler(function(firstMethod, payload)
		if firstMethod == "Email/changes" then
			return emptyChangesOk("s200")
		elseif firstMethod == "Email/get" then
			local targetId = payload.methodCalls[1][2].ids[1]
			if targetId == "m-plain" then
				return jmapOk({
					{
						"Email/get",
						{
							list = {
								{
									id = "m-plain",
									subject = "Plain Subject",
									from = { { name = "Sender One", email = "one@example.com" } },
									to = { { name = "Alice", email = "alice@example.com" } },
									receivedAt = "2026-12-01T10:00:00Z",
									textBody = { { partId = "p1", type = "text/plain" } },
									bodyValues = {
										p1 = { value = "Hello plain\r\nLine two" },
									},
								},
							},
						},
						"body",
					},
				})
			elseif targetId == "m-html" then
				return jmapOk({
					{
						"Email/get",
						{
							list = {
								{
									id = "m-html",
									subject = "HTML Subject",
									from = { { email = "html@example.com" } },
									receivedAt = "2026-12-01T11:00:00Z",
									htmlBody = { { partId = "h1", type = "text/html" } },
									bodyValues = {
										h1 = {
											value = "<style>body{display:none}</style><p>Hello&nbsp;<b>World</b> &amp; &lt;tag&gt;</p><p>It&#39;s clean</p>",
										},
									},
								},
							},
						},
						"body",
					},
				})
			end
		end
		error("unexpected body test request: " .. tostring(firstMethod))
	end)

	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp() -- session
	env.flushNextHttp() -- startup sync

	local callsBeforeBody = env.httpCalls()

	env.host.state.set("body_request", { generation = env.sharedState.inbox.generation, id = "m-plain", requestedAt = 1 })
	assertEq(env.sharedState.email_body.status, "loading", "publishes loading before http completes")
	env.flushNextHttp()
	assertEq(env.sharedState.email_body.status, "ready", "plain body loaded")
	assertEq(env.sharedState.email_body.text, "Hello plain\nLine two", "normalizes CRLF plain text body")
	assertEq(env.sharedState.email_body.to, "Alice <alice@example.com>", "formats recipient header")
	assertEq(env.httpCalls(), callsBeforeBody + 1, "one HTTP call for uncached m-plain")

	env.host.state.set("body_request", { generation = env.sharedState.inbox.generation, id = "m-html", requestedAt = 2 })
	env.flushNextHttp()
	assertEq(env.sharedState.email_body.status, "ready", "html body loaded")
	assertEq(env.sharedState.email_body.text, "Hello World & <tag>\n\nIt's clean", "strips HTML body cleanly")

	local callsBeforeCached = env.httpCalls()
	env.host.state.set("body_request", { generation = env.sharedState.inbox.generation, id = "m-plain", requestedAt = 3 })
	assertEq(env.httpCalls(), callsBeforeCached, "cached m-plain emits no HTTP request")
	assertEq(env.sharedState.email_body.id, "m-plain", "cached email_body restored")
end)

-- body_request stale drop (including A -> B -> A same-ID race) and HTTP error handling
runTest("body-request-stale-same-id-and-error", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s200"),
	}, { deferHttp = true })

	local failBody = false
	env.setJmapHandler(function(firstMethod)
		if firstMethod == "Email/changes" then
			return emptyChangesOk("s200")
		elseif firstMethod == "Email/get" then
			if failBody then
				return { ok = false, status = 500, body = "" }
			end
			return jmapOk({
				{ "Email/get", { list = { { id = "m-a", preview = "default" } } }, "body" },
			})
		end
		error("unexpected method: " .. tostring(firstMethod))
	end)

	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp()
	env.flushNextHttp()

	env.host.state.set("body_request", { generation = env.sharedState.inbox.generation, id = "m-a", requestedAt = 1 })
	env.host.state.set("body_request", { generation = env.sharedState.inbox.generation, id = "m-b", requestedAt = 2 })
	env.host.state.set("body_request", { generation = env.sharedState.inbox.generation, id = "m-a", requestedAt = 3 })

	env.flushNextHttp(jmapOk({
		{ "Email/get", { list = { { id = "m-a", preview = "stale-a-v1" } } }, "body" },
	}))
	assertEq(env.sharedState.email_body.id, "m-a", "active email stays m-a")
	assertEq(env.sharedState.email_body.status, "loading", "earlier stale response for same id m-a dropped")

	env.flushNextHttp(jmapOk({
		{ "Email/get", { list = { { id = "m-b", preview = "stale-b" } } }, "body" },
	}))
	assertEq(env.sharedState.email_body.status, "loading", "superseded m-b response dropped")

	env.flushNextHttp(jmapOk({
		{ "Email/get", { list = { { id = "m-a", preview = "fresh-a-v3" } } }, "body" },
	}))
	assertEq(env.sharedState.email_body.status, "ready", "latest m-a response accepted")
	assertEq(env.sharedState.email_body.text, "fresh-a-v3", "fresh m-a body published")

	failBody = true
	env.host.state.set("body_request", { generation = env.sharedState.inbox.generation, id = "m-err", requestedAt = 4 })
	env.flushNextHttp()
	assertEq(env.sharedState.email_body.id, "m-err", "error state targets active email")
	assertEq(env.sharedState.email_body.status, "error", "HTTP failure publishes body error status")
end)

-- body_request cancels on suspend and rejects new requests while suspended
runTest("body-request-suspend-cancellation-and-guard", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s200"),
	}, { deferHttp = true })

	env.setJmapHandler(function(firstMethod)
		if firstMethod == "Email/changes" then
			return emptyChangesOk("s200")
		elseif firstMethod == "Email/get" then
			return jmapOk({
				{ "Email/get", { list = { { id = "m-suspend", preview = "late" } } }, "body" },
			})
		end
		error("unexpected method: " .. tostring(firstMethod))
	end)

	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp()
	env.flushNextHttp()

	env.host.state.set("body_request", { generation = env.sharedState.inbox.generation, id = "m-suspend", requestedAt = 1 })
	assertEq(env.sharedState.email_body.status, "loading", "m-suspend enters loading")
	svc.onSuspend()
	assertEq(env.sharedState.email_body.id, "m-suspend", "suspend error targets in-flight email")
	assertEq(env.sharedState.email_body.status, "error", "suspend cancels in-flight body instead of stranding loading")
	env.flushNextHttp()
	assertEq(env.sharedState.email_body.status, "error", "late response after suspend stays dropped")

	local callsWhileSuspended = env.httpCalls()
	env.host.state.set("body_request", { generation = env.sharedState.inbox.generation, id = "m-new-while-suspended", requestedAt = 2 })
	assertEq(env.httpCalls(), callsWhileSuspended, "body_request while suspended issues zero HTTP calls")
	assertEq(env.pendingHttpCount(), 0, "no deferred HTTP request queued while suspended")
	assertEq(env.sharedState.email_body.id, "m-new-while-suspended", "suspended body error targets requested email")
	assertEq(env.sharedState.email_body.status, "error", "suspended body_request publishes error immediately")
	assertEq(env.sharedState.email_body.error, "service suspended", "suspended body_request explains reason")
end)

-- HTTP 401/403 during body_request leaves "connected" and schedules token/session recovery
runTest("body-request-401-recovery", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s220"),
	}, { deferHttp = true })

	local lastAuthHeader = nil
	local rejectBodyAuth = true
	env.setHttpHandler(function(req)
		local authHdr = findAuthHeader(req.headers)
		if authHdr ~= nil then
			lastAuthHeader = authHdr
		end
		if req.method == "GET" then
			return nil
		end
		local payload = json.decode(req.body)
		local firstMethod = payload.methodCalls[1][1]
		if firstMethod == "Email/changes" then
			return emptyChangesOk("s220")
		elseif firstMethod == "Email/get" and rejectBodyAuth then
			return { ok = true, status = 401, body = "" }
		end
		error("unexpected request: " .. tostring(firstMethod))
	end)

	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp()
	env.flushNextHttp()
	assertEq(env.sharedState.status, "connected", "starts connected before body 401")
	assert(env.getStream() ~= nil, "SSE stream active before body 401")

	env.host.state.set("body_request", { generation = env.sharedState.inbox.generation, id = "m-401", requestedAt = 1 })
	env.flushNextHttp()

	assertEq(env.sharedState.email_body.id, "m-401", "body error targets rejected email")
	assertEq(env.sharedState.email_body.status, "error", "body 401 publishes error status")
	assert(env.getStream() == nil, "body 401 tears down SSE stream")
	assertEq(env.sharedState.status, "retrying", "body 401 leaves connected and schedules retry")

	env.files[DEFAULT_TOKEN_PATH] = "jmap-rotated-token\n"
	rejectBodyAuth = false
	env.advanceMs(2000)
	svc.update()
	env.flushNextHttp()
	env.flushNextHttp()

	assertEq(lastAuthHeader, "Authorization: Bearer jmap-rotated-token", "recovery sync reloads rotated token")
	assertEq(env.sharedState.status, "connected", "service recovers to connected after backoff")
	assert(env.getStream() ~= nil, "SSE stream reopens after auth recovery")
end)

-- Synchronous SSE 401 between changes pages aborts pagination until the first retry.
runTest("sync-sse-401-aborts-followup", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s300"),
	})

	local changesCalls = 0
	env.setJmapHandler(function(firstMethod, payload)
		if firstMethod == "Email/changes" then
			changesCalls = changesCalls + 1
			assertEq(payload.methodCalls[1][2].sinceState, "s300", "retry starts from the last committed cursor")
			if changesCalls > 1 then
				return emptyChangesOk("s302")
			end
			return jmapOk({
				{ "Email/changes", { newState = "s301", hasMoreChanges = true, created = {} }, "c" },
				{ "Email/get", { list = {} }, "g" },
				{ "Email/query", { ids = {}, total = 0 }, "u" },
				{ "Email/get", { list = {} }, "ug" },
			})
		end
		error("unexpected method: " .. tostring(firstMethod))
	end)

	env.setStreamFactory(function(stream)
		stream.close({ ok = true, status = 401 })
	end)

	local svc = createService(env.host)
	svc.init()

	assertEq(env.streamStats(), 1, "one SSE open attempted between pages")
	assertEq(changesCalls, 1, "synchronous SSE 401 must abort hasMoreChanges follow-up")
	assertEq(env.sharedState.status, "retrying", "service enters retrying after synchronous SSE 401")

	env.setStreamFactory(nil)
	local callsAfter401 = env.httpCalls()
	env.advanceMs(1999)
	svc.update()
	assertEq(env.httpCalls(), callsAfter401, "no retry before the first backoff expires")
	env.advanceMs(1)
	svc.update()
	assertEq(changesCalls, 2, "a single 401 must allow recovery after 2s")
	assertEq(env.sharedState.status, "connected", "sync recovers on the first retry")
	assert(env.getStream() ~= nil, "SSE reopens after auth recovery")
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "s302", "recovery saves the new cursor")
end)

-- Partial bootstrap (persisted emailState without inboxId) chains directly into Email/changes
runTest("partial-bootstrap-chains-changes-sync", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = json.encode({
			version = 1,
			accountId = "u1234",
			emailState = "s400",
		}),
	})

	local methodsSeen = {}
	env.setJmapHandler(function(firstMethod, payload)
		table.insert(methodsSeen, firstMethod)
		if firstMethod == "Mailbox/get" then
			return jmapOk({
				{ "Mailbox/get", { list = { { id = "mb-inbox", name = "Inbox", role = "inbox" } } }, "mb" },
			})
		elseif firstMethod == "Email/changes" then
			assertEq(payload.methodCalls[1][2].sinceState, "s400", "uses the saved cursor after inbox discovery")
			return jmapOk({
				{ "Email/changes", { newState = "s401", hasMoreChanges = false, created = { "m-partial" } }, "c" },
				{
					"Email/get",
					{
						list = {
							makeEmail({
								id = "m-partial",
								subject = "Recovered after inboxId discovery",
								from = { { name = "Partial" } },
							}),
						},
					},
					"g",
				},
				{ "Email/query", { ids = { "m-partial" }, total = 1 }, "u" },
				{ "Email/get", { list = {} }, "ug" },
			})
		end
		error("unexpected method: " .. tostring(firstMethod))
	end)

	local svc = createService(env.host)
	svc.init()

	assertEq(#methodsSeen, 2, "runs Mailbox/get then Email/changes directly")
	assertEq(methodsSeen[1], "Mailbox/get", "discovers inboxId first")
	assertEq(methodsSeen[2], "Email/changes", "chains directly into Email/changes")
	assertEq(#env.notifications, 1, "delivers missed mail on chained delta sync")
	assertEq(env.sharedState.status, "connected", "reaches connected after chained sync completes")
	local saved = json.decode(env.files["/mock-data/state.json"])
	assertEq(saved.inboxId, "mb-inbox", "persists discovered inboxId")
	assertEq(saved.emailState, "s401", "persists advanced emailState")
end)

-- update() guards poll-fallback after synchronous SSE 401 and during slow in-flight sync
runTest("update-guards-poll-fallback-after-sse-401-and-during-sync", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s500"),
	}, { deferHttp = true })

	env.setConfigValue("poll_fallback_seconds", 30)
	local sseMode = "ok"
	env.setJmapHandler(function()
		return emptyChangesOk("s500")
	end)
	env.setStreamFactory(function(stream)
		if sseMode == "auth401" then
			stream.close({ ok = true, status = 401 })
		end
	end)

	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp()
	env.flushNextHttp()
	assertEq(env.sharedState.status, "connected", "starts connected")

	local callsBefore401Update = env.httpCalls()
	sseMode = "auth401"
	env.getStream().close({ ok = true, status = 503 })
	env.advanceMs(310000)
	svc.update()
	assertEq(env.httpCalls(), callsBefore401Update, "synchronous SSE 401 in update() must not fire poll-fallback")
	assertEq(env.sharedState.status, "retrying", "service enters retrying after SSE 401 in update()")

	sseMode = "ok"
	env.advanceMs(5000)
	svc.update()
	env.flushNextHttp()
	env.flushNextHttp()
	assertEq(env.sharedState.status, "connected", "recovered to connected")

	svc.onIpc("sync")
	assertEq(env.pendingHttpCount(), 1, "manual sync in flight")
	env.advanceMs(35000)
	svc.update()
	env.flushNextHttp()
	assertEq(env.pendingHttpCount(), 0, "poll-fallback must not queue redundant follow-up during in-flight sync")
end)

-- stateStore retries persistence after a transient save failure
runTest("state-store-retries-after-save-failure", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s600"),
	})
	local nextState = "s601"
	env.setJmapHandler(function()
		return emptyChangesOk(nextState)
	end)
	local failWrite = true
	env.setWriteFileBehavior(function()
		if failWrite then
			return false, "disk full"
		end
		return true
	end)

	local svc = createService(env.host)
	svc.init()
	local savedAfterFail = json.decode(env.files["/mock-data/state.json"])
	assertEq(savedAfterFail.emailState, "s600", "on-disk state unchanged after failed write")

	failWrite = false
	svc.onIpc("sync")
	local savedAfterRetry = json.decode(env.files["/mock-data/state.json"])
	assertEq(savedAfterRetry.emailState, "s601", "dirty flag preserved across failed save and flushed on next sync")
end)

-- onResume cancels in-flight body_request and onExit invalidates in-flight sync callbacks
runTest("on-resume-cancels-body-and-on-exit-invalidates-inflight", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s700"),
	}, { deferHttp = true })

	env.setJmapHandler(function(firstMethod)
		if firstMethod == "Email/changes" then
			return jmapOk({
				{ "Email/changes", { newState = "s701", hasMoreChanges = false, created = { "m-exit" } }, "c" },
				{
					"Email/get",
					{
						list = {
							makeEmail({ id = "m-exit", subject = "Should not notify", from = { { name = "Late" } } }),
						},
					},
					"g",
				},
				{ "Email/query", { ids = { "m-exit" }, total = 1 }, "u" },
				{ "Email/get", { list = {} }, "ug" },
			})
		elseif firstMethod == "Email/get" then
			return jmapOk({
				{ "Email/get", { list = { { id = "m-resume", preview = "stale body" } } }, "body" },
			})
		end
		error("unexpected method: " .. tostring(firstMethod))
	end)

	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp()
	env.flushNextHttp(emptyChangesOk("s700"))

	env.host.state.set("body_request", { generation = env.sharedState.inbox.generation, id = "m-resume", requestedAt = 1 })
	assertEq(env.sharedState.email_body.status, "loading", "body request starts loading")
	svc.onResume()
	assertEq(env.sharedState.email_body.id, "m-resume", "onResume cancels in-flight email body")
	assertEq(env.sharedState.email_body.status, "error", "onResume moves in-flight body out of loading")
	assertEq(env.sharedState.email_body.error, "service resuming", "onResume publishes resume cancel reason")
	env.flushNextHttp()
	assertEq(env.sharedState.email_body.status, "error", "stale body response after onResume stays dropped")

	assertEq(env.pendingHttpCount(), 1, "resume sync is in flight before onExit")
	svc.onExit()
	env.flushNextHttp()
	assertEq(#env.notifications, 0, "onExit drops late sync notifications")
	local saved = json.decode(env.files["/mock-data/state.json"])
	assertEq(saved.emailState, "s700", "onExit prevents late sync from writing state.json")
	assert(env.getStream() == nil, "onExit prevents late sync from opening SSE stream")
end)

-- body_request accepts distinct email IDs within the same millisecond and deduplicates exact repeats
runTest("body-request-same-timestamp-distinct-id", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s710"),
	}, { deferHttp = true })

	env.setJmapHandler(function(firstMethod, payload)
		if firstMethod == "Email/changes" then
			return emptyChangesOk("s710")
		elseif firstMethod == "Email/get" then
			local id = payload.methodCalls[1][2].ids[1]
			return jmapOk({
				{ "Email/get", { list = { { id = id, preview = "body-" .. id } } }, "body" },
			})
		end
		error("unexpected method: " .. tostring(firstMethod))
	end)

	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp()
	env.flushNextHttp()

	local callsBefore = env.httpCalls()
	env.host.state.set("body_request", { generation = env.sharedState.inbox.generation, id = "m-1", requestedAt = 500 })
	env.host.state.set("body_request", { generation = env.sharedState.inbox.generation, id = "m-2", requestedAt = 500 })
	assertEq(env.httpCalls(), callsBefore + 2, "distinct email id at identical timestamp is not dropped")

	env.host.state.set("body_request", { generation = env.sharedState.inbox.generation, id = "m-2", requestedAt = 500 })
	assertEq(env.httpCalls(), callsBefore + 2, "exact duplicate id+timestamp is deduplicated")

	env.flushNextHttp()
	env.flushNextHttp()
	assertEq(env.sharedState.email_body.id, "m-2", "second same-ms email wins")
	assertEq(env.sharedState.email_body.status, "ready", "second same-ms email finishes loading")
	assertEq(env.sharedState.email_body.text, "body-m-2", "second same-ms email body published")
end)

-- Switching auth config clears prior account unread state and body cache
runTest("config-switch-clears-stale-unread-state", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s720"),
	}, { deferHttp = true })

	env.setHttpHandler(function(req)
		if req.method == "GET" then
			return {
				ok = true,
				status = 200,
				body = DEFAULT_SESSION_JSON,
			}
		end
		local payload = json.decode(req.body)
		local firstMethod = payload.methodCalls[1][1]
		if firstMethod == "Email/changes" then
			return jmapOk({
				{ "Email/changes", { newState = "s720", hasMoreChanges = false, created = {} }, "c" },
				{ "Email/get", { list = {} }, "g" },
				{ "Email/query", { ids = { "m-acct-a" }, total = 3 }, "u" },
				{
					"Email/get",
					{
						list = {
							makeEmail({ id = "m-acct-a", subject = "Account A secret", from = { { name = "A" } } }),
						},
					},
					"ug",
				},
			})
		elseif firstMethod == "Email/get" then
			return jmapOk({
				{ "Email/get", { list = { { id = "m-acct-a", preview = "secret body A" } } }, "body" },
			})
		end
		error("unexpected method: " .. tostring(firstMethod))
	end)

	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp()
	env.flushNextHttp()
	env.host.state.set("body_request", { generation = env.sharedState.inbox.generation, id = "m-acct-a", requestedAt = 1 })
	env.flushNextHttp()
	assertEq(env.sharedState.inbox.count, 3, "Account A unread count populated")
	assertEq(#env.sharedState.inbox.emails, 1, "Account A unread list populated")
	assertEq(env.sharedState.email_body.text, "secret body A", "Account A body loaded before switching")

	env.files["/mock-secrets/jmap-token-b"] = "jmap-acct-b\n"
	env.setConfigValue("token_file", "/mock-secrets/jmap-token-b")
	svc.onConfigChanged()
	assertEq(env.sharedState.inbox.count, 0, "onConfigChanged clears previous unread_count")
	assertEq(#env.sharedState.inbox.emails, 0, "onConfigChanged clears previous unread_emails")
	assertEq(env.sharedState.email_body.id, "", "onConfigChanged clears previous ready email_body")

	env.host.state.set("body_request", { generation = env.sharedState.inbox.generation, id = "m-acct-a", requestedAt = 2 })
	assertEq(env.sharedState.email_body.status, "loading", "same email ID requires a fresh read under the new config")
	assertEq(env.sharedState.email_body.text, nil, "loading must not expose Account A's cached body")
end)

-- Protocol parsers reject empty state strings and malformed JMAP responses
runTest("protocol-rejects-empty-state-and-malformed-responses", function()
	local emptyChanges, emptyChangesErr = protocol.parseEmailChangesResponse({
		{ "Email/changes", { newState = "", hasMoreChanges = false, created = {} }, "c" },
		{ "Email/get", { list = {} }, "g" },
	})
	assertEq(emptyChanges, nil, "parseEmailChangesResponse rejects empty newState")
	assert(emptyChangesErr ~= nil, "parseEmailChangesResponse returns error on empty newState")

	local q1, err1 = protocol.parseUnreadQueryResponse({
		{ "Email/get", { state = "" }, "before" },
		{ "Email/query", { position = 0, queryState = "q1", ids = {}, total = 0 }, "q" },
	}, 0)
	assertEq(q1, nil, "parseUnreadQueryResponse rejects empty before state")
	assert(err1 ~= nil, "parseUnreadQueryResponse returns error on empty before state")

	local q2, err2 = protocol.parseUnreadQueryResponse({
		{ "Email/get", { state = "before" }, "before" },
		{ "Email/query", "not-a-table", "q" },
	}, 0)
	assertEq(q2, nil, "parseUnreadQueryResponse rejects non-table Email/query data")
	assert(err2 ~= nil, "parseUnreadQueryResponse returns error on non-table Email/query data")

	local g1, gErr1 = protocol.parseEmailsGetResponse({
		{ "Email/get", { state = "", list = {} }, "g" },
	}, {})
	assertEq(g1, nil, "parseEmailsGetResponse rejects empty state")
	assert(gErr1 ~= nil, "parseEmailsGetResponse returns error on empty state")

	local mbId, mbErr = protocol.parseMailboxInboxResponse({
		{ "Mailbox/get", { list = { { id = "mb-sent", name = "Sent", role = "sent" } } }, "mb" },
	})
	assertEq(mbId, nil, "parseMailboxInboxResponse rejects missing inbox")
	assertEq(mbErr, "inbox mailbox not found", "parseMailboxInboxResponse reports missing inbox")
end)

runTest("linear-trim-and-timestamp-order", function()
	local spaces = string.rep(" ", 64000)
	assertEq(protocol.trim(spaces .. "\tkeep   this\r\n" .. spaces), "keep   this")
	assertEq(protocol.trim(spaces), "")
	local sorted = protocol.filterNotifiableEmails({
		makeEmail({ id = "a", receivedAt = "2026-01-01T00:00:00.10Z" }),
		makeEmail({ id = "b", receivedAt = "2026-01-01T00:00:00.1Z" }),
		makeEmail({ id = "c", receivedAt = "2026-01-01T00:00:00Z" }),
		makeEmail({ id = "d", receivedAt = "2026-01-01T00:00:00.09Z" }),
	}, "mb-inbox", {})
	assertEq(sorted[1].id .. sorted[2].id .. sorted[3].id .. sorted[4].id, "cdab")
end)

runTest("JMAP-ids-at-ingestion-and-opener", function()
	local env = makeMockHost({}, { config = { open_command = "mail-opener -- {id}" } })
	for _, id in ipairs({ "", "x.y", "{{.Account}}", "a b", "x\n", "한", string.rep("a", 256) }) do
		assertEq(
			protocol.parseEmailChangesResponse({
				{ "Email/changes", { newState = "s2", created = { id }, hasMoreChanges = false }, "c" },
				{ "Email/get", { list = { makeEmail({ id = id }) } }, "g" },
			}),
			nil,
			"invalid created id"
		)
		assertEq(
			protocol.parseMailboxInboxResponse({
				{ "Mailbox/get", { list = { { id = id, role = "inbox" } } }, "mb" },
			}),
			nil,
			"invalid inbox id"
		)
		assertEq(protocol.openInClient(env.host, id), false)
	end
	assertEq(#env.ranAsync, 0)
	assert(protocol.isId(string.rep("Z", 255)))
	assert(protocol.openInClient(env.host, "-p"))
	assertEq(json.encode(env.ranAsync[1]), '["mail-opener","--","-p"]')
end)

runTest("bearer-tokens-require-absolute-HTTPS", function()
	assert(protocol.isHttpsUrl("https://mail.example:8443/api"))
	assert(protocol.isHttpsUrl("https://[2001:db8::1]:8443/api"))
	assert(protocol.isHttpsUrl("https://[::1]/api"))
	for _, url in ipairs({
		"http://mail.example",
		"/relative",
		"https://",
		"https:///api",
		"https://?foo",
		"https://:443",
		"https://name@",
		"https://u:p@host",
		"https://bad host",
		"https://bad\\host",
		"https://bad\nhost",
		"https://bad..host",
		"https://mail:70000",
		"https://mail:",
		"https://mail:abc",
		"https://-foo",
		"https://#host",
		"https://[::1",
		"https://[a::b::c]",
		"https://[::::]",
		"https://{types}/api",
	}) do
		local env = makeMockHost({}, { config = { session_url = url } })
		createService(env.host).init()
		assertEq(env.httpCalls(), 0, "no session credentials for " .. url)
		assertEq(env.sharedState.status, "invalid_config", "invalid session_url enters invalid_config: " .. url)
		for _, field in ipairs({ "apiUrl", "eventSourceUrl" }) do
			local session = json.decode(DEFAULT_SESSION_JSON)
			session[field] = url
			local discovered = makeMockHost({})
			discovered.setHttpHandler(function(req)
				assertEq(req.method, "GET", "no authenticated JMAP POST for " .. url)
				return { ok = true, status = 200, body = json.encode(session) }
			end)
			createService(discovered.host).init()
			assertEq(discovered.sharedState.status, "retrying")
			assertEq(discovered.streamStats(), 0)
		end
	end
end)

runTest("complete-created-coverage-and-body-identity", function()
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("before") })
	local result = { list = { makeEmail({ id = "a" }) } }
	env.setJmapHandler(function()
		return jmapOk({
			{ "Email/changes", { newState = "after", created = { "a", "b" }, hasMoreChanges = false }, "c" },
			{ "Email/get", result, "g" },
		})
	end)
	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.status, "retrying")
	assertEq(#env.notifications, 0)
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "before")
	result.notFound = { "b" }
	svc.onIpc("refresh")
	assertEq(#env.notifications, 1)
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "after")
	assertEq(
		protocol.parseEmailBodyResponse({
			{ "Email/get", { list = { makeEmail({ id = "wrong" }) } }, "body" },
		}, "requested"),
		nil
	)
end)

runTest("partial-unread-pair-does-not-mix-snapshots", function()
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") })
	local seen = 0
	env.host.state.watch("inbox", function(snapshot)
		if snapshot.count then
			seen += 1
			assertEq(snapshot.count, 2)
			assertEq(#snapshot.emails, 1)
			assertEq(snapshot.emails[1].id, "inbox")
		end
	end)
	local fail = false
	env.setJmapHandler(function()
		return jmapOk({
			{ "Email/changes", { newState = "s1", created = {}, hasMoreChanges = false }, "c" },
			{ "Email/get", { list = {} }, "g" },
			{ "Email/query", { ids = { "inbox", "moved" }, total = fail and 99 or 2 }, "u" },
			fail and { "error", { type = "serverFail" }, "ug" } or {
				"Email/get",
				{
					list = {
						makeEmail({ id = "inbox" }),
						makeEmail({ id = "moved", mailboxIds = { archive = true } }),
					},
				},
				"ug",
			},
		})
	end)
	local svc = createService(env.host)
	svc.init()
	fail = true
	svc.onIpc("sync")
	assertEq(seen, 1, "the failed pair published no new snapshot")
end)

runTest("fallback-scans-every-page-fetches-needed-metadata-then-reconciles", function()
	local first = {}
	for i = 1, 50 do
		table.insert(first, "old-" .. tostring(i))
	end
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("stale", first) })
	local steps = {}
	local fetchedIdsCount = 0
	env.setJmapHandler(function(method, payload)
		local calls = payload.methodCalls
		if method == "Email/changes" then
			local since = calls[1][2].sinceState
			table.insert(steps, since)
			if since == "stale" then
				return jmapOk({ { "error", { type = "cannotCalculateChanges" }, "c" } })
			end
			assertEq(since, "before", "must not skip mail arriving between query and get")
			assertEq(#env.notifications, 0, "enqueue waits for the reconciliation")
			return jmapOk({
				{ "Email/changes", { newState = "caught-up", created = { "late", "page2" }, hasMoreChanges = false }, "c" },
				{
					"Email/get",
					{ list = { makeEmail({ id = "late", subject = "late" }), makeEmail({ id = "page2", subject = "page2" }) } },
					"g",
				},
			})
		elseif method == "Email/query" then
			if calls[2] and calls[2][3] == "before" then
				assertEq(calls[3][2].position, 0)
				assertEq(calls[3][2].limit, 500)
				table.insert(steps, "scan")
				-- Simulate a server capping query pages at 50 items.
				return scanQueryPage({ ids = first, total = 52, position = 0, queryState = "stable" }, "before")
			end
			assertEq(calls[1][2].position, 50)
			table.insert(steps, "more")
			return scanQueryPage({ ids = { "page2", "scan-only" }, total = 52, position = 50, queryState = "stable" })
		elseif method == "Email/get" then
			table.insert(steps, "get")
			local reqIds = calls[1][2].ids
			fetchedIdsCount += #reqIds
			return scanGetResult(reqIds, "during")
		end
		error("unexpected method: " .. tostring(method))
	end)
	createService(env.host).init()
	assertEq(table.concat(steps, ","), "stale,scan,more,get,before")
	assertEq(fetchedIdsCount, 27, "fetches only top 25 preview + 2 unnotified instead of all 52")
	assertEq(#env.notifications, 3, "scan and changes overlap on page2, which must notify once")
	assertEq(env.notifications[1].body, "late")
	assertEq(env.notifications[2].body, "page2")
	assertEq(env.notifications[3].body, "scan-only")
	assertEq(env.sharedState.inbox.count, 52)
	assertEq(#env.sharedState.inbox.emails, 25)
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "caught-up")
end)

runTest("bootstrap-suppresses-history-but-not-mail-created-during-the-scan", function()
	local env = makeMockHost({}, { config = { open_command = "mail-opener -- {id}" } })
	env.setJmapHandler(function(method, payload)
		if method == "Mailbox/get" then
			return jmapOk({ { "Mailbox/get", { list = { { role = "inbox", id = "mb-inbox" } } }, "mb" } })
		elseif method == "Email/query" then
			return scanQueryPage({ ids = { "new", "old" }, total = 2, position = 0, queryState = "q" }, "before")
		elseif method == "Email/get" then
			return scanGetResult(payload.methodCalls[1][2].ids, "during")
		end
		assertEq(payload.methodCalls[1][2].sinceState, "before")
		return jmapOk({
			{ "Email/changes", { newState = "after", created = { "new" }, hasMoreChanges = false }, "c" },
			{ "Email/get", { list = { makeEmail({ id = "new" }) } }, "g" },
		})
	end)
	local svc = createService(env.host)
	svc.init()
	assertEq(#env.notifications, 1)
	clickNotification(svc, env.notifications[1])
	assertEq(env.ranAsync[1][3], "new", "the notification opens the arrival during the scan")
	local saved = json.decode(env.files["/mock-data/state.json"])
	assertEq(saved.emailState, "after")
	assertEq(table.concat(saved.notifiedIds, ","), "old,new")
end)

runTest("missing-or-expired-fallback-anchor-leaves-the-stale-cursor-intact", function()
	for _, before in ipairs({ "", "expired" }) do
		local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("stale") })
		local scans = 0
		env.setJmapHandler(function(method, payload)
			if method == "Email/changes" then
				return jmapOk({ { "error", { type = "cannotCalculateChanges" }, "c" } })
			elseif method == "Email/query" then
				scans += 1
				assertEq(scans, 1, "an expired anchor must not recurse into another scan")
				return scanQueryPage({ ids = { "new" }, total = 1, position = 0, queryState = "q" }, before)
			elseif method == "Email/get" then
				return scanGetResult(payload.methodCalls[1][2].ids, "during")
			end
			error("unexpected method: " .. tostring(method))
		end)
		createService(env.host).init()
		assertEq(env.sharedState.status, "retrying")
		assertEq(#env.notifications, 0)
		assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "stale")
	end
end)

runTest("inconsistent-fallback-pages-never-advance-the-cursor", function()
	for _, second in ipairs({
		{ ids = { "b" }, position = 1, queryState = "changed", total = 2 },
		{ ids = { "b" }, position = 1, queryState = "q", total = 3 },
		{ ids = { "b" }, position = 0, queryState = "q", total = 2 },
		{ ids = { "a" }, position = 1, queryState = "q", total = 2 },
		{ ids = {}, position = 1, queryState = "q", total = 2 },
	}) do
		local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("stale") })
		local step = 0
		env.setJmapHandler(function()
			step += 1
			if step == 1 then
				return jmapOk({ { "error", { type = "cannotCalculateChanges" }, "c" } })
			elseif step == 2 then
				return scanQueryPage({ ids = { "a" }, position = 0, queryState = "q", total = 2 }, "before")
			end
			assertEq(step, 3, "stop on an inconsistent page")
			return scanQueryPage(second)
		end)
		createService(env.host).init()
		assertEq(env.sharedState.status, "retrying")
		assertEq(#env.notifications, 0)
		assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "stale")
	end
end)

runTest("single-notification-budget-across-changes-pages", function()
	local env = makeMockHost(
		{ ["/mock-data/state.json"] = makePersistedState("s0") },
		{ config = { max_notifications_per_sync = 2, open_command = "mail-opener -- {id}" } }
	)
	local page = 0
	env.setJmapHandler(function(_, payload)
		assertEq(payload.methodCalls[1][2].sinceState, "s" .. page)
		page += 1
		local id = page == 1 and "__inbox__" or "m" .. page
		return jmapOk({
			{ "Email/changes", { newState = "s" .. page, created = { id }, hasMoreChanges = page < 12 }, "c" },
			{ "Email/get", { list = { makeEmail({ id = id }) } }, "g" },
		})
	end)
	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.status, "retrying", "follow-up cap enters retrying cleanly")
	assertEq(#env.notifications, 0)
	env.advanceMs(2000)
	svc.update()
	assertEq(page, 12)
	assertEq(#env.notifications, 2)
	assertEq(env.notifications[2].body, "11 more unread emails in Inbox")
	clickNotification(svc, env.notifications[1])
	assertEq(env.ranAsync[1][3], "__inbox__", "sentinel-looking id is still an email")
	clickNotification(svc, env.notifications[2])
	assertEq(#env.toggledPanels, 1)
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "s12")
end)

runTest("SSE-coalesces-during-sync-backoff-manual-refresh-overrides", function()
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") })
	local fail = false
	env.setJmapHandler(function()
		return fail and { ok = false } or emptyChangesOk("s0")
	end)
	local svc = createService(env.host)
	svc.init()
	local stream = env.getStream()
	local function change()
		stream.emitLine('data: {"changed":{"u1234":{"Email":"s1"}}}')
		stream.emitLine("")
	end
	fail = true
	change()
	local calls = env.httpCalls()
	change()
	env.advanceMs(1999)
	change()
	assertEq(env.httpCalls(), calls)
	fail = false
	env.advanceMs(1)
	svc.update()
	assertEq(env.httpCalls(), calls + 1, "one retry covers both changes")
	fail = true
	change()
	fail = false
	svc.onIpc("refresh")
	assertEq(env.httpCalls(), calls + 3)
	assertEq(env.sharedState.status, "connected")
end)

runTest("lost-HTTP-callback-times-out-and-late-result-is-ignored", function()
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("start") }, { deferHttp = true })
	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp()
	env.advanceMs(60000)
	svc.update()
	assertEq(env.sharedState.status, "retrying")
	env.advanceMs(2000)
	svc.update()
	assertEq(env.pendingHttpCount(), 2)
	env.flushNextHttp({ ok = true, status = 401 })
	assertEq(env.pendingHttpCount(), 1)
	env.flushNextHttp(emptyChangesOk("recovered"))
	assertEq(env.sharedState.status, "connected")
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "recovered")
	env.host.state.set("body_request", { generation = env.sharedState.inbox.generation, id = "m", requestedAt = 1 })
	env.advanceMs(60000)
	svc.update()
	assertEq(env.sharedState.email_body.status, "error")
	env.flushNextHttp(jmapOk({ { "Email/get", { list = { { id = "m", preview = "late" } } }, "body" } }))
	assertEq(env.sharedState.email_body.status, "error")
end)

runTest("SSE-heartbeat-extends-idle-deadline", function()
	local env = makeMockHost(
		{ ["/mock-data/state.json"] = makePersistedState("s") },
		{ config = { poll_fallback_seconds = 3600 } }
	)
	env.setJmapHandler(function()
		return emptyChangesOk("s")
	end)
	local svc = createService(env.host)
	svc.init()
	local original = env.getStream()
	env.advanceMs(300000)
	original.emitLine(": ping")
	env.advanceMs(359999)
	svc.update()
	assertEq(env.getStream(), original)
	env.advanceMs(1)
	svc.update()
	assertEq(env.getStream(), nil, "stop silent stream")
	env.advanceMs(2000)
	svc.update()
	local opens, stops = env.streamStats()
	assertEq(opens, 2)
	assertEq(stops, 1)
end)

runTest("transient-state-read-and-directory-loss-retry-without-bootstrap", function()
	local path = "/mock-data/state.json"
	local env = makeMockHost({ [path] = makePersistedState("saved") })
	local readFile = env.host.readFile
	local dir = env.host.pluginDataDir
	env.host.readFile = function(file)
		if file == path then
			return nil, "temporarily unavailable"
		end
		return readFile(file)
	end
	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.status, "retrying")
	assertEq(env.httpCalls(), 0, "do not overwrite a cursor we cannot read")
	env.host.readFile = readFile
	local expected = "saved"
	env.setJmapHandler(function(method, payload)
		assertEq(method, "Email/changes")
		assertEq(payload.methodCalls[1][2].sinceState, expected)
		if expected == "saved" then
			env.host.pluginDataDir = function()
				return nil
			end
		end
		return emptyChangesOk("updated")
	end)
	env.advanceMs(2000)
	svc.update()
	assertEq(json.decode(env.files[path]).emailState, "saved")
	expected = "updated"
	env.host.pluginDataDir = dir
	svc.onIpc("refresh")
	assertEq(json.decode(env.files[path]).emailState, "updated", "dirty save retries at unchanged cursor")
end)

runTest("reject-wrong-account-even-when-body-id-matches", function()
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") })
	env.setJmapHandler(function(method)
		if method == "Email/changes" then
			return emptyChangesOk("s0")
		end
		return jmapOk({
			{ "Email/get", { accountId = "other", list = { { id = "same", preview = "private" } } }, "body" },
		})
	end)
	createService(env.host).init()
	env.host.state.set("body_request", { generation = env.sharedState.inbox.generation, id = "same", requestedAt = 1 })
	assertEq(env.sharedState.email_body.status, "error")
	assertEq(env.sharedState.email_body.text, nil)
end)

runTest("unsupported-or-unowned-cursors-cannot-seed-changes", function()
	for _, state in ipairs({
		{ version = 2, accountId = "u1234", inboxId = "mb", emailState = "old" },
		{ version = 1, inboxId = "mb", emailState = "old" },
		{ version = 1, accountId = "other", inboxId = "mb", emailState = "old" },
	}) do
		local env = makeMockHost({ ["/mock-data/state.json"] = json.encode(state) })
		env.setJmapHandler(function(method)
			assertEq(method, "Mailbox/get")
			return { ok = false }
		end)
		createService(env.host).init()
		assertEq(env.httpCalls(), 2)
	end
end)

runTest("panel-account-switch-invalidates-same-id-bodies-and-captured-actions", function()
	local env = makeMockHost(
		{ ["/mock-data/state.json"] = makePersistedState("s") },
		{ deferHttp = true, config = { open_command = "mail-opener -- {id}" } }
	)
	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp()
	local old = makeEmail({ id = "same", subject = "private A" })
	env.flushNextHttp(jmapOk({
		{ "Email/changes", { newState = "s1", created = { "same" }, hasMoreChanges = false }, "c" },
		{ "Email/get", { list = { old } }, "g" },
		{ "Email/query", { ids = { "same" }, total = 1 }, "u" },
		{ "Email/get", { list = { old } }, "ug" },
	}))
	local screen = mountPanel(env.host)
	local selectOld = screen.clicks.same
	local openOld = screen.clicks["open-same"]
	selectOld()
	assert(screen.text["Loading message…"])
	local openDetail = screen.clicks["Open mail"]
	env.flushNextHttp(jmapOk({ { "Email/get", { list = { { id = "same", preview = "body A" } } }, "body" } }))
	assert(screen.text["body A"])
	local generation = env.sharedState.inbox.generation
	env.getStream().close({ status = 401 })
	assert(not screen.text["private A"] and not screen.text["body A"] and not screen.text["Loading message…"])
	-- The body consumer initiates session discovery before the retrying sync joins it.
	env.host.state.set("body_request", { generation = env.sharedState.inbox.generation, id = "same", requestedAt = 2 })
	env.advanceMs(2000)
	svc.update()
	assertEq(env.pendingHttpCount(), 1, "body and sync share the session fetch")
	local session = json.decode(DEFAULT_SESSION_JSON)
	session.primaryAccounts[protocol.JMAP_MAIL] = "uB"
	session.accounts.uB = { name = "bob@example.com" }
	env.flushNextHttp({ ok = true, status = 200, body = json.encode(session) })
	assertEq(env.pendingHttpCount(), 1, "only mailbox lookup proceeds under the new account")
	env.flushNextHttp(jmapOk({ { "Mailbox/get", { list = { { role = "inbox", id = "mb-inbox" } } }, "mb" } }))
	env.flushNextHttp(scanQueryPage({ ids = { "same" }, total = 1, position = 0, queryState = "q" }, "during"))
	env.flushNextHttp(scanGetResult({ "same" }, "during"))
	assert(screen.clicks.same and not screen.text["Loading message…"])
	openOld()
	selectOld()
	openDetail()
	clickNotification(svc, env.notifications[1])
	assertEq(#env.ranAsync, 0)
	assertEq(env.pendingHttpCount(), 0)
	screen.clicks.same()
	assertEq(env.pendingHttpCount(), 1, "new account fetches its own body for the same id")
	env.host.state.set("email_body", { generation = generation, id = "same", status = "ready", text = "stale A" })
	assert(not screen.text["stale A"] and screen.text["Loading message…"])
	env.flushNextHttp(jmapOk({ { "Email/get", { list = { { id = "same", preview = "body B" } } }, "body" } }))
	assert(screen.text["body B"])
	local runAsync = env.host.runAsync
	env.host.runAsync = function()
		return false
	end
	screen.clicks["Open mail"]()
	assertEq(screen.closes, 0, "refused opener leaves panel open")
	env.host.runAsync = runAsync
	screen.clicks["Open mail"]()
	assertEq(screen.closes, 1)
	assertEq(env.ranAsync[1][3], "same")
end)

runTest("bootstrap-failed-changes-does-not-persist-empty-history-or-spam", function()
	local env = makeMockHost({})
	local phase = "fail-changes"
	env.setJmapHandler(function(method, payload)
		if method == "Mailbox/get" then
			return jmapOk({ { "Mailbox/get", { list = { { role = "inbox", id = "mb-inbox" } } }, "mb" } })
		elseif method == "Email/query" then
			if phase == "fail-changes" then
				return scanQueryPage({ ids = { "hist-1", "hist-2" }, total = 2, position = 0, queryState = "q1" }, "s-before")
			end
			return scanQueryPage({ ids = { "hist-1", "hist-2" }, total = 2, position = 0, queryState = "q2" }, "s-settled")
		elseif method == "Email/get" then
			local state = phase == "fail-changes" and "during" or "s-settled"
			return scanGetResult(payload.methodCalls[1][2].ids, state)
		elseif method == "Email/changes" then
			assertEq(payload.methodCalls[1][2].sinceState, "s-before")
			return jmapOk({ { "error", { type = "cannotCalculateChanges" }, "c" } })
		end
		error("unexpected method: " .. tostring(method))
	end)
	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.status, "retrying")
	assertEq(env.files["/mock-data/state.json"], nil, "failed bootstrap reconciliation must not persist empty history")
	assertEq(#env.notifications, 0)

	phase = "settled"
	env.advanceMs(2000)
	svc.update()
	assertEq(env.sharedState.status, "connected")
	assertEq(#env.notifications, 0, "retry re-bootstraps silently without spamming history")
	local saved = json.decode(env.files["/mock-data/state.json"])
	assertEq(saved.emailState, "s-settled")
	assertEq(#saved.notifiedIds, 2)
end)

-- Measurable gate: 550-unread bootstrap and fallback fetch only 25 Email/get objects in 2 round trips,
-- while small server query pages still cap at MAX_SCAN_PAGES.
runTest("full-scan-fetches-only-needed-metadata-and-caps-pages", function()
	local totalUnread = 550
	local function pageIds(pos, lim)
		local ids = {}
		for i = pos + 1, math.min(totalUnread, pos + lim) do
			table.insert(ids, "m-" .. tostring(i))
		end
		return ids
	end
	local env = makeMockHost({})
	local queryCalls = 0
	local getCalls = 0
	local getIdsFetched = 0
	local phase = "bootstrap"
	env.setJmapHandler(function(method, payload)
		local calls = payload.methodCalls
		if method == "Mailbox/get" then
			return jmapOk({ { "Mailbox/get", { list = { { role = "inbox", id = "mb-inbox" } } }, "mb" } })
		elseif method == "Email/changes" then
			local since = calls[1][2].sinceState
			if phase == "fallback" and since == "s-boot" then
				return jmapOk({ { "error", { type = "cannotCalculateChanges" }, "c" } })
			end
			return jmapOk({
				{ "Email/changes", { newState = "s-reconciled", created = {}, hasMoreChanges = false }, "c" },
				{ "Email/get", { list = {} }, "g" },
			})
		elseif method == "Email/query" then
			queryCalls += 1
			local queryCall = calls[1][3] == "q" and calls[1] or calls[3]
			local pos = queryCall[2].position
			local lim = queryCall[2].limit
			local ids = pageIds(pos, lim)
			return scanQueryPage(
				{ ids = ids, total = totalUnread, position = pos, queryState = "q-" .. phase },
				pos == 0 and (phase == "bootstrap" and "s-boot" or "s-fb") or nil
			)
		elseif method == "Email/get" then
			getCalls += 1
			local reqIds = calls[1][2].ids
			getIdsFetched += #reqIds
			return scanGetResult(reqIds, phase == "bootstrap" and "s-boot" or "during")
		end
		error("unexpected method: " .. tostring(method))
	end)

	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.status, "connected")
	assertEq(queryCalls, 1, "bootstrap queries 500 IDs in 1 round trip")
	assertEq(getCalls, 1, "bootstrap runs 1 Email/get batch")
	assertEq(getIdsFetched, 25, "bootstrap fetches metadata for only top 25 preview emails")
	assertEq(env.sharedState.inbox.count, totalUnread, "preserves true unread total above 500")
	assertEq(#env.notifications, 0)
	local saved = json.decode(env.files["/mock-data/state.json"])
	assertEq(#saved.notifiedIds, 500, "bootstrap retains exactly the newest 500 IDs")
	assert(table.find(saved.notifiedIds, "m-1"), "retains the newest email")
	assert(table.find(saved.notifiedIds, "m-500"), "retains the last email within the cap")
	assertEq(table.find(saved.notifiedIds, "m-501"), nil, "excludes the first email beyond the cap")

	queryCalls = 0
	getCalls = 0
	getIdsFetched = 0
	phase = "fallback"
	svc.onIpc("refresh")
	assertEq(env.sharedState.status, "connected")
	assertEq(queryCalls, 1, "fallback queries 500 IDs in 1 round trip")
	assertEq(getCalls, 1, "fallback runs 1 Email/get batch")
	assertEq(getIdsFetched, 25, "fallback skips already-notified IDs beyond top 25 preview")
	assertEq(env.sharedState.inbox.count, totalUnread)
	assertEq(#env.notifications, 0, "no eviction-thrash notifications when unread exceeds 500")

	-- Small pages from server must hit MAX_SCAN_PAGES instead of paginating unboundedly.
	local envCap = makeMockHost({})
	local smallPages = 0
	envCap.setJmapHandler(function(method, payload)
		if method == "Mailbox/get" then
			return jmapOk({ { "Mailbox/get", { list = { { role = "inbox", id = "mb-inbox" } } }, "mb" } })
		end
		smallPages += 1
		local calls = payload.methodCalls
		local queryCall = calls[1][3] == "q" and calls[1] or calls[3]
		local pos = queryCall[2].position
		return scanQueryPage(
			{ ids = { "tiny-" .. tostring(pos + 1) }, total = 25, position = pos, queryState = "q-tiny" },
			pos == 0 and "s0" or nil
		)
	end)
	createService(envCap.host).init()
	assertEq(smallPages, 20, "stops at MAX_SCAN_PAGES")
	assertEq(envCap.sharedState.status, "retrying")
end)

runTest("zero-byte-state-file-recovers-via-bootstrap", function()
	local env = makeMockHost({ ["/mock-data/state.json"] = "" })
	env.setJmapHandler(function(method)
		if method == "Mailbox/get" then
			return jmapOk({ { "Mailbox/get", { list = { { role = "inbox", id = "mb-inbox" } } }, "mb" } })
		end
		return scanQueryPage({ ids = {}, total = 0, position = 0, queryState = "q0" }, "s0")
	end)
	createService(env.host).init()
	assertEq(env.sharedState.status, "connected")
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "s0")
end)

print("JMAP_MAIL_LUAU_TESTS_PASSED")
