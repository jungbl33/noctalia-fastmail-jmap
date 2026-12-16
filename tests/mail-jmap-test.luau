--!nonstrict

local json = require("./test_json")
local protocol = require("./lib/protocol")
local jmap = require("./lib/jmap")
local panelLib = require("./lib/panel")

local function createService(host)
	return jmap.createService(host, protocol, host.monotonicMs)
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

local function changesOk(state, data)
	local function ids(emails)
		local result = {}
		for _, email in ipairs(emails) do
			table.insert(result, email.id)
		end
		return result
	end
	data = data or {}
	local created = data.created or {}
	local unread = data.unread or created
	return jmapOk({
		{ "Email/changes", { newState = state, hasMoreChanges = data.more or false, created = ids(created) }, "c" },
		{ "Email/get", { list = created, state = state }, "g" },
		{ "Email/query", { ids = ids(unread), total = data.total or #unread, position = 0, queryState = "q" }, "u" },
		{ "Email/get", { list = unread, state = state }, "ug" },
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
	local clockMs = if opts and opts.initialMonotonicMs ~= nil then opts.initialMonotonicMs else 100000
	local wallClockMs = 1700000000000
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
		monotonicMs = function()
			return clockMs
		end,
		-- Wall clock stays still unless stepped explicitly, so any service timer reading it fails.
		nowMs = function()
			return wallClockMs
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
		stepWallClockMs = function(ms)
			wallClockMs = wallClockMs + ms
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

local function inboxPage(query, before, state, list)
	local responses = {}
	if before then
		table.insert(responses, { "Email/get", { state = before }, "before" })
	end
	if not list then
		list = {}
		for _, id in ipairs(query.ids) do
			table.insert(list, makeEmail({ id = id, subject = id }))
		end
	end
	table.insert(responses, { "Email/query", query, "u" })
	table.insert(responses, { "Email/get", { state = state or before, list = list }, "ug" })
	return jmapOk(responses)
end

local function emptyInbox(state)
	return inboxPage({ ids = {}, total = 0, position = 0, queryState = "q" }, state)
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

	assert(protocol.parseIsoTimestamp("2024-02-29T00:00:00Z"))
	for _, invalid in ipairs({
		"2026-13-01T00:00:00Z", "2026-01-32T00:00:00Z", "2026-02-29T00:00:00Z",
		"2026-04-31T00:00:00Z", "2026-01-01T25:00:00Z", "2026-01-01T00:60:00Z",
	}) do
		assertEq(protocol.parseIsoTimestamp(invalid), nil, invalid)
	end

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

runTest("open-command-parsing-and-quoting", function()
	for _, invalid in ipairs({
		"", "   ", '"unclosed', "'unclosed", "cmd\nnewline", "{id}", "prog-{id} arg",
		"http://insecure.example/", "https://#host", "https://{id}.example.com/mail",
		"https://webmail.example.com/mail/{bad}", "https://webmail.example/ extra",
		"xdg-open https://{id}.example.com/mail", "browser --url=https://{id}.example/",
		"browser https://good.example:{id}/", "xdg-open https://user@{id}/",
		"browser --url=http://insecure.example/", "xdg-open {id}://mail.example/inbox",
	}) do
		assertEq(protocol.parseOpenCommand(invalid, "M123"), nil, invalid)
	end
	for _, command in ipairs({
		"mail-opener -- {id}", "https://webmail.example/view?id={id}",
		"https://mail.example.com/#/inbox/{id}", "xdg-open https://webmail.example/inbox/{id}",
	}) do
		assertEq(protocol.parseOpenCommand(command, nil), nil, "missing ID for " .. command)
	end
	assertEq(protocol.parseOpenCommand("mail-opener -- {id}", "bad id"), nil)
	for _, case in ipairs({
		{ "thunderbird", nil, { "thunderbird" } },
		{ "ghostty\t-e\taerc", nil, { "ghostty", "-e", "aerc" } },
		{ "https://app.fastmail.com/mail/Inbox/", nil, { "xdg-open", "https://app.fastmail.com/mail/Inbox/" } },
		{ "https://webmail.example/view?id={id}", "M123", { "xdg-open", "https://webmail.example/view?id=M123" } },
		{ "https://mail.example/#/inbox/{id}", "M9", { "xdg-open", "https://mail.example/#/inbox/M9" } },
		{ "xdg-open https://webmail.example/{id}", "M1", { "xdg-open", "https://webmail.example/M1" } },
		{ "browser --url=https://mail.example/{id}", "M1", { "browser", "--url=https://mail.example/M1" } },
		{ "mail-opener -- {id}", "-p", { "mail-opener", "--", "-p" } },
		{ '"/opt/My Mail/open" \'--flag\' "{id}"', "M42", { "/opt/My Mail/open", "--flag", "M42" } },
		{ [=[client pre"two words"'!' "" "a\"b\\c\z"]=], nil, { "client", "pretwo words!", "", [=[a"b\c\z]=] } },
	}) do
		assertEq(json.encode(protocol.parseOpenCommand(case[1], case[2])), json.encode(case[3]), case[1])
	end
end)

-- Fresh install without config enters unconfigured state and opens settings cleanly
runTest("unconfigured-and-invalid-config-states", function()
	local env = makeMockHost({}, {
		tokenFileContent = false,
		config = { session_url = "", token_file = "", api_token = "" },
	})
	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.inbox.status, "unconfigured", "fresh install reports unconfigured")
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
	assertEq(env.sharedState.inbox.status, "invalid_config", "non-HTTPS URL reports invalid_config")
	assertEq(env.httpCalls(), 0, "non-HTTPS URL never sends credentials")

	-- Providing valid HTTPS session_url + api_token connects immediately.
	env.setJmapHandler(function(method)
		if method == "Mailbox/get" then
			return jmapOk({ { "Mailbox/get", { list = { { id = "mb-inbox", name = "Inbox", role = "inbox" } } }, "mb" } })
		end
		return emptyInbox("s0")
	end)
	env.setConfigValue("session_url", DEFAULT_SESSION_URL)
	svc.onConfigChanged()
	assertEq(env.sharedState.inbox.status, "connected", "valid config connects cleanly")
	assertEq(env.sharedState.inbox.account, "alice@example.com", "derives account name from JMAP session")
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
			return inboxPage({ position = 0, queryState = "q1", ids = { "old-1" }, total = 1 }, "s10")
		elseif firstMethod == "Email/changes" then
			assertEq(payload.methodCalls[1][2].sinceState, "s10", "changes sinceState")
			local incoming = makeEmail({
				id = "m-new",
				subject = "Welcome to JMAP",
				from = { { name = "Carol", email = "carol@example.com" } },
				preview = "Hello from JMAP",
			})
			return changesOk("s11", {
				created = {
					makeEmail({ id = "m-seen", keywords = { ["$seen"] = true } }),
					makeEmail({ id = "m-sent", mailboxIds = { ["mb-sent"] = true } }),
					incoming,
				},
				unread = { incoming, makeEmail({ id = "old-1" }) },
			})
		end
		error("unexpected method: " .. tostring(firstMethod))
	end)

	local svc = createService(env.host)
	svc.init()

	assertEq(#env.notifications, 0, "bootstrap should not spam historical mail")
	assertEq(env.sharedState.inbox.count, 1, "bootstrap unread count")
	assertEq(env.sharedState.inbox.account, "alice@example.com", "account name derived from session")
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
		return emptyInbox("s0")
	end)
	createService(bearerEnv.host).init()
	assertEq(bearerEnv.sharedState.inbox.status, "connected", "Bearer mode connects even if username is filled")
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
	assertEq(missingUserEnv.sharedState.inbox.status, "unconfigured", "Basic auth without username reports unconfigured")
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
		return emptyInbox("s0")
	end)

	local svc = createService(env.host)
	svc.init()

	assertEq(env.sharedState.inbox.status, "connected", "Basic auth connects cleanly")
	assertEq(env.sharedState.inbox.account, "Work Mail", "account_label overrides session name")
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

-- Onboarding errors (302 redirect, 401 auth) surface clear status detail and Open settings in panel
runTest("onboarding-errors-surface-reason-and-settings-action", function()
	local env = makeMockHost({})
	env.setHttpHandler(function()
		return { ok = true, status = 302, body = "" }
	end)
	createService(env.host).init()
	assertEq(env.sharedState.inbox.status, "retrying", "302 enters retrying")
	assert(string.find(env.sharedState.inbox.statusDetail, "302", 1, true) ~= nil, "surfaces 302 redirect hint")
	local screen = mountPanel(env.host)
	assert(screen.text["Sync failed"], "panel surfaces Sync failed on onboarding error")
	assert(screen.text[env.sharedState.inbox.statusDetail], "panel displays exact status detail reason")
	assert(screen.namedClicks["onOpenSettingsClicked"], "panel offers Open settings on connection error")

	local authEnv = makeMockHost({})
	authEnv.setHttpHandler(function()
		return { ok = true, status = 401, body = "" }
	end)
	createService(authEnv.host).init()
	assertEq(authEnv.sharedState.inbox.status, "retrying", "401 enters retrying")
	assert(
		string.find(authEnv.sharedState.inbox.statusDetail, "Authentication rejected (401)", 1, true) ~= nil,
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
			local query = payload.methodCalls[#payload.methodCalls - 1][2]
			local ids = {}
			for i = query.position + 1, query.position + query.limit do
				table.insert(ids, "m-" .. tostring(i))
			end
			table.insert(getBatchSizes, #ids)
			return inboxPage({ ids = ids, total = 25, position = query.position, queryState = "q1" }, "s0")
		end
		return changesOk("s0")
	end)
	local pollSvc = createService(pollEnv.host)
	pollSvc.init()
	assertEq(pollEnv.sharedState.inbox.status, "connected", "connects cleanly without eventSourceUrl")
	assertEq(pollEnv.streamStats(), 0, "never opens SSE when eventSourceUrl absent")
	assertEq(json.encode(getBatchSizes), "[10,10,5]", "respects server maxObjectsInGet = 10 during batching")

	-- Case 2: Server returns 501 Not Implemented on SSE; stops retrying SSE and stays connected on polling.
	local env501 = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") })
	local syncs = 0
	env501.setJmapHandler(function()
		syncs += 1
		return changesOk("s0")
	end)
	local svc501 = createService(env501.host)
	svc501.init()
	env501.getStream().close({ ok = true, status = 501 })
	assertEq(env501.sharedState.inbox.status, "connected", "501 on SSE falls back to connected polling mode")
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
				return changesOk("s-recovered", { unread = sleepEmails })
			elseif phase == "startup" then
				return changesOk("s-stale")
			else
				return jmapOk({
					{ "error", { type = "cannotCalculateChanges" }, "c" },
					{ "Email/query", { ids = { "sleep-2" }, total = 3 }, "u" },
				})
			end
		elseif firstMethod == "Email/query" then
			return inboxPage(
				{ position = 0, queryState = "q1", ids = { "sleep-2", "sleep-1", "already-notified" }, total = 3 },
				"s-before", "s-recovered", sleepEmails
			)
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
	assertEq(env.sharedState.inbox.status, "suspended", "suspended status")

	phase = "resume"
	svc.onResume()

	assertEq(env.sharedState.inbox.status, "connected", "recovered to connected after resume")
	assertEq(#env.notifications, 0, "cannotCalculateChanges recovery suppresses unproven per-email toasts")
	assertEq(env.sharedState.inbox.count, 3, "recovered unread count reflects all unread mail")
	assertEq(#env.sharedState.inbox.emails, 3, "recovered unread preview list populated")
	assertEq(env.sharedState.inbox.emails[1].id, "sleep-2", "newest unread shown first")
	local saved = json.decode(env.files["/mock-data/state.json"])
	assertEq(saved.emailState, "s-recovered", "fallback persisted recovered emailState")
	local opens2, _ = env.streamStats()
	assertEq(opens2, 2, "SSE reopened after resume")
end)

-- A connection that died during suspend fails every request after 30 s and returns to Noctalia's
-- shared libcurl pool with a refreshed idle timestamp. Retries must leave a >118 s idle gap with
-- no SSE stream open so libcurl replaces the dead connection, while preserving cached mail and cursor.
runTest("resume-retries-let-libcurl-replace-a-dead-connection", function()
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") }, { deferHttp = true })
	local svc = createService(env.host)
	local cached = makeEmail({ id = "old", subject = "Cached" })
	svc.init()
	env.flushNextHttp() -- session
	env.flushNextHttp(changesOk("s1", { unread = { cached } }))
	svc.onSuspend()
	svc.onResume()

	local idleSeconds = 0
	for _ = 1, 10 do
		env.advanceMs(30000)
		env.flushNextHttp({ ok = false, status = 0, body = "" })
		assertEq(env.sharedState.inbox.status, "retrying")
		assertEq(
			env.sharedState.inbox.statusDetail,
			"changes: network error after 30.0s",
			"reports elapsed time to distinguish dead-socket timeouts from instant failures"
		)
		assertEq(env.sharedState.inbox.count, 1, "cached unread count preserved while retrying")
		assertEq(env.sharedState.inbox.emails[1].id, "old", "cached unread preview preserved while retrying")
		assertEq(env.getStream(), nil, "no stream keeps the dead connection in use")
		idleSeconds = 0
		while env.pendingHttpCount() == 0 do
			env.advanceMs(1000)
			idleSeconds += 1
			svc.update()
		end
		if idleSeconds > 118 then
			break
		end
	end
	assert(idleSeconds > 118, "retries never left the connection idle for over 118 s")

	env.setJmapHandler(function(method, payload)
		assertEq(method, "Email/changes")
		assertEq(payload.methodCalls[1][2].sinceState, "s1", "saved cursor preserved across stale-connection retries")
		return changesOk("s2", { created = { makeEmail({ id = "new", subject = "Arrived" }) } })
	end)
	env.flushNextHttp()
	assertEq(env.sharedState.inbox.status, "connected")
	assertEq(env.sharedState.inbox.statusDetail, "")
	assertEq(#env.notifications, 1, "new arrival notifies once on recovery")
	assertEq(env.streamStats(), 2, "SSE reopens after catch-up recovery")
end)

-- Configured token_file that is missing or whitespace retries cleanly without falling back to api_token
runTest("missing-or-whitespace-token-file-retries", function()
	local env = makeMockHost({}, { tokenFileContent = false, config = { api_token = "ignored-fallback" } })
	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.inbox.status, "retrying", "retries when configured token_file missing")
	assertEq(env.httpCalls(), 0, "missing token_file does not fall back to api_token")

	local blankEnv = makeMockHost({ [DEFAULT_TOKEN_PATH] = "  \t\n" })
	local blankSvc = createService(blankEnv.host)
	blankSvc.init()
	assertEq(blankEnv.sharedState.inbox.status, "retrying", "retries when token_file whitespace")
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
		return emptyInbox("s-rot")
	end)

	local svc = createService(env.host)
	svc.init()
	assertEq(seenAuth[1], "Authorization: Bearer jmap-secret-token", "initial bearer token sent")
	assertEq(env.sharedState.inbox.status, "retrying", "schedules retry after 401")

	env.setTokenFileContent("jmap-rotated-token\n")
	env.advanceMs(5000)
	svc.update()

	assertEq(seenAuth[2], "Authorization: Bearer jmap-rotated-token", "reloads rotated token after backoff")
	assertEq(env.sharedState.inbox.status, "connected", "reconnects with rotated token")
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

	assertEq(env.sharedState.inbox.status, "retrying", "Email/get error must enter retrying")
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
		return changesOk("s40")
	end)

	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.inbox.status, "connected", "initial sync connected")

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
		return changesOk("s50")
	end)
	local svc = createService(env.host)
	svc.init()
	env.getStream().close({ ok = true, status = 503 })
	assertEq(env.sharedState.inbox.status, "retrying")
	assertEq(syncRequests, 1, "only 1 JMAP sync executed")

	env.advanceMs(1000)
	svc.update()
	local opensStill, _ = env.streamStats()
	assertEq(opensStill, 1, "SSE remains backed off before 2s")
	assertEq(syncRequests, 1, "no extra JMAP sync during SSE backoff")

	env.advanceMs(1500)
	svc.update()
	assertEq(env.streamStats(), 2, "SSE retried at 2s")
	env.getStream().close({ ok = true, status = 503 })
	assertEq(syncRequests, 1, "SSE retry did not force JMAP sync")

	env.advanceMs(3000)
	svc.update()
	local opensAt3s, _ = env.streamStats()
	assertEq(opensAt3s, 2, "SSE backoff grew to 5s rather than resetting to 2s")
end)

-- Deferred HTTP across onSuspend/onResume & onConfigChanged rejects stale callbacks cleanly
runTest("suspend-and-credential-change-discard-stale-http", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s60"),
	}, { deferHttp = true })

	env.setJmapHandler(function()
		return changesOk("s61", { created = { makeEmail({ id = "m-race" }) } })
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
	assertEq(env.sharedState.inbox.status, "suspended", "stale session response ignored while suspended")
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
	assertEq(savedAfterRace.emailState, "s60", "stale Email/changes response rejected after credential change")
	assertEq(#env.notifications, 0, "stale response did not emit notifications")

	env.flushNextHttp()
	env.flushNextHttp()
	local savedFinal = json.decode(env.files["/mock-data/state.json"])
	assertEq(savedFinal.emailState, "s61", "new config sync completed cleanly without duplicate notification")
	assertEq(#env.notifications, 1, "m-race notified once with current credentials")
end)

-- max_notifications_per_sync = 1 emits 1 summary targeting the plugin panel
runTest("max-notifications-per-sync-summary", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s70"),
	}, {
		config = { max_notifications_per_sync = 1 },
	})
	env.setJmapHandler(function()
		return changesOk("s71", { created = { makeEmail({ id = "e1" }), makeEmail({ id = "e2" }) } })
	end)

	local svc = createService(env.host)
	svc.init()

	assertEq(env.sharedState.inbox.status, "connected")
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
		return changesOk("s71")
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
		return changesOk(nextSyncState)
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
		return changesOk("s81", { created = { makeEmail({ id = "m-after" }) } })
	end)

	local svc = createService(env.host)
	svc.init()
	local saved = json.decode(env.files["/mock-data/state.json"])
	assertEq(#saved.notifiedIds, 2, "600 duplicate ids normalized to 1 before appending m-after")
	assertEq(saved.notifiedIds[1], "same-id", "deduplicated existing id preserved")
	assertEq(saved.notifiedIds[2], "m-after", "new notified id appended")
end)

-- Sync success preserves "retrying" status while sseRetry backoff is pending
runTest("sync-success-preserves-sse-retrying-status", function()
	local env = makeMockHost({
		["/mock-data/state.json"] = makePersistedState("s90"),
	})
	local nextState = "s90"
	env.setJmapHandler(function()
		return changesOk(nextState)
	end)

	local svc = createService(env.host)
	svc.init()
	env.getStream().close({ ok = true, status = 503 })
	assertEq(env.sharedState.inbox.status, "retrying", "SSE failure sets status to retrying")

	env.advanceMs(500)
	nextState = "s91"
	svc.onIpc("sync")
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "s91", "manual sync saves the new cursor")
	assertEq(env.sharedState.inbox.status, "retrying", "successful JMAP sync keeps retrying while SSE backoff is pending")

	env.advanceMs(2000)
	svc.update()
	assert(env.getStream() ~= nil, "SSE reopens after backoff")
	env.getStream().emitLine(": heartbeat")
	assertEq(env.sharedState.inbox.status, "connected", "healthy SSE traffic clears retrying to connected")
end)

-- unread list populates newest-first across bootstrap, delta (u+ug), and clears at 0
runTest("unread-emails-ordering-and-clear", function()
	local env = makeMockHost({})
	local phase = "bootstrap"
	env.setJmapHandler(function(firstMethod)
		if firstMethod == "Mailbox/get" then
			return jmapOk({
				{ "Mailbox/get", { list = { { id = "mb-inbox", name = "Inbox", role = "inbox" } } }, "mb" },
			})
		elseif firstMethod == "Email/query" and phase == "bootstrap" then
			return inboxPage(
				{ position = 0, queryState = "q1", ids = { "b-new", "b-old" }, total = 2 },
				"s100", "s100", {
					makeEmail({ id = "b-old", subject = "Older Boot" }),
					makeEmail({ id = "b-new", subject = "Newer Boot", from = { { name = "Newer" } } }),
				}
			)
		elseif firstMethod == "Email/changes" and phase == "delta" then
			local top = makeEmail({ id = "b-top" })
			return jmapOk({
				{ "Email/changes", { newState = "s101", hasMoreChanges = false, created = { "b-top" } }, "c" },
				{ "Email/get", { list = { top } }, "g" },
				{ "Email/query", { ids = { "b-top", "b-new" }, total = 2, position = 0 }, "u" },
				-- Email/get is free to return the messages in a different order.
				{ "Email/get", { list = { makeEmail({ id = "b-new" }), top } }, "ug" },
			})
		elseif firstMethod == "Email/changes" and phase == "clear" then
			return changesOk("s102")
		end
		error("unexpected method in ordering test: " .. tostring(firstMethod))
	end)

	local svc = createService(env.host)
	svc.init()

	assertEq(#env.sharedState.inbox.emails, 2, "bootstrap populated unread list")
	assertEq(env.sharedState.inbox.emails[1].id, "b-new", "bootstrap preserves Email/query newest-first order")
	assertEq(env.sharedState.inbox.emails[1].sender, "Newer", "formatted sender in unread list")
	assertEq(env.sharedState.inbox.emails[2].id, "b-old", "second unread item matches query order")

	phase = "delta"
	svc.onIpc("sync")
	assertEq(#env.sharedState.inbox.emails, 2, "delta u+ug updated unread list")
	assertEq(env.sharedState.inbox.emails[1].id, "b-top", "newest delta email placed first")
	assertEq(env.sharedState.inbox.emails[2].id, "b-new", "remaining unread item kept in query order")

	phase = "clear"
	svc.onIpc("sync")
	assertEq(#env.sharedState.inbox.emails, 0, "unread list cleared when unread total drops to 0")
end)

runTest("sse-auth-rejection-invalidates-the-in-flight-changes-page", function()
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s300") }, { deferHttp = true })
	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp()
	env.flushNextHttp(changesOk("s301", { more = true }))
	assertEq(env.pendingHttpCount(), 1)
	env.getStream().close({ ok = true, status = 401 })
	env.flushNextHttp(changesOk("stale"))
	assertEq(env.sharedState.inbox.status, "retrying")
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "s300")
	env.advanceMs(1999)
	svc.update()
	assertEq(env.pendingHttpCount(), 0)
	env.advanceMs(1)
	svc.update()
	env.flushNextHttp()
	env.setJmapHandler(function(_, payload)
		assertEq(payload.methodCalls[1][2].sinceState, "s300")
		return changesOk("s302")
	end)
	env.flushNextHttp()
	assertEq(env.sharedState.inbox.status, "connected")
	assert(env.getStream() ~= nil)
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "s302")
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
			return changesOk("s401", {
				created = { makeEmail({ id = "m-partial", subject = "Recovered after inboxId discovery" }) },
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
	assertEq(env.sharedState.inbox.status, "connected", "reaches connected after chained sync completes")
	local saved = json.decode(env.files["/mock-data/state.json"])
	assertEq(saved.inboxId, "mb-inbox", "persists discovered inboxId")
	assertEq(saved.emailState, "s401", "persists advanced emailState")
end)

runTest("poll-does-not-queue-another-sync-during-a-slow-request", function()
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s500") }, {
		deferHttp = true, config = { poll_fallback_seconds = 30 },
	})
	env.setJmapHandler(function()
		return changesOk("s500")
	end)
	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp()
	env.flushNextHttp()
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
		return changesOk(nextState)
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
			return changesOk("s701", { created = { makeEmail({ id = "m-exit", subject = "Should not notify" }) } })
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
	env.flushNextHttp(changesOk("s700"))

	env.host.state.set("mark_read_request", { generation = env.sharedState.inbox.generation, id = "m-resume" })
	assertEq(env.sharedState.inbox.markingIds["m-resume"], true, "mark-read marks row in flight")
	svc.onResume()
	assertEq(env.sharedState.inbox.markingIds["m-resume"], nil, "onResume clears in-flight marking state")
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
			return changesOk("s720", {
				unread = { makeEmail({ id = "m-acct-a", subject = "Account A secret" }) },
				total = 3,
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
	assertEq(env.sharedState.inbox.canWrite, true, "Account A starts writable")

	env.host.state.set("mark_read_request", { generation = env.sharedState.inbox.generation, id = "m-acct-a" })
	env.flushNextHttp()
	assertEq(env.sharedState.inbox.canWrite, false, "write 403 latches canWrite false")
	assert(env.sharedState.inbox.writeNotice ~= "", "write 403 sets notice")

	env.files["/mock-secrets/jmap-token-b"] = "jmap-acct-b\n"
	env.setConfigValue("token_file", "/mock-secrets/jmap-token-b")
	svc.onConfigChanged()
	assertEq(env.sharedState.inbox.count, nil, "onConfigChanged resets unread count to unknown (nil)")
	assertEq(#env.sharedState.inbox.emails, 0, "onConfigChanged clears previous unread list")
	assertEq(env.sharedState.inbox.canWrite, false, "onConfigChanged resets canWrite until new session loads")
	assertEq(env.sharedState.inbox.writeNotice, "", "onConfigChanged clears previous write_notice")
	local resetScreen = mountPanel(env.host)
	assert(resetScreen.text["Syncing inbox…"], "panel shows Syncing inbox… instead of caught up after account reset")

	env.flushNextHttp() -- new session for Account B
	assertEq(env.sharedState.inbox.canWrite, true, "new session re-initializes canWrite")
end)

-- Protocol parsers reject empty state strings and malformed JMAP responses
runTest("protocol-rejects-empty-state-and-malformed-responses", function()
	local emptyChanges, emptyChangesErr = protocol.parseEmailChangesResponse({
		{ "Email/changes", { newState = "", hasMoreChanges = false, created = {} }, "c" },
		{ "Email/get", { list = {} }, "g" },
	})
	assertEq(emptyChanges, nil, "parseEmailChangesResponse rejects empty newState")
	assert(emptyChangesErr ~= nil, "parseEmailChangesResponse returns error on empty newState")

	assertEq(protocol.parseUnreadPair({ { "Email/query", "not-a-table", "u" } }, 0, 25), nil)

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
		assertEq(env.sharedState.inbox.status, "invalid_config", "invalid session_url enters invalid_config: " .. url)
		for _, field in ipairs({ "apiUrl", "eventSourceUrl" }) do
			local session = json.decode(DEFAULT_SESSION_JSON)
			session[field] = url
			local discovered = makeMockHost({})
			discovered.setHttpHandler(function(req)
				assertEq(req.method, "GET", "no authenticated JMAP POST for " .. url)
				return { ok = true, status = 200, body = json.encode(session) }
			end)
			createService(discovered.host).init()
			assertEq(discovered.sharedState.inbox.status, "retrying")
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
	assertEq(env.sharedState.inbox.status, "retrying")
	assertEq(#env.notifications, 0)
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "before")
	result.notFound = { "b" }
	svc.onIpc("refresh")
	assertEq(#env.notifications, 1)
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "after")
end)

runTest("partial-unread-pair-does-not-mix-snapshots", function()
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") })
	local seen = false
	env.host.state.watch("inbox", function(snapshot)
		if snapshot.count then
			seen = true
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
	assertEq(env.sharedState.inbox.status, "connected")
	fail = true
	svc.onIpc("sync")
	assert(seen, "the last complete snapshot remains visible")
	assertEq(env.sharedState.inbox.status, "retrying", "failed unread pair must not report connected")
	assertEq(env.sharedState.inbox.statusDetail, "unread snapshot incomplete")
end)

runTest("bounded-unread-preview-on-bootstrap-and-expired-history", function()
	for _, serverLimit in ipairs({ 550, 10, 1 }) do
		local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState(nil, { "notified" }) })
		local state = "boot"
		local pages, returned = 0, 0
		env.setJmapHandler(function(method, payload)
			local calls = payload.methodCalls
			if method == "Email/changes" then
				assertEq(calls[1][2].sinceState, "boot")
				return jmapOk({ { "error", { type = "cannotCalculateChanges" }, "c" } })
			end
			local query, get = calls[#calls - 1], calls[#calls]
			assertEq(query[1], "Email/query")
			assertEq(get[1], "Email/get")
			assertEq(get[2]["#ids"].resultOf, query[3])
			assertEq(get[2]["#ids"].path, "/ids")
			local args = query[2]
			assert(args.calculateTotal and not args.sort[1].isAscending)
			assertEq(args.sort[1].property, "receivedAt")
			assertEq(args.position, returned)
			assert(args.position + args.limit <= 25, "only request IDs needed for the panel")
			if returned == 0 then
				assertEq(calls[2][1], "Email/get", "capture the state before querying unread")
				assertEq(calls[2][2]["#ids"].resultOf, calls[1][3])
			end
			pages += 1
			local ids = {}
			for i = 1, math.min(args.limit, serverLimit) do
				table.insert(ids, "m-" .. (returned + i))
			end
			local response = inboxPage({
				ids = ids, total = 550, position = returned, queryState = "stable",
			}, returned == 0 and state or nil, state)
			returned += #ids
			return response
		end)

		local svc = createService(env.host)
		for _, phase in ipairs({ "boot", "recovered" }) do
			pages, returned, state = 0, 0, phase
			if phase == "boot" then
				svc.init()
			else
				svc.onIpc("refresh")
			end
			assertEq(env.sharedState.inbox.status, "connected")
			assertEq(pages, math.ceil(25 / serverLimit), "stop at the visible window")
			assertEq(env.sharedState.inbox.count, 550)
			assertEq(#env.sharedState.inbox.emails, 25)
			assertEq(env.sharedState.inbox.emails[25].id, "m-25")
			assertEq(#env.notifications, 0)
			local saved = json.decode(env.files["/mock-data/state.json"])
			assertEq(saved.emailState, state)
			assertEq(table.concat(saved.notifiedIds, ","), "notified", "history retains only actual notifications")
		end
	end
end)

runTest("split-requests-keep-the-anchor-across-reauth-and-retry-the-preview", function()
	local session = json.decode(DEFAULT_SESSION_JSON)
	session.capabilities = { ["urn:ietf:params:jmap:core"] = { maxCallsInRequest = 3 } }
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState(nil) })
	local mail = makeEmail({ id = "new" })
	local phase = "boot"
	env.setHttpHandler(function(req)
		if req.method == "GET" then
			return { ok = true, status = 200, body = json.encode(session) }
		end
		local calls = json.decode(req.body).methodCalls
		assert(#calls <= 3, "honor maxCallsInRequest")
		local source, get = calls[1], calls[2]
		assertEq(get[2]["#ids"].resultOf, source[3])
		assertEq(get[2]["#ids"].name, source[1])
		if source[1] == "Email/changes" then
			local new = phase == "arrival"
			assertEq(source[2].sinceState, new and "s0" or "s1")
			return jmapOk({
				{ "Email/changes", { newState = "s1", created = new and { "new" } or {}, hasMoreChanges = false }, source[3] },
				{ "Email/get", { list = new and { mail } or {}, state = "s1" }, get[3] },
			})
		elseif not source[2].filter then
			assertEq(phase, "boot", "restarting after a 401 would suppress the arrival")
			return jmapOk({
				{ "Email/query", { ids = {}, position = 0, queryState = "q0" }, source[3] },
				{ "Email/get", { list = {}, state = "s0" }, get[3] },
			})
		elseif phase == "boot" then
			return { ok = true, status = 401, body = "" }
		elseif phase == "arrival" then
			return { ok = true, status = 503, body = "" }
		end
		return inboxPage({ ids = { "new" }, total = 1, position = 0, queryState = "q" }, nil, "s1")
	end)
	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.inbox.status, "retrying")
	phase = "arrival"
	env.advanceMs(2000)
	svc.update()
	assertEq(env.sharedState.inbox.status, "retrying")
	assertEq(env.sharedState.inbox.count, nil)
	assertEq(#env.notifications, 1)
	phase = "retry"
	env.advanceMs(5000)
	svc.update()
	assertEq(env.sharedState.inbox.status, "connected")
	assertEq(env.sharedState.inbox.count, 1)
	assertEq(#env.notifications, 1)
end)

runTest("bootstrap-suppresses-history-but-not-mail-created-during-the-scan", function()
	local env = makeMockHost({}, { config = { open_command = "mail-opener -- {id}" } })
	env.setJmapHandler(function(method, payload)
		if method == "Mailbox/get" then
			return jmapOk({ { "Mailbox/get", { list = { { role = "inbox", id = "mb-inbox" } } }, "mb" } })
		elseif method == "Email/query" then
			return inboxPage({ ids = { "new", "old" }, total = 2, position = 0, queryState = "q" }, "before", "during")
		end
		assertEq(payload.methodCalls[1][2].sinceState, "before")
		local arrival = makeEmail({ id = "new" })
		return changesOk("after", { created = { arrival }, unread = { arrival, makeEmail({ id = "old" }) } })
	end)
	local svc = createService(env.host)
	svc.init()
	assertEq(#env.notifications, 1)
	clickNotification(svc, env.notifications[1])
	assertEq(env.ranAsync[1][3], "new", "the notification opens the arrival during the scan")
	local saved = json.decode(env.files["/mock-data/state.json"])
	assertEq(saved.emailState, "after")
	assertEq(table.concat(saved.notifiedIds, ","), "new")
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
				return inboxPage({ ids = { "new" }, total = 1, position = 0, queryState = "q" }, before, "during")
			end
			error("unexpected method: " .. tostring(method))
		end)
		createService(env.host).init()
		assertEq(env.sharedState.inbox.status, "retrying")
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
				return inboxPage({ ids = { "a" }, position = 0, queryState = "q", total = 2 }, "before")
			end
			assertEq(step, 3, "stop on an inconsistent page")
			return inboxPage(second, nil, "before")
		end)
		createService(env.host).init()
		assertEq(env.sharedState.inbox.status, "retrying")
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
		return changesOk("s" .. page, { created = { makeEmail({ id = id }) }, more = page < 12 })
	end)
	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.inbox.status, "retrying", "follow-up cap enters retrying cleanly")
	assertEq(#env.notifications, 0)
	env.advanceMs(2000)
	svc.update()
	assertEq(page, 12)
	assertEq(env.sharedState.inbox.status, "connected")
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
		return fail and { ok = false } or changesOk("s0")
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
	assertEq(env.sharedState.inbox.status, "connected")
end)

runTest("lost-HTTP-callback-times-out-and-late-result-is-ignored", function()
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("start") }, { deferHttp = true })
	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp()
	env.advanceMs(60000)
	svc.update()
	assertEq(env.sharedState.inbox.status, "retrying")
	env.advanceMs(2000)
	svc.update()
	assertEq(env.pendingHttpCount(), 2)
	env.flushNextHttp({ ok = true, status = 401 })
	assertEq(env.pendingHttpCount(), 1)
	env.flushNextHttp(changesOk("recovered"))
	assertEq(env.sharedState.inbox.status, "connected")
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "recovered")
	env.host.state.set("mark_read_request", { generation = env.sharedState.inbox.generation, id = "m" })
	assertEq(env.sharedState.inbox.markingIds.m, true, "mark-read request marked in flight")
	env.advanceMs(60000)
	svc.update()
	assertEq(env.sharedState.inbox.markingIds.m, nil, "timed-out mark-read clears in-flight state")
	assertEq(env.sharedState.inbox.writeNotice, "Mark as read timed out", "timed-out mark-read publishes notice")
	assertEq(env.sharedState.inbox.canWrite, true, "timeout does not falsely latch read-only")
	assertEq(env.pendingHttpCount(), 2, "timeout triggers reconciliation sync alongside hung write")
	env.flushNextHttp({
		ok = true,
		status = 200,
		body = '{"methodResponses":[["Email/set",{"notUpdated":{"m":{"type":"forbidden"}}},"mr"]]}',
	})
	assertEq(env.sharedState.inbox.canWrite, true, "late response from timed-out write is ignored")
	env.flushNextHttp(changesOk("recovered"))
	assertEq(env.sharedState.inbox.writeNotice, "", "successful reconciliation sync clears transient timeout notice")
end)

runTest("SSE-heartbeat-extends-idle-deadline", function()
	local env = makeMockHost(
		{ ["/mock-data/state.json"] = makePersistedState("s") },
		{ config = { poll_fallback_seconds = 3600 } }
	)
	env.setJmapHandler(function()
		return changesOk("s")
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
	assertEq(env.sharedState.inbox.status, "retrying")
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
		return changesOk("updated")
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
			return changesOk("s0")
		end
		return jmapOk({
			{ "Email/set", { accountId = "other", updated = {} }, "mr" },
		})
	end)
	createService(env.host).init()
	env.host.state.set("mark_read_request", { generation = env.sharedState.inbox.generation, id = "same" })
	assertEq(env.sharedState.inbox.status, "connected", "wrong-account Email/set preserves session")
	assertEq(env.sharedState.inbox.canWrite, true, "wrong-account Email/set does not latch read-only")
	assertEq(env.sharedState.inbox.markingIds.same, nil, "wrong-account Email/set clears marking state")
	assert(
		string.find(env.sharedState.inbox.writeNotice, "unexpected JMAP response account", 1, true) ~= nil,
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
	env.host.state.watch("inbox", function(view)
		local row = view.emails[1]
		if row then
			local expected = if row.subject == "private A" then "alice@example.com" else "bob@example.com"
			assertEq(view.account, expected, "each published list belongs to the displayed account")
		end
	end)
	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp()
	local old = makeEmail({ id = "same", subject = "private A" })
	env.flushNextHttp(changesOk("s1", { created = { old } }))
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
	session.primaryAccounts["urn:ietf:params:jmap:mail"] = "uB"
	session.accounts.uB = { name = "bob@example.com" }
	env.flushNextHttp({ ok = true, status = 200, body = json.encode(session) })
	env.flushNextHttp(jmapOk({ { "Mailbox/get", { list = { { role = "inbox", id = "mb-inbox" } } }, "mb" } }))
	env.flushNextHttp(inboxPage({ ids = { "same" }, total = 1, position = 0, queryState = "q" }, "during"))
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
			local query = { ids = { "hist-1", "hist-2" }, total = 2, position = 0, queryState = "q" }
			if phase == "fail-changes" then
				return inboxPage(query, "s-before", "during")
			end
			return inboxPage(query, "s-settled")
		elseif method == "Email/changes" then
			assertEq(payload.methodCalls[1][2].sinceState, "s-before")
			return jmapOk({ { "error", { type = "cannotCalculateChanges" }, "c" } })
		end
		error("unexpected method: " .. tostring(method))
	end)
	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.inbox.status, "retrying")
	assertEq(env.files["/mock-data/state.json"], nil, "failed bootstrap reconciliation must not persist empty history")
	assertEq(#env.notifications, 0)

	phase = "settled"
	env.advanceMs(2000)
	svc.update()
	assertEq(env.sharedState.inbox.status, "connected")
	assertEq(#env.notifications, 0, "retry re-bootstraps silently without spamming history")
	local saved = json.decode(env.files["/mock-data/state.json"])
	assertEq(saved.emailState, "s-settled")
	assertEq(saved.notifiedIds, nil)
end)

runTest("zero-byte-state-file-recovers-via-bootstrap", function()
	local env = makeMockHost({ ["/mock-data/state.json"] = "" })
	env.setJmapHandler(function(method)
		if method == "Mailbox/get" then
			return jmapOk({ { "Mailbox/get", { list = { { role = "inbox", id = "mb-inbox" } } }, "mb" } })
		end
		return emptyInbox("s0")
	end)
	createService(env.host).init()
	assertEq(env.sharedState.inbox.status, "connected")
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
				return changesOk("s10", { unread = { m1 } })
			elseif phase == "after-m1" then
				return changesOk("s12", { created = { m2 } })
			elseif phase == "after-m2" then
				return changesOk("s14")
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
	assertEq(env.sharedState.inbox.canWrite, true)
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
	assertEq(next(env.sharedState.inbox.markingIds), nil, "pending writes empty after completion")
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
					return changesOk("s20", { unread = { m1 } })
				end
				return changesOk("s21", { created = { m2 }, unread = { m2, m1 } })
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
		assertEq(env.sharedState.inbox.status, "connected", tc.name .. ": status stays connected")
		assertEq(env.getStream(), streamBefore, tc.name .. ": SSE stream stays alive")
		assertEq(env.sharedState.inbox.count, 1, tc.name .. ": unread count preserved")
		assertEq(#env.sharedState.inbox.emails, 1, tc.name .. ": unread list preserved")
		assertEq(env.sharedState.inbox.canWrite, false, tc.name .. ": canWrite latched false")
		assert(env.sharedState.inbox.writeNotice ~= "", tc.name .. ": non-destructive notice set")
		assertEq(screen.clicks["mark-read-m1"], nil, tc.name .. ": mark-read button hidden in panel")
		assert(screen.text["Keep visible"], tc.name .. ": unread row stays visible in panel")
		assert(screen.text[env.sharedState.inbox.writeNotice], tc.name .. ": notice shown in panel")
		assertEq(next(env.sharedState.inbox.markingIds), nil, tc.name .. ": pending writes cleared")

		-- Extra request after latching issues zero HTTP calls.
		env.host.state.set("mark_read_request", { generation = env.sharedState.inbox.generation, id = "m1" })
		assertEq(setCalls, 1, tc.name .. ": latched read-only blocks further Email/set calls")

		-- Subsequent notifications continue normally without mark-read action, and read-only notice persists.
		svc.onIpc("sync")
		assertEq(#env.notifications, 1, tc.name .. ": notifications keep working after write refusal")
		assertEq(#env.notifications[1].options.actions, 1, tc.name .. ": latched read-only hides toast mark-read")
		assert(env.sharedState.inbox.writeNotice ~= "", tc.name .. ": read-only notice persists across sync")
	end

	-- Toast-triggered write 403 emits one informational notice toast while preserving session.
	local toastEnv = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s30") })
	toastEnv.setJmapHandler(function(method)
		if method == "Email/changes" then
			return changesOk("s31", { created = { makeEmail({ id = "m-toast", subject = "Toast mail" }) } })
		elseif method == "Email/set" then
			return { ok = true, status = 403, body = "" }
		end
		error("unexpected method: " .. tostring(method))
	end)
	local toastSvc = createService(toastEnv.host)
	toastSvc.init()
	assertEq(#toastEnv.notifications, 1)
	toastSvc.onNotificationAction("mark-read", toastEnv.notifications[1].options.context)
	assertEq(toastEnv.sharedState.inbox.status, "connected", "toast write 403 preserves session")
	assertEq(toastEnv.sharedState.inbox.canWrite, false, "toast write 403 latches canWrite false")
	assertEq(#toastEnv.notifications, 2, "toast write 403 emits non-destructive info notification")

	-- Transient HTTP 500 on Email/set does NOT latch read-only; HTTP 401 STILL invalidates auth.
	local errEnv = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s40") })
	local setStatus = 500
	errEnv.setJmapHandler(function(method)
		if method == "Email/changes" then
			return changesOk("s40")
		elseif method == "Email/set" then
			return { ok = true, status = setStatus, body = "" }
		end
		error("unexpected method: " .. tostring(method))
	end)
	local errSvc = createService(errEnv.host)
	errSvc.init()
	errEnv.host.state.set("mark_read_request", { generation = errEnv.sharedState.inbox.generation, id = "m500" })
	assertEq(errEnv.sharedState.inbox.status, "connected", "HTTP 500 on Email/set keeps session")
	assertEq(errEnv.sharedState.inbox.canWrite, true, "HTTP 500 on Email/set does NOT latch read-only")
	assert(errEnv.sharedState.inbox.writeNotice ~= "", "HTTP 500 surfaces transient error notice")

	setStatus = 401
	errEnv.host.state.set("mark_read_request", { generation = errEnv.sharedState.inbox.generation, id = "m401" })
	assertEq(errEnv.sharedState.inbox.status, "retrying", "HTTP 401 on Email/set invalidates auth and schedules recovery")
	assertEq(errEnv.getStream(), nil, "HTTP 401 on Email/set tears down SSE stream")
	assertEq(next(errEnv.sharedState.inbox.markingIds), nil, "HTTP 401 clears pending writes")
end)

-- Session accounts[id].isReadOnly = true sets canWrite = false and hides Mark as read everywhere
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
			return changesOk("s51", { created = { m } })
		elseif firstMethod == "Email/set" then
			setCalls += 1
			return { ok = true, status = 200, body = '{"methodResponses":[["Email/set",{"updated":{"m-ro":null}},"mr"]]}' }
		end
		error("unexpected method: " .. tostring(firstMethod))
	end)

	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.inbox.canWrite, false, "read-only session publishes canWrite = false")
	assertEq(#env.notifications, 1)
	assertEq(#env.notifications[1].options.actions, 1, "read-only session omits mark-read toast action")

	local screen = mountPanel(env.host)
	assert(screen.text["Read-only mail"], "unread mail shown in read-only session")
	assertEq(screen.clicks["mark-read-m-ro"], nil, "panel hides mark-read button when isReadOnly = true")

	svc.onNotificationAction("mark-read", env.notifications[1].options.context)
	assertEq(setCalls, 0, "read-only session ignores mark-read toast action")

	-- Switching to writable token re-initializes canWrite = true.
	isRo = false
	env.files["/mock-secrets/rw-token"] = "rw-secret\n"
	env.setConfigValue("token_file", "/mock-secrets/rw-token")
	svc.onConfigChanged()
	assertEq(env.sharedState.inbox.canWrite, true, "writable session publishes canWrite = true")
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
			return changesOk("s61", { created = { m1 }, unread = { m1, m2 } })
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
		local createdList = {}
		for i = (page - 1) * 10 + 1, page * 10 do
			local id = "e-" .. tostring(i)
			table.insert(createdList, makeEmail({ id = id, subject = "Msg " .. tostring(i) }))
		end
		return changesOk("s" .. tostring(page * 10), { created = createdList, total = page * 10, more = page < 3 })
	end)

	createService(env.host).init()
	assertEq(env.sharedState.inbox.status, "connected")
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
		return emptyInbox("s0")
	end)
	createService(passEnv.host).init()
	assertEq(passEnv.sharedState.inbox.status, "connected")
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
		return emptyInbox("s0")
	end)
	createService(basicPassEnv.host).init()
	assertEq(basicPassEnv.sharedState.inbox.status, "connected")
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
		assertEq(badEnv.sharedState.inbox.status, "invalid_config")
		assertEq(badEnv.httpCalls(), 0)
	end

	-- Bearer token_file with space on line 1 is rejected before sending HTTP.
	local badFileEnv = makeMockHost({ [DEFAULT_TOKEN_PATH] = "bad bearer token\n" })
	createService(badFileEnv.host).init()
	assertEq(badFileEnv.sharedState.inbox.status, "retrying")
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
		return emptyInbox("s0")
	end)
	local retrySvc = createService(retryEnv.host)
	retrySvc.init()
	assertEq(seenAuth[1], "Authorization: Bearer first-tok")
	retryEnv.setTokenFileContent("second-tok\n")
	failSession = false
	retryEnv.advanceMs(2000)
	retrySvc.update()
	assertEq(seenAuth[2], "Authorization: Bearer second-tok", "reloads token_file after non-401 session failure")
	assertEq(retryEnv.sharedState.inbox.status, "connected")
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
			return changesOk("s-v1")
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
		return emptyInbox("s-other")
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
	env.flushNextHttp(changesOk("s10"))
	assertEq(env.sharedState.inbox.status, "connected")

	-- Start a manual sync, then 10s later start an independent mark-read.
	svc.onIpc("sync")
	env.advanceMs(10000)
	env.host.state.set("mark_read_request", { generation = env.sharedState.inbox.generation, id = "m-keep" })
	assertEq(env.pendingHttpCount(), 2, "sync and mark-read both in flight")

	-- Sync hits 60s timeout at +50s while mark-read still has 10s left.
	env.advanceMs(50000)
	svc.update()
	assertEq(env.sharedState.inbox.status, "retrying", "sync timed out")
	assertEq(env.sharedState.inbox.markingIds["m-keep"], true, "sync timeout does NOT clear in-flight mark-read")

	-- Drop hung sync callback, then let mark-read succeed!
	env.flushNextHttp({ ok = false, status = 0, body = "" }) -- stale sync
	env.flushNextHttp({
		ok = true,
		status = 200,
		body = '{"methodResponses":[["Email/set",{"updated":{"m-keep":null}},"mr"]]}',
	})
	assertEq(env.sharedState.inbox.markingIds["m-keep"], nil, "mark-read completed normally despite earlier sync timeout")
	env.flushNextHttp(changesOk("s11")) -- reconciliation sync triggered by mark-read success
	assertEq(env.sharedState.inbox.status, "connected")

	-- Now test a timed-out mark-read whose late response is HTTP 401: must NOT kill live session!
	local streamBefore = env.getStream()
	env.host.state.set("mark_read_request", { generation = env.sharedState.inbox.generation, id = "m-stale401" })
	env.advanceMs(60000)
	svc.update()
	assertEq(env.sharedState.inbox.markingIds["m-stale401"], nil, "mark-read timed out")
	env.flushNextHttp({ ok = true, status = 401, body = "" }) -- late 401 from timed-out write
	assertEq(env.sharedState.inbox.status, "connected", "late 401 from timed-out write must NOT kill live session")
	assertEq(env.getStream(), streamBefore, "SSE stream stays alive after stale write 401")
	env.flushNextHttp(changesOk("s11")) -- reconciliation sync queued by timeout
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
	env.flushNextHttp(changesOk("s21", {
			created = { makeEmail({ id = "a" }), makeEmail({ id = "b" }), makeEmail({ id = "c" }) },
		}))
	assertEq(#env.notifications, 3)

	svc.onNotificationAction("mark-read", env.notifications[1].options.context)
	svc.onNotificationAction("mark-read", env.notifications[2].options.context)
	svc.onNotificationAction("mark-read", env.notifications[3].options.context)
	assertEq(env.pendingHttpCount(), 3)

	env.flushNextHttp({ ok = true, status = 403, body = "" }) -- a -> latches read-only, 1 toast
	assertEq(env.sharedState.inbox.canWrite, false)
	local notice = env.sharedState.inbox.writeNotice
	assertEq(#env.notifications, 4, "first toast 403 emits one info notification")

	env.flushNextHttp({ ok = true, status = 403, body = "" }) -- b -> duplicate 403 must NOT emit second toast
	assertEq(#env.notifications, 4, "second concurrent 403 suppresses duplicate info toast")

	env.flushNextHttp({ ok = true, status = 500, body = "" }) -- c -> transient 500 must NOT overwrite read-only notice
	assertEq(env.sharedState.inbox.writeNotice, notice, "sibling 500 preserves read-only notice")

	-- Uncertain failures (network disconnect status 0, serverPartialFail) trigger reconciliation sync; queue busy does not.
	local uncEnv = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s30") })
	local mode = "neterr"
	local syncCount = 0
	uncEnv.setJmapHandler(function(method)
		if method == "Email/changes" then
			syncCount += 1
			return changesOk("s30")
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
	uncEnv.host.state.set("mark_read_request", { generation = uncEnv.sharedState.inbox.generation, id = "u1" })
	assertEq(syncCount, syncsBefore + 1, "in-transit network error reconciles via sync")

	mode = "partial"
	uncEnv.host.state.set("mark_read_request", { generation = uncEnv.sharedState.inbox.generation, id = "u2" })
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
		return changesOk(nextState)
	end)
	local svc = createService(env.host)
	svc.init()
	env.getStream().close({ ok = true, status = 503 })
	assertEq(syncCalls, 1)

	env.advanceMs(2000)
	svc.update()
	local callsBeforeRecover = syncCalls
	nextState = "s1"
	env.getStream().emitLine("event: state")
	assertEq(syncCalls, callsBeforeRecover, "unterminated event: line does not trigger recovery sync")
	env.getStream().emitLine('data: {"changed":{"u1234":{"Email":"s1"}}}')
	env.getStream().emitLine("")
	assertEq(syncCalls, callsBeforeRecover + 1, "recovery via StateChange runs exactly one catch-up sync")
	assertEq(env.sharedState.inbox.status, "connected")
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "s1")
end)

runTest("panel-keys-and-service-reload-generation", function()
	-- Reloaded service bumps generation from shared inbox state so stale pre-reload toasts are ignored.
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") })
	env.host.state.set("inbox", { generation = 7, count = 1, emails = {} })
	env.setJmapHandler(function()
		return changesOk("s0", { unread = { makeEmail({ id = "m1", subject = "One" }) }, total = 5 })
	end)
	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.inbox.generation, 8, "reloaded service increments existing generation")
	svc.onNotificationAction("default", "7:email:m1")
	assertEq(#env.toggledPanels, 0, "pre-reload toast generation is ignored")

	-- Panel keys scroll by generation and keys conditional banner/footer with explicit textAlign/maxLines.
	local inbox = table.clone(env.sharedState.inbox)
	inbox.writeNotice = "Read-only notice"
	env.host.state.set("inbox", inbox)
	local screen = mountPanel(env.host)
	assert(screen.nodes["inbox-list-8"] ~= nil, "scroll key scoped by inbox generation")
	assertEq(screen.nodes["status-banner"].props.textAlign, "start", "status banner sets explicit textAlign")
	assertEq(screen.nodes["status-banner"].props.maxLines, 2, "status banner sets explicit maxLines")
	assertEq(screen.nodes["more-unread-footer"].props.textAlign, "center", "footer sets explicit textAlign")
	assertEq(screen.nodes["more-unread-footer"].props.maxLines, 1, "footer sets explicit maxLines")
end)

runTest("expired-history-ignores-old-mail-entering-the-preview", function()
	for _, withArrival in ipairs({ false, true }) do
		local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("stale") })
		local arrival = makeEmail({ id = "fresh", subject = "Arrived during recovery" })
		env.setJmapHandler(function(method, payload)
			if method == "Email/query" then
				-- The previous top message is now read and an older one has slid into view.
				local ids = {}
				for i = 2, 26 do
					table.insert(ids, "m-" .. i)
				end
				return inboxPage({ ids = ids, total = 500, position = 0, queryState = "q" },
					"before", withArrival and "during" or "before")
			end
			local since = payload.methodCalls[1][2].sinceState
			if since == "stale" then
				return jmapOk({ { "error", { type = "cannotCalculateChanges" }, "c" } })
			end
			assertEq(since, "before")
			return changesOk("after", { created = { arrival }, total = 501 })
		end)
		createService(env.host).init()
		assertEq(env.sharedState.inbox.status, "connected")
		if withArrival then
			assertEq(#env.notifications, 1)
			assertEq(env.notifications[1].body, "Arrived during recovery")
			assertEq(env.sharedState.inbox.count, 501)
		else
			assertEq(#env.notifications, 0)
			assertEq(env.sharedState.inbox.emails[1].id, "m-2")
			assertEq(env.sharedState.inbox.count, 500)
		end
	end
end)

-- Partial unread snapshot failure notifies and advances cursor, marks retrying, and recovers without duplicates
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
			return changesOk("s1", { unread = { emailA } })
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
		return changesOk("s2", { unread = { emailB, emailA } })
	end)

	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.inbox.status, "connected")
	assertEq(env.sharedState.inbox.count, 1)
	assertEq(env.sharedState.inbox.emails[1].id, "a")
	assertEq(#env.notifications, 0)

	svc.onIpc("sync")
	assertEq(#env.notifications, 1, "confirmed new email notifies immediately despite failed ug")
	assertEq(env.notifications[1].body, "Second")
	assertEq(env.sharedState.inbox.status, "retrying", "stale unread snapshot must not display connected")
	assertEq(env.sharedState.inbox.statusDetail, "unread snapshot incomplete")
	assertEq(env.sharedState.inbox.count, 1, "previous unread snapshot preserved without mixing")
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "s2", "cursor committed")

	env.advanceMs(2000)
	svc.update()
	assertEq(env.sharedState.inbox.status, "connected", "recovers to connected on retry")
	assertEq(env.sharedState.inbox.statusDetail, "")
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
	assertEq(coldEnv.sharedState.inbox.status, "offline")
	assertEq(coldEnv.sharedState.inbox.canWrite, false)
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
		return changesOk("s1", { unread = { emailOne } })
	end)
	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.inbox.status, "connected")
	assertEq(env.sharedState.inbox.canWrite, true)
	local opens1, stops1 = env.streamStats()
	assertEq(opens1, 1)
	assertEq(stops1, 0)
	local callsBeforeOffline = env.httpCalls()

	env.setSettingValue("shell.offline_mode", true)
	svc.onConfigChanged()
	assertEq(env.sharedState.inbox.status, "offline")
	assertEq(env.sharedState.inbox.statusDetail, "")
	assertEq(env.sharedState.inbox.canWrite, false, "mark-as-read disabled while offline")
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
	})
	svc.onSuspend()
	assertEq(env.sharedState.inbox.status, "suspended")
	svc.onResume()
	assertEq(env.sharedState.inbox.status, "offline", "resume stays offline when shell.offline_mode is still true")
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
	assertEq(env.sharedState.inbox.status, "connected")
	assertEq(env.sharedState.inbox.canWrite, true, "writes restored on reconnect")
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
		return changesOk("s1", { created = { emailOne } })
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

-- An expired change chain is independent of the following recovery.
runTest("expired-history-mid-pagination-allows-state-token-reuse", function()
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") })
	local changesCall = 0
	env.setJmapHandler(function(method, payload)
		if method == "Email/changes" then
			changesCall += 1
			local since = payload.methodCalls[1][2].sinceState
			if changesCall == 1 then
				assertEq(since, "s0")
				return changesOk("s1", { more = true })
			elseif changesCall == 2 then
				assertEq(since, "s1")
				return jmapOk({ { "error", { type = "cannotCalculateChanges" }, "c" } })
			elseif changesCall == 3 then
				assertEq(since, "s-reset")
				return changesOk("s1", { more = true })
			end
			assertEq(since, "s1")
			return changesOk("s2")
		elseif method == "Email/query" then
			return inboxPage({ ids = { "old-1" }, total = 1, position = 0, queryState = "q1" }, "s-reset", "s-during")
		end
		error("unexpected method: " .. tostring(method))
	end)
	createService(env.host).init()
	assertEq(env.sharedState.inbox.status, "connected", "reused state token after history reset must not trip loop guard")
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "s2")
end)

runTest("failed-preview-preserves-the-anchor-for-arrivals-during-retry", function()
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s-stale") })
	local scans = 0
	env.setJmapHandler(function(method, payload)
		if method == "Email/changes" then
			local since = payload.methodCalls[1][2].sinceState
			if since == "s-stale" then
				return jmapOk({ { "error", { type = "cannotCalculateChanges" }, "c" } })
			end
			assertEq(since, "s-anchor", "retry reuses pre-scan anchor instead of re-scanning and suppressing arrival")
			local arrived = makeEmail({ id = "m-during-retry", subject = "Arrived during retry" })
			local oldMail = makeEmail({ id = "m-old", subject = "Old" })
			return changesOk("s-done", { created = { arrived }, unread = { arrived, oldMail } })
		elseif method == "Email/query" then
			scans += 1
			assertEq(scans, 1, "one anchor survives a failed unread get")
			return jmapOk({
				{ "Email/get", { state = "s-anchor" }, "before" },
				{ "Email/query", { ids = { "m-old" }, total = 1, position = 0, queryState = "q1" }, "u" },
				{ "error", { type = "serverFail" }, "ug" },
			})
		end
		error("unexpected method: " .. tostring(method))
	end)
	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.inbox.status, "retrying")
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "s-stale", "cursor stays unadvanced on disk")
	assertEq(#env.notifications, 0)

	env.advanceMs(2000)
	svc.update()
	assertEq(env.sharedState.inbox.status, "connected")
	assertEq(#env.notifications, 1, "arrival during transient recovery failure still notifies")
	assertEq(env.notifications[1].body, "Arrived during retry")
	local saved = json.decode(env.files["/mock-data/state.json"])
	assertEq(saved.emailState, "s-done")
	assertEq(table.concat(saved.notifiedIds, ","), "m-during-retry")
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
		return changesOk("s2", { unread = { email2, email1 } })
	end)

	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp() -- session
	-- Queue a pending sync while syncStep 1 is in flight (simulating concurrent SSE push).
	svc.onIpc("sync")
	env.flushNextHttp() -- syncStep 1 completes with contradictory u; pending follow-up queues syncStep 2 immediately
	assertEq(#env.notifications, 1)
	assertEq(env.sharedState.inbox.status, "retrying", "status shows retrying during follow-up after failed snapshot")
	assertEq(env.pendingHttpCount(), 1, "pending follow-up sync was not dropped by snapshot failure")

	env.flushNextHttp() -- syncStep 2 also fails ug -> arms syncRetry (2s)
	assertEq(#env.notifications, 2)
	assertEq(env.sharedState.inbox.status, "retrying")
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
	assertEq(env.sharedState.inbox.status, "connected")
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
			return changesOk("s2", { created = { lateMail }, unread = { lateMail, emailOne } })
		end
		return changesOk("s1", { unread = { emailOne } })
	end)

	local svc = createService(env.host)
	svc.init()
	env.flushNextHttp() -- session
	env.flushNextHttp() -- initial sync
	assertEq(env.sharedState.inbox.status, "connected")
	assertEq(env.sharedState.inbox.canWrite, true)

	-- Transient write failure sets write_notice; onSuspend clears write_notice and disables canWrite.
	mode = "write-500"
	env.host.state.set("mark_read_request", { id = "m1", generation = env.sharedState.inbox.generation })
	env.flushNextHttp()
	assert(env.sharedState.inbox.writeNotice ~= "", "transient write error surfaced")
	svc.onSuspend()
	assertEq(env.sharedState.inbox.status, "suspended")
	assertEq(env.sharedState.inbox.canWrite, false, "writes disabled while suspended")
	assertEq(env.sharedState.inbox.writeNotice, "", "transient write error cleared on suspend")
	svc.onResume()
	assertEq(env.sharedState.inbox.status, "resuming")
	env.flushNextHttp()
	assertEq(env.sharedState.inbox.status, "connected")

	-- Going offline while a sync and mark-read are in flight drops both late responses cleanly.
	mode = "late-sync"
	svc.onIpc("sync")
	env.host.state.set("mark_read_request", { id = "m1", generation = env.sharedState.inbox.generation })
	assertEq(env.pendingHttpCount(), 2)
	env.setSettingValue("shell.offline_mode", true)
	svc.onConfigChanged()
	assertEq(env.sharedState.inbox.status, "offline")
	env.flushNextHttp() -- late sync 200
	env.flushNextHttp() -- late mark-read 403
	assertEq(#env.notifications, 0, "late in-flight sync dropped after going offline")
	assertEq(env.sharedState.inbox.writeNotice, "", "late mark-read 403 did not latch read-only after going offline")

	-- Display/opener-only config edit while online or offline does not queue sync or wipe state.
	local callsBeforeDisplayEdit = env.httpCalls()
	env.setConfigValue("account_label", "Work")
	svc.onConfigChanged()
	assertEq(env.sharedState.inbox.account, "Work")
	assertEq(env.httpCalls(), callsBeforeDisplayEdit, "display-only edit queues zero HTTP calls")

	-- Coming back online enters resuming (not premature connected) until catch-up finishes.
	mode = "init"
	env.setSettingValue("shell.offline_mode", false)
	svc.onConfigChanged()
	assertEq(env.sharedState.inbox.status, "resuming", "offline->online transitions through resuming before connected")
	assertEq(env.pendingHttpCount(), 1)

	-- Auth change during resuming resets phase so new account shows starting rather than resuming.
	env.setConfigValue("session_url", "https://mail2.example.com/jmap/session")
	svc.onConfigChanged()
	assertEq(env.sharedState.inbox.status, "starting", "auth change during resuming resets status to starting")
	env.flushNextHttp() -- drop old/new session cleanly
	env.flushNextHttp() -- initial sync on new account

	-- Panel paused empty state (0 unread offline) never claims "Inbox is caught up" and guards onSyncClicked.
	env.host.state.set("inbox", { generation = 99, status = "offline", count = 0, emails = {} })
	local pausedScreen = mountPanel(env.host)
	assertEq(pausedScreen.labels["0 unread · offline"] ~= nil, true, "subtitle shows cached 0 unread · offline")
	assertEq(pausedScreen.labels["Offline"] ~= nil, true)
	assertEq(pausedScreen.labels["Sync paused while offline mode is enabled"] ~= nil, true)
	assertEq(pausedScreen.labels["Inbox is caught up"], nil, "never claims caught up while offline")
	local syncBefore = env.sharedState.sync_requested_at
	pausedScreen.view.onSyncClicked()
	assertEq(env.sharedState.sync_requested_at, syncBefore, "panel onSyncClicked is a no-op while offline")
end)

-- Noctalia aborts a callback that throws or exceeds its CPU budget. The sync must retry from
-- the committed cursor instead of blocking later syncs, without repeating delivered toasts.
runTest("interrupted-sync-callback-recovers-without-duplicate-toasts", function()
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") }, { deferHttp = true })
	local arrived = false
	env.setJmapHandler(function()
		if not arrived then
			return changesOk("s0")
		end
		return changesOk("s1", {
			created = {
				makeEmail({ id = "a", subject = "a", receivedAt = "2026-12-01T10:00:00Z" }),
				makeEmail({ id = "b", subject = "b", receivedAt = "2026-12-01T10:01:00Z" }),
			},
		})
	end)
	local svc = createService(env.host)
	svc.init()
	for _ = 1, 2 do -- session, then Email/changes, each at the host's HTTP time limit
		env.advanceMs(30000)
		svc.update()
		assertEq(env.sharedState.inbox.status, "starting", "each request restarts the interruption deadline")
		env.flushNextHttp()
	end
	assertEq(env.sharedState.inbox.status, "connected")

	arrived = true
	svc.onIpc("sync")
	local notify = env.host.notify
	env.host.notify = function(title, body, options)
		if body == "b" then
			error("call budget exceeded")
		end
		notify(title, body, options)
	end
	assertEq(pcall(env.flushNextHttp), false, "the host aborts the callback at the second toast")
	env.host.notify = notify

	env.advanceMs(59999)
	svc.update()
	assertEq(env.pendingHttpCount(), 0, "no retry before the interruption deadline")
	env.advanceMs(1)
	svc.update()
	assertEq(env.sharedState.inbox.status, "retrying", "surfaces the interrupted sync instead of staying connected")
	env.advanceMs(2000)
	svc.update()
	env.flushNextHttp()
	assertEq(env.sharedState.inbox.status, "connected")
	assertEq(#env.notifications, 2, "each new email notifies once across the interruption")
	assertEq(env.notifications[2].body, "b")
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "s1")
end)

-- NTP stepping the wall clock backward (or a monotonic clock starting at 0) never stalls timers.
runTest("wall-clock-backward-step-does-not-stall-retries", function()
	local env = makeMockHost(
		{ ["/mock-data/state.json"] = makePersistedState("s0") },
		{ initialMonotonicMs = 0 }
	)
	local failSync = true
	env.setJmapHandler(function()
		if failSync then
			return { ok = false, status = 0, body = "" }
		end
		return changesOk("s1")
	end)
	local svc = createService(env.host)
	svc.init()
	assertEq(env.sharedState.inbox.status, "retrying")

	-- Simulate a 9-hour backward NTP jump right after backoff was scheduled.
	env.stepWallClockMs(-9 * 3600 * 1000)
	failSync = false
	env.advanceMs(1999)
	svc.update()
	assertEq(env.sharedState.inbox.status, "retrying", "backoff still waits for 2s monotonic elapsed")
	env.advanceMs(1)
	svc.update()
	assertEq(env.sharedState.inbox.status, "connected", "retry fires on monotonic clock despite wall-clock jump")
	assertEq(json.decode(env.files["/mock-data/state.json"]).emailState, "s1")
end)

-- Late line/close events from a stopped SSE stream must never corrupt active state or trigger auth errors.
runTest("stale-stream-events-ignored-after-stop", function()
	local env = makeMockHost({ ["/mock-data/state.json"] = makePersistedState("s0") })
	local captured = {}
	local baseHttpStream = env.host.httpStream
	env.host.httpStream = function(req, onLine, onClose)
		table.insert(captured, { onLine = onLine, onClose = onClose })
		return baseHttpStream(req, onLine, onClose)
	end
	env.setJmapHandler(function()
		return changesOk("s0")
	end)
	local svc = createService(env.host)
	svc.init()
	assertEq(#captured, 1)
	assertEq(env.sharedState.inbox.status, "connected")

	-- Suspend stops stream #1, resume opens stream #2.
	svc.onSuspend()
	captured[1].onClose({ status = 401 })
	assertEq(env.sharedState.inbox.status, "suspended", "late 401 from stopped stream ignored while suspended")

	svc.onResume()
	assertEq(#captured, 2)
	assertEq(env.sharedState.inbox.status, "connected")

	-- Late line and close from stream #1 must not disturb stream #2 or schedule a retry.
	local callsBefore = env.httpCalls()
	captured[1].onLine('data: {"changed":{"u1234":{"Email":"s999"}}}')
	captured[1].onLine("")
	captured[1].onClose({ status = 503 })
	assertEq(env.httpCalls(), callsBefore, "late frame from stopped stream triggers no sync")
	assertEq(env.sharedState.inbox.status, "connected", "late 503 from stopped stream keeps active stream connected")
end)

print("JMAP_MAIL_LUAU_TESTS_PASSED")
