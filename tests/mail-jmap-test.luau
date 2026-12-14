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
		open_message_command = "",
	}
	if opts and opts.config then
		for k, v in pairs(opts.config) do
			cfg[k] = v
		end
	end
	local settings = {}
	if opts and opts.settings then
		for k, v in pairs(opts.settings) do
			settings[k] = v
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
		getSetting = function(path)
			return settings[path]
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
		setSettingValue = function(path, v)
			settings[path] = v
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
		__index = function(self, kind)
			return function(props, children)
				return { kind = kind, props = props, children = children or {} }
			end
		end,
	})
	host.formatTime = function(fmt, ts)
		if fmt == "%Y-%m-%d %H:%M" then
			return "2026-12-01 12:00"
		elseif fmt == "%Y-%m-%d" then
			return "2026-12-01"
		elseif fmt == "%H:%M" then
			return "12:00"
		end
		return "Dec 01"
	end
	local view = panelLib.createPanel(host, ui, {
		close = function()
			screen.closes += 1
		end,
		render = function(tree)
			screen.root = tree
			screen.clicks = {}
			screen.namedClicks = {}
			screen.text = {}
			screen.nodes = {}
			screen.labels = {}
			local function visit(node)
				local props = node.props
				if props.key then
					screen.nodes[props.key] = node
				end
				if props.text then
					screen.text[props.text] = true
					if node.kind == "label" then
						screen.labels[props.text] = props
					end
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

	-- formatEmailListItem preserves full RFC 8621 256-char preview and up to 200-char subject.
	local preview256 = string.rep("p", 256)
	local preview300 = string.rep("p", 300)
	local subj200 = string.rep("s", 200)
	local item256 = protocol.formatEmailListItem(makeEmail({ id = "m256", subject = subj200, preview = preview256 }))
	assertEq(#item256.preview, 256, "256-char RFC 8621 preview is not truncated")
	assertEq(#item256.subject, 200, "200-char subject is preserved for inline expansion")
	local item300 = protocol.formatEmailListItem(makeEmail({ id = "m300", subject = "x", preview = preview300 }))
	assertEq(#item300.preview, 256, "preview above 256 chars truncates cleanly at 256")
end)

-- Quote-aware external command parsing without invoking a shell, plus single https:// auto-wrapping
runTest("open-command-parsing-and-quoting", function()
	assertEq(protocol.parseOpenCommand("", "M1"), nil, "empty command returns nil")
	assertEq(protocol.parseOpenCommand("   ", nil), nil, "whitespace command returns nil")
	assertEq(protocol.parseOpenCommand('"unclosed', nil), nil, "unclosed double quote rejected")
	assertEq(protocol.parseOpenCommand("'unclosed", nil), nil, "unclosed single quote rejected")
	assertEq(protocol.parseOpenCommand("cmd\nnewline", nil), nil, "control character rejected")

	assertEq(json.encode(protocol.parseOpenCommand("thunderbird", "M1")), '["thunderbird"]')
	assertEq(json.encode(protocol.parseOpenCommand("thunderbird", nil)), '["thunderbird"]')
	assertEq(
		json.encode(protocol.parseOpenCommand("xdg-terminal-exec -- aerc", nil)),
		'["xdg-terminal-exec","--","aerc"]'
	)
	assertEq(
		json.encode(protocol.parseOpenCommand("https://app.fastmail.com/mail/Inbox/", nil)),
		'["xdg-open","https://app.fastmail.com/mail/Inbox/"]',
		"single https:// URL auto-wraps with xdg-open"
	)
	assertEq(
		json.encode(protocol.parseOpenCommand("https://app.fastmail.com/mail/Inbox/", "M1")),
		'["xdg-open","https://app.fastmail.com/mail/Inbox/"]',
		"single https:// URL auto-wraps with email id present"
	)
	assertEq(
		json.encode(protocol.parseOpenCommand("https://webmail.example/view?id={id}", "M123")),
		'["xdg-open","https://webmail.example/view?id=M123"]',
		"single https:// URL with {id} auto-wraps after substitution"
	)
	assertEq(
		protocol.parseOpenCommand("https://webmail.example/view?id={id}", nil),
		nil,
		"URL template with {id} refuses nil emailId to avoid broken URL"
	)
	assertEq(
		protocol.parseOpenCommand("http://insecure.example/", nil),
		nil,
		"non-HTTPS standalone URL is rejected instead of executed as a command"
	)
	assertEq(
		protocol.parseOpenCommand("https://{id}.example.com/mail", "M123"),
		nil,
		"{id} cannot select URL hostname"
	)
	assertEq(
		protocol.parseOpenCommand("https://webmail.example.com/mail/{bad}", "M123"),
		nil,
		"unknown placeholder braces in standalone URL rejected"
	)
	assertEq(
		json.encode(protocol.parseOpenCommand("xdg-open https://webmail.example/inbox/{id}", "M123")),
		'["xdg-open","https://webmail.example/inbox/M123"]'
	)
	assertEq(
		protocol.parseOpenCommand("xdg-open https://webmail.example/inbox/{id}", nil),
		nil,
		"explicit xdg-open URL template with {id} refuses nil emailId"
	)
	assertEq(
		json.encode(protocol.parseOpenCommand("mail-opener -- {id}", "-p")),
		'["mail-opener","--","-p"]'
	)
	assertEq(
		protocol.parseOpenCommand("mail-opener -- {id}", nil),
		nil,
		"custom opener with {id} refuses nil emailId"
	)
	assertEq(
		protocol.parseOpenCommand("{id}", "M1"),
		nil,
		"bare {id} cannot become executable argv[1]"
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
	assert(screen.text["Configure JMAP Mail Notifier"], "panel prompts user to configure plugin")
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

-- First-run bootstrap without spamming old mail, SSE notifications, and panel/external click handoff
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
	assertEq(env.notifications[1].options.actions[1].label, "Open inbox", "default toast label when open_command empty")
	assertEq(#env.notifications[1].options.actions, 2, "writable account includes mark-read toast action")
	assertEq(env.notifications[1].options.actions[2].id, "mark-read", "second toast action id")
	assertEq(env.notifications[1].options.actions[2].label, "Mark read", "second toast action label")

	-- Default behavior (open_command empty): clicking toast toggles panel directly.
	clickNotification(svc, env.notifications[1])
	assertEq(#env.ranAsync, 0, "no external process spawned when open_command empty")
	assertEq(#env.toggledPanels, 1, "toast opens inbox panel directly")
	assertEq(env.toggledPanels[1], "jungbl33/jmap-mail-notifier:inbox-panel", "targets exact panel id")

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

-- Suspend/resume + cannotCalculateChanges fallback recovers unread snapshot silently without false history toasts
runTest("suspend-resume-and-fallback-full-sync", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s-stale", { "already-notified" }),
	})
	local phase = "startup"
	local sleepEmails = {
		makeEmail({
			id = "sleep-2",
			subject = "Newer missed during suspend",
			from = { { name = "Later" } },
			preview = "two",
			receivedAt = "2026-12-01T05:00:00Z",
		}),
		makeEmail({
			id = "sleep-1",
			subject = "Earlier missed during suspend",
			from = { { name = "Earlier" } },
			preview = "one",
			receivedAt = "2026-12-01T04:00:00Z",
		}),
		makeEmail({
			id = "already-notified",
			subject = "Old unread",
			from = { { name = "Dup" } },
			preview = "dup",
			receivedAt = "2026-12-01T01:00:00Z",
		}),
	}
	env.setJmapHandler(function(firstMethod, payload)
		if firstMethod == "Email/changes" then
			if payload.methodCalls[1][2].sinceState == "s-before" then
				return jmapOk({
					{ "Email/changes", { newState = "s-recovered", hasMoreChanges = false, created = {} }, "c" },
					{ "Email/get", { list = {} }, "g" },
					{ "Email/query", { ids = { "sleep-2", "sleep-1", "already-notified" }, total = 3 }, "u" },
					{ "Email/get", { list = sleepEmails }, "ug" },
				})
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
						list = sleepEmails,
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

	assertEq(env.sharedState.status, "connected", "recovered to connected after resume")
	assertEq(#env.notifications, 0, "cannotCalculateChanges recovery suppresses unproven per-email toasts")
	assertEq(env.sharedState.inbox.count, 3, "recovered unread count reflects all unread mail")
	assertEq(#env.sharedState.inbox.emails, 3, "recovered unread preview list populated")
	assertEq(env.sharedState.inbox.emails[1].id, "sleep-2", "newest unread shown first")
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
	assertEq(#env.notifications[1].options.actions, 1, "summary toast never exposes mark-read")
	clickNotification(svc, env.notifications[1])
	assertEq(#env.toggledPanels, 1, "summary toast opens inbox panel")
	assertEq(env.toggledPanels[1], "jungbl33/jmap-mail-notifier:inbox-panel", "targets exact inbox-panel ID")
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
					"ug",
				},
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

-- onResume clears in-flight mark-read state and onExit invalidates in-flight sync callbacks
runTest("on-resume-clears-marking-and-on-exit-invalidates-inflight", function()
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
		elseif firstMethod == "Email/set" then
			return {
				ok = true,
				status = 200,
				body = '{"methodResponses":[["Email/set",{"updated":{"m-resume":null},"newState":"s702"},"mr"]]}',
			}
		end
		error("unexpected method: " .. tostring(firstMethod))
	end)

	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp()
	env.flushNextHttp(emptyChangesOk("s700"))

	env.host.state.set("mark_read_request", { generation = env.sharedState.inbox.generation, id = "m-resume", requestedAt = 1 })
	assertEq(env.sharedState.marking_ids["m-resume"], true, "mark-read marks row in flight")
	svc.onResume()
	assertEq(env.sharedState.marking_ids["m-resume"], nil, "onResume clears in-flight marking state")
	env.flushNextHttp() -- stale Email/set response dropped cleanly

	assertEq(env.pendingHttpCount(), 1, "resume sync is in flight before onExit")
	svc.onExit()
	env.flushNextHttp()
	assertEq(#env.notifications, 0, "onExit drops late sync notifications")
	local saved = json.decode(env.files["/mock-data/state.json"])
	assertEq(saved.emailState, "s700", "onExit prevents late sync from writing state.json")
	assert(env.getStream() == nil, "onExit prevents late sync from opening SSE stream")
end)

-- Switching auth config clears prior account unread state, write flags, and in-flight marking state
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
		elseif firstMethod == "Email/set" then
			return { ok = true, status = 403, body = "" }
		end
		error("unexpected method: " .. tostring(firstMethod))
	end)

	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp()
	env.flushNextHttp()
	assertEq(env.sharedState.inbox.count, 3, "Account A unread count populated")
	assertEq(#env.sharedState.inbox.emails, 1, "Account A unread list populated")
	assertEq(env.sharedState.can_write, true, "Account A starts writable")

	env.host.state.set("mark_read_request", { generation = env.sharedState.inbox.generation, id = "m-acct-a", requestedAt = 1 })
	env.flushNextHttp()
	assertEq(env.sharedState.can_write, false, "write 403 latches can_write false")
	assert(env.sharedState.write_notice ~= "", "write 403 sets notice")

	env.files["/mock-secrets/jmap-token-b"] = "jmap-acct-b\n"
	env.setConfigValue("token_file", "/mock-secrets/jmap-token-b")
	svc.onConfigChanged()
	assertEq(env.sharedState.inbox.count, nil, "onConfigChanged resets unread count to unknown (nil)")
	assertEq(#env.sharedState.inbox.emails, 0, "onConfigChanged clears previous unread_emails")
	assertEq(env.sharedState.can_write, false, "onConfigChanged resets can_write until new session loads")
	assertEq(env.sharedState.write_notice, "", "onConfigChanged clears previous write_notice")
	local resetScreen = mountPanel(env.host)
	assert(resetScreen.text["Syncing inbox…"], "panel shows Syncing inbox… instead of caught up after account reset")

	env.flushNextHttp() -- new session for Account B
	assertEq(env.sharedState.can_write, true, "new session re-initializes can_write")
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

runTest("complete-created-coverage", function()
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
	assertEq(env.sharedState.status, "connected")
	fail = true
	svc.onIpc("sync")
	assertEq(seen, 1, "the failed pair published no new snapshot")
	assertEq(env.sharedState.status, "retrying", "failed unread pair must not report connected")
	assertEq(env.sharedState.status_detail, "unread snapshot incomplete")
end)

runTest("fallback-scans-every-page-fetches-needed-metadata-then-reconciles", function()
	local first = {}
	for i = 1, 50 do
		table.insert(first, "old-" .. tostring(i))
	end
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("stale", first) })
	local steps = {}
	local fetchedIdsCount = 0
	local previewIds = {}
	local previewList = {}
	for i = 1, 25 do
		local id = first[i]
		table.insert(previewIds, id)
		table.insert(previewList, makeEmail({ id = id, subject = id }))
	end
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
				{ "Email/query", { ids = previewIds, total = 52 }, "u" },
				{ "Email/get", { list = previewList }, "ug" },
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
	assertEq(fetchedIdsCount, 25, "fetches only top 25 preview items on fallback recovery")
	assertEq(#env.notifications, 2, "notifies only proven Email/changes creations since pre-scan anchor")
	assertEq(env.notifications[1].body, "late")
	assertEq(env.notifications[2].body, "page2")
	assertEq(env.sharedState.status, "connected")
	assertEq(env.sharedState.inbox.count, 52)
	assertEq(#env.sharedState.inbox.emails, 25)
	local saved = json.decode(env.files["/mock-data/state.json"])
	assertEq(saved.emailState, "caught-up")
	assert(table.find(saved.notifiedIds, "scan-only") ~= nil, "suppresses scan-only IDs into history")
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
	env.host.state.set("mark_read_request", { generation = env.sharedState.inbox.generation, id = "m", requestedAt = 1 })
	assertEq(env.sharedState.marking_ids.m, true, "mark-read request marked in flight")
	env.advanceMs(60000)
	svc.update()
	assertEq(env.sharedState.marking_ids.m, nil, "timed-out mark-read clears in-flight state")
	assertEq(env.sharedState.write_notice, "Mark as read timed out", "timed-out mark-read publishes notice")
	assertEq(env.sharedState.can_write, true, "timeout does not falsely latch read-only")
	assertEq(env.pendingHttpCount(), 2, "timeout triggers reconciliation sync alongside hung write")
	env.flushNextHttp({
		ok = true,
		status = 200,
		body = '{"methodResponses":[["Email/set",{"notUpdated":{"m":{"type":"forbidden"}}},"mr"]]}',
	})
	assertEq(env.sharedState.can_write, true, "late response from timed-out write is ignored")
	env.flushNextHttp(emptyChangesOk("recovered"))
	assertEq(env.sharedState.write_notice, "", "successful reconciliation sync clears transient timeout notice")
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

runTest("reject-wrong-account-on-email-set", function()
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") })
	env.setJmapHandler(function(method)
		if method == "Email/changes" then
			return emptyChangesOk("s0")
		end
		return jmapOk({
			{ "Email/set", { accountId = "other", updated = {} }, "mr" },
		})
	end)
	createService(env.host).init()
	env.host.state.set("mark_read_request", { generation = env.sharedState.inbox.generation, id = "same", requestedAt = 1 })
	assertEq(env.sharedState.status, "connected", "wrong-account Email/set preserves session")
	assertEq(env.sharedState.can_write, true, "wrong-account Email/set does not latch read-only")
	assertEq(env.sharedState.marking_ids.same, nil, "wrong-account Email/set clears marking state")
	assert(
		string.find(env.sharedState.write_notice, "unexpected JMAP response account", 1, true) ~= nil,
		"surfaces wrong-account rejection"
	)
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

runTest("panel-account-switch-invalidates-captured-actions-and-notifications", function()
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
	local clickOldRow = screen.clicks.same
	local markOldRead = screen.clicks["mark-read-same"]
	assert(clickOldRow ~= nil and markOldRead ~= nil, "row click and mark-read action present")
	assertEq(screen.nodes["open-same"], nil, "per-row external-link button is removed")

	env.getStream().close({ status = 401 })
	assert(not screen.text["private A"], "auth rejection clears previous account rows")
	env.advanceMs(2000)
	svc.update()
	local session = json.decode(DEFAULT_SESSION_JSON)
	session.primaryAccounts[protocol.JMAP_MAIL] = "uB"
	session.accounts.uB = { name = "bob@example.com" }
	env.flushNextHttp({ ok = true, status = 200, body = json.encode(session) })
	env.flushNextHttp(jmapOk({ { "Mailbox/get", { list = { { role = "inbox", id = "mb-inbox" } } }, "mb" } }))
	env.flushNextHttp(scanQueryPage({ ids = { "same" }, total = 1, position = 0, queryState = "q" }, "during"))
	env.flushNextHttp(scanGetResult({ "same" }, "during"))
	assert(screen.clicks.same ~= nil, "new account row rendered")

	clickOldRow()
	markOldRead()
	clickNotification(svc, env.notifications[1])
	svc.onNotificationAction("mark-read", env.notifications[1].options.context)
	assertEq(#env.ranAsync, 0, "stale row click and toast do not launch external command")
	assertEq(env.pendingHttpCount(), 0, "stale mark-read closures and toasts issue no HTTP calls")

	local runAsync = env.host.runAsync
	env.host.runAsync = function()
		return false
	end
	screen.clicks.same()
	assertEq(screen.closes, 0, "refused opener leaves panel open")
	env.host.runAsync = runAsync
	screen.clicks.same()
	assertEq(screen.closes, 1, "successful row opener closes panel")
	assertEq(env.ranAsync[1][3], "same", "row click passes new account email id")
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
			local previewIds = pageIds(0, 25)
			local previewList = {}
			for _, id in ipairs(previewIds) do
				table.insert(previewList, makeEmail({ id = id, subject = id }))
			end
			return jmapOk({
				{ "Email/changes", { newState = "s-reconciled", created = {}, hasMoreChanges = false }, "c" },
				{ "Email/get", { list = {} }, "g" },
				{ "Email/query", { ids = previewIds, total = totalUnread }, "u" },
				{ "Email/get", { list = previewList }, "ug" },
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

-- Email/set JSON null key-loss handling, single-item patch, toast mark-read, and cursor preservation
runTest("mark-read-null-updated-success-and-cursor-preservation", function()
	-- Verify raw JSON decode drops the key from {"m1": null}, and parser still treats it as success.
	local decodedNull = json.decode('{"methodResponses":[["Email/set",{"updated":{"m1":null},"newState":"s11"},"mr"]]}')
	assertEq(decodedNull.methodResponses[1][2].updated.m1, nil, "JSON null decodes to Lua nil, dropping key m1")
	local okRes = protocol.parseEmailMarkReadResponse(decodedNull.methodResponses, "m1")
	assertEq(okRes.ok, true, "updated: {m1: null} succeeds despite Lua key loss")
	assertEq(okRes.readOnly, false)

	local roMethod = protocol.parseEmailMarkReadResponse({
		{ "error", { type = "accountReadOnly", description = "read-only account" }, "mr" },
	}, "m1")
	assertEq(roMethod.ok, false)
	assertEq(roMethod.readOnly, true, "accountReadOnly method error flags readOnly")

	local forbSet = protocol.parseEmailMarkReadResponse({
		{ "Email/set", { notUpdated = { m1 = { type = "forbidden" } } }, "mr" },
	}, "m1")
	assertEq(forbSet.ok, false)
	assertEq(forbSet.readOnly, true, "notUpdated forbidden flags readOnly")

	local nfSet = protocol.parseEmailMarkReadResponse({
		{ "Email/set", { notUpdated = { m1 = { type = "notFound" } } }, "mr" },
	}, "m1")
	assertEq(nfSet.ok, false)
	assertEq(nfSet.readOnly, false, "notFound does not flag readOnly")

	-- End-to-end: panel mark-read + concurrent arrival must NOT be skipped by Email/set.newState.
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s10"),
	}, { config = { open_command = "https://app.fastmail.com/mail/Inbox/" } })

	local m1 = makeEmail({ id = "m1", subject = "First", from = { { name = "One" } } })
	local m2 = makeEmail({ id = "m2", subject = "Concurrent arrival", from = { { name = "Two" } } })
	local phase = "init"
	local seenSetPayloads = {}
	local seenSinceStates = {}

	env.setJmapHandler(function(firstMethod, payload)
		if firstMethod == "Email/changes" then
			table.insert(seenSinceStates, payload.methodCalls[1][2].sinceState)
			if phase == "init" then
				return jmapOk({
					{ "Email/changes", { newState = "s10", hasMoreChanges = false, created = {} }, "c" },
					{ "Email/get", { list = {} }, "g" },
					{ "Email/query", { ids = { "m1" }, total = 1 }, "u" },
					{ "Email/get", { list = { m1 } }, "ug" },
				})
			elseif phase == "after-m1" then
				return jmapOk({
					{ "Email/changes", { newState = "s12", hasMoreChanges = false, created = { "m2" } }, "c" },
					{ "Email/get", { list = { m2 } }, "g" },
					{ "Email/query", { ids = { "m2" }, total = 1 }, "u" },
					{ "Email/get", { list = { m2 } }, "ug" },
				})
			elseif phase == "after-m2" then
				return emptyChangesOk("s14")
			end
		elseif firstMethod == "Email/set" then
			table.insert(seenSetPayloads, payload.methodCalls[1][2])
			if payload.methodCalls[1][2].update.m1 ~= nil then
				phase = "after-m1"
				return {
					ok = true,
					status = 200,
					body = '{"methodResponses":[["Email/set",{"updated":{"m1":null},"newState":"s11"},"mr"]]}',
				}
			elseif payload.methodCalls[1][2].update.m2 ~= nil then
				phase = "after-m2"
				return {
					ok = true,
					status = 200,
					body = '{"methodResponses":[["Email/set",{"updated":{"m2":null},"newState":"s13"},"mr"]]}',
				}
			end
		end
		error("unexpected method: " .. tostring(firstMethod))
	end)

	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.can_write, true)
	assertEq(env.sharedState.inbox.count, 1)

	local screen = mountPanel(env.host)
	assert(screen.clicks["mark-read-m1"] ~= nil, "panel exposes mark-read button for writable account")
	screen.clicks["mark-read-m1"]()

	assertEq(#seenSetPayloads, 1, "issued one Email/set for m1")
	assertEq(json.encode(seenSetPayloads[1].update), '{"m1":{"keywords/$seen":true}}', "patches only keywords/$seen")
	assertEq(seenSinceStates[2], "s10", "Email/set.newState (s11) did NOT overwrite emailState cursor (s10)")
	assertEq(#env.notifications, 1, "concurrent arrival m2 was notified instead of skipped")
	assertEq(env.notifications[1].summary, "Two")
	assertEq(env.notifications[1].options.actions[1].label, "Open mail", "configured opener toast label")
	assertEq(env.notifications[1].options.actions[2].id, "mark-read", "toast exposes mark-read button")
	assertEq(env.sharedState.inbox.count, 1)
	assertEq(env.sharedState.inbox.emails[1].id, "m2", "m1 removed and m2 shown after sync")
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "s12")

	-- Toast mark-read action marks m2 read without opening external client or panel.
	svc.onNotificationAction("mark-read", env.notifications[1].options.context)
	assertEq(#seenSetPayloads, 2, "toast mark-read issued Email/set for m2")
	assertEq(json.encode(seenSetPayloads[2].update), '{"m2":{"keywords/$seen":true}}')
	assertEq(seenSinceStates[3], "s12", "toast mark-read also preserved cursor s12")
	assertEq(#env.ranAsync, 0, "toast mark-read does not spawn open_command")
	assertEq(#env.toggledPanels, 0, "toast mark-read does not toggle panel")
	assertEq(env.sharedState.inbox.count, 0, "inbox count drops to 0 after marking m2 read")
	assertEq(next(env.sharedState.marking_ids), nil, "marking_ids empty after completion")
end)

-- Write permission refusals (HTTP 403, accountReadOnly, forbidden) preserve session/SSE/inbox and latch canWrite=false
runTest("mark-read-write-refusal-preserves-session-and-latches-readonly", function()
	local refusalCases = {
		{
			name = "http-403",
			response = { ok = true, status = 403, body = "" },
		},
		{
			name = "jmap-accountReadOnly",
			response = jmapOk({
				{ "error", { type = "accountReadOnly", description = "Account is read-only" }, "mr" },
			}),
		},
		{
			name = "jmap-notUpdated-forbidden",
			response = jmapOk({
				{ "Email/set", { notUpdated = { m1 = { type = "forbidden" } } }, "mr" },
			}),
		},
	}

	for _, tc in ipairs(refusalCases) do
		local env = makeMockHost({
			["/mock-data/state.json"] = makePersistedState("s20"),
		})
		local m1 = makeEmail({ id = "m1", subject = "Keep visible", from = { { name = "Sender" } } })
		local m2 = makeEmail({ id = "m2", subject = "Later arrival", from = { { name = "Later" } } })
		local setCalls = 0
		local syncStep = 0
		env.setJmapHandler(function(firstMethod)
			if firstMethod == "Email/changes" then
				syncStep += 1
				if syncStep == 1 then
					return jmapOk({
						{ "Email/changes", { newState = "s20", hasMoreChanges = false, created = {} }, "c" },
						{ "Email/get", { list = {} }, "g" },
						{ "Email/query", { ids = { "m1" }, total = 1 }, "u" },
						{ "Email/get", { list = { m1 } }, "ug" },
					})
				end
				return jmapOk({
					{ "Email/changes", { newState = "s21", hasMoreChanges = false, created = { "m2" } }, "c" },
					{ "Email/get", { list = { m2 } }, "g" },
					{ "Email/query", { ids = { "m2", "m1" }, total = 2 }, "u" },
					{ "Email/get", { list = { m2, m1 } }, "ug" },
				})
			elseif firstMethod == "Email/set" then
				setCalls += 1
				return tc.response
			end
			error("unexpected method in " .. tc.name .. ": " .. tostring(firstMethod))
		end)

		local svc = createService(env.host)
		svc.init()
		local streamBefore = env.getStream()
		assert(streamBefore ~= nil, tc.name .. ": SSE active before mark-read")
		local screen = mountPanel(env.host)
		assert(screen.clicks["mark-read-m1"] ~= nil, tc.name .. ": mark-read visible initially")

		screen.clicks["mark-read-m1"]()
		assertEq(setCalls, 1, tc.name .. ": one Email/set sent")
		assertEq(env.sharedState.status, "connected", tc.name .. ": status stays connected")
		assertEq(env.getStream(), streamBefore, tc.name .. ": SSE stream stays alive")
		assertEq(env.sharedState.inbox.count, 1, tc.name .. ": unread count preserved")
		assertEq(#env.sharedState.inbox.emails, 1, tc.name .. ": unread list preserved")
		assertEq(env.sharedState.can_write, false, tc.name .. ": can_write latched false")
		assert(env.sharedState.write_notice ~= "", tc.name .. ": non-destructive notice set")
		assertEq(screen.clicks["mark-read-m1"], nil, tc.name .. ": mark-read button hidden in panel")
		assert(screen.text["Keep visible"], tc.name .. ": unread row stays visible in panel")
		assert(screen.text[env.sharedState.write_notice], tc.name .. ": notice shown in panel")
		assertEq(next(env.sharedState.marking_ids), nil, tc.name .. ": marking_ids cleared")

		-- Extra request after latching issues zero HTTP calls.
		env.host.state.set("mark_read_request", { generation = env.sharedState.inbox.generation, id = "m1", requestedAt = 999 })
		assertEq(setCalls, 1, tc.name .. ": latched read-only blocks further Email/set calls")

		-- Subsequent notifications continue normally without mark-read action, and read-only notice persists.
		svc.onIpc("sync")
		assertEq(#env.notifications, 1, tc.name .. ": notifications keep working after write refusal")
		assertEq(#env.notifications[1].options.actions, 1, tc.name .. ": latched read-only hides toast mark-read")
		assert(env.sharedState.write_notice ~= "", tc.name .. ": read-only notice persists across sync")
	end

	-- Toast-triggered write 403 emits one informational notice toast while preserving session.
	local toastEnv = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s30") })
	toastEnv.setJmapHandler(function(method)
		if method == "Email/changes" then
			return jmapOk({
				{ "Email/changes", { newState = "s31", hasMoreChanges = false, created = { "m-toast" } }, "c" },
				{ "Email/get", { list = { makeEmail({ id = "m-toast", subject = "Toast mail" }) } }, "g" },
				{ "Email/query", { ids = { "m-toast" }, total = 1 }, "u" },
				{ "Email/get", { list = { makeEmail({ id = "m-toast", subject = "Toast mail" }) } }, "ug" },
			})
		elseif method == "Email/set" then
			return { ok = true, status = 403, body = "" }
		end
		error("unexpected method: " .. tostring(method))
	end)
	local toastSvc = createService(toastEnv.host)
	toastSvc.init()
	assertEq(#toastEnv.notifications, 1)
	toastSvc.onNotificationAction("mark-read", toastEnv.notifications[1].options.context)
	assertEq(toastEnv.sharedState.status, "connected", "toast write 403 preserves session")
	assertEq(toastEnv.sharedState.can_write, false, "toast write 403 latches can_write false")
	assertEq(#toastEnv.notifications, 2, "toast write 403 emits non-destructive info notification")

	-- Transient HTTP 500 on Email/set does NOT latch read-only; HTTP 401 STILL invalidates auth.
	local errEnv = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s40") })
	local setStatus = 500
	errEnv.setJmapHandler(function(method)
		if method == "Email/changes" then
			return emptyChangesOk("s40")
		elseif method == "Email/set" then
			return { ok = true, status = setStatus, body = "" }
		end
		error("unexpected method: " .. tostring(method))
	end)
	local errSvc = createService(errEnv.host)
	errSvc.init()
	errEnv.host.state.set("mark_read_request", { generation = errEnv.sharedState.inbox.generation, id = "m500", requestedAt = 1 })
	assertEq(errEnv.sharedState.status, "connected", "HTTP 500 on Email/set keeps session")
	assertEq(errEnv.sharedState.can_write, true, "HTTP 500 on Email/set does NOT latch read-only")
	assert(errEnv.sharedState.write_notice ~= "", "HTTP 500 surfaces transient error notice")

	setStatus = 401
	errEnv.host.state.set("mark_read_request", { generation = errEnv.sharedState.inbox.generation, id = "m401", requestedAt = 2 })
	assertEq(errEnv.sharedState.status, "retrying", "HTTP 401 on Email/set invalidates auth and schedules recovery")
	assertEq(errEnv.getStream(), nil, "HTTP 401 on Email/set tears down SSE stream")
	assertEq(next(errEnv.sharedState.marking_ids), nil, "HTTP 401 clears marking_ids")
end)

-- Session accounts[id].isReadOnly = true sets can_write = false and hides Mark as read everywhere
runTest("session-is-read-only-hides-mark-read-and-resets-on-switch", function()
	local roSession = json.decode(DEFAULT_SESSION_JSON)
	roSession.accounts.u1234.isReadOnly = true
	local parsedRo = protocol.parseSession(roSession, 300)
	assertEq(parsedRo.isReadOnly, true, "parseSession reads accounts[id].isReadOnly = true")
	local parsedRw = protocol.parseSession(json.decode(DEFAULT_SESSION_JSON), 300)
	assertEq(parsedRw.isReadOnly, false, "parseSession defaults missing isReadOnly to false")

	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s50") })
	local isRo = true
	local setCalls = 0
	env.setHttpHandler(function(req)
		if req.method == "GET" then
			local sess = json.decode(DEFAULT_SESSION_JSON)
			sess.accounts.u1234.isReadOnly = isRo
			return { ok = true, status = 200, body = json.encode(sess) }
		end
		local payload = json.decode(req.body)
		local firstMethod = payload.methodCalls[1][1]
		if firstMethod == "Email/changes" then
			local m = makeEmail({ id = "m-ro", subject = "Read-only mail" })
			return jmapOk({
				{ "Email/changes", { newState = "s51", hasMoreChanges = false, created = { "m-ro" } }, "c" },
				{ "Email/get", { list = { m } }, "g" },
				{ "Email/query", { ids = { "m-ro" }, total = 1 }, "u" },
				{ "Email/get", { list = { m } }, "ug" },
			})
		elseif firstMethod == "Email/set" then
			setCalls += 1
			return { ok = true, status = 200, body = '{"methodResponses":[["Email/set",{"updated":{"m-ro":null}},"mr"]]}' }
		end
		error("unexpected method: " .. tostring(firstMethod))
	end)

	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.can_write, false, "read-only session publishes can_write = false")
	assertEq(#env.notifications, 1)
	assertEq(#env.notifications[1].options.actions, 1, "read-only session omits mark-read toast action")

	local screen = mountPanel(env.host)
	assert(screen.text["Read-only mail"], "unread mail shown in read-only session")
	assertEq(screen.clicks["mark-read-m-ro"], nil, "panel hides mark-read button when isReadOnly = true")

	svc.onNotificationAction("mark-read", env.notifications[1].options.context)
	assertEq(setCalls, 0, "read-only session ignores mark-read toast action")

	-- Switching to writable token re-initializes can_write = true.
	isRo = false
	env.files["/mock-secrets/rw-token"] = "rw-secret\n"
	env.setConfigValue("token_file", "/mock-secrets/rw-token")
	svc.onConfigChanged()
	assertEq(env.sharedState.can_write, true, "writable session publishes can_write = true")
	assert(screen.clicks["mark-read-m-ro"] ~= nil, "panel shows mark-read button after switching to writable token")
end)

-- Panel list root flexGrow=1 scroll fix, inline expansion vs external https:// handoff, {id} header safety, and row disabling
runTest("panel-scroll-flexgrow-inline-expand-and-external-handoff", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s60"),
	}, { deferHttp = true })

	local longPreview = string.rep("A", 256)
	local m1 = makeEmail({
		id = "m1",
		subject = "First subject",
		from = { { name = "Alice" } },
		preview = longPreview,
		receivedAt = "2026-12-01T12:00:00Z",
	})
	local m2 = makeEmail({
		id = "m2",
		subject = "Second subject",
		from = { { name = "Bob" } },
		preview = "Short preview",
		receivedAt = "2026-12-01T12:05:00Z",
	})

	local setStatus = 500
	env.setJmapHandler(function(method)
		if method == "Email/changes" then
			return jmapOk({
				{ "Email/changes", { newState = "s61", hasMoreChanges = false, created = { "m1" } }, "c" },
				{ "Email/get", { list = { m1 } }, "g" },
				{ "Email/query", { ids = { "m1", "m2" }, total = 2 }, "u" },
				{ "Email/get", { list = { m1, m2 } }, "ug" },
			})
		elseif method == "Email/set" then
			return { ok = true, status = setStatus, body = "" }
		end
		error("unexpected method: " .. tostring(method))
	end)

	local svc = createService(env.host)
	svc.init()
	local screen = mountPanel(env.host)
	assertEq(screen.root.props.flexGrow, 0, "empty syncing view root uses flexGrow = 0")

	env.flushNextHttp() -- session
	env.flushNextHttp() -- initial sync

	assertEq(screen.root.props.flexGrow, 1, "list view root column sets flexGrow = 1 so ui.scroll can scroll")
	assertEq(screen.namedClicks["onOpenExternalClicked"], nil, "header external button hidden when open_command empty")

	-- Empty open_command: row click toggles inline expansion (maxLines 2 -> 0, full timestamp, full 256-char preview).
	assertEq(screen.labels["First subject"].maxLines, 2, "collapsed subject clamps to 2 lines")
	assertEq(screen.labels[longPreview].maxLines, 2, "collapsed preview clamps to 2 lines")
	assert(screen.text["12:00"], "collapsed row shows short timestamp")
	assertEq(screen.text["2026-12-01 12:00"], nil, "collapsed row hides full timestamp")

	screen.clicks.m1()
	assertEq(screen.closes, 0, "inline expand keeps panel open")
	assertEq(#env.ranAsync, 0, "inline expand spawns no external process")
	assertEq(screen.labels["First subject"].maxLines, 0, "expanded subject explicitly clears maxLines to 0")
	assertEq(screen.labels[longPreview].maxLines, 0, "expanded 256-char preview explicitly clears maxLines to 0")
	assert(screen.text["2026-12-01 12:00"], "expanded row shows full timestamp")

	screen.clicks.m1()
	assertEq(screen.labels["First subject"].maxLines, 2, "second click collapses subject back to maxLines = 2")
	assertEq(screen.labels[longPreview].maxLines, 2, "second click collapses preview back to maxLines = 2")

	-- Clicking mark-read disables only that row's button and dims only that row while in flight.
	assertEq(screen.nodes["mark-read-m1"].props.enabled, true, "m1 mark-read starts enabled")
	assertEq(screen.nodes["mark-read-m2"].props.enabled, true, "m2 mark-read starts enabled")
	screen.clicks["mark-read-m1"]()
	assertEq(screen.nodes["mark-read-m1"].props.enabled, false, "in-flight m1 mark-read button disabled")
	assertEq(screen.nodes.m1.props.opacity, 0.6, "in-flight m1 row dimmed")
	assertEq(screen.nodes["mark-read-m2"].props.enabled, true, "other row m2 stays enabled")
	assertEq(screen.nodes.m2.props.opacity, 1, "other row m2 stays full opacity")
	screen.clicks.m1()
	assertEq(screen.labels["First subject"].maxLines, 2, "clicking an in-flight marking row is ignored")

	-- After transient failure, m1 re-enables explicitly (enabled = true, opacity = 1).
	env.flushNextHttp()
	assertEq(screen.nodes["mark-read-m1"].props.enabled, true, "m1 button explicitly re-enables after failure")
	assertEq(screen.nodes.m1.props.opacity, 1, "m1 row explicitly restores opacity = 1")

	-- Single https:// URL open_command: header, row click, and toast click all auto-wrap in xdg-open.
	env.setConfigValue("open_command", "https://app.fastmail.com/mail/Inbox/")
	screen.view.onOpen()
	assertEq(screen.namedClicks["onOpenExternalClicked"], true, "header external button shown for plain https:// URL")
	screen.view.onOpenExternalClicked()
	assertEq(screen.closes, 1, "header external click closes panel")
	assertEq(json.encode(env.ranAsync[1]), '["xdg-open","https://app.fastmail.com/mail/Inbox/"]')

	screen.view.onOpen()
	screen.clicks.m1()
	assertEq(screen.closes, 2, "row click with open_command closes panel")
	assertEq(json.encode(env.ranAsync[2]), '["xdg-open","https://app.fastmail.com/mail/Inbox/"]')
	assertEq(screen.labels["First subject"].maxLines, 2, "row click with open_command does not expand inline")

	clickNotification(svc, env.notifications[1])
	assertEq(json.encode(env.ranAsync[3]), '["xdg-open","https://app.fastmail.com/mail/Inbox/"]')

	-- open_command with {id}: header button hidden (no broken ?id= URL), row click substitutes id.
	env.setConfigValue("open_command", "https://mail.example.com/view?id={id}")
	screen.view.onOpen()
	assertEq(screen.namedClicks["onOpenExternalClicked"], nil, "header button hidden when open_command requires {id}")
	screen.clicks.m1()
	assertEq(screen.closes, 3, "row click with {id} template closes panel")
	assertEq(json.encode(env.ranAsync[4]), '["xdg-open","https://mail.example.com/view?id=m1"]')
end)

-- Incremental Email/changes and bundled unread preview respect server maxObjectsInGet
runTest("changes-pages-respect-max-objects-in-get", function()
	local smallSession = json.decode(DEFAULT_SESSION_JSON)
	smallSession.capabilities = { ["urn:ietf:params:jmap:core"] = { maxObjectsInGet = 10 } }
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") })

	local page = 0
	env.setHttpHandler(function(req)
		if req.method == "GET" then
			return { ok = true, status = 200, body = json.encode(smallSession) }
		end
		local payload = json.decode(req.body)
		local cArgs = payload.methodCalls[1][2]
		local uArgs = payload.methodCalls[3][2]
		assert(cArgs.maxChanges <= 10, "Email/changes maxChanges must respect maxObjectsInGet")
		assert(uArgs.limit <= 10, "bundled unread preview limit must respect maxObjectsInGet")
		page += 1
		local createdIds, createdList = {}, {}
		for i = (page - 1) * 10 + 1, page * 10 do
			local id = "e-" .. tostring(i)
			table.insert(createdIds, id)
			table.insert(createdList, makeEmail({ id = id, subject = "Msg " .. tostring(i) }))
		end
		return jmapOk({
			{
				"Email/changes",
				{ oldState = cArgs.sinceState, newState = "s" .. tostring(page * 10), hasMoreChanges = page < 3, created = createdIds },
				"c",
			},
			{ "Email/get", { list = createdList }, "g" },
			{ "Email/query", { ids = createdIds, total = page * 10 }, "u" },
			{ "Email/get", { list = createdList }, "ug" },
		})
	end)

	createService(env.host).init()
	assertEq(env.sharedState.status, "connected")
	assertEq(page, 3, "paginates 30 emails in 3 pages of 10")
	assertEq(#env.notifications, 25, "respects default max_notifications_per_sync = 25")
	assertEq(env.notifications[25].body, "6 more unread emails in Inbox")
	assertEq(#env.sharedState.inbox.emails, 10, "preview list capped at maxObjectsInGet = 10")
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "s30")
end)

-- Credential boundary validation, pass(1)-style first-line token_file, and reload after non-401 failure
runTest("credential-validation-and-multiline-token-file", function()
	-- pass(1)-style multi-line token_file sends only line 1 in Bearer and Basic modes.
	local passEnv = makeMockHost({
		[DEFAULT_TOKEN_PATH] = "\n  pass-first-line  \nX-Injected: evil\nuser: alice\n",
	})
	local seenBearerHeader = nil
	passEnv.setHttpHandler(function(req)
		if req.method == "GET" then
			seenBearerHeader = findAuthHeader(req.headers)
			return { ok = true, status = 200, body = DEFAULT_SESSION_JSON }
		end
		local payload = json.decode(req.body)
		if payload.methodCalls[1][1] == "Mailbox/get" then
			return jmapOk({ { "Mailbox/get", { list = { { id = "mb-inbox", role = "inbox" } } }, "mb" } })
		end
		return scanQueryPage({ ids = {}, total = 0, position = 0, queryState = "q0" }, "s0")
	end)
	createService(passEnv.host).init()
	assertEq(passEnv.sharedState.status, "connected")
	assertEq(seenBearerHeader, "Authorization: Bearer pass-first-line", "only first non-blank line enters Bearer header")

	local basicPassEnv = makeMockHost({
		[DEFAULT_TOKEN_PATH] = "my pass phrase\nurl: https://mail.example.com\n",
	}, {
		config = { auth_mode = "basic", username = "bob@example.com" },
	})
	local seenBasicPw = nil
	basicPassEnv.setHttpHandler(function(req)
		if req.method == "GET" then
			seenBasicPw = req.basic_password
			return { ok = true, status = 200, body = DEFAULT_SESSION_JSON }
		end
		local payload = json.decode(req.body)
		if payload.methodCalls[1][1] == "Mailbox/get" then
			return jmapOk({ { "Mailbox/get", { list = { { id = "mb-inbox", role = "inbox" } } }, "mb" } })
		end
		return scanQueryPage({ ids = {}, total = 0, position = 0, queryState = "q0" }, "s0")
	end)
	createService(basicPassEnv.host).init()
	assertEq(basicPassEnv.sharedState.status, "connected")
	assertEq(seenBasicPw, "my pass phrase", "Basic mode allows spaces in first line and ignores later lines")

	-- Invalid auth_mode, Basic username with ':', or bearer token with spaces/CRLF enters invalid_config with 0 HTTP.
	for _, badCfg in ipairs({
		{ auth_mode = "digest", api_token = "tok", token_file = "" },
		{ auth_mode = "basic", username = "bob:bad", api_token = "pw", token_file = "" },
		{ auth_mode = "basic", username = "bob\nbad", api_token = "pw", token_file = "" },
		{ auth_mode = "bearer", api_token = "tok en", token_file = "" },
		{ auth_mode = "bearer", api_token = "tok\r\nX-Evil: 1", token_file = "" },
		{ auth_mode = "basic", username = "bob", api_token = "pw\0null", token_file = "" },
	}) do
		local badEnv = makeMockHost({}, { tokenFileContent = false, config = badCfg })
		createService(badEnv.host).init()
		assertEq(badEnv.sharedState.status, "invalid_config")
		assertEq(badEnv.httpCalls(), 0)
	end

	-- Bearer token_file with space on line 1 is rejected before sending HTTP.
	local badFileEnv = makeMockHost({ [DEFAULT_TOKEN_PATH] = "bad bearer token\n" })
	createService(badFileEnv.host).init()
	assertEq(badFileEnv.sharedState.status, "retrying")
	assertEq(badFileEnv.httpCalls(), 0, "invalid token_file secret never sent over HTTP")

	-- Non-401 session failure (503) re-reads updated token_file on next retry.
	local retryEnv = makeMockHost({ [DEFAULT_TOKEN_PATH] = "first-tok\n" })
	local seenAuth = {}
	local failSession = true
	retryEnv.setHttpHandler(function(req)
		table.insert(seenAuth, findAuthHeader(req.headers))
		if req.method == "GET" then
			if failSession then
				return { ok = true, status = 503, body = "" }
			end
			return { ok = true, status = 200, body = DEFAULT_SESSION_JSON }
		end
		local payload = json.decode(req.body)
		if payload.methodCalls[1][1] == "Mailbox/get" then
			return jmapOk({ { "Mailbox/get", { list = { { id = "mb-inbox", role = "inbox" } } }, "mb" } })
		end
		return scanQueryPage({ ids = {}, total = 0, position = 0, queryState = "q0" }, "s0")
	end)
	local retrySvc = createService(retryEnv.host)
	retrySvc.init()
	assertEq(seenAuth[1], "Authorization: Bearer first-tok")
	retryEnv.setTokenFileContent("second-tok\n")
	failSession = false
	retryEnv.advanceMs(2000)
	retrySvc.update()
	assertEq(seenAuth[2], "Authorization: Bearer second-tok", "reloads token_file after non-401 session failure")
	assertEq(retryEnv.sharedState.status, "connected")
end)

-- Different JMAP servers sharing the same accountId cannot reuse each other's state.json cursor
runTest("cross-server-state-isolation-and-v1-migration", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s-v1", { "old-1" }),
	}, {
		config = { session_url = "https://Mail.Example.COM/jmap/session?secret=1" },
	})
	env.setJmapHandler(function(method)
		if method == "Email/changes" then
			return emptyChangesOk("s-v1")
		end
		error("unexpected method on v1 migration: " .. tostring(method))
	end)
	local svc = createService(env.host)
	svc.init()
	local migrated = json.decode(env.files["/mock-data/state.json"])
	assertEq(migrated.server, "mail.example.com", "migrates v1 state with normalized host[:port] only (no path/query)")
	assertEq(migrated.emailState, "s-v1", "preserves existing cursor during v1 migration")

	-- Switching to a different server with the SAME accountId u1234 resets inboxId/cursor via fresh bootstrap.
	local methodsSeen = {}
	env.setJmapHandler(function(method)
		table.insert(methodsSeen, method)
		if method == "Mailbox/get" then
			return jmapOk({ { "Mailbox/get", { list = { { id = "mb-other", role = "inbox" } } }, "mb" } })
		end
		return scanQueryPage({ ids = {}, total = 0, position = 0, queryState = "q-other" }, "s-other")
	end)
	env.setConfigValue("session_url", "https://other.example.net:8443/jmap/session")
	svc.onConfigChanged()
	assertEq(methodsSeen[1], "Mailbox/get", "cross-server same accountId discards old inboxId/cursor")
	local afterSwitch = json.decode(env.files["/mock-data/state.json"])
	assertEq(afterSwitch.server, "other.example.net:8443", "persists new server host:port")
	assertEq(afterSwitch.inboxId, "mb-other")
	assertEq(afterSwitch.emailState, "s-other")
end)

-- Sync timeout does not cancel independent Mark as read, and a timed-out write's late 401 cannot kill session
runTest("sync-timeout-and-stale-write-401-isolation", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s10"),
	}, { deferHttp = true })
	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp() -- session
	env.flushNextHttp(emptyChangesOk("s10"))
	assertEq(env.sharedState.status, "connected")

	-- Start a manual sync, then 10s later start an independent mark-read.
	svc.onIpc("sync")
	env.advanceMs(10000)
	env.host.state.set("mark_read_request", { generation = env.sharedState.inbox.generation, id = "m-keep", requestedAt = 1 })
	assertEq(env.pendingHttpCount(), 2, "sync and mark-read both in flight")

	-- Sync hits 60s timeout at +50s while mark-read still has 10s left.
	env.advanceMs(50000)
	svc.update()
	assertEq(env.sharedState.status, "retrying", "sync timed out")
	assertEq(env.sharedState.marking_ids["m-keep"], true, "sync timeout does NOT clear in-flight mark-read")

	-- Drop hung sync callback, then let mark-read succeed!
	env.flushNextHttp({ ok = false, status = 0, body = "" }) -- stale sync
	env.flushNextHttp({
		ok = true,
		status = 200,
		body = '{"methodResponses":[["Email/set",{"updated":{"m-keep":null}},"mr"]]}',
	})
	assertEq(env.sharedState.marking_ids["m-keep"], nil, "mark-read completed normally despite earlier sync timeout")
	env.flushNextHttp(emptyChangesOk("s11")) -- reconciliation sync triggered by mark-read success
	assertEq(env.sharedState.status, "connected")

	-- Now test a timed-out mark-read whose late response is HTTP 401: must NOT kill live session!
	local streamBefore = env.getStream()
	env.host.state.set("mark_read_request", { generation = env.sharedState.inbox.generation, id = "m-stale401", requestedAt = 2 })
	env.advanceMs(60000)
	svc.update()
	assertEq(env.sharedState.marking_ids["m-stale401"], nil, "mark-read timed out")
	env.flushNextHttp({ ok = true, status = 401, body = "" }) -- late 401 from timed-out write
	assertEq(env.sharedState.status, "connected", "late 401 from timed-out write must NOT kill live session")
	assertEq(env.getStream(), streamBefore, "SSE stream stays alive after stale write 401")
	env.flushNextHttp(emptyChangesOk("s11")) -- reconciliation sync queued by timeout
end)

-- Concurrent mark-read writes preserve read-only notice without duplicate toasts, handle uncertain writes, and validate Email/set
runTest("concurrent-mark-read-readonly-latch-and-uncertain-failures", function()
	-- Protocol validation on Email/set: updated=null, wrong id, non-empty notUpdated, and long/multiline reason.
	assertEq(
		protocol.parseEmailMarkReadResponse({ { "Email/set", { updated = nil }, "mr" } }, "m1").ok,
		false,
		"updated: null fails instead of false positive"
	)
	assertEq(
		protocol.parseEmailMarkReadResponse({ { "Email/set", { updated = { other = {} } }, "mr" } }, "m1").ok,
		false,
		"unexpected email ID in updated fails"
	)
	local sanitized = protocol.parseEmailMarkReadResponse({
		{ "error", { type = "serverPartialFail", description = "line1\n  line2 " .. string.rep("x", 200) }, "mr" },
	}, "m1")
	assertEq(sanitized.ok, false)
	assertEq(sanitized.uncertain, true, "serverPartialFail flags uncertain outcome")
	assert(string.find(sanitized.reason, "\n", 1, true) == nil, "server error newlines collapsed")
	assert(#sanitized.reason <= 160, "server error truncated to 160 chars")

	-- Two concurrent toast mark-reads: both get 403 -> only ONE info toast; sibling 500/success cannot clear notice.
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s20") }, { deferHttp = true })
	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp() -- session
	env.flushNextHttp(jmapOk({
		{ "Email/changes", { newState = "s21", hasMoreChanges = false, created = { "a", "b", "c" } }, "c" },
		{
			"Email/get",
			{ list = { makeEmail({ id = "a" }), makeEmail({ id = "b" }), makeEmail({ id = "c" }) } },
			"g",
		},
		{ "Email/query", { ids = { "a", "b", "c" }, total = 3 }, "u" },
		{
			"Email/get",
			{ list = { makeEmail({ id = "a" }), makeEmail({ id = "b" }), makeEmail({ id = "c" }) } },
			"ug",
		},
	}))
	assertEq(#env.notifications, 3)

	svc.onNotificationAction("mark-read", env.notifications[1].options.context)
	svc.onNotificationAction("mark-read", env.notifications[2].options.context)
	svc.onNotificationAction("mark-read", env.notifications[3].options.context)
	assertEq(env.pendingHttpCount(), 3)

	env.flushNextHttp({ ok = true, status = 403, body = "" }) -- a -> latches read-only, 1 toast
	assertEq(env.sharedState.can_write, false)
	local notice = env.sharedState.write_notice
	assertEq(#env.notifications, 4, "first toast 403 emits one info notification")

	env.flushNextHttp({ ok = true, status = 403, body = "" }) -- b -> duplicate 403 must NOT emit second toast
	assertEq(#env.notifications, 4, "second concurrent 403 suppresses duplicate info toast")

	env.flushNextHttp({ ok = true, status = 500, body = "" }) -- c -> transient 500 must NOT overwrite read-only notice
	assertEq(env.sharedState.write_notice, notice, "sibling 500 preserves read-only notice")

	-- Uncertain failures (network disconnect status 0, serverPartialFail) trigger reconciliation sync; queue busy does not.
	local uncEnv = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s30") })
	local mode = "neterr"
	local syncCount = 0
	uncEnv.setJmapHandler(function(method)
		if method == "Email/changes" then
			syncCount += 1
			return emptyChangesOk("s30")
		elseif method == "Email/set" then
			if mode == "neterr" then
				return { ok = false, status = 0, body = "" }
			end
			return jmapOk({ { "error", { type = "serverPartialFail" }, "mr" } })
		end
		error("unexpected method: " .. tostring(method))
	end)
	local uncSvc = createService(uncEnv.host)
	uncSvc.init()
	local syncsBefore = syncCount
	uncEnv.host.state.set("mark_read_request", { generation = uncEnv.sharedState.inbox.generation, id = "u1", requestedAt = 1 })
	assertEq(syncCount, syncsBefore + 1, "in-transit network error reconciles via sync")

	mode = "partial"
	uncEnv.host.state.set("mark_read_request", { generation = uncEnv.sharedState.inbox.generation, id = "u2", requestedAt = 2 })
	assertEq(syncCount, syncsBefore + 2, "serverPartialFail reconciles via sync")
end)

-- Overlapping catch-up reconciles updated/destroyed emails, excludes $draft, and validates metadata/oldState
runTest("overlapping-catchup-reconciles-updated-destroyed-and-excludes-drafts", function()
	-- Drafts are excluded by unread filter & notification filter.
	local draft = makeEmail({ id = "m-draft", subject = "Draft", keywords = { ["$draft"] = true } })
	local real = makeEmail({ id = "m-real", subject = "Real" })
	assertEq(#protocol.filterNotifiableEmails({ draft, real }, "mb-inbox", {}), 1, "$draft excluded from notifications")
	assertEq(#protocol.buildUnreadEmailList({ "m-draft", "m-real" }, { draft, real }, "mb-inbox"), 1, "$draft excluded from panel")

	-- Multi-page Email/changes: m-read created on page 1, updated ($seen) on page 2; m-del destroyed on page 2; m-ok kept.
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") })
	local page = 0
	local fetchedRefreshIds = nil
	env.setJmapHandler(function(method, payload)
		if method == "Email/changes" then
			page += 1
			if page == 1 then
				return jmapOk({
					{
						"Email/changes",
						{ oldState = "s0", newState = "s1", hasMoreChanges = true, created = { "m-read", "m-del", "m-ok" } },
						"c",
					},
					{
						"Email/get",
						{ list = { makeEmail({ id = "m-read" }), makeEmail({ id = "m-del" }), makeEmail({ id = "m-ok" }) } },
						"g",
					},
				})
			end
			return jmapOk({
				{
					"Email/changes",
					{
						oldState = "s1",
						newState = "s2",
						hasMoreChanges = false,
						created = {},
						updated = { "m-read" },
						destroyed = { "m-del" },
					},
					"c",
				},
				{ "Email/get", { list = {} }, "g" },
				{ "Email/query", { ids = { "m-ok" }, total = 1 }, "u" },
				{ "Email/get", { list = { makeEmail({ id = "m-ok" }) } }, "ug" },
			})
		elseif method == "Email/get" then
			fetchedRefreshIds = payload.methodCalls[1][2].ids
			return jmapOk({
				{
					"Email/get",
					{ state = "s2", list = { makeEmail({ id = "m-read", keywords = { ["$seen"] = true } }) } },
					"g",
				},
			})
		end
		error("unexpected method: " .. tostring(method))
	end)
	createService(env.host).init()
	assertEq(json.encode(fetchedRefreshIds), '["m-read"]', "re-fetches only updated candidate m-read (not destroyed m-del)")
	assertEq(#env.notifications, 1, "only still-unread m-ok is notified")
	assertEq(env.notifications[1].options.context, "1:email:m-ok")

	-- Mismatched oldState or incomplete Email/get metadata (missing mailboxIds/keywords) rejects response.
	local badOld, badOldErr = protocol.parseEmailChangesResponse({
		{ "Email/changes", { oldState = "wrong", newState = "s1", hasMoreChanges = false, created = {} }, "c" },
		{ "Email/get", { list = {} }, "g" },
	}, "expected")
	assertEq(badOld, nil, "mismatched oldState rejected")
	assert(badOldErr ~= nil)

	local badMeta, badMetaErr = protocol.parseEmailChangesResponse({
		{ "Email/changes", { newState = "s1", hasMoreChanges = false, created = { "x" } }, "c" },
		{ "Email/get", { list = { { id = "x" } } }, "g" },
	}, "s0")
	assertEq(badMeta, nil, "Email/get item missing mailboxIds/keywords rejected")
	assert(badMetaErr ~= nil)
end)

-- SSE UTF-8 BOM stripping, unterminated event: handling, and single catch-up sync on stream recovery
runTest("sse-reconnect-catchup-bom-and-activity-boundaries", function()
	local parseSse = protocol.createSseFrameParser()
	local f0, act0 = parseSse("\239\187\191event: state")
	assertEq(f0, nil)
	assertEq(act0, false, "unterminated event: line does not count as live activity")
	local f1, act1 = parseSse('data: {"changed":{"u1":{"Email":"s2"}}}')
	assertEq(f1, nil)
	assertEq(act1, false)
	local f2, act2 = parseSse("")
	assertEq(act2, true, "completed BOM-prefixed frame reports activity")
	assertEq(f2.eventType, "state", "UTF-8 BOM stripped from first event: line")

	-- Empty event frame (event: ping\n\n) counts as heartbeat activity on blank line.
	local _, p1 = parseSse("event: ping")
	assertEq(p1, false)
	local pf, p2 = parseSse("")
	assertEq(pf, nil)
	assertEq(p2, true, "completed event-only ping frame counts as activity")

	-- Reconnecting after 503 runs exactly 1 catch-up sync on first healthy activity (even if it's a StateChange).
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") })
	local syncCalls = 0
	local nextState = "s0"
	env.setJmapHandler(function()
		syncCalls += 1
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
	assertEq(syncCalls, 1)

	failSse = false
	env.advanceMs(2000)
	svc.update()
	local callsBeforeRecover = syncCalls
	nextState = "s1"
	env.getStream().emitLine("event: state")
	assertEq(syncCalls, callsBeforeRecover, "unterminated event: line does not trigger recovery sync")
	env.getStream().emitLine('data: {"changed":{"u1234":{"Email":"s1"}}}')
	env.getStream().emitLine("")
	assertEq(syncCalls, callsBeforeRecover + 1, "recovery via StateChange runs exactly one catch-up sync")
	assertEq(env.sharedState.status, "connected")
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "s1")
end)

-- Service reload generation continuity, panel keyed siblings/scroll, SPA hash URLs, and ISO timestamp range checks
runTest("panel-keys-service-reload-generation-and-spa-url-date-bounds", function()
	-- SPA fragment URLs and tab-separated open_command parse safely.
	assertEq(
		json.encode(protocol.parseOpenCommand("https://mail.example.com/#/inbox", nil)),
		'["xdg-open","https://mail.example.com/#/inbox"]',
		"SPA hash webmail URL auto-wraps in xdg-open"
	)
	assertEq(
		json.encode(protocol.parseOpenCommand("https://mail.example.com/#/inbox/{id}", "M9")),
		'["xdg-open","https://mail.example.com/#/inbox/M9"]',
		"SPA hash URL with {id} auto-wraps after substitution"
	)
	assertEq(protocol.parseOpenCommand("https://mail.example.com/#/inbox/{id}", nil), nil)
	assertEq(
		protocol.parseOpenCommand("https://#host", nil),
		nil,
		"authority-less hash URL is rejected instead of executed as a command"
	)
	assertEq(
		json.encode(protocol.parseOpenCommand("ghostty\t-e\taerc", nil)),
		'["ghostty","-e","aerc"]',
		"tab-separated open_command parses cleanly"
	)

	-- Out-of-range calendar timestamps rejected instead of overflowing os.time.
	assertEq(protocol.parseIsoTimestamp("2026-13-01T00:00:00Z"), nil, "month 13 rejected")
	assertEq(protocol.parseIsoTimestamp("2026-01-32T00:00:00Z"), nil, "day 32 rejected")
	assertEq(protocol.parseIsoTimestamp("2026-01-01T25:00:00Z"), nil, "hour 25 rejected")
	assertEq(protocol.parseIsoTimestamp("2026-01-01T00:60:00Z"), nil, "minute 60 rejected")

	-- Reloaded service bumps generation from shared inbox state so stale pre-reload toasts are ignored.
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") })
	env.host.state.set("inbox", { generation = 7, count = 1, emails = {} })
	env.setJmapHandler(function()
		return jmapOk({
			{ "Email/changes", { newState = "s0", hasMoreChanges = false, created = {} }, "c" },
			{ "Email/get", { list = {} }, "g" },
			{ "Email/query", { ids = { "m1" }, total = 5 }, "u" },
			{ "Email/get", { list = { makeEmail({ id = "m1", subject = "One" }) } }, "ug" },
		})
	end)
	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.inbox.generation, 8, "reloaded service increments existing generation")
	svc.onNotificationAction("default", "7:email:m1")
	assertEq(#env.toggledPanels, 0, "pre-reload toast generation is ignored")

	-- Panel keys scroll by generation and keys conditional banner/footer with explicit textAlign/maxLines.
	env.host.state.set("write_notice", "Read-only notice")
	local screen = mountPanel(env.host)
	assert(screen.nodes["inbox-list-8"] ~= nil, "scroll key scoped by inbox generation")
	assertEq(screen.nodes["status-banner"].props.textAlign, "start", "status banner sets explicit textAlign")
	assertEq(screen.nodes["status-banner"].props.maxLines, 2, "status banner sets explicit maxLines")
	assertEq(screen.nodes["more-unread-footer"].props.textAlign, "center", "footer sets explicit textAlign")
	assertEq(screen.nodes["more-unread-footer"].props.maxLines, 1, "footer sets explicit maxLines")
end)

-- P0-1: Reading newest email in 499/500/501/550-unread inbox + cannotCalculateChanges never emits false toasts
runTest("cannot-calculate-changes-sliding-window-no-false-toasts", function()
	for _, initialTotal in ipairs({ 499, 500, 501, 550 }) do
		local unreadIds = {}
		for i = 1, initialTotal do
			table.insert(unreadIds, "m-" .. tostring(i))
		end
		local phase = "bootstrap"
		local env = makeMockHost({})
		env.setJmapHandler(function(method, payload)
			local calls = payload.methodCalls
			if method == "Mailbox/get" then
				return jmapOk({ { "Mailbox/get", { list = { { role = "inbox", id = "mb-inbox" } } }, "mb" } })
			elseif method == "Email/changes" then
				local since = calls[1][2].sinceState
				if phase == "after-read" and since == "s-boot" then
					return jmapOk({ { "error", { type = "cannotCalculateChanges" }, "c" } })
				end
				error("unexpected Email/changes sinceState=" .. tostring(since))
			elseif method == "Email/query" then
				local queryCall = calls[1][3] == "q" and calls[1] or calls[3]
				local pos = queryCall[2].position
				local lim = queryCall[2].limit
				local page = {}
				for i = pos + 1, math.min(#unreadIds, pos + lim) do
					table.insert(page, unreadIds[i])
				end
				return scanQueryPage(
					{ ids = page, total = #unreadIds, position = pos, queryState = "q-" .. phase },
					pos == 0 and (phase == "bootstrap" and "s-boot" or "s-after") or nil
				)
			elseif method == "Email/get" then
				return scanGetResult(calls[1][2].ids, phase == "bootstrap" and "s-boot" or "s-after")
			end
			error("unexpected method: " .. tostring(method))
		end)

		local svc = createService(env.host)
		svc.init()
		assertEq(env.sharedState.status, "connected")
		assertEq(env.sharedState.inbox.count, initialTotal)
		assertEq(#env.notifications, 0)

		-- Mark the newest email (m-1) read externally; for 501/550 unread, m-501 enters the 500-ID window.
		table.remove(unreadIds, 1)
		phase = "after-read"
		svc.onIpc("sync")

		assertEq(env.sharedState.status, "connected", "recovered cleanly for total=" .. tostring(initialTotal))
		assertEq(env.sharedState.inbox.count, initialTotal - 1, "updated unread total for " .. tostring(initialTotal))
		assertEq(env.sharedState.inbox.emails[1].id, "m-2", "newest remaining unread shown first")
		assertEq(#env.notifications, 0, "no false toast when sliding window exposes m-501 (" .. tostring(initialTotal) .. ")")
	end

	-- Proven creation during cannotCalculateChanges recovery still notifies without notifying m-501.
	local unread501 = {}
	for i = 1, 501 do
		table.insert(unread501, "m-" .. tostring(i))
	end
	local env2 = makeMockHost({})
	local phase2 = "bootstrap"
	env2.setJmapHandler(function(method, payload)
		local calls = payload.methodCalls
		if method == "Mailbox/get" then
			return jmapOk({ { "Mailbox/get", { list = { { role = "inbox", id = "mb-inbox" } } }, "mb" } })
		elseif method == "Email/changes" then
			local since = calls[1][2].sinceState
			if since == "s-boot" then
				return jmapOk({ { "error", { type = "cannotCalculateChanges" }, "c" } })
			end
			assertEq(since, "s-pre-recovery")
			local previewIds = { "m-fresh" }
			local previewList = { makeEmail({ id = "m-fresh", subject = "Arrived during recovery" }) }
			for i = 1, 24 do
				table.insert(previewIds, unread501[i])
				table.insert(previewList, makeEmail({ id = unread501[i], subject = unread501[i] }))
			end
			return jmapOk({
				{ "Email/changes", { newState = "s-fresh", hasMoreChanges = false, created = { "m-fresh" } }, "c" },
				{ "Email/get", { list = { makeEmail({ id = "m-fresh", subject = "Arrived during recovery" }) } }, "g" },
				{ "Email/query", { ids = previewIds, total = #unread501 + 1 }, "u" },
				{ "Email/get", { list = previewList }, "ug" },
			})
		elseif method == "Email/query" then
			local queryCall = calls[1][3] == "q" and calls[1] or calls[3]
			local pos = queryCall[2].position
			local lim = queryCall[2].limit
			local page = {}
			for i = pos + 1, math.min(#unread501, pos + lim) do
				table.insert(page, unread501[i])
			end
			return scanQueryPage(
				{ ids = page, total = #unread501, position = pos, queryState = "q-" .. phase2 },
				pos == 0 and (phase2 == "bootstrap" and "s-boot" or "s-pre-recovery") or nil
			)
		elseif method == "Email/get" then
			return scanGetResult(calls[1][2].ids, phase2 == "bootstrap" and "s-boot" or "s-during")
		end
		error("unexpected method: " .. tostring(method))
	end)
	local svc2 = createService(env2.host)
	svc2.init()
	table.remove(unread501, 1)
	phase2 = "recovery"
	svc2.onIpc("sync")
	assertEq(env2.sharedState.status, "connected")
	assertEq(#env2.notifications, 1, "only proven arrival during recovery notifies")
	assertEq(env2.notifications[1].body, "Arrived during recovery")
	assertEq(env2.sharedState.inbox.count, 501)
end)

-- P0-2: Partial unread snapshot failure notifies and advances cursor, marks retrying, and recovers without duplicates
runTest("partial-unread-snapshot-failure-marks-retrying-and-recovers", function()
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") })
	local emailA = makeEmail({ id = "a", subject = "First", receivedAt = "2026-12-01T01:00:00Z" })
	local emailB = makeEmail({ id = "b", subject = "Second", receivedAt = "2026-12-01T02:00:00Z" })
	local step = 0
	env.setJmapHandler(function(_, payload)
		step += 1
		local since = payload.methodCalls[1][2].sinceState
		if step == 1 then
			assertEq(since, "s0")
			return jmapOk({
				{ "Email/changes", { newState = "s1", hasMoreChanges = false, created = {} }, "c" },
				{ "Email/get", { list = {} }, "g" },
				{ "Email/query", { ids = { "a" }, total = 1 }, "u" },
				{ "Email/get", { list = { emailA } }, "ug" },
			})
		elseif step == 2 then
			assertEq(since, "s1")
			return jmapOk({
				{ "Email/changes", { newState = "s2", hasMoreChanges = false, created = { "b" } }, "c" },
				{ "Email/get", { list = { emailB } }, "g" },
				{ "Email/query", { ids = { "b", "a" }, total = 2 }, "u" },
				{ "error", { type = "serverFail" }, "ug" },
			})
		end
		assertEq(since, "s2", "retry resumes from already-committed cursor")
		return jmapOk({
			{ "Email/changes", { newState = "s2", hasMoreChanges = false, created = {} }, "c" },
			{ "Email/get", { list = {} }, "g" },
			{ "Email/query", { ids = { "b", "a" }, total = 2 }, "u" },
			{ "Email/get", { list = { emailB, emailA } }, "ug" },
		})
	end)

	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.status, "connected")
	assertEq(env.sharedState.inbox.count, 1)
	assertEq(env.sharedState.inbox.emails[1].id, "a")
	assertEq(#env.notifications, 0)

	svc.onIpc("sync")
	assertEq(#env.notifications, 1, "confirmed new email notifies immediately despite failed ug")
	assertEq(env.notifications[1].body, "Second")
	assertEq(env.sharedState.status, "retrying", "stale unread snapshot must not display connected")
	assertEq(env.sharedState.status_detail, "unread snapshot incomplete")
	assertEq(env.sharedState.inbox.count, 1, "previous unread snapshot preserved without mixing")
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "s2", "cursor committed")

	env.advanceMs(2000)
	svc.update()
	assertEq(env.sharedState.status, "connected", "recovers to connected on retry")
	assertEq(env.sharedState.status_detail, "")
	assertEq(env.sharedState.inbox.count, 2, "unread count caught up on retry")
	assertEq(env.sharedState.inbox.emails[1].id, "b", "unread list caught up on retry")
	assertEq(#env.notifications, 1, "no duplicate notification on snapshot recovery")
end)

-- shell.offline_mode stops SSE/polling/writes cleanly and resumes with one catch-up sync
runTest("offline-mode-pauses-sync-sse-writes-and-resumes-cleanly", function()
	-- Starting directly in offline mode makes zero network calls and shows Offline in panel.
	local coldEnv = makeMockHost({}, { settings = { ["shell.offline_mode"] = true } })
	local coldSvc = createService(coldEnv.host)
	coldSvc.init()
	assertEq(coldEnv.httpCalls(), 0, "cold start in offline mode issues zero HTTP calls")
	local coldOpens, _ = coldEnv.streamStats()
	assertEq(coldOpens, 0, "cold start in offline mode opens zero SSE streams")
	assertEq(coldEnv.sharedState.status, "offline")
	assertEq(coldEnv.sharedState.can_write, false)
	local coldScreen = mountPanel(coldEnv.host)
	assertEq(coldScreen.labels["Offline"] ~= nil, true, "panel shows Offline notice when started offline")
	assertEq(
		coldScreen.labels["Sync paused while offline mode is enabled"] ~= nil,
		true,
		"panel explains offline pause instead of Syncing..."
	)
	assertEq(coldScreen.nodes["header-sync"].props.enabled, false, "header sync disabled while offline")

	-- Going offline while connected stops SSE, keeps last unread snapshot, blocks network/writes, and resumes cleanly.
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") })
	local emailOne = makeEmail({ id = "m1", subject = "Cached while offline" })
	env.setJmapHandler(function()
		return jmapOk({
			{ "Email/changes", { newState = "s1", hasMoreChanges = false, created = {} }, "c" },
			{ "Email/get", { list = {} }, "g" },
			{ "Email/query", { ids = { "m1" }, total = 1 }, "u" },
			{ "Email/get", { list = { emailOne } }, "ug" },
		})
	end)
	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.status, "connected")
	assertEq(env.sharedState.can_write, true)
	local opens1, stops1 = env.streamStats()
	assertEq(opens1, 1)
	assertEq(stops1, 0)
	local callsBeforeOffline = env.httpCalls()

	env.setSettingValue("shell.offline_mode", true)
	svc.onConfigChanged()
	assertEq(env.sharedState.status, "offline")
	assertEq(env.sharedState.status_detail, "")
	assertEq(env.sharedState.can_write, false, "mark-as-read disabled while offline")
	assertEq(env.sharedState.inbox.count, 1, "last unread snapshot preserved while offline")
	local _, stops2 = env.streamStats()
	assertEq(stops2, 1, "active SSE stopped immediately on offline mode")

	-- Ticks, manual sync, mark-read, and suspend/resume while offline perform zero network operations.
	env.advanceMs(600000)
	svc.update()
	svc.onIpc("sync")
	env.host.state.set("mark_read_request", {
		id = "m1",
		generation = env.sharedState.inbox.generation,
		requestedAt = env.host.nowMs(),
	})
	svc.onSuspend()
	assertEq(env.sharedState.status, "suspended")
	svc.onResume()
	assertEq(env.sharedState.status, "offline", "resume stays offline when shell.offline_mode is still true")
	assertEq(env.httpCalls(), callsBeforeOffline, "zero HTTP requests while offline")
	local opensStill, _ = env.streamStats()
	assertEq(opensStill, 1, "zero SSE reconnects while offline")

	-- Panel shows preserved list with offline header button disabled.
	local offlineScreen = mountPanel(env.host)
	assertEq(offlineScreen.nodes["header-sync"].props.enabled, false, "header sync disabled with cached list")
	assertEq(offlineScreen.nodes["mark-read-m1"], nil, "mark-read button hidden while offline")

	-- Coming back online triggers one catch-up sync, restores writes, and reopens SSE.
	env.setSettingValue("shell.offline_mode", false)
	svc.onConfigChanged()
	assertEq(env.sharedState.status, "connected")
	assertEq(env.sharedState.can_write, true, "writes restored on reconnect")
	assertEq(env.httpCalls(), callsBeforeOffline + 1, "single catch-up sync on coming back online")
	local opensAfter, _ = env.streamStats()
	assertEq(opensAfter, 2, "SSE reopened when back online")
end)

-- Bulwark deep-link coexistence: open_command opens inbox while open_message_command opens {id}
runTest("open-message-command-coexists-with-inbox-opener", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s0"),
	}, {
		config = {
			open_command = "https://webmail.example.com/mail/folder/inbox",
			open_message_command = "https://webmail.example.com/mail/message/{id}",
		},
	})
	local emailOne = makeEmail({ id = "M42", subject = "Bulwark deep link" })
	env.setJmapHandler(function()
		return jmapOk({
			{ "Email/changes", { newState = "s1", hasMoreChanges = false, created = { "M42" } }, "c" },
			{ "Email/get", { list = { emailOne } }, "g" },
			{ "Email/query", { ids = { "M42" }, total = 1 }, "u" },
			{ "Email/get", { list = { emailOne } }, "ug" },
		})
	end)

	local svc = createService(env.host)
	svc.init()
	assertEq(#env.notifications, 1)
	assertEq(env.notifications[1].options.actions[1].label, "Open mail")

	-- Single-email toast click uses open_message_command with {id}.
	clickNotification(svc, env.notifications[1])
	assertEq(#env.ranAsync, 1)
	assertEq(
		json.encode(env.ranAsync[1]),
		'["xdg-open","https://webmail.example.com/mail/message/M42"]',
		"single-email toast opens Bulwark message deep link"
	)

	-- Panel header button stays visible and opens inbox URL; row click opens message deep link.
	local screen = mountPanel(env.host)
	assertEq(screen.namedClicks["onOpenExternalClicked"], true, "header Open mail button visible alongside open_message_command")
	screen.view.onOpenExternalClicked()
	assertEq(
		json.encode(env.ranAsync[2]),
		'["xdg-open","https://webmail.example.com/mail/folder/inbox"]',
		"header button opens inbox URL"
	)
	screen.view.onOpen()
	screen.clicks.M42()
	assertEq(
		json.encode(env.ranAsync[3]),
		'["xdg-open","https://webmail.example.com/mail/message/M42"]',
		"row click opens message deep link"
	)

	-- Clearing open_message_command falls back to open_command for row clicks.
	env.setConfigValue("open_message_command", "")
	assertEq(protocol.openInClient(env.host, "M42"), true)
	assertEq(
		json.encode(env.ranAsync[4]),
		'["xdg-open","https://webmail.example.com/mail/folder/inbox"]',
		"falls back to open_command when open_message_command is empty"
	)

	-- Setting only open_message_command hides header button while keeping message clicks active.
	env.setConfigValue("open_command", "")
	env.setConfigValue("open_message_command", "https://webmail.example.com/mail/message/{id}")
	assertEq(protocol.canOpenInbox(env.host), false, "no inbox opener when open_command is empty")
	assertEq(protocol.hasOpenCommand(env.host), true, "message opener still active")
	local msgOnlyScreen = mountPanel(env.host)
	assertEq(msgOnlyScreen.namedClicks["onOpenExternalClicked"], nil, "header button hidden without inbox opener")
	msgOnlyScreen.clicks.M42()
	assertEq(
		json.encode(env.ranAsync[5]),
		'["xdg-open","https://webmail.example.com/mail/message/M42"]',
		"row click works with open_message_command alone"
	)

	-- Invalid or control-character open_message_command fails closed without falling back to open_command,
	-- while keeping a valid open_command inbox header button active and routing toast clicks to the panel.
	env.setConfigValue("open_command", "https://webmail.example.com/mail/folder/inbox")
	for _, badMsgCmd in ipairs({ "{id} --bad", "https://webmail.example.com/mail/message/{id}\n", "\n" }) do
		env.setConfigValue("open_message_command", badMsgCmd)
		assertEq(protocol.canOpenInbox(env.host), true, "inbox header stays available despite invalid open_message_command")
		assertEq(protocol.hasOpenCommand(env.host), false, "invalid open_message_command fails closed")
		assertEq(protocol.openInClient(env.host, "M42"), false, "invalid open_message_command does not execute")
	end
	assertEq(#env.ranAsync, 5)
	local panelsBefore = #env.toggledPanels
	clickNotification(svc, env.notifications[1])
	assertEq(#env.toggledPanels, panelsBefore + 1, "toast click falls back to panel when message opener is invalid")
end)

-- Mid-pagination cannotCalculateChanges resets visitedStates and pendingScan preserves anchor across transient retry
runTest("recovery-resets-visited-states-and-retains-pending-scan-anchor", function()
	-- Part 1: mid-pagination cannotCalculateChanges resets visitedStates so reused state tokens succeed.
	local env1 = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") })
	local changesCall = 0
	env1.setJmapHandler(function(method, payload)
		if method == "Email/changes" then
			changesCall += 1
			local since = payload.methodCalls[1][2].sinceState
			if changesCall == 1 then
				assertEq(since, "s0")
				return jmapOk({
					{ "Email/changes", { newState = "s1", hasMoreChanges = true, created = {} }, "c" },
					{ "Email/get", { list = {} }, "g" },
					{ "Email/query", { ids = {}, total = 0 }, "u" },
					{ "Email/get", { list = {} }, "ug" },
				})
			elseif changesCall == 2 then
				assertEq(since, "s1")
				return jmapOk({ { "error", { type = "cannotCalculateChanges" }, "c" } })
			elseif changesCall == 3 then
				assertEq(since, "s-reset")
				return jmapOk({
					{ "Email/changes", { newState = "s1", hasMoreChanges = true, created = {} }, "c" },
					{ "Email/get", { list = {} }, "g" },
					{ "Email/query", { ids = {}, total = 0 }, "u" },
					{ "Email/get", { list = {} }, "ug" },
				})
			end
			assertEq(since, "s1")
			return emptyChangesOk("s2")
		elseif method == "Email/query" then
			return scanQueryPage({ ids = { "old-1" }, total = 1, position = 0, queryState = "q1" }, "s-reset")
		elseif method == "Email/get" then
			return scanGetResult(payload.methodCalls[1][2].ids, "s-during")
		end
		error("unexpected method: " .. tostring(method))
	end)
	createService(env1.host).init()
	assertEq(env1.sharedState.status, "connected", "reused state token after full-scan reset must not trip loop guard")
	assertEq(json.decode(env1.files["/mock-data/state.json"]).emailState, "s2")

	-- Part 2: transient Email/get failure during recovery keeps pendingScan anchor so new arrivals notify on retry.
	local env2 = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s-stale") })
	local failGetOnce = true
	env2.setJmapHandler(function(method, payload)
		if method == "Email/changes" then
			local since = payload.methodCalls[1][2].sinceState
			if since == "s-stale" then
				return jmapOk({ { "error", { type = "cannotCalculateChanges" }, "c" } })
			end
			assertEq(since, "s-anchor", "retry reuses pre-scan anchor instead of re-scanning and suppressing arrival")
			local arrived = makeEmail({ id = "m-during-retry", subject = "Arrived during retry" })
			local oldMail = makeEmail({ id = "m-old", subject = "Old" })
			return jmapOk({
				{ "Email/changes", { newState = "s-done", hasMoreChanges = false, created = { "m-during-retry" } }, "c" },
				{ "Email/get", { list = { arrived } }, "g" },
				{ "Email/query", { ids = { "m-during-retry", "m-old" }, total = 2 }, "u" },
				{ "Email/get", { list = { arrived, oldMail } }, "ug" },
			})
		elseif method == "Email/query" then
			return scanQueryPage({ ids = { "m-old" }, total = 1, position = 0, queryState = "q1" }, "s-anchor")
		elseif method == "Email/get" then
			if failGetOnce then
				failGetOnce = false
				return { ok = false, status = 0, body = "" }
			end
			error("should not re-run Email/get after reusing pendingScan anchor")
		end
		error("unexpected method: " .. tostring(method))
	end)
	local svc2 = createService(env2.host)
	svc2.init()
	assertEq(env2.sharedState.status, "retrying")
	assertEq(json.decode(env2.files["/mock-data/state.json"]).emailState, "s-stale", "cursor stays unadvanced on disk")
	assertEq(#env2.notifications, 0)

	env2.advanceMs(2000)
	svc2.update()
	assertEq(env2.sharedState.status, "connected")
	assertEq(#env2.notifications, 1, "arrival during transient recovery failure still notifies")
	assertEq(env2.notifications[1].body, "Arrived during retry")
	local saved2 = json.decode(env2.files["/mock-data/state.json"])
	assertEq(saved2.emailState, "s-done")
	assert(table.find(saved2.notifiedIds, "m-old") ~= nil, "historical scan ID suppressed on commit")
end)

-- Contradictory unread window rejected; partial unread failure honors pending follow-up and independent SSE reconnect
runTest("partial-unread-retry-honors-pending-followup-and-sse-reconnect", function()
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") }, { deferHttp = true })
	local email1 = makeEmail({ id = "m1", subject = "One" })
	local email2 = makeEmail({ id = "m2", subject = "Two" })
	local syncStep = 0
	env.setJmapHandler(function(_, payload)
		syncStep += 1
		local since = payload.methodCalls[1][2].sinceState
		if syncStep == 1 then
			-- Contradictory unread query: total=1 with empty ids at position 0 must fail snapshot freshness.
			assertEq(since, "s0")
			return jmapOk({
				{ "Email/changes", { newState = "s1", hasMoreChanges = false, created = { "m1" } }, "c" },
				{ "Email/get", { list = { email1 } }, "g" },
				{ "Email/query", { ids = {}, total = 1 }, "u" },
				{ "Email/get", { list = {} }, "ug" },
			})
		elseif syncStep == 2 or syncStep == 3 then
			assertEq(since, syncStep == 2 and "s1" or "s2", "runs from latest committed state")
			return jmapOk({
				{
					"Email/changes",
					{
						newState = "s2",
						hasMoreChanges = false,
						created = syncStep == 2 and { "m2" } or {},
					},
					"c",
				},
				{ "Email/get", { list = syncStep == 2 and { email2 } or {} }, "g" },
				{ "Email/query", { ids = { "m2", "m1" }, total = 2 }, "u" },
				{ "error", { type = "serverFail" }, "ug" },
			})
		end
		return jmapOk({
			{ "Email/changes", { newState = "s2", hasMoreChanges = false, created = {} }, "c" },
			{ "Email/get", { list = {} }, "g" },
			{ "Email/query", { ids = { "m2", "m1" }, total = 2 }, "u" },
			{ "Email/get", { list = { email2, email1 } }, "ug" },
		})
	end)

	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp() -- session
	-- Queue a pending sync while syncStep 1 is in flight (simulating concurrent SSE push).
	svc.onIpc("sync")
	env.flushNextHttp() -- syncStep 1 completes with contradictory u; pending follow-up queues syncStep 2 immediately
	assertEq(#env.notifications, 1)
	assertEq(env.sharedState.status, "retrying", "status shows retrying during follow-up after failed snapshot")
	assertEq(env.pendingHttpCount(), 1, "pending follow-up sync was not dropped by snapshot failure")

	env.flushNextHttp() -- syncStep 2 also fails ug -> arms syncRetry (2s)
	assertEq(#env.notifications, 2)
	assertEq(env.sharedState.status, "retrying")
	env.advanceMs(2000)
	svc.update()
	env.flushNextHttp() -- syncStep 3 fails ug -> syncRetry backs off to 5s
	local opensBeforeClose, _ = env.streamStats()
	assertEq(opensBeforeClose, 1)

	-- Close SSE while syncRetry still has 5s remaining; 2s later sseRetry MUST reopen SSE independently.
	env.getStream().close({ ok = true, status = 503 })
	env.advanceMs(2000)
	svc.update()
	local opensAfterReconnect, _ = env.streamStats()
	assertEq(opensAfterReconnect, 2, "SSE reconnects on sseRetry even while syncRetry is armed for later")

	-- Reopened SSE receives activity, clears sseRetry, and syncStep 4 catches up cleanly.
	env.getStream().emitLine(": ping")
	env.advanceMs(3000)
	svc.update()
	env.flushNextHttp() -- syncStep 4 succeeds cleanly
	assertEq(env.sharedState.status, "connected")
	assertEq(env.sharedState.inbox.count, 2)
	assertEq(#env.notifications, 2, "no duplicate notifications on recovery")
end)

-- Async offline races, suspend write cleanup, resuming transition, display-only config edits, and panel offline empty states
runTest("offline-suspend-resuming-and-display-config-lifecycle", function()
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") }, { deferHttp = true })
	local emailOne = makeEmail({ id = "m1", subject = "One" })
	local lateMail = makeEmail({ id = "m-late", subject = "Late" })
	local mode = "init"
	env.setJmapHandler(function(method)
		if method == "Email/set" then
			if mode == "write-500" then
				return { ok = true, status = 500, body = "" }
			end
			return { ok = true, status = 403, body = "" }
		end
		if mode == "late-sync" then
			return jmapOk({
				{ "Email/changes", { newState = "s2", hasMoreChanges = false, created = { "m-late" } }, "c" },
				{ "Email/get", { list = { lateMail } }, "g" },
				{ "Email/query", { ids = { "m-late", "m1" }, total = 2 }, "u" },
				{ "Email/get", { list = { lateMail, emailOne } }, "ug" },
			})
		end
		return jmapOk({
			{ "Email/changes", { newState = "s1", hasMoreChanges = false, created = {} }, "c" },
			{ "Email/get", { list = {} }, "g" },
			{ "Email/query", { ids = { "m1" }, total = 1 }, "u" },
			{ "Email/get", { list = { emailOne } }, "ug" },
		})
	end)

	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp() -- session
	env.flushNextHttp() -- initial sync
	assertEq(env.sharedState.status, "connected")
	assertEq(env.sharedState.can_write, true)

	-- Transient write failure sets write_notice; onSuspend clears write_notice and disables can_write.
	mode = "write-500"
	env.host.state.set("mark_read_request", { id = "m1", generation = env.sharedState.inbox.generation, requestedAt = 1 })
	env.flushNextHttp()
	assert(env.sharedState.write_notice ~= "", "transient write error surfaced")
	svc.onSuspend()
	assertEq(env.sharedState.status, "suspended")
	assertEq(env.sharedState.can_write, false, "writes disabled while suspended")
	assertEq(env.sharedState.write_notice, "", "transient write error cleared on suspend")
	svc.onResume()
	assertEq(env.sharedState.status, "resuming")
	env.flushNextHttp()
	assertEq(env.sharedState.status, "connected")

	-- Going offline while a sync and mark-read are in flight drops both late responses cleanly.
	mode = "late-sync"
	svc.onIpc("sync")
	env.host.state.set("mark_read_request", { id = "m1", generation = env.sharedState.inbox.generation, requestedAt = 2 })
	assertEq(env.pendingHttpCount(), 2)
	env.setSettingValue("shell.offline_mode", true)
	svc.onConfigChanged()
	assertEq(env.sharedState.status, "offline")
	env.flushNextHttp() -- late sync 200
	env.flushNextHttp() -- late mark-read 403
	assertEq(#env.notifications, 0, "late in-flight sync dropped after going offline")
	assertEq(env.sharedState.write_notice, "", "late mark-read 403 did not latch read-only after going offline")

	-- Display/opener-only config edit while online or offline does not queue sync or wipe state.
	local callsBeforeDisplayEdit = env.httpCalls()
	env.setConfigValue("account_label", "Work")
	svc.onConfigChanged()
	assertEq(env.sharedState.account, "Work")
	assertEq(env.httpCalls(), callsBeforeDisplayEdit, "display-only edit queues zero HTTP calls")

	-- Coming back online enters resuming (not premature connected) until catch-up finishes.
	mode = "init"
	env.setSettingValue("shell.offline_mode", false)
	svc.onConfigChanged()
	assertEq(env.sharedState.status, "resuming", "offline->online transitions through resuming before connected")
	assertEq(env.pendingHttpCount(), 1)

	-- Auth change during resuming resets phase so new account shows starting rather than resuming.
	env.setConfigValue("session_url", "https://mail2.example.com/jmap/session")
	svc.onConfigChanged()
	assertEq(env.sharedState.status, "starting", "auth change during resuming resets status to starting")
	env.flushNextHttp() -- drop old/new session cleanly
	env.flushNextHttp() -- initial sync on new account

	-- Panel paused empty state (0 unread offline) never claims "Inbox is caught up" and guards onSyncClicked.
	env.host.state.set("inbox", { generation = 99, count = 0, emails = {} })
	env.host.state.set("status", "offline")
	local pausedScreen = mountPanel(env.host)
	assertEq(pausedScreen.labels["0 unread · offline"] ~= nil, true, "subtitle shows cached 0 unread · offline")
	assertEq(pausedScreen.labels["Offline"] ~= nil, true)
	assertEq(pausedScreen.labels["Sync paused while offline mode is enabled"] ~= nil, true)
	assertEq(pausedScreen.labels["Inbox is caught up"], nil, "never claims caught up while offline")
	local syncBefore = env.sharedState.sync_requested_at
	pausedScreen.view.onSyncClicked()
	assertEq(env.sharedState.sync_requested_at, syncBefore, "panel onSyncClicked is a no-op while offline")
end)

print("JMAP_MAIL_LUAU_TESTS_PASSED")
