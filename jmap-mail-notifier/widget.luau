--!nonstrict

local protocol = require("./lib/protocol.luau")

local status

local function render(inbox)
	inbox = type(inbox) == "table" and inbox or {}
	local emails = inbox.emails or {}
	status = inbox.status or "starting"
	local statusDetail = inbox.statusDetail or ""
	local account = inbox.account or protocol.trim(noctalia.getConfig("account_label"))
	local needsSetup = status == "unconfigured" or status == "invalid_config"
	local cached = status == "offline"
		or status == "suspended"
		or status == "resuming"
		or (status == "retrying" and statusDetail ~= "")
	local count = inbox.count or 0
	local showCount = not needsSetup and count > 0
	barWidget.setGlyph(showCount and "mail-filled" or "mail")
	barWidget.setText(showCount and tostring(count) or "")
	barWidget.setGlyphColor(
		if needsSetup or cached then "on_surface_variant" elseif showCount then "primary" else "on_surface"
	)

	local rows = {}
	if account ~= "" then
		table.insert(rows, { key = "Account", value = account })
	else
		table.insert(rows, { key = "Mail", value = protocol.DEFAULT_TITLE })
	end
	if needsSetup then
		table.insert(rows, { key = "Status", value = statusDetail ~= "" and statusDetail or tostring(status) })
	else
		table.insert(rows, {
			key = cached and "Last unread count" or "Unread",
			value = inbox.count and tostring(inbox.count) or "—",
		})
		table.insert(rows, { key = "Status", value = status })
		if status == "retrying" and statusDetail ~= "" then
			table.insert(rows, { key = "Error", value = statusDetail })
		end
		if count > 0 and emails[1] then
			table.insert(rows, { key = "Latest", value = protocol.truncate(emails[1].subject, 80) })
		end
	end
	barWidget.setTooltip(rows)
end

-- Noctalia does not replay writes made before a watcher was registered.
noctalia.state.watch("inbox", render)
render(noctalia.state.get("inbox") or { emails = {} })

function onClick()
	noctalia.togglePanel(protocol.PANEL_ID)
end

function onRightClick()
	if status == "offline" or status == "suspended" then
		return
	end
	noctalia.state.set("sync_requested_at", noctalia.nowMs())
end
