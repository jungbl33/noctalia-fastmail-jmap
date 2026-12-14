--!nonstrict

local M = {}

function M.createPanel(host, ui, panel, protocol)
	assert(type(host) == "table", "host adapter is required")
	assert(type(ui) == "table", "ui module is required")
	assert(type(panel) == "table", "panel adapter is required")
	assert(type(protocol) == "table", "protocol module is required")

	local inbox = {}
	local status = "starting"
	local statusDetail = ""
	local account = ""
	local canWrite = false
	local markingIds = {}
	local writeNotice = ""

	local function syncFromHostState()
		local rawInbox = host.state.get("inbox")
		inbox = type(rawInbox) == "table" and rawInbox or {}
		local rawStatus = host.state.get("status")
		status = type(rawStatus) == "string" and rawStatus or "starting"
		local rawDetail = host.state.get("status_detail")
		statusDetail = type(rawDetail) == "string" and rawDetail or ""
		local rawAccount = host.state.get("account")
		account = type(rawAccount) == "string" and rawAccount or protocol.trim(host.getConfig("account_label"))
		canWrite = host.state.get("can_write") == true
		local rawMarking = host.state.get("marking_ids")
		markingIds = type(rawMarking) == "table" and rawMarking or {}
		local rawNotice = host.state.get("write_notice")
		writeNotice = type(rawNotice) == "string" and rawNotice or ""
	end

	syncFromHostState()

	local isOpen = false
	local hoveredId = nil
	local expandedId = nil
	local lastSyncRequestAt = 0
	local lastMarkReadRequestAt = 0

	local function formatShortTimestamp(iso)
		local ts = protocol.parseIsoTimestamp(iso)
		if ts == nil then
			return type(iso) == "string" and string.sub(iso, 1, 10) or ""
		end
		if host.formatTime("%Y-%m-%d", ts) == host.formatTime("%Y-%m-%d") then
			return host.formatTime("%H:%M", ts)
		end
		return host.formatTime("%b %d", ts)
	end

	local function formatFullTimestamp(iso)
		local ts = protocol.parseIsoTimestamp(iso)
		if ts == nil then
			return type(iso) == "string" and iso or ""
		end
		return host.formatTime("%Y-%m-%d %H:%M", ts)
	end

	local function openExternal(emailId, generation)
		if generation == inbox.generation and protocol.openInClient(host, emailId) then
			panel.close()
		end
	end

	local render

	local function toggleExpanded(emailId, generation)
		if generation ~= inbox.generation or not protocol.isId(emailId) then
			return
		end
		expandedId = if expandedId == emailId then nil else emailId
		render()
	end

	local function requestMarkRead(emailId, generation)
		if generation ~= inbox.generation or not canWrite or markingIds[emailId] == true or not protocol.isId(emailId) then
			return
		end
		lastMarkReadRequestAt = math.max(lastMarkReadRequestAt + 1, host.nowMs())
		host.state.set("mark_read_request", {
			id = emailId,
			generation = generation,
			requestedAt = lastMarkReadRequestAt,
		})
	end

	local function headerTitle()
		if type(account) == "string" and account ~= "" then
			return account
		end
		return protocol.DEFAULT_TITLE
	end

	local function statusSubtitle()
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

	local function renderNoticeView(header, glyph, glyphColor, title, subtitle, showSettingsAction)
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
		if showSettingsAction and type(host.openSettings) == "function" then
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

	local function renderListView()
		local generation = inbox.generation
		local list = type(inbox.emails) == "table" and inbox.emails or {}
		local count = type(inbox.count) == "number" and inbox.count or #list
		local needsSetup = status == "unconfigured" or status == "invalid_config"
		local paused = status == "offline" or status == "suspended"
		local hasExternalOpener = protocol.hasOpenCommand(host)
		local hasInboxOpener = protocol.canOpenInbox(host)

		local headerChildren = {
			ui.glyph({ name = "mail", size = 18, color = "primary" }),
			ui.column({ gap = 1, flexGrow = 1 }, {
				ui.label({
					text = headerTitle(),
					fontSize = 15,
					fontWeight = "bold",
					color = "on_surface",
					maxLines = 1,
				}),
				ui.label({ text = statusSubtitle(), fontSize = 12, color = "on_surface_variant", maxLines = 1 }),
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

		if hasInboxOpener then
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

		if needsSetup then
			return renderNoticeView(
				header,
				"settings",
				status == "invalid_config" and "error" or "on_surface_variant",
				status == "invalid_config" and "Invalid JMAP settings" or ("Configure " .. protocol.DEFAULT_TITLE),
				statusDetail ~= "" and statusDetail or "Set JMAP session URL and credentials in settings",
				true
			)
		end

		if #list == 0 then
			local emptyGlyph = "mail-check"
			local emptyGlyphColor = "on_surface_variant"
			local emptyTitle = "No unread mail"
			local emptySubtitle = "Inbox is caught up"
			local showSettingsAction = false
			if paused then
				emptyGlyph = "mail"
				emptyTitle = if type(inbox.count) == "number" and inbox.count > 0
					then tostring(inbox.count) .. " unread in Inbox"
					elseif status == "offline" then "Offline"
					else "Suspended"
				emptySubtitle = status == "offline" and "Sync paused while offline mode is enabled" or "Sync paused"
			elseif status == "retrying" and statusDetail ~= "" then
				emptyGlyph = "alert-circle"
				emptyGlyphColor = "error"
				emptyTitle = "Connection failed"
				emptySubtitle = statusDetail
				showSettingsAction = true
			elseif type(inbox.count) ~= "number" or status == "resuming" then
				emptyGlyph = "refresh"
				emptyTitle = "Syncing inbox…"
				emptySubtitle = status == "retrying" and "Waiting to reconnect" or "Fetching unread messages"
			elseif inbox.count > 0 then
				emptyGlyph = "mail"
				emptyTitle = tostring(inbox.count) .. " unread in Inbox"
				emptySubtitle = "Sync to load unread messages"
			end
			return renderNoticeView(header, emptyGlyph, emptyGlyphColor, emptyTitle, emptySubtitle, showSettingsAction)
		end

		local rows = {}
		for _, item in ipairs(list) do
			local email = item
			local isHovered = hoveredId == email.id
			local isMarking = markingIds[email.id] == true
			local isExpanded = (not hasExternalOpener) and (expandedId == email.id)
			local ts = isExpanded and formatFullTimestamp(email.receivedAt) or formatShortTimestamp(email.receivedAt)
			local topRowChildren = {
				ui.label({
					text = tostring(email.sender or protocol.DEFAULT_SENDER),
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
			if canWrite then
				table.insert(
					topRowChildren,
					ui.button({
						key = "mark-read-" .. tostring(email.id),
						glyph = "mail-opened",
						glyphSize = 12,
						variant = "ghost",
						controlSize = "sm",
						tooltip = isMarking and "Marking as read…" or "Mark as read",
						enabled = not isMarking,
						onClick = function()
							requestMarkRead(email.id, generation)
						end,
					})
				)
			end

			local children = {
				ui.row({ gap = 6, align = "center" }, topRowChildren),
				ui.label({
					text = tostring(email.subject or "(No subject)"),
					fontSize = 13,
					fontWeight = "bold",
					color = "on_surface",
					maxLines = isExpanded and 0 or 2,
				}),
			}

			if type(email.preview) == "string" and email.preview ~= "" then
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

			table.insert(
				rows,
				ui.column({
					key = email.id,
					gap = 3,
					paddingH = 10,
					paddingV = 8,
					radius = 10,
					fill = (isHovered or isExpanded) and "surface_container_high" or "surface_container",
					opacity = isMarking and 0.6 or 1,
					onHover = "onRowHover",
					onClick = function()
						if isMarking or markingIds[email.id] == true then
							return
						end
						if hasExternalOpener then
							openExternal(email.id, generation)
						else
							toggleExpanded(email.id, generation)
						end
					end,
				}, children)
			)
		end

		local sections = {
			header,
			ui.separator({}),
		}

		-- Key conditional sibling labels so Noctalia's retained-node reconciler
		-- never reuses the centered footer node for a left-aligned banner.
		if status == "retrying" and statusDetail ~= "" then
			table.insert(
				sections,
				ui.label({
					key = "status-banner",
					text = statusDetail,
					fontSize = 11,
					color = "error",
					textAlign = "start",
					maxLines = 2,
				})
			)
		elseif writeNotice ~= "" then
			table.insert(
				sections,
				ui.label({
					key = "status-banner",
					text = writeNotice,
					fontSize = 11,
					color = "on_surface_variant",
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
		if type(value) ~= "table" then
			return
		end
		if inbox.generation ~= value.generation then
			hoveredId = nil
			expandedId = nil
		elseif hoveredId ~= nil or expandedId ~= nil then
			local hasHovered, hasExpanded = false, false
			for _, item in ipairs(type(value.emails) == "table" and value.emails or {}) do
				if item.id == hoveredId then
					hasHovered = true
				end
				if item.id == expandedId then
					hasExpanded = true
				end
			end
			if not hasHovered then
				hoveredId = nil
			end
			if not hasExpanded then
				expandedId = nil
			end
		end
		inbox = value
		render()
	end)

	host.state.watch("status", function(value)
		status = type(value) == "string" and value or "unknown"
		render()
	end)

	host.state.watch("status_detail", function(value)
		statusDetail = type(value) == "string" and value or ""
		render()
	end)

	host.state.watch("account", function(value)
		if type(value) == "string" then
			account = value
			render()
		end
	end)

	host.state.watch("can_write", function(value)
		canWrite = value == true
		render()
	end)

	host.state.watch("marking_ids", function(value)
		markingIds = type(value) == "table" and value or {}
		render()
	end)

	host.state.watch("write_notice", function(value)
		writeNotice = type(value) == "string" and value or ""
		render()
	end)

	local view = {}

	function view.onRowHover(state, key)
		if state == "true" then
			hoveredId = key
		elseif hoveredId == key then
			hoveredId = nil
		end
		if isOpen then
			render()
		end
	end

	function view.onSyncClicked()
		if status == "offline" or status == "suspended" then
			return
		end
		lastSyncRequestAt = math.max(lastSyncRequestAt + 1, host.nowMs())
		host.state.set("sync_requested_at", lastSyncRequestAt)
	end

	function view.onOpenExternalClicked()
		openExternal(nil, inbox.generation)
	end

	function view.onOpenSettingsClicked()
		if type(host.openSettings) == "function" then
			host.openSettings()
			panel.close()
		end
	end

	function view.onOpen(_context)
		isOpen = true
		syncFromHostState()
		hoveredId = nil
		expandedId = nil
		render()
	end

	function view.onClose()
		isOpen = false
		hoveredId = nil
		expandedId = nil
	end

	return view
end

return M
