--!nonstrict

local P = {}

P.JMAP_CORE = "urn:ietf:params:jmap:core"
P.JMAP_MAIL = "urn:ietf:params:jmap:mail"
P.PLUGIN_ID = "jungbl33/jmap-mail"
P.PANEL_ID = P.PLUGIN_ID .. ":inbox-panel"
P.LOG_PREFIX = "[jmap-mail] "
P.DEFAULT_TITLE = "JMAP Mail"
P.DEFAULT_SENDER = "Unknown sender"
P.DEFAULT_POLL_FALLBACK_SECONDS = 300
P.DEFAULT_MAX_NOTIFICATIONS_PER_SYNC = 25
P.MAX_INBOX_ITEMS = 25
P.MAX_BODY_CHARS = 8000
P.MAX_BODY_VALUE_BYTES = 65536
P.MAX_SSE_EVENT_BYTES = 65536
P.EMAIL_PROPERTIES = { "id", "subject", "from", "preview", "receivedAt", "mailboxIds", "keywords" }
P.EMAIL_BODY_PROPERTIES = {
	"id",
	"subject",
	"from",
	"to",
	"receivedAt",
	"preview",
	"textBody",
	"htmlBody",
	"bodyValues",
}

local HTML_ENTITIES = {
	nbsp = " ",
	lt = "<",
	gt = ">",
	quot = '"',
	apos = "'",
	amp = "&",
}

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

-- Quote-aware argv splitting without invoking a shell. Supports single quotes,
-- double quotes (with \" and \\ escapes), and optional {id} substitution.
function P.parseOpenCommand(commandTemplate, emailId)
	if type(commandTemplate) ~= "string" or string.find(commandTemplate, "[%c]") then
		return nil
	end
	if emailId ~= nil and not P.isId(emailId) then
		return nil
	end

	local rawTokens = {}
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
		table.insert(rawTokens, table.concat(buf))
	end

	if #rawTokens == 0 then
		return nil
	end

	local argv = {}
	for _, token in ipairs(rawTokens) do
		if string.find(token, "{id}", 1, true) ~= nil then
			if emailId ~= nil then
				local replaced = string.gsub(token, "{id}", function()
					return emailId
				end)
				table.insert(argv, replaced)
			elseif token == "{id}" then
				if #argv > 1 and argv[#argv] == "--" then
					table.remove(argv)
				end
			else
				local replaced = string.gsub(token, "{id}", "")
				if replaced ~= "" then
					table.insert(argv, replaced)
				end
			end
		else
			table.insert(argv, token)
		end
	end

	if #argv == 0 or argv[1] == "" then
		return nil
	end
	return argv
end

function P.hasOpenCommand(host)
	return P.parseOpenCommand(host.getConfig("open_command"), nil) ~= nil
end

function P.openInClient(host, id)
	if type(host.runAsync) ~= "function" then
		return false
	end
	local argv = P.parseOpenCommand(host.getConfig("open_command"), id)
	if argv == nil then
		return false
	end
	return host.runAsync(argv) == true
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
	local base = os.time({
		year = tonumber(y),
		month = tonumber(m),
		day = tonumber(d),
		hour = tonumber(hh),
		min = tonumber(mm),
		sec = tonumber(ss),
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

function P.expandEventSourceUrl(templateUrl, pingSeconds)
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
		subject = P.truncate(subject, 120),
		preview = P.truncate(preview, 200),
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

function P.formatRecipients(addrList)
	if type(addrList) ~= "table" or #addrList == 0 then
		return ""
	end
	local parts = {}
	for _, entry in ipairs(addrList) do
		if type(entry) == "table" then
			local name = P.collapseWhitespace(entry.name or "")
			local addr = P.collapseWhitespace(entry.email or "")
			if name ~= "" and addr ~= "" and name ~= addr then
				table.insert(parts, name .. " <" .. addr .. ">")
			elseif addr ~= "" then
				table.insert(parts, addr)
			elseif name ~= "" then
				table.insert(parts, name)
			end
		end
	end
	return P.truncate(table.concat(parts, ", "), 200)
end

local function validHtmlCodePoint(code)
	return code ~= nil and code >= 32 and code <= 0x10FFFF and (code < 0xD800 or code > 0xDFFF)
end

local function decodeHtmlEntity(ent)
	local lower = string.lower(ent)
	local named = HTML_ENTITIES[lower]
	if named ~= nil then
		return named
	end
	local dec = string.match(lower, "^#(%d+)$")
	if dec ~= nil then
		local code = tonumber(dec)
		if validHtmlCodePoint(code) then
			return utf8.char(code)
		end
	end
	local hex = string.match(lower, "^#x(%x+)$")
	if hex ~= nil then
		local code = tonumber(hex, 16)
		if validHtmlCodePoint(code) then
			return utf8.char(code)
		end
	end
	return "&" .. ent .. ";"
end

function P.stripHtmlToText(html)
	if type(html) ~= "string" or html == "" then
		return ""
	end
	local text = string.gsub(html, "<!%-%-.-%-%->", "")
	text = string.gsub(text, "<[sS][cC][rR][iI][pP][tT].-</[sS][cC][rR][iI][pP][tT]>", "")
	text = string.gsub(text, "<[sS][tT][yY][lL][eE].-</[sS][tT][yY][lL][eE]>", "")
	text = string.gsub(text, "<[hH][eE][aA][dD].-</[hH][eE][aA][dD]>", "")
	text = string.gsub(text, "<[bB][rR][^>]*>", "\n")
	text = string.gsub(text, "</[pP][^>]*>", "\n\n")
	text = string.gsub(text, "</[dD][iI][vV][^>]*>", "\n")
	text = string.gsub(text, "</[lL][iI][^>]*>", "\n")
	text = string.gsub(text, "</[tT][rR][^>]*>", "\n")
	text = string.gsub(text, "</[hH][1-6][^>]*>", "\n\n")
	text = string.gsub(text, "<[^>]+>", "")
	text = string.gsub(text, "&([#%w]+);", decodeHtmlEntity)
	text = string.gsub(text, "\r\n", "\n")
	text = string.gsub(text, "[ \t]+\n", "\n")
	text = string.gsub(text, "\n[ \t]+", "\n")
	text = string.gsub(text, "\n\n\n+", "\n\n")
	return P.trim(text)
end

local function extractPartTexts(parts, bodyValues, stripHtml)
	if type(parts) ~= "table" or type(bodyValues) ~= "table" then
		return ""
	end
	local chunks = {}
	for _, part in ipairs(parts) do
		local partId = type(part) == "table" and part.partId or nil
		local val = (type(partId) == "string") and bodyValues[partId] or nil
		if type(val) == "table" and type(val.value) == "string" and val.value ~= "" then
			local chunk = if stripHtml or part.type == "text/html"
				then P.stripHtmlToText(val.value)
				else P.trim(string.gsub(val.value, "\r\n", "\n"))
			if chunk ~= "" then
				table.insert(chunks, chunk)
			end
		end
	end
	return table.concat(chunks, "\n\n")
end

function P.extractEmailBodyText(email)
	if type(email) ~= "table" then
		return "(No text content)"
	end
	local bodyText = extractPartTexts(email.textBody, email.bodyValues, false)
	if bodyText == "" then
		bodyText = extractPartTexts(email.htmlBody, email.bodyValues, true)
	end
	if bodyText == "" then
		bodyText = P.collapseWhitespace(email.preview or "")
	end
	if bodyText == "" then
		return "(No text content)"
	end
	return P.truncate(bodyText, P.MAX_BODY_CHARS)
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
	for _, email in ipairs(emails) do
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
	local args = {
		accountId = accountId,
		filter = {
			inMailbox = inboxId,
			notKeyword = "$seen",
		},
		sort = {
			{ property = "receivedAt", isAscending = false },
		},
		limit = limit,
		calculateTotal = true,
	}
	if position ~= nil then
		args.position = position
	end
	return { "Email/query", args, callId }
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

function P.emailChangesFetchCalls(accountId, inboxId, sinceState, maxChanges)
	return {
		{
			"Email/changes",
			{
				accountId = accountId,
				sinceState = sinceState,
				maxChanges = maxChanges or 100,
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
		unreadQueryCall(accountId, inboxId, P.MAX_INBOX_ITEMS, nil, "u"),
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

function P.emailBodyGetCall(accountId, emailId)
	return {
		"Email/get",
		{
			accountId = accountId,
			ids = { emailId },
			properties = P.EMAIL_BODY_PROPERTIES,
			fetchTextBodyValues = true,
			fetchHTMLBodyValues = true,
			maxBodyValueBytes = P.MAX_BODY_VALUE_BYTES,
		},
		"body",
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

local function isUniqueIdArray(ids)
	if not isArray(ids) then
		return false
	end
	local seen = {}
	for _, id in ipairs(ids) do
		if not P.isId(id) or seen[id] then
			return false
		end
		seen[id] = true
	end
	return true
end

-- A successful Email/get must account for each requested id exactly once.
local function coversIds(ids, result)
	if
		not isArray(ids)
		or type(result) ~= "table"
		or not isArray(result.list)
		or (result.notFound ~= nil and not isArray(result.notFound))
	then
		return false
	end
	local missing = {}
	for _, id in ipairs(ids) do
		if not P.isId(id) or missing[id] then
			return false
		end
		missing[id] = true
	end
	for _, email in ipairs(result.list) do
		if type(email) ~= "table" or not missing[email.id] then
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

local function parseUnreadPair(responses, queryId, getId)
	local qName, query = findMethodResponse(responses, queryId)
	local gName, result = findMethodResponse(responses, getId)
	if
		qName ~= "Email/query"
		or type(query) ~= "table"
		or gName ~= "Email/get"
		or not coversIds(query.ids, result)
		or type(query.total) ~= "number"
		or query.total % 1 ~= 0
		or query.total < #query.ids
	then
		return nil
	end
	return query, result
end

function P.parseUnreadQueryResponse(methodResponses, position)
	local qName, query = findMethodResponse(methodResponses, "q")
	if
		qName ~= "Email/query"
		or type(query) ~= "table"
		or type(position) ~= "number"
		or not isUniqueIdArray(query.ids)
		or type(query.total) ~= "number"
		or query.total % 1 ~= 0
		or query.total < #query.ids
		or not P.nonEmptyString(query.queryState)
		or query.position ~= position
		or position + #query.ids > query.total
		or (#query.ids == 0 and position < query.total)
	then
		return nil, "invalid unread query page"
	end
	local before = nil
	if position == 0 then
		local name, probe = findMethodResponse(methodResponses, "before")
		before = name == "Email/get" and type(probe) == "table" and P.nonEmptyString(probe.state)
		if not before then
			return nil, "missing pre-scan Email state"
		end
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

function P.parseEmailChangesResponse(methodResponses)
	local cName, cData = findMethodResponse(methodResponses, "c")
	local query, result = parseUnreadPair(methodResponses, "u", "ug")
	local unreadSnapshot = query and { query = query, list = result.list }

	if cName == "error" and type(cData) == "table" and cData.type == "cannotCalculateChanges" then
		return {
			kind = "cannotCalculateChanges",
			unread = unreadSnapshot,
		}, nil
	end

	local newState = type(cData) == "table" and P.nonEmptyString(cData.newState) or nil
	if cName ~= "Email/changes" or newState == nil or type(cData.hasMoreChanges) ~= "boolean" then
		return nil, "unexpected Email/changes response: " .. tostring(cName), unreadSnapshot
	end

	local gName, gData = findMethodResponse(methodResponses, "g")
	if gName ~= "Email/get" or not coversIds(cData.created, gData) then
		return nil, "incomplete Email/get response: " .. tostring(gName), unreadSnapshot
	end

	return {
		kind = "changes",
		newState = newState,
		hasMoreChanges = cData.hasMoreChanges == true,
		createdEmails = gData.list,
		unread = unreadSnapshot,
	}, nil
end

function P.parseEmailBodyResponse(methodResponses, emailId)
	local gName, gData = findMethodResponse(methodResponses, "body")
	if gName ~= "Email/get" or type(gData) ~= "table" or type(gData.list) ~= "table" then
		return nil, "unexpected Email/get body response"
	end
	local emailObj = gData.list[1]
	if not P.isId(emailId) or type(emailObj) ~= "table" or emailObj.id ~= emailId or #gData.list ~= 1 then
		return nil, "message not found"
	end
	local subject = P.collapseWhitespace(emailObj.subject or "")
	if subject == "" then
		subject = "(No subject)"
	end
	return {
		id = emailId,
		status = "ready",
		sender = P.formatSender(emailObj),
		to = P.formatRecipients(emailObj.to),
		subject = P.truncate(subject, 200),
		receivedAt = P.nonEmptyString(emailObj.receivedAt) or "",
		text = P.extractEmailBodyText(emailObj),
	}, nil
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
	if type(decoded.accounts) == "table" then
		local acct = decoded.accounts[accountId]
		if type(acct) == "table" then
			accountName = P.nonEmptyString(P.trim(acct.name))
		end
	end
	if accountName == nil then
		accountName = P.nonEmptyString(P.trim(decoded.username))
	end
	local maxObjectsInGet = nil
	local caps = type(decoded.capabilities) == "table" and decoded.capabilities
	local core = type(caps) == "table" and caps[P.JMAP_CORE]
	if type(core) == "table" and type(core.maxObjectsInGet) == "number" and core.maxObjectsInGet >= 1 then
		maxObjectsInGet = math.floor(core.maxObjectsInGet)
	end
	return {
		apiUrl = apiUrl,
		eventSourceUrl = eventSourceUrl,
		accountId = accountId,
		accountName = accountName,
		maxObjectsInGet = maxObjectsInGet,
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
--   sawActivity: true when the line confirms a live stream (comment, event, or completed/dropped frame).
function P.createSseFrameParser()
	local sseEvent = ""
	local sseData = {}
	local sseBytes = 0
	local oversized = false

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
		if line == "" then
			if oversized then
				reset()
				return nil, true
			end
			if #sseData == 0 then
				sseEvent = ""
				return nil, false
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
			return nil, true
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
