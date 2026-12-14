--!nonstrict

local M = {}

function M.createPanel(host, ui, panel, protocol)
	assert(type(host) == "table", "host adapter is required")
	assert(type(ui) == "table", "ui module is required")
	assert(type(panel) == "table", "panel adapter is required")
	assert(type(protocol) == "table", "protocol module is required")

	local inbox = host.state.get("inbox") or {}
	local status = host.state.get("status") or "starting"
	local statusDetail = host.state.get("status_detail") or ""
	local account = host.state.get("account") or protocol.trim(host.getConfig("account_label"))
	local emailBody = host.state.get("email_body")

	local isOpen = false
	local selectedEmail = nil
	local hoveredId = nil
	local lastBodyRequestAt = 0
	local lastConsumedOpenAt = 0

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

	local function formatDetailTimestamp(iso)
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

	local function selectEmail(email, generation)
		if generation ~= inbox.generation or not protocol.isId(email.id) then
			return
		end
		selectedEmail = email
		hoveredId = nil
		-- Clear a stale error state for this email so the detail view shows loading
		-- immediately while the fresh body request is in flight.
		if type(emailBody) == "table" and emailBody.id == email.id and emailBody.status == "error" then
			emailBody = nil
		end
		lastBodyRequestAt = math.max(lastBodyRequestAt + 1, host.nowMs())
		host.state.set("body_request", {
			id = email.id,
			generation = generation,
			requestedAt = lastBodyRequestAt,
		})
		render()
	end

	local function findEmailById(id)
		if type(id) ~= "string" or id == "" or type(inbox.emails) ~= "table" then
			return nil
		end
		for _, item in ipairs(inbox.emails) do
			if item.id == id then
				return item
			end
		end
		return nil
	end

	local function tryConsumeOpenRequest(req)
		if
			type(req) ~= "table"
			or req.generation ~= inbox.generation
			or type(req.requestedAt) ~= "number"
			or req.requestedAt <= lastConsumedOpenAt
		then
			return false
		end
		local item = findEmailById(req.id)
		if item == nil then
			return false
		end
		lastConsumedOpenAt = req.requestedAt
		selectEmail(item, inbox.generation)
		return true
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
		local base = if type(inbox.count) ~= "number"
			then "Syncing…"
			elseif inbox.count > 0 then tostring(inbox.count) .. " unread"
			else "All caught up"
		if status == "connected" then
			return base
		end
		return base .. " · " .. tostring(status)
	end

	local function renderListView()
		local generation = inbox.generation
		local list = type(inbox.emails) == "table" and inbox.emails or {}
		local count = type(inbox.count) == "number" and inbox.count or #list
		local needsSetup = status == "unconfigured" or status == "invalid_config"
		local hasExternalOpener = protocol.hasOpenCommand(host)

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
					glyph = "refresh",
					glyphSize = 14,
					variant = "ghost",
					controlSize = "sm",
					tooltip = "Sync now",
					onClick = "onSyncClicked",
				})
			)
		end

		if hasExternalOpener then
			table.insert(
				headerChildren,
				ui.button({
					glyph = "external-link",
					glyphSize = 14,
					variant = "ghost",
					controlSize = "sm",
					tooltip = "Open mail client",
					onClick = "onOpenExternalClicked",
				})
			)
		end

		local header = ui.row({ gap = 8, align = "center" }, headerChildren)

		if needsSetup then
			local setupChildren = {
				ui.glyph({
					name = "settings",
					size = 28,
					color = status == "invalid_config" and "error" or "on_surface_variant",
				}),
				ui.label({
					text = status == "invalid_config" and "Invalid JMAP settings" or "Configure JMAP Mail",
					fontSize = 14,
					fontWeight = "semibold",
					color = "on_surface",
				}),
				ui.label({
					text = statusDetail ~= "" and statusDetail or "Set JMAP session URL and credentials in settings",
					fontSize = 12,
					color = "on_surface_variant",
					textAlign = "center",
				}),
			}
			if type(host.openSettings) == "function" then
				table.insert(
					setupChildren,
					ui.button({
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
			return ui.column({ gap = 10, padding = 4 }, {
				header,
				ui.separator({}),
				ui.column({ gap = 8, padding = 20, align = "center" }, setupChildren),
			})
		end

		if #list == 0 then
			local emptyGlyph = "mail-check"
			local emptyGlyphColor = "on_surface_variant"
			local emptyTitle = "No unread mail"
			local emptySubtitle = "Inbox is caught up"
			local showSettingsAction = false
			if status == "retrying" and statusDetail ~= "" then
				emptyGlyph = "alert-circle"
				emptyGlyphColor = "error"
				emptyTitle = "Connection failed"
				emptySubtitle = statusDetail
				showSettingsAction = true
			elseif type(inbox.count) ~= "number" then
				emptyGlyph = "refresh"
				emptyTitle = "Syncing inbox…"
				emptySubtitle = status == "retrying" and "Waiting to reconnect" or "Fetching unread messages"
			elseif inbox.count > 0 then
				emptyGlyph = "mail"
				emptyTitle = tostring(inbox.count) .. " unread in Inbox"
				emptySubtitle = "Sync to load unread messages"
			end
			local emptyChildren = {
				ui.glyph({ name = emptyGlyph, size = 28, color = emptyGlyphColor }),
				ui.label({ text = emptyTitle, fontSize = 14, fontWeight = "semibold", color = "on_surface" }),
				ui.label({
					text = emptySubtitle,
					fontSize = 12,
					color = "on_surface_variant",
					textAlign = "center",
				}),
			}
			if showSettingsAction and type(host.openSettings) == "function" then
				table.insert(
					emptyChildren,
					ui.button({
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
			return ui.column({ gap = 10, padding = 4 }, {
				header,
				ui.separator({}),
				ui.column({ gap = 8, padding = 20, align = "center" }, emptyChildren),
			})
		end

		local rows = {}
		for _, item in ipairs(list) do
			local email = item
			local isHovered = hoveredId == email.id
			local ts = formatShortTimestamp(email.receivedAt)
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
			if hasExternalOpener then
				table.insert(
					topRowChildren,
					ui.button({
						key = "open-" .. tostring(email.id),
						glyph = "external-link",
						glyphSize = 12,
						variant = "ghost",
						controlSize = "sm",
						tooltip = "Open mail",
						onClick = function()
							openExternal(email.id, generation)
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
					maxLines = 2,
				}),
			}

			if type(email.preview) == "string" and email.preview ~= "" then
				table.insert(
					children,
					ui.label({
						text = email.preview,
						fontSize = 12,
						color = "on_surface_variant",
						maxLines = 2,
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
					fill = isHovered and "surface_container_high" or "surface_container",
					onHover = "onRowHover",
					onClick = function()
						selectEmail(email, generation)
					end,
				}, children)
			)
		end

		local sections = {
			header,
			ui.separator({}),
		}

		if status == "retrying" and statusDetail ~= "" then
			table.insert(
				sections,
				ui.label({
					text = statusDetail,
					fontSize = 11,
					color = "error",
					maxLines = 2,
				})
			)
		end

		table.insert(sections, ui.scroll({ key = "inbox-list-scroll", flexGrow = 1, gap = 6 }, rows))

		if count > #list then
			table.insert(
				sections,
				ui.label({
					text = "+" .. tostring(count - #list) .. " more unread in Inbox",
					fontSize = 11,
					color = "on_surface_variant",
					textAlign = "center",
				})
			)
		end

		return ui.column({ gap = 8, padding = 4 }, sections)
	end

	local function renderDetailView()
		local generation = inbox.generation
		local email = selectedEmail
		local matchingBody = type(emailBody) == "table"
				and emailBody.id == email.id
				and emailBody.generation == generation
				and emailBody
			or nil

		local senderText = (matchingBody and matchingBody.sender) or email.sender or protocol.DEFAULT_SENDER
		local subjectText = (matchingBody and matchingBody.subject) or email.subject or "(No subject)"
		local whenText = formatDetailTimestamp((matchingBody and matchingBody.receivedAt) or email.receivedAt)

		local headerChildren = {
			ui.button({
				glyph = "arrow-left",
				glyphSize = 14,
				variant = "ghost",
				controlSize = "sm",
				tooltip = "Back to list",
				onClick = "onBackClicked",
			}),
			ui.label({
				text = tostring(senderText),
				fontSize = 13,
				fontWeight = "semibold",
				color = "primary",
				maxLines = 1,
				flexGrow = 1,
			}),
		}

		if protocol.hasOpenCommand(host) then
			table.insert(
				headerChildren,
				ui.button({
					text = "Open mail",
					glyph = "external-link",
					glyphSize = 13,
					fontSize = 12,
					variant = "primary",
					controlSize = "sm",
					onClick = function()
						openExternal(email.id, generation)
					end,
				})
			)
		end

		local header = ui.row({ gap = 8, align = "center" }, headerChildren)

		local metaParts = {}
		if whenText ~= "" then
			table.insert(metaParts, whenText)
		end
		if matchingBody and type(matchingBody.to) == "string" and matchingBody.to ~= "" then
			table.insert(metaParts, "To: " .. matchingBody.to)
		end

		local bodyContent = {}
		if matchingBody == nil or matchingBody.status == "loading" then
			table.insert(bodyContent, ui.label({ text = "Loading message…", fontSize = 12, color = "on_surface_variant" }))
		elseif matchingBody.status == "error" then
			table.insert(
				bodyContent,
				ui.label({
					text = "Could not load full body: " .. tostring(matchingBody.error or "unknown error"),
					fontSize = 12,
					color = "error",
				})
			)
			if type(email.preview) == "string" and email.preview ~= "" then
				table.insert(bodyContent, ui.label({ text = email.preview, fontSize = 13, color = "on_surface" }))
			end
		else
			table.insert(
				bodyContent,
				ui.label({
					text = tostring(matchingBody.text or email.preview or "(No text content)"),
					fontSize = 13,
					color = "on_surface",
				})
			)
		end

		local metaNodes = {
			header,
			ui.separator({}),
			ui.label({
				text = tostring(subjectText),
				fontSize = 14,
				fontWeight = "bold",
				color = "on_surface",
				maxLines = 3,
			}),
		}

		if #metaParts > 0 then
			table.insert(
				metaNodes,
				ui.label({
					text = table.concat(metaParts, " · "),
					fontSize = 11,
					color = "on_surface_variant",
					maxLines = 2,
				})
			)
		end

		table.insert(
			metaNodes,
			ui.scroll({
				key = "inbox-detail-scroll",
				flexGrow = 1,
				padding = 10,
				radius = 10,
				fill = "surface_container",
			}, bodyContent)
		)

		return ui.column({ gap = 8, padding = 4 }, metaNodes)
	end

	render = function()
		if not isOpen then
			return
		end
		if selectedEmail ~= nil then
			panel.render(renderDetailView())
		else
			panel.render(renderListView())
		end
	end

	host.state.watch("inbox", function(value)
		if type(value) ~= "table" then
			return
		end
		if inbox.generation ~= value.generation then
			selectedEmail = nil
			hoveredId = nil
			emailBody = nil
		end
		inbox = value
		render()
	end)

	host.state.watch("status", function(value)
		status = value or "unknown"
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

	host.state.watch("email_body", function(value)
		if type(value) ~= "table" or value.generation ~= inbox.generation then
			return
		end
		emailBody = value
		if selectedEmail ~= nil then
			render()
		end
	end)

	host.state.watch("open_email_request", function(value)
		if isOpen then
			tryConsumeOpenRequest(value)
		end
	end)

	local view = {}

	function view.onRowHover(state, key)
		if state == "true" then
			hoveredId = key
		elseif hoveredId == key then
			hoveredId = nil
		end
		if isOpen and selectedEmail == nil then
			render()
		end
	end

	function view.onSyncClicked()
		host.state.set("sync_requested_at", host.nowMs())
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

	function view.onBackClicked()
		selectedEmail = nil
		hoveredId = nil
		render()
	end

	function view.onOpen(context)
		isOpen = true
		inbox = host.state.get("inbox") or {}
		status = host.state.get("status") or status
		statusDetail = host.state.get("status_detail") or ""
		account = host.state.get("account") or protocol.trim(host.getConfig("account_label"))
		emailBody = host.state.get("email_body")
		hoveredId = nil
		selectedEmail = nil

		local target = findEmailById(context)
		if target ~= nil then
			selectEmail(target, inbox.generation)
			return
		end

		if tryConsumeOpenRequest(host.state.get("open_email_request")) then
			return
		end

		render()
	end

	function view.onClose()
		isOpen = false
		hoveredId = nil
		selectedEmail = nil
	end

	return view
end

return M
