--!nonstrict

-- Pure Luau JSON codec for standalone `luau` runtime tests (Noctalia provides
-- native `noctalia.json.encode`/`decode` inside the shell).
local json = {}

local function isArray(t)
	local count = 0
	for k, _ in pairs(t) do
		if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
			return false
		end
		count = count + 1
	end
	return count > 0 and count == #t
end

local function escapeStr(s)
	s = string.gsub(s, "\\", "\\\\")
	s = string.gsub(s, '"', '\\"')
	s = string.gsub(s, "\n", "\\n")
	s = string.gsub(s, "\r", "\\r")
	s = string.gsub(s, "\t", "\\t")
	return '"' .. s .. '"'
end

function json.encode(val)
	local tv = type(val)
	if val == nil then
		return "null"
	elseif tv == "boolean" then
		return val and "true" or "false"
	elseif tv == "number" then
		return tostring(val)
	elseif tv == "string" then
		return escapeStr(val)
	elseif tv == "table" then
		if isArray(val) then
			local parts = {}
			for i = 1, #val do
				parts[i] = json.encode(val[i])
			end
			return "[" .. table.concat(parts, ",") .. "]"
		else
			local keys = {}
			for k, _ in pairs(val) do
				table.insert(keys, tostring(k))
			end
			table.sort(keys)
			local parts = {}
			for _, k in ipairs(keys) do
				table.insert(parts, escapeStr(k) .. ":" .. json.encode(val[k]))
			end
			return "{" .. table.concat(parts, ",") .. "}"
		end
	end
	error("unsupported json type: " .. tv)
end

function json.decode(str)
	local pos = 1
	local len = #str

	local function skipWs()
		while pos <= len do
			local c = string.sub(str, pos, pos)
			if c == " " or c == "\t" or c == "\r" or c == "\n" then
				pos = pos + 1
			else
				break
			end
		end
	end

	local parseValue

	local function readHexUnit()
		local digits = string.sub(str, pos, pos + 3)
		if not string.match(digits, "^%x%x%x%x$") then
			error("invalid Unicode escape")
		end
		pos += 4
		return tonumber(digits, 16)
	end

	local function parseString()
		pos = pos + 1
		local out = {}
		while pos <= len do
			local c = string.sub(str, pos, pos)
			if c == '"' then
				pos = pos + 1
				return table.concat(out)
			elseif c == "\\" then
				pos = pos + 1
				local esc = string.sub(str, pos, pos)
				pos = pos + 1
				if esc == "n" then
					table.insert(out, "\n")
				elseif esc == "r" then
					table.insert(out, "\r")
				elseif esc == "t" then
					table.insert(out, "\t")
				elseif esc == "u" then
					local code = readHexUnit()
					if code >= 0xD800 and code <= 0xDBFF then
						if string.sub(str, pos, pos + 1) ~= "\\u" then
							error("missing low surrogate")
						end
						pos += 2
						local low = readHexUnit()
						if low < 0xDC00 or low > 0xDFFF then
							error("invalid low surrogate")
						end
						code = 0x10000 + (code - 0xD800) * 1024 + low - 0xDC00
					elseif code >= 0xDC00 and code <= 0xDFFF then
						error("unpaired low surrogate")
					end
					table.insert(out, utf8.char(code))
				elseif esc == "b" or esc == "f" then
					table.insert(out, esc == "b" and "\b" or "\f")
				elseif esc == '"' or esc == "/" or esc == "\\" then
					table.insert(out, esc)
				else
					error("unknown escape")
				end
			else
				table.insert(out, c)
				pos = pos + 1
			end
		end
		error("unterminated string")
	end

	local function parseNumber()
		local startPos = pos
		while pos <= len do
			local c = string.sub(str, pos, pos)
			if string.find("0123456789+-.eE", c, 1, true) then
				pos = pos + 1
			else
				break
			end
		end
		if pos == startPos then
			error("unexpected token at " .. tostring(pos))
		end
		local num = tonumber(string.sub(str, startPos, pos - 1))
		if num == nil then
			error("invalid number at " .. tostring(startPos))
		end
		return num
	end

	local function parseArray()
		pos = pos + 1
		local arr = {}
		skipWs()
		if string.sub(str, pos, pos) == "]" then
			pos = pos + 1
			return arr
		end
		while true do
			skipWs()
			local value = parseValue()
			if value == nil then
				error("array nulls are unsupported")
			end
			table.insert(arr, value)
			skipWs()
			local c = string.sub(str, pos, pos)
			if c == "]" then
				pos = pos + 1
				return arr
			elseif c == "," then
				pos = pos + 1
			else
				error("expected ',' or ']' at " .. tostring(pos))
			end
		end
	end

	local function parseObject()
		pos = pos + 1
		local obj = {}
		skipWs()
		if string.sub(str, pos, pos) == "}" then
			pos = pos + 1
			return obj
		end
		while true do
			skipWs()
			local key = parseString()
			skipWs()
			if string.sub(str, pos, pos) ~= ":" then
				error("expected ':' at " .. tostring(pos))
			end
			pos = pos + 1
			skipWs()
			obj[key] = parseValue()
			skipWs()
			local c = string.sub(str, pos, pos)
			if c == "}" then
				pos = pos + 1
				return obj
			elseif c == "," then
				pos = pos + 1
			else
				error("expected ',' or '}' at " .. tostring(pos))
			end
		end
	end

	parseValue = function()
		skipWs()
		local c = string.sub(str, pos, pos)
		if c == '"' then
			return parseString()
		elseif c == "[" then
			return parseArray()
		elseif c == "{" then
			return parseObject()
		elseif string.sub(str, pos, pos + 3) == "true" then
			pos = pos + 4
			return true
		elseif string.sub(str, pos, pos + 4) == "false" then
			pos = pos + 5
			return false
		elseif string.sub(str, pos, pos + 3) == "null" then
			pos = pos + 4
			return nil
		else
			return parseNumber()
		end
	end

	local ok, result = pcall(function()
		local value = parseValue()
		skipWs()
		if pos <= len then
			error("trailing token at " .. tostring(pos))
		end
		return value
	end)
	if not ok then
		return nil, result
	end
	return result
end

return json
