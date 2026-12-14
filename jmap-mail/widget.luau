--!nonstrict

local protocol = require("./lib/protocol.luau")

local inbox = noctalia.state.get("inbox") or {}
local status = noctalia.state.get("status") or "starting"
local statusDetail = noctalia.state.get("status_detail") or ""
local account = noctalia.state.get("account") or protocol.trim(noctalia.getConfig("account_label"))

local function render()
	local needsSetup = status == "unconfigured" or status == "invalid_config"
	local count = type(inbox.count) == "number" and inbox.count or 0
	if needsSetup then
		barWidget.setGlyph("mail")
		barWidget.setText("")
		barWidget.setGlyphColor("on_surface_variant")
	elseif count > 0 then
		barWidget.setGlyph("mail-filled")
		barWidget.setText(tostring(count))
		barWidget.setGlyphColor("primary")
	else
		barWidget.setGlyph("mail")
		barWidget.setText("")
		barWidget.setGlyphColor("on_surface")
	end

	local rows = {}
	if account ~= "" then
		table.insert(rows, { key = "Account", value = account })
	else
		table.insert(rows, { key = "Mail", value = protocol.DEFAULT_TITLE })
	end
	if needsSetup then
		table.insert(rows, { key = "Status", value = statusDetail ~= "" and statusDetail or tostring(status) })
	else
		table.insert(rows, { key = "Unread", value = type(inbox.count) == "number" and tostring(inbox.count) or "—" })
		table.insert(rows, { key = "Status", value = tostring(status) })
		if status == "retrying" and statusDetail ~= "" then
			table.insert(rows, { key = "Error", value = statusDetail })
		end
		if
			count > 0
			and type(inbox.emails) == "table"
			and #inbox.emails > 0
			and type(inbox.emails[1].subject) == "string"
		then
			table.insert(rows, { key = "Latest", value = inbox.emails[1].subject })
		end
	end
	barWidget.setTooltip(rows)
end

noctalia.state.watch("inbox", function(value)
	if type(value) ~= "table" then
		return
	end
	inbox = value
	render()
end)

noctalia.state.watch("status", function(value)
	status = value or "unknown"
	render()
end)

noctalia.state.watch("status_detail", function(value)
	statusDetail = type(value) == "string" and value or ""
	render()
end)

noctalia.state.watch("account", function(value)
	if type(value) == "string" then
		account = value
		render()
	end
end)

render()

function onClick()
	noctalia.togglePanel(protocol.PANEL_ID)
end

function onRightClick()
	noctalia.state.set("sync_requested_at", noctalia.nowMs())
end
