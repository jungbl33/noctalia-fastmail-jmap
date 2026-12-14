--!nonstrict

local protocol = require("./lib/protocol.luau")

local lastSyncRequestAt = 0

local function render()
	local rawInbox = noctalia.state.get("inbox")
	local inbox = type(rawInbox) == "table" and rawInbox or {}
	local rawStatus = noctalia.state.get("status")
	local status = type(rawStatus) == "string" and rawStatus or "starting"
	local rawDetail = noctalia.state.get("status_detail")
	local statusDetail = type(rawDetail) == "string" and rawDetail or ""
	local rawAccount = noctalia.state.get("account")
	local account = type(rawAccount) == "string" and rawAccount or protocol.trim(noctalia.getConfig("account_label"))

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
			table.insert(rows, { key = "Latest", value = protocol.truncate(inbox.emails[1].subject, 80) })
		end
	end
	barWidget.setTooltip(rows)
end

-- Noctalia does not replay writes made before a watcher was registered.
for _, key in ipairs({ "inbox", "status", "status_detail", "account" }) do
	noctalia.state.watch(key, render)
end
render()

function onClick()
	noctalia.togglePanel(protocol.PANEL_ID)
end

function onRightClick()
	lastSyncRequestAt = math.max(lastSyncRequestAt + 1, noctalia.nowMs())
	noctalia.state.set("sync_requested_at", lastSyncRequestAt)
end
