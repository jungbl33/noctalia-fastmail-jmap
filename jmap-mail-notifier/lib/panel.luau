--!nonstrict

local M = {}

function M.createPanel(host, ui, panel, protocol)
	local inbox = {}
	local isOpen = false
	local hoveredId, expandedId
	local render

	local function formatTimestamp(iso, expanded)
		local ts = protocol.parseIsoTimestamp(iso)
		if not ts then
			return if expanded then iso else string.sub(iso, 1, 10)
		end
		if expanded then
			return host.formatTime("%Y-%m-%d %H:%M", ts)
		end
		if host.formatTime("%Y-%m-%d", ts) == host.formatTime("%Y-%m-%d") then
			return host.formatTime("%H:%M", ts)
		end
		return host.formatTime("%b %d", ts)
	end

	local function openExternal(emailId)
		if protocol.openInClient(host, emailId) then
			panel.close()
		end
	end

	local function statusSubtitle(status)
		if status == "unconfigured" then
			return "Setup required"
		end
		if status == "invalid_config" then
			return "Invalid configuration"
		end
		if type(inbox.count) ~= "number" then
			return if status == "offline"
				then "Offline"
				elseif status == "suspended" then "Suspended"
				elseif status == "retrying" then "Retrying…"
				else "Syncing…"
		end
		local base = tostring(inbox.count) .. " unread"
		if status == "connected" then
			return inbox.count == 0 and "All caught up" or base
		end
		return base .. " · " .. tostring(status)
	end

	local function renderNoticeView(header, status, detail)
		local glyph, title, subtitle
		local glyphColor = "on_surface_variant"
		local showSettings = false
		if status == "invalid_config" or status == "unconfigured" then
			glyph = "settings"
			glyphColor = if status == "invalid_config" then "error" else glyphColor
			title = if status == "invalid_config" then "Invalid JMAP settings" else "Configure " .. protocol.DEFAULT_TITLE
			subtitle = if detail ~= "" then detail else "Set JMAP session URL and credentials in settings"
			showSettings = true
		elseif status == "offline" or status == "suspended" then
			glyph = "mail"
			title = if inbox.count and inbox.count > 0
				then tostring(inbox.count) .. " unread in Inbox"
				elseif status == "offline" then "Offline"
				else "Suspended"
			subtitle = if status == "offline" then "Sync paused while offline mode is enabled" else "Sync paused"
		elseif status == "retrying" and detail ~= "" then
			glyph, glyphColor = "alert-circle", "error"
			title, subtitle = "Connection failed", detail
			showSettings = true
		elseif inbox.count == nil or status == "resuming" then
			glyph, title = "refresh", "Syncing inbox…"
			subtitle = if status == "retrying" then "Waiting to reconnect" else "Fetching unread messages"
		elseif inbox.count > 0 then
			glyph = "mail"
			title, subtitle = tostring(inbox.count) .. " unread in Inbox", "Sync to load unread messages"
		else
			glyph, title, subtitle = "mail-check", "No unread mail", "Inbox is caught up"
		end

		local bodyChildren = {
			ui.glyph({ name = glyph, size = 28, color = glyphColor }),
			ui.label({
				key = "notice-title",
				text = title,
				fontSize = 14,
				fontWeight = "semibold",
				color = "on_surface",
				textAlign = "center",
				maxLines = 2,
			}),
			ui.label({
				key = "notice-subtitle",
				text = subtitle,
				fontSize = 12,
				color = "on_surface_variant",
				textAlign = "center",
				maxLines = 0,
			}),
		}
		if showSettings then
			table.insert(
				bodyChildren,
				ui.button({
					key = "notice-open-settings",
					text = "Open settings",
					glyph = "settings",
					glyphSize = 13,
					fontSize = 12,
					variant = "primary",
					controlSize = "sm",
					onClick = "onOpenSettingsClicked",
				})
			)
		end
		return ui.column({ gap = 10, padding = 4, flexGrow = 0 }, {
			header,
			ui.separator({}),
			ui.column({ gap = 8, padding = 20, align = "center" }, bodyChildren),
		})
	end

	local function renderRow(email, hasExternalOpener)
		local id, generation = email.id, inbox.generation
		local isHovered = hoveredId == id
		local isMarking = inbox.markingIds and inbox.markingIds[id]
		local isExpanded = (not hasExternalOpener) and (expandedId == id)
		local ts = formatTimestamp(email.receivedAt, isExpanded)
		local topRowChildren = {
			ui.label({
				text = email.sender,
				fontSize = 12,
				fontWeight = "semibold",
				color = "primary",
				maxLines = 1,
				flexGrow = 1,
			}),
			ui.label({
				text = ts,
				fontSize = 11,
				color = "on_surface_variant",
				maxLines = 1,
			}),
		}
		if inbox.canWrite then
			table.insert(
				topRowChildren,
				ui.button({
					key = "mark-read-" .. id,
					glyph = "mail-opened",
					glyphSize = 12,
					variant = "ghost",
					controlSize = "sm",
					tooltip = isMarking and "Marking as read…" or "Mark as read",
					enabled = not isMarking,
					onClick = function()
						if generation == inbox.generation and inbox.canWrite and not (inbox.markingIds and inbox.markingIds[id]) then
							host.state.set("mark_read_request", { id = id, generation = generation })
						end
					end,
				})
			)
		end

		local children = {
			ui.row({ gap = 6, align = "center" }, topRowChildren),
			ui.label({
				text = email.subject,
				fontSize = 13,
				fontWeight = "bold",
				color = "on_surface",
				maxLines = isExpanded and 0 or 2,
			}),
		}

		if email.preview ~= "" then
			table.insert(
				children,
				ui.label({
					text = email.preview,
					fontSize = 12,
					color = "on_surface_variant",
					maxLines = isExpanded and 0 or 2,
				})
			)
		end

		return ui.column({
			key = id,
			gap = 3,
			paddingH = 10,
			paddingV = 8,
			radius = 10,
			fill = (isHovered or isExpanded) and "surface_container_high" or "surface_container",
			opacity = isMarking and 0.6 or 1,
			onHover = "onRowHover",
			onClick = function()
				if generation ~= inbox.generation or isMarking or (inbox.markingIds and inbox.markingIds[id]) then
					return
				end
				if hasExternalOpener then
					openExternal(id)
				else
					expandedId = if expandedId == id then nil else id
					render()
				end
			end,
		}, children)
	end

	local function renderListView()
		local generation = inbox.generation
		local list = inbox.emails or {}
		local count = inbox.count or #list
		local status = inbox.status or "starting"
		local statusDetail = inbox.statusDetail or ""
		local account = inbox.account or protocol.trim(host.getConfig("account_label"))
		local needsSetup = status == "unconfigured" or status == "invalid_config"
		local paused = status == "offline" or status == "suspended"

		local headerChildren = {
			ui.glyph({ name = "mail", size = 18, color = "primary" }),
			ui.column({ gap = 1, flexGrow = 1 }, {
				ui.label({
					text = account ~= "" and account or protocol.DEFAULT_TITLE,
					fontSize = 15,
					fontWeight = "bold",
					color = "on_surface",
					maxLines = 1,
				}),
				ui.label({ text = statusSubtitle(status), fontSize = 12, color = "on_surface_variant", maxLines = 1 }),
			}),
		}

		if not needsSetup then
			table.insert(
				headerChildren,
				ui.button({
					key = "header-sync",
					glyph = "refresh",
					glyphSize = 14,
					variant = "ghost",
					controlSize = "sm",
					tooltip = paused and "Sync paused" or "Sync now",
					enabled = not paused,
					onClick = "onSyncClicked",
				})
			)
		end

		if protocol.canOpenInbox(host) then
			table.insert(
				headerChildren,
				ui.button({
					key = "header-open-external",
					glyph = "external-link",
					glyphSize = 14,
					variant = "ghost",
					controlSize = "sm",
					tooltip = "Open mail",
					onClick = "onOpenExternalClicked",
				})
			)
		end

		local header = ui.row({ gap = 8, align = "center" }, headerChildren)

		if needsSetup or #list == 0 then
			return renderNoticeView(header, status, statusDetail)
		end

		local rows = {}
		local hasExternalOpener = protocol.hasOpenCommand(host)
		for _, email in ipairs(list) do
			table.insert(rows, renderRow(email, hasExternalOpener))
		end

		local sections = {
			header,
			ui.separator({}),
		}

		-- Key conditional sibling labels so Noctalia's retained-node reconciler
		-- never reuses the centered footer node for a left-aligned banner.
		local syncError = status == "retrying" and statusDetail ~= ""
		local banner = syncError and statusDetail or inbox.writeNotice
		if banner and banner ~= "" then
			table.insert(
				sections,
				ui.label({
					key = "status-banner",
					text = banner,
					fontSize = 11,
					color = syncError and "error" or "on_surface_variant",
					textAlign = "start",
					maxLines = 2,
				})
			)
		end

		-- Scope the scroll container key by generation because Noctalia resolves
		-- queued clicks by key path and email IDs can collide across accounts.
		table.insert(sections, ui.scroll({ key = "inbox-list-" .. tostring(generation), flexGrow = 1, gap = 6 }, rows))

		if count > #list then
			table.insert(
				sections,
				ui.label({
					key = "more-unread-footer",
					text = "+" .. tostring(count - #list) .. " more unread in Inbox",
					fontSize = 11,
					color = "on_surface_variant",
					textAlign = "center",
					maxLines = 1,
				})
			)
		end

		-- Root column must grow inside PluginPanel's m_contentFlex so ui.scroll gets a
		-- bounded viewport when unread rows exceed max_height = 560.
		return ui.column({ gap = 8, padding = 4, flexGrow = 1 }, sections)
	end

	render = function()
		if not isOpen then
			return
		end
		panel.render(renderListView())
	end

	host.state.watch("inbox", function(value)
		if not isOpen or type(value) ~= "table" then
			return
		end
		if inbox.generation ~= value.generation then
			hoveredId, expandedId = nil, nil
		elseif hoveredId or expandedId then
			local hovered, expanded
			for _, email in ipairs(value.emails or {}) do
				if email.id == hoveredId then
					hovered = email.id
				end
				if email.id == expandedId then
					expanded = email.id
				end
			end
			hoveredId, expandedId = hovered, expanded
		end
		inbox = value
		render()
	end)

	local view = {}

	function view.onRowHover(state, key)
		if state == "true" then
			hoveredId = key
		elseif hoveredId == key then
			hoveredId = nil
		end
		render()
	end

	function view.onSyncClicked()
		if inbox.status == "offline" or inbox.status == "suspended" then
			return
		end
		host.state.set("sync_requested_at", host.nowMs())
	end

	function view.onOpenExternalClicked()
		openExternal(nil)
	end

	function view.onOpenSettingsClicked()
		host.openSettings()
		panel.close()
	end

	function view.onOpen(_context)
		isOpen = true
		local raw = host.state.get("inbox")
		inbox = type(raw) == "table" and raw or { emails = {} }
		hoveredId, expandedId = nil, nil
		render()
	end

	function view.onClose()
		isOpen = false
		inbox = {}
		hoveredId, expandedId = nil, nil
	end

	return view
end

return M
