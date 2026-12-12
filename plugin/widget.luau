--!nonstrict

local protocol = require("./lib/protocol.luau")

local inbox = noctalia.state.get("inbox") or {}
local status = noctalia.state.get("status") or "starting"
local account = noctalia.state.get("account") or noctalia.getConfig("account") or protocol.DEFAULT_ACCOUNT

local function render()
	local count = type(inbox.count) == "number" and inbox.count or 0
	if count > 0 then
		barWidget.setGlyph("mail-filled")
		barWidget.setText(tostring(count))
		barWidget.setGlyphColor("primary")
	else
		barWidget.setGlyph("mail")
		barWidget.setText("")
		barWidget.setGlyphColor("on_surface")
	end

	local rows = {
		{ key = "Fastmail", value = account },
		{ key = "Unread", value = type(inbox.count) == "number" and tostring(inbox.count) or "—" },
		{ key = "Status", value = tostring(status) },
	}
	if count > 0 and type(inbox.emails) == "table" and #inbox.emails > 0 and type(inbox.emails[1].subject) == "string" then
		table.insert(rows, { key = "Latest", value = inbox.emails[1].subject })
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

noctalia.state.watch("account", function(value)
	if type(value) == "string" and value ~= "" then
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
