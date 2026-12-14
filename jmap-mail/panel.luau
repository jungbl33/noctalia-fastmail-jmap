--!nonstrict

local protocol = require("./lib/protocol.luau")
local panelLib = require("./lib/panel.luau")
local view = panelLib.createPanel(noctalia, ui, panel, protocol)

function onOpen(context)
	view.onOpen(context)
end

function onClose()
	view.onClose()
end

function onRowHover(state, key)
	view.onRowHover(state, key)
end

function onSyncClicked()
	view.onSyncClicked()
end

function onOpenExternalClicked()
	view.onOpenExternalClicked()
end

function onOpenSettingsClicked()
	view.onOpenSettingsClicked()
end

function onBackClicked()
	view.onBackClicked()
end
