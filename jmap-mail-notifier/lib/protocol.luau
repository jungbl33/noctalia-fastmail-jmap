--!nonstrict

local P = {}

P.JMAP_CORE = "urn:ietf:params:jmap:core"
P.JMAP_MAIL = "urn:ietf:params:jmap:mail"
P.PLUGIN_ID = "jungbl33/jmap-mail-notifier"
P.PANEL_ID = P.PLUGIN_ID .. ":inbox-panel"
P.LOG_PREFIX = "[jmap-mail-notifier] "
P.DEFAULT_TITLE = "JMAP Mail Notifier"
P.DEFAULT_SENDER = "Unknown sender"
P.DEFAULT_POLL_FALLBACK_SECONDS = 300
P.DEFAULT_MAX_NOTIFICATIONS_PER_SYNC = 25
P.MAX_INBOX_ITEMS = 25
P.MAX_SSE_EVENT_BYTES = 65536
local MAX_EMAIL_GET_IDS = 100
P.EMAIL_PROPERTIES = { "id", "subject", "from", "preview", "receivedAt", "mailboxIds", "keywords" }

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

function P.collapseWhitespace(s)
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

-- Quote-aware argv splitting without invoking a shell. Supports single quotes,
-- double quotes (with \" and \\ escapes), and optional {id} substitution.
function P.parseOpenCommand(commandTemplate, emailId)
	if type(commandTemplate) ~= "string" or string.find(commandTemplate, "[\0-\8\10-\31\127]") then
		return nil
	end
	if emailId ~= nil and not P.isId(emailId) then
		return nil
	end

	local argv = {}
	local i = 1
	local len = #commandTemplate
	while i <= len do
		while i <= len do
			local c = string.sub(commandTemplate, i, i)
			if c == " " or c == "\t" then
				i += 1
			else
				break
			end
		end
		if i > len then
			break
		end

		local buf = {}
		while i <= len do
			local c = string.sub(commandTemplate, i, i)
			if c == " " or c == "\t" then
				break
			elseif c == "'" then
				i += 1
				local closed = false
				while i <= len do
					local q = string.sub(commandTemplate, i, i)
					i += 1
					if q == "'" then
						closed = true
						break
					end
					table.insert(buf, q)
				end
				if not closed then
					return nil
				end
			elseif c == '"' then
				i += 1
				local closed = false
				while i <= len do
					local q = string.sub(commandTemplate, i, i)
					i += 1
					if q == '"' then
						closed = true
						break
					elseif q == "\\" and i <= len then
						local nextCh = string.sub(commandTemplate, i, i)
						if nextCh == '"' or nextCh == "\\" then
							table.insert(buf, nextCh)
							i += 1
						else
							table.insert(buf, q)
						end
					else
						table.insert(buf, q)
					end
				end
				if not closed then
					return nil
				end
			else
				table.insert(buf, c)
				i += 1
			end
		end
		table.insert(argv, table.concat(buf))
	end

	if P.trim(argv[1]) == "" then
		return nil
	end

	local program = argv[1]
	if string.match(program, "^%a[%w+%.%-]*:") then
		-- Validate before substituting the ID so it cannot select the host.
		-- A webmail URL may include a fragment for client-side routing.
		local base = string.match(program, "^([^#]+)#[^%s%c\\]*$") or program
		local withoutId = string.gsub(program, "{id}", "")
		if #argv ~= 1 or not P.isHttpsUrl(base) or string.find(withoutId, "[{}]") then
			return nil
		end
		argv = { "xdg-open", program }
	elseif string.find(program, "{id}", 1, true) then
		return nil
	end

	for index = 2, #argv do
		local token = argv[index]
		if string.find(token, "{id}", 1, true) ~= nil then
			if emailId == nil then
				return nil
			end
			argv[index] = string.gsub(token, "{id}", emailId)
		end
	end

	return argv
end

local function resolveOpenArgv(host, id)
	if type(host.runAsync) ~= "function" then
		return nil
	end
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
	if type(host.log) == "function" then
		host.log(P.LOG_PREFIX .. "external open command refused")
	end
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
	local suffix = string.gsub(rest or "", "^%.%d+", "")
	local offsetSec = 0
	if suffix == "" or suffix == "Z" or suffix == "z" then
		offsetSec = 0
	else
		local sign, zh, zm = string.match(suffix, "^([%+%-])(%d%d):?(%d%d)$")
		if sign == nil then
			return nil
		end
		local hNum = tonumber(zh)
		local mNum = tonumber(zm)
		if hNum == nil or mNum == nil or hNum > 23 or mNum > 59 then
			return nil
		end
		offsetSec = (hNum * 3600 + mNum * 60) * (sign == "+" and 1 or -1)
	end
	local year, month, day = tonumber(y), tonumber(m), tonumber(d)
	local hour, min, sec = tonumber(hh), tonumber(mm), tonumber(ss)
	if
		year == nil
		or month == nil
		or day == nil
		or hour == nil
		or min == nil
		or sec == nil
		or month < 1
		or month > 12
		or day < 1
		or day > 31
		or hour > 23
		or min > 59
		or sec > 60
	then
		return nil
	end
	local base = os.time({
		year = year,
		month = month,
		day = day,
		hour = hour,
		min = min,
		sec = sec,
	})
	if type(base) ~= "number" then
		return nil
	end
	return base - offsetSec
end

function P.sanitizeUtf8(s)
	if utf8.len(s) ~= nil then
		return s
	end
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
	local safe = P.sanitizeUtf8(s)
	local charCount = utf8.len(safe) or 0
	if charCount <= maxLen then
		return safe
	end
	if maxLen <= 3 then
		local endByte = utf8.offset(safe, maxLen + 1)
		if endByte == nil then
			return safe
		end
		return string.sub(safe, 1, endByte - 1)
	end
	local keepChars = maxLen - 3
	local endByte = utf8.offset(safe, keepChars + 1)
	if endByte == nil then
		return safe
	end
	return string.sub(safe, 1, endByte - 1) .. "..."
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

function P.formatSender(email)
	local fromList = email and email.from
	if type(fromList) == "table" and #fromList > 0 then
		local first = fromList[1]
		if type(first) == "table" then
			local name = P.collapseWhitespace(first.name or "")
			local addr = P.collapseWhitespace(first.email or "")
			if name ~= "" then
				return P.truncate(name, 80)
			elseif addr ~= "" then
				return P.truncate(addr, 80)
			end
		end
	end
	return P.DEFAULT_SENDER
end

function P.formatNotification(email)
	local sender = P.formatSender(email)
	local subject = P.collapseWhitespace((email and email.subject) or "")
	if subject == "" then
		subject = "(No subject)"
	end
	local preview = P.collapseWhitespace((email and email.preview) or "")
	local body = P.truncate(subject, 120)
	if preview ~= "" then
		body = body .. "\n" .. P.truncate(preview, 180)
	end
	return sender, body
end

function P.formatEmailListItem(email)
	local subject = P.collapseWhitespace((email and email.subject) or "")
	if subject == "" then
		subject = "(No subject)"
	end
	local preview = P.collapseWhitespace((email and email.preview) or "")
	return {
		id = email.id,
		sender = P.formatSender(email),
		subject = P.truncate(subject, 200),
		preview = P.truncate(preview, 256),
		receivedAt = P.nonEmptyString(email and email.receivedAt) or "",
	}
end

local function isUnreadInInbox(email, inboxId)
	return type(email) == "table"
		and P.isId(email.id)
		and type(email.mailboxIds) == "table"
		and email.mailboxIds[inboxId] == true
		and type(email.keywords) == "table"
		and email.keywords["$seen"] ~= true
		and email.keywords["$draft"] ~= true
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
			byId[id] = nil
			if #items == P.MAX_INBOX_ITEMS then
				break
			end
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
		if isUnreadInInbox(email, inboxId) and not notifiedSet[email.id] and not keys[email.id] then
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

function P.buildNotificationQueue(emails, maxPerSync, account)
	local queue = {}
	if type(emails) ~= "table" or #emails == 0 then
		return queue
	end
	local cap = math.max(1, math.floor(maxPerSync or P.DEFAULT_MAX_NOTIFICATIONS_PER_SYNC))
	local total = #emails
	local individualCount = if total <= cap then total else cap - 1

	for i = 1, individualCount do
		local email = emails[i]
		local summary, body = P.formatNotification(email)
		table.insert(queue, {
			summary = summary,
			body = body,
			ids = { email.id },
		})
	end

	if individualCount < total then
		local remainderIds = {}
		for i = individualCount + 1, total do
			table.insert(remainderIds, emails[i].id)
		end
		local summaryBody = if individualCount == 0
			then tostring(total) .. " unread emails in Inbox"
			else tostring(#remainderIds) .. " more unread emails in Inbox"
		local summaryTitle = P.nonEmptyString(P.trim(account)) or P.DEFAULT_TITLE
		table.insert(queue, {
			summary = summaryTitle,
			body = summaryBody,
			ids = remainderIds,
		})
	end

	return queue
end

function P.buildJmapRequest(methodCalls)
	return {
		using = { P.JMAP_CORE, P.JMAP_MAIL },
		methodCalls = methodCalls,
	}
end

local function findMethodResponse(methodResponses, expectedCallId)
	if type(methodResponses) ~= "table" then
		return nil, nil
	end
	for _, entry in ipairs(methodResponses) do
		if type(entry) == "table" and entry[3] == expectedCallId then
			return entry[1], entry[2]
		end
	end
	return nil, nil
end

local function findInboxId(mailboxes)
	if type(mailboxes) ~= "table" then
		return nil
	end
	for _, mb in ipairs(mailboxes) do
		if type(mb) == "table" and mb.role == "inbox" and P.isId(mb.id) then
			return mb.id
		end
	end
	for _, mb in ipairs(mailboxes) do
		if
			type(mb) == "table"
			and type(mb.name) == "string"
			and string.lower(mb.name) == "inbox"
			and P.isId(mb.id)
		then
			return mb.id
		end
	end
	return nil
end

local function unreadQueryCall(accountId, inboxId, limit, position, callId)
	return {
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
			sort = {
				{ property = "receivedAt", isAscending = false },
			},
			limit = limit,
			position = position,
			calculateTotal = true,
		},
		callId,
	}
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

function P.unreadQueryCalls(accountId, inboxId, limit, position)
	local qCall = unreadQueryCall(accountId, inboxId, limit, position, "q")
	if position > 0 then
		return { qCall }
	end
	-- A result reference supplies an actual JSON array even for an empty
	-- account. Noctalia's json.encode serializes an empty Luau table as {}.
	return {
		{ "Email/query", { accountId = accountId, limit = 1 }, "probe" },
		{
			"Email/get",
			{
				accountId = accountId,
				["#ids"] = { resultOf = "probe", name = "Email/query", path = "/ids" },
				properties = { "id" },
			},
			"before",
		},
		qCall,
	}
end

function P.emailsGetCall(accountId, ids)
	return {
		"Email/get",
		{
			accountId = accountId,
			ids = ids,
			properties = P.EMAIL_PROPERTIES,
		},
		"g",
	}
end

-- Both Email/get calls resolve ids by result reference, so maxIds (the session's
-- emailGetLimit) caps maxChanges (RFC 8620 §5.2) and the preview query.
function P.emailChangesFetchCalls(accountId, inboxId, sinceState, maxIds)
	local batchLimit = maxIds or MAX_EMAIL_GET_IDS
	return {
		{
			"Email/changes",
			{
				accountId = accountId,
				sinceState = sinceState,
				maxChanges = batchLimit,
			},
			"c",
		},
		{
			"Email/get",
			{
				accountId = accountId,
				["#ids"] = {
					resultOf = "c",
					name = "Email/changes",
					path = "/created",
				},
				properties = P.EMAIL_PROPERTIES,
			},
			"g",
		},
		unreadQueryCall(accountId, inboxId, math.min(P.MAX_INBOX_ITEMS, batchLimit), nil, "u"),
		{
			"Email/get",
			{
				accountId = accountId,
				["#ids"] = {
					resultOf = "u",
					name = "Email/query",
					path = "/ids",
				},
				properties = P.EMAIL_PROPERTIES,
			},
			"ug",
		},
	}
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

-- Both scans and incremental previews request a positive limit and a total.
local function validUnreadWindow(query, position, limit)
	local size = #query.ids
	return type(query.total) == "number"
		and query.total % 1 == 0
		and position + size <= query.total
		and (size > 0 or position == query.total)
		and (limit == nil or size <= limit)
end

local function parseUnreadPair(responses)
	local qName, query = findMethodResponse(responses, "u")
	local gName, result = findMethodResponse(responses, "ug")
	if
		qName ~= "Email/query"
		or type(query) ~= "table"
		or gName ~= "Email/get"
		or not coversIds(query.ids, result)
		or (query.position ~= nil and query.position ~= 0)
		or not validUnreadWindow(query, 0, P.MAX_INBOX_ITEMS)
	then
		return nil
	end
	return { query = query, list = result.list, notFound = result.notFound }
end

function P.parseUnreadQueryResponse(methodResponses, position, limit)
	local before = nil
	if position == 0 then
		local name, probe = findMethodResponse(methodResponses, "before")
		before = name == "Email/get" and type(probe) == "table" and P.nonEmptyString(probe.state)
		if not before then
			return nil, "missing pre-scan Email state"
		end
	end
	local qName, query = findMethodResponse(methodResponses, "q")
	if
		qName ~= "Email/query"
		or type(query) ~= "table"
		or type(position) ~= "number"
		or not idSet(query.ids)
		or not P.nonEmptyString(query.queryState)
		or query.position ~= position
		or not validUnreadWindow(query, position, limit)
	then
		return nil, "invalid unread query page", before
	end
	return query, nil, before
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
	local unreadSnapshot = parseUnreadPair(methodResponses)

	if cName == "error" and type(cData) == "table" and cData.type == "cannotCalculateChanges" then
		return {
			kind = "cannotCalculateChanges",
			unread = unreadSnapshot,
		}, nil
	end

	local newState = type(cData) == "table" and P.nonEmptyString(cData.newState) or nil
	if cName ~= "Email/changes" or newState == nil or type(cData.hasMoreChanges) ~= "boolean" then
		return nil, "unexpected Email/changes response", unreadSnapshot
	end
	if sinceState ~= nil and cData.oldState ~= nil and cData.oldState ~= sinceState then
		return nil, "Email/changes returned a different starting state", unreadSnapshot
	end
	if (cData.updated ~= nil and not idSet(cData.updated)) or (cData.destroyed ~= nil and not idSet(cData.destroyed)) then
		return nil, "invalid Email/changes IDs", unreadSnapshot
	end

	local gName, gData = findMethodResponse(methodResponses, "g")
	if gName ~= "Email/get" or not coversIds(cData.created, gData) then
		return nil, "incomplete Email/get response", unreadSnapshot
	end

	return {
		kind = "changes",
		newState = newState,
		hasMoreChanges = cData.hasMoreChanges == true,
		created = gData,
		updated = cData.updated or {},
		destroyed = cData.destroyed or {},
		unread = unreadSnapshot,
	}, nil
end

local function sanitizeServerReason(raw, fallback)
	local cleaned = P.nonEmptyString(P.truncate(P.collapseWhitespace(raw), 160))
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
	local accountId = primaryAccounts and P.nonEmptyString(primaryAccounts[P.JMAP_MAIL]) or nil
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
	local caps = type(decoded.capabilities) == "table" and decoded.capabilities
	local core = type(caps) == "table" and caps[P.JMAP_CORE]
	if type(core) == "table" and type(core.maxObjectsInGet) == "number" and core.maxObjectsInGet >= 1 then
		emailGetLimit = math.min(emailGetLimit, math.floor(core.maxObjectsInGet))
	end
	return {
		apiUrl = apiUrl,
		eventSourceUrl = eventSourceUrl,
		accountId = accountId,
		accountName = accountName,
		isReadOnly = isReadOnly,
		emailGetLimit = emailGetLimit,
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
			if sseBytes + addedBytes > P.MAX_SSE_EVENT_BYTES then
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
