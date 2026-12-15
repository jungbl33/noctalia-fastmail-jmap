--!nonstrict

local P = {}

P.PANEL_ID = "jungbl33/jmap-mail-notifier:inbox-panel"
P.LOG_PREFIX = "[jmap-mail-notifier] "
P.DEFAULT_TITLE = "JMAP Mail Notifier"
P.MAX_INBOX_ITEMS = 25

local JMAP_CORE = "urn:ietf:params:jmap:core"
local JMAP_MAIL = "urn:ietf:params:jmap:mail"
local MAX_SSE_EVENT_BYTES = 65536
local MAX_EMAIL_GET_IDS = 100
local EMAIL_PROPERTIES = { "id", "subject", "from", "preview", "receivedAt", "mailboxIds", "keywords" }

function P.trim(s)
	if type(s) ~= "string" then
		return ""
	end
	local first = string.find(s, "%S")
	if first == nil then
		return ""
	end
	local last = #s
	while last > first and string.match(s, "^%s", last) do
		last -= 1
	end
	return string.sub(s, first, last)
end

local function collapseWhitespace(s)
	if type(s) ~= "string" then
		return ""
	end
	return P.trim(string.gsub(s, "%s+", " "))
end

function P.nonEmptyString(v)
	if type(v) == "string" and v ~= "" then
		return v
	end
	return nil
end

function P.isId(value)
	return type(value) == "string" and #value <= 255 and string.match(value, "^[A-Za-z0-9_%-]+$") ~= nil
end

-- Extract the first non-blank line from a token file (pass(1)-style files store
-- metadata on subsequent lines, and newlines must never enter HTTP headers).
function P.parseSecretLine(raw)
	if type(raw) ~= "string" then
		return nil
	end
	return P.nonEmptyString(P.trim(string.match(raw, "^%s*([^\r\n]*)")))
end

-- Split first so the message ID can only become data in an existing argument.
local function splitCommand(command)
	local argv, token, quote = {}, nil, nil
	local i = 1
	while i <= #command do
		local c = string.sub(command, i, i)
		if not quote and (c == " " or c == "\t") then
			if token then
				table.insert(argv, table.concat(token))
				token = nil
			end
		elseif c == quote then
			quote = nil
		elseif not quote and (c == "'" or c == '"') then
			quote = c
			token = token or {} -- Empty quoted arguments count.
		else
			if quote == '"' and c == "\\" then
				local nextChar = string.sub(command, i + 1, i + 1)
				if nextChar == '"' or nextChar == "\\" then
					c = nextChar
					i += 1
				end
			end
			token = token or {}
			table.insert(token, c)
		end
		i += 1
	end
	if quote then
		return nil
	end
	if token then
		table.insert(argv, table.concat(token))
	end
	return argv
end

local function validWebmailUrl(url)
	-- A fragment may route within webmail. Validate the authority before
	-- substitution so an email ID can never choose a host or port.
	local base = string.match(url, "^([^#]+)#[^%s%c\\]*$") or url
	local withoutId = string.gsub(url, "{id}", "")
	return P.isHttpsUrl(base) and not string.find(withoutId, "[{}]")
end

function P.parseOpenCommand(command, emailId)
	if type(command) ~= "string" or string.find(command, "[\0-\8\10-\31\127]") then
		return nil
	end
	if emailId ~= nil and not P.isId(emailId) then
		return nil
	end
	local argv = splitCommand(command)
	if not argv or P.trim(argv[1]) == "" then
		return nil
	end
	local program = argv[1]
	if string.match(program, "^%a[%w+%.%-]*:") then
		if #argv ~= 1 or not string.match(program, "^https://") then
			return nil
		end
		argv = { "xdg-open", program }
	elseif string.find(program, "{id}", 1, true) then
		return nil
	end

	for index = 2, #argv do
		local arg = argv[index]
		local value = string.match(arg, "^%-%-?[%w_%-]+=(.*)$") or arg
		if string.find(value, "://", 1, true) and not validWebmailUrl(value) then
			return nil
		end
		if string.find(arg, "{id}", 1, true) then
			if not emailId then
				return nil
			end
			argv[index] = string.gsub(arg, "{id}", emailId)
		end
	end
	return argv
end

local function resolveOpenArgv(host, id)
	if id ~= nil then
		local messageCmd = host.getConfig("open_message_command")
		if messageCmd ~= nil and (type(messageCmd) ~= "string" or string.find(messageCmd, "[^ \t]")) then
			return P.parseOpenCommand(messageCmd, id)
		end
	end
	return P.parseOpenCommand(host.getConfig("open_command"), id)
end

function P.hasOpenCommand(host)
	return resolveOpenArgv(host, "0") ~= nil
end

function P.canOpenInbox(host)
	return resolveOpenArgv(host, nil) ~= nil
end

function P.openInClient(host, id)
	local argv = resolveOpenArgv(host, id)
	if argv == nil then
		return false
	end
	if host.runAsync(argv) == true then
		return true
	end
	host.log(P.LOG_PREFIX .. "external open command refused")
	return false
end

local function validIpv6(address)
	local compressed = string.find(address, "::", 1, true)
	if
		string.find(address, ":::", 1, true)
		or (compressed and string.find(address, "::", compressed + 2, true))
		or string.match(address, "^:[^:]")
		or string.match(address, "[^:]:$")
	then
		return false
	end
	local groups = 0
	for group in string.gmatch(address, "[^:]+") do
		if #group > 4 or not string.match(group, "^%x+$") then
			return false
		end
		groups += 1
	end
	return (compressed ~= nil and groups < 8) or (compressed == nil and groups == 8)
end

-- Reject userinfo, escapes and ambiguous separators before handing credentials
-- to HTTP. Allow a numeric port on DNS names and IP literals.
function P.isHttpsUrl(url)
	if type(url) ~= "string" or string.find(url, "[%s%c\\#]") then
		return false
	end
	local authority = string.match(url, "^https://([^/?]+)")
	if not authority then
		return false
	end
	local name, port = string.match(authority, "^(.+):(%d+)$")
	if port and (tonumber(port) < 1 or tonumber(port) > 65535) then
		return false
	end
	name = name or authority
	local literal = string.match(name, "^%[(.+)%]$")
	if literal then
		return validIpv6(literal)
	end
	if
		#name > 253
		or string.find(name, "[^A-Za-z0-9.%-]")
		or string.find(name, "..", 1, true)
		or string.sub(name, 1, 1) == "."
	then
		return false
	end
	for label in string.gmatch(name, "[^.]+") do
		if #label > 63 or string.sub(label, 1, 1) == "-" or string.sub(label, -1) == "-" then
			return false
		end
	end
	return true
end

function P.parseIsoTimestamp(iso)
	if type(iso) ~= "string" then
		return nil
	end
	local y, m, d, hh, mm, ss, rest =
		string.match(iso, "^(%d%d%d%d)%-(%d%d)%-(%d%d)[Tt ](%d%d):(%d%d):(%d%d)(.*)$")
	if y == nil then
		return nil
	end
	local suffix = string.gsub(rest, "^%.%d+", "")
	local offsetSec = 0
	if suffix ~= "" and suffix ~= "Z" and suffix ~= "z" then
		local sign, zh, zm = string.match(suffix, "^([%+%-])(%d%d):?(%d%d)$")
		if not sign or tonumber(zh) > 23 or tonumber(zm) > 59 then
			return nil
		end
		offsetSec = (tonumber(zh) * 3600 + tonumber(zm) * 60) * (sign == "+" and 1 or -1)
	end
	local hour, min, sec = tonumber(hh), tonumber(mm), tonumber(ss)
	if hour > 23 or min > 59 or sec > 60 then
		return nil
	end
	-- Luau os.time uses UTC and normalizes invalid dates such as February 30.
	local midnight = os.time({ year = tonumber(y), month = tonumber(m), day = tonumber(d), hour = 0 })
	if not midnight or os.date("!%Y-%m-%d", midnight) ~= string.sub(iso, 1, 10) then
		return nil
	end
	return midnight + hour * 3600 + min * 60 + sec - offsetSec
end

local function sanitizeUtf8(s)
	local out = {}
	local i = 1
	local len = #s
	while i <= len do
		local validCount, errPos = utf8.len(s, i)
		if validCount ~= nil then
			table.insert(out, string.sub(s, i))
			break
		end
		if errPos > i then
			table.insert(out, string.sub(s, i, errPos - 1))
		end
		table.insert(out, "?")
		i = errPos + 1
	end
	return table.concat(out)
end

function P.truncate(s, maxLen)
	if type(s) ~= "string" or maxLen <= 0 then
		return ""
	end
	local charCount = utf8.len(s)
	if not charCount then
		s = sanitizeUtf8(s)
		charCount = utf8.len(s)
	end
	if charCount <= maxLen then
		return s
	end
	local suffix = if maxLen > 3 then "..." else ""
	local endByte = utf8.offset(s, maxLen - #suffix + 1)
	return string.sub(s, 1, endByte - 1) .. suffix
end

function P.expandEventSourceUrl(templateUrl, pingSeconds): string?
	if type(templateUrl) ~= "string" or templateUrl == "" then
		return nil
	end
	local params = {
		types = "Email",
		closeafter = "no",
		ping = tostring(pingSeconds or 300),
	}
	local expanded = string.gsub(templateUrl, "{([?&])([%w_,]+)}", function(op, varList)
		local parts = {}
		for name in string.gmatch(varList, "[^,]+") do
			local val = params[name]
			if val ~= nil then
				table.insert(parts, name .. "=" .. val)
			end
		end
		if #parts == 0 then
			return ""
		end
		return op .. table.concat(parts, "&")
	end)
	expanded = string.gsub(expanded, "{([%w_]+)}", function(name)
		return params[name] or ("{" .. name .. "}")
	end)
	return expanded
end

local function formatSender(email)
	local first = type(email.from) == "table" and email.from[1]
	if type(first) == "table" then
		local sender = P.nonEmptyString(collapseWhitespace(first.name)) or collapseWhitespace(first.email)
		if sender ~= "" then
			return P.truncate(sender, 80)
		end
	end
	return "Unknown sender"
end

local function formatSubject(email, limit)
	local subject = P.nonEmptyString(collapseWhitespace(email.subject)) or "(No subject)"
	return P.truncate(subject, limit)
end

function P.formatNotification(email)
	local body = formatSubject(email, 120)
	local preview = collapseWhitespace(email.preview)
	if preview ~= "" then
		body = body .. "\n" .. P.truncate(preview, 180)
	end
	return formatSender(email), body
end

function P.formatEmailListItem(email)
	return {
		id = email.id,
		sender = formatSender(email),
		subject = formatSubject(email, 200),
		preview = P.truncate(collapseWhitespace(email.preview), 256),
		receivedAt = P.nonEmptyString(email.receivedAt) or "",
	}
end

local function isUnreadInInbox(email, inboxId)
	-- coversIds has already validated both sets. The email can have changed
	-- since Email/query selected it.
	return email.mailboxIds[inboxId] and not email.keywords["$seen"] and not email.keywords["$draft"]
end

function P.buildUnreadEmailList(orderedIds, emailList, inboxId)
	local byId = {}
	for _, email in ipairs(emailList) do
		if isUnreadInInbox(email, inboxId) then
			byId[email.id] = email
		end
	end
	local items = {}
	for _, id in ipairs(orderedIds) do
		local email = byId[id]
		if email ~= nil then
			table.insert(items, P.formatEmailListItem(email))
		end
	end
	return items
end

-- JMAP UTCDate uses a trailing Z with optional fractional seconds. Drop
-- the suffix and insignificant zeroes so whole seconds sort before fractions.
local function receivedKey(email)
	local timestamp = type(email.receivedAt) == "string" and email.receivedAt or ""
	local seconds, fraction = string.match(timestamp, "^([^.Z]+)%.(%d+)Z$")
	if not seconds then
		return (string.gsub(timestamp, "Z$", "."))
	end
	local last = #fraction
	while last > 0 and string.byte(fraction, last) == 48 do
		last -= 1
	end
	return seconds .. "." .. string.sub(fraction, 1, last)
end

function P.filterNotifiableEmails(emails, inboxId, notifiedSet)
	local matches = {}
	local keys = {}
	for _, email in pairs(emails) do
		if type(email) == "table" and isUnreadInInbox(email, inboxId) and not notifiedSet[email.id] then
			keys[email.id] = receivedKey(email)
			table.insert(matches, email)
		end
	end
	table.sort(matches, function(a, b)
		if keys[a.id] ~= keys[b.id] then
			return keys[a.id] < keys[b.id]
		end
		return a.id < b.id
	end)
	return matches
end

function P.buildJmapRequest(methodCalls)
	return {
		using = { JMAP_CORE, JMAP_MAIL },
		methodCalls = methodCalls,
	}
end

local function findMethodResponse(methodResponses, expectedCallId)
	for _, entry in ipairs(methodResponses) do
		if type(entry) == "table" and entry[3] == expectedCallId then
			return entry[1], entry[2]
		end
	end
	return nil, nil
end

local function findInboxId(mailboxes)
	local byName
	for _, mb in ipairs(mailboxes) do
		if type(mb) == "table" and P.isId(mb.id) then
			if mb.role == "inbox" then
				return mb.id
			elseif not byName and type(mb.name) == "string" and string.lower(mb.name) == "inbox" then
				byName = mb.id
			end
		end
	end
	return byName
end

local function referencedGet(source, path, callId, properties)
	return {
		"Email/get",
		{
			accountId = source[2].accountId,
			["#ids"] = { resultOf = source[3], name = source[1], path = path },
			properties = properties or EMAIL_PROPERTIES,
		},
		callId,
	}
end

local function unreadPair(accountId, inboxId, position, limit)
	local query = {
		"Email/query",
		{
			accountId = accountId,
			filter = {
				operator = "AND",
				conditions = {
					{ inMailbox = inboxId, notKeyword = "$seen" },
					{ notKeyword = "$draft" },
				},
			},
			sort = { { property = "receivedAt", isAscending = false } },
			limit = limit,
			position = position,
			calculateTotal = true,
		},
		"u",
	}
	return query, referencedGet(query, "/ids", "ug")
end

function P.mailboxGetCall(accountId)
	return {
		"Mailbox/get",
		{
			accountId = accountId,
			properties = { "id", "name", "role" },
		},
		"mb",
	}
end

function P.initialInboxCalls(accountId, inboxId, position, limit)
	local query, get = unreadPair(accountId, inboxId, position, limit)
	if position > 0 then
		return { query, get }
	end
	-- Get the account-wide Email state before the unread query (RFC 8620 §§3.3, 5.1).
	-- A result reference supplies a JSON array even when the account is empty.
	-- Noctalia encodes an empty Luau table as an object.
	local probe = { "Email/query", { accountId = accountId, limit = 1 }, "probe" }
	return { probe, referencedGet(probe, "/ids", "before", { "id" }), query, get }
end

function P.emailsGetCall(accountId, ids)
	return {
		"Email/get",
		{
			accountId = accountId,
			ids = ids,
			properties = EMAIL_PROPERTIES,
		},
		"g",
	}
end

-- Both references must fit maxObjectsInGet, including on a changes page.
function P.emailChangesFetchCalls(accountId, inboxId, sinceState, maxIds)
	local query, get = unreadPair(accountId, inboxId, 0, math.min(P.MAX_INBOX_ITEMS, maxIds))
	local changes = { "Email/changes", { accountId = accountId, sinceState = sinceState, maxChanges = maxIds }, "c" }
	return { changes, referencedGet(changes, "/created", "g"), query, get }
end

function P.emailMarkReadCall(accountId, emailId)
	return {
		"Email/set",
		{
			accountId = accountId,
			update = {
				[emailId] = {
					["keywords/$seen"] = true,
				},
			},
		},
		"mr",
	}
end

function P.parseMailboxInboxResponse(methodResponses)
	local mbName, mbData = findMethodResponse(methodResponses, "mb")
	if mbName ~= "Mailbox/get" or type(mbData) ~= "table" or type(mbData.list) ~= "table" then
		return nil, "unexpected Mailbox/get response"
	end
	local inboxId = findInboxId(mbData.list)
	if inboxId == nil then
		return nil, "inbox mailbox not found"
	end
	return inboxId, nil
end

local function isArray(values)
	if type(values) ~= "table" then
		return false
	end
	local count = 0
	for key in pairs(values) do
		count += 1
		if type(key) ~= "number" or key < 1 or key > #values or key % 1 ~= 0 then
			return false
		end
	end
	return count == #values
end

local function idSet(ids)
	if not isArray(ids) then
		return nil
	end
	local seen = {}
	for _, id in ipairs(ids) do
		if not P.isId(id) or seen[id] then
			return nil
		end
		seen[id] = true
	end
	return seen
end

local function isStringSet(values)
	if type(values) ~= "table" then
		return false
	end
	for key, value in pairs(values) do
		if not P.nonEmptyString(key) or value ~= true then
			return false
		end
	end
	return true
end

-- Each requested ID must be missing on the server or carry valid mailboxIds and
-- keywords before we advance the notification cursor (RFC 8621 §§2, 4).
local function coversIds(ids, result)
	local missing = idSet(ids)
	if
		not missing
		or type(result) ~= "table"
		or not isArray(result.list)
		or (result.notFound ~= nil and not isArray(result.notFound))
	then
		return false
	end
	for _, email in ipairs(result.list) do
		if
			type(email) ~= "table"
			or not missing[email.id]
			or not isStringSet(email.mailboxIds)
			or next(email.mailboxIds) == nil
			or not isStringSet(email.keywords)
		then
			return false
		end
		missing[email.id] = nil
	end
	for _, id in ipairs(result.notFound or {}) do
		if not missing[id] then
			return false
		end
		missing[id] = nil
	end
	return next(missing) == nil
end

function P.initialEmailState(calls, responses)
	if calls[1][3] ~= "probe" then
		return nil
	end
	local name, result = findMethodResponse(responses, "before")
	if name == "Email/get" and type(result) == "table" then
		return P.nonEmptyString(result.state)
	end
	return nil
end

-- The total and previews are one snapshot. A failed pair must not replace
-- either half, even when the same request successfully fetched changes.
function P.parseUnreadPair(responses, position, limit)
	local qName, query = findMethodResponse(responses, "u")
	local gName, result = findMethodResponse(responses, "ug")
	if
		qName ~= "Email/query"
		or type(query) ~= "table"
		or gName ~= "Email/get"
		or not coversIds(query.ids, result)
		or (query.position ~= nil and query.position ~= position)
		or type(query.total) ~= "number"
		or query.total % 1 ~= 0
		or position + #query.ids > query.total
		or (#query.ids == 0 and position < query.total)
		or #query.ids > limit
	then
		return nil
	end
	return { query = query, list = result.list, notFound = result.notFound, state = result.state }
end

function P.parseEmailsGetResponse(methodResponses, expectedIds)
	local gName, result = findMethodResponse(methodResponses, "g")
	if gName ~= "Email/get" or not coversIds(expectedIds, result) or not P.nonEmptyString(result.state) then
		return nil, "invalid Email/get response"
	end
	return result, nil
end

function P.parseEmailChangesResponse(methodResponses, sinceState)
	local cName, cData = findMethodResponse(methodResponses, "c")

	if cName == "error" and type(cData) == "table" and cData.type == "cannotCalculateChanges" then
		return { kind = "cannotCalculateChanges" }
	end

	local newState = type(cData) == "table" and P.nonEmptyString(cData.newState) or nil
	if cName ~= "Email/changes" or newState == nil or type(cData.hasMoreChanges) ~= "boolean" then
		return nil, "unexpected Email/changes response"
	end
	if sinceState ~= nil and cData.oldState ~= nil and cData.oldState ~= sinceState then
		return nil, "Email/changes returned a different starting state"
	end
	if (cData.updated ~= nil and not idSet(cData.updated)) or (cData.destroyed ~= nil and not idSet(cData.destroyed)) then
		return nil, "invalid Email/changes IDs"
	end

	local gName, gData = findMethodResponse(methodResponses, "g")
	if gName ~= "Email/get" or not coversIds(cData.created, gData) then
		return nil, "incomplete Email/get response"
	end

	return {
		kind = "changes",
		newState = newState,
		hasMoreChanges = cData.hasMoreChanges,
		created = gData,
		updated = cData.updated or {},
		destroyed = cData.destroyed or {},
	}, nil
end

local function sanitizeServerReason(raw, fallback)
	local cleaned = P.nonEmptyString(P.truncate(collapseWhitespace(raw), 160))
	return cleaned or fallback
end

local function markReadFailure(errType, description)
	local safeType = sanitizeServerReason(errType, "error")
	return {
		ok = false,
		readOnly = safeType == "accountReadOnly" or safeType == "forbidden",
		uncertain = safeType == "serverPartialFail",
		reason = sanitizeServerReason(description, safeType),
	}
end

function P.parseEmailMarkReadResponse(methodResponses, emailId)
	if not P.isId(emailId) then
		return markReadFailure("invalid email id")
	end
	local name, data = findMethodResponse(methodResponses, "mr")
	if name == "error" then
		local errType = type(data) == "table" and data.type or "error"
		local desc = type(data) == "table" and data.description or nil
		return markReadFailure(errType, desc)
	end
	if name ~= "Email/set" or type(data) ~= "table" then
		return markReadFailure("unexpected Email/set response")
	end
	if data.notUpdated ~= nil and (type(data.notUpdated) ~= "table" or next(data.notUpdated) ~= nil) then
		local setErr = type(data.notUpdated) == "table" and data.notUpdated[emailId] or nil
		local errType = type(setErr) == "table" and setErr.type or "notUpdated"
		local desc = type(setErr) == "table" and setErr.description or nil
		return markReadFailure(errType, desc)
	end
	-- Noctalia drops the inner key in `{"updated":{"M1":null}}`, decoding it as `{}`
	-- (still a table), whereas RFC 8620 §5.3 `"updated": null` decodes as Lua `nil`.
	if type(data.updated) ~= "table" then
		return markReadFailure("missing Email/set update")
	end
	for id, patch in pairs(data.updated) do
		if id ~= emailId or type(patch) ~= "table" then
			return markReadFailure("unexpected Email/set update")
		end
	end
	return { ok = true, readOnly = false, uncertain = false, reason = nil }
end

function P.parseSession(decoded, pingSeconds)
	if type(decoded) ~= "table" then
		return nil
	end
	local apiUrl = decoded.apiUrl
	local primaryAccounts = type(decoded.primaryAccounts) == "table" and decoded.primaryAccounts
	local accountId = primaryAccounts and P.nonEmptyString(primaryAccounts[JMAP_MAIL]) or nil
	if not P.isHttpsUrl(apiUrl) or not P.isId(accountId) then
		return nil
	end
	local eventSourceUrl = nil
	if decoded.eventSourceUrl ~= nil and decoded.eventSourceUrl ~= "" then
		local template = decoded.eventSourceUrl
		if type(template) ~= "string" or not P.isHttpsUrl((string.gsub(template, "{[?&]", "?"))) then
			return nil
		end
		eventSourceUrl = P.expandEventSourceUrl(template, pingSeconds)
		if not P.isHttpsUrl(eventSourceUrl) or string.find(eventSourceUrl, "[{}]") ~= nil then
			return nil
		end
	end
	local accountName = nil
	local isReadOnly = false
	if type(decoded.accounts) == "table" then
		local acct = decoded.accounts[accountId]
		if type(acct) == "table" then
			accountName = P.nonEmptyString(P.trim(acct.name))
			isReadOnly = acct.isReadOnly == true
		end
	end
	if accountName == nil then
		accountName = P.nonEmptyString(P.trim(decoded.username))
	end
	-- RFC 8620 §§2, 5.1: an Email/get naming more ids than maxObjectsInGet fails with requestTooLarge.
	local emailGetLimit = MAX_EMAIL_GET_IDS
	local maxCalls = 4 -- the largest request this client makes
	local caps = type(decoded.capabilities) == "table" and decoded.capabilities
	local core = type(caps) == "table" and caps[JMAP_CORE]
	if type(core) == "table" then
		if type(core.maxObjectsInGet) == "number" and core.maxObjectsInGet >= 1 then
			emailGetLimit = math.min(emailGetLimit, math.floor(core.maxObjectsInGet))
		end
		if type(core.maxCallsInRequest) == "number" then
			maxCalls = math.floor(core.maxCallsInRequest)
		end
	end
	return {
		apiUrl = apiUrl,
		eventSourceUrl = eventSourceUrl,
		accountId = accountId,
		accountName = accountName,
		isReadOnly = isReadOnly,
		emailGetLimit = emailGetLimit,
		maxCalls = maxCalls,
	}
end

function P.parseSseStateChange(eventType, rawData, accountId, decodeJson)
	if eventType ~= "" and eventType ~= "state" and eventType ~= "message" then
		return nil
	end
	if type(accountId) ~= "string" or accountId == "" then
		return nil
	end
	local decoded = decodeJson(rawData)
	if type(decoded) ~= "table" or type(decoded.changed) ~= "table" then
		return nil
	end
	local acctChanges = decoded.changed[accountId]
	if type(acctChanges) == "table" then
		return P.nonEmptyString(acctChanges.Email)
	end
	return nil
end

-- Returns (frame, sawActivity):
--   frame: { eventType, rawData } when a blank line completes an event within the byte limit, else nil.
--   sawActivity: true when the line confirms a live stream (comment or completed/dropped frame).
function P.createSseFrameParser()
	local sseEvent = ""
	local sseData = {}
	local sseBytes = 0
	local oversized = false
	local firstLine = true

	local function reset()
		sseEvent = ""
		sseData = {}
		sseBytes = 0
		oversized = false
	end

	return function(rawLine)
		if type(rawLine) ~= "string" then
			return nil, false
		end
		local line = string.gsub(rawLine, "\r$", "")
		if firstLine then
			firstLine = false
			if string.sub(line, 1, 3) == "\239\187\191" then
				line = string.sub(line, 4)
			end
		end
		if line == "" then
			if oversized then
				reset()
				return nil, true
			end
			if #sseData == 0 then
				local hadEvent = sseEvent ~= ""
				sseEvent = ""
				return nil, hadEvent
			end
			local frame = {
				eventType = sseEvent,
				rawData = table.concat(sseData, "\n"),
			}
			reset()
			return frame, true
		elseif string.sub(line, 1, 1) == ":" then
			return nil, true
		elseif string.sub(line, 1, 6) == "event:" then
			sseEvent = P.trim(string.sub(line, 7))
			return nil, false
		elseif string.sub(line, 1, 5) == "data:" then
			if oversized then
				return nil, false
			end
			local payload = string.sub(line, 6)
			if string.sub(payload, 1, 1) == " " then
				payload = string.sub(payload, 2)
			end
			local addedBytes = #payload + (if #sseData > 0 then 1 else 0)
			if sseBytes + addedBytes > MAX_SSE_EVENT_BYTES then
				oversized = true
				sseData = {}
				sseBytes = 0
				return nil, false
			end
			table.insert(sseData, payload)
			sseBytes = sseBytes + addedBytes
		end
		return nil, false
	end
end

return P
