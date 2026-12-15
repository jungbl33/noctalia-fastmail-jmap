--!nonstrict

local protocol = require("./lib/protocol.luau")
local panelLib = require("./lib/panel.luau")
local view = panelLib.createPanel(noctalia, ui, panel, protocol)

onOpen = view.onOpen
onClose = view.onClose
onRowHover = view.onRowHover
onSyncClicked = view.onSyncClicked
onOpenExternalClicked = view.onOpenExternalClicked
onOpenSettingsClicked = view.onOpenSettingsClicked
