--!nonstrict

local protocol = require("./lib/protocol.luau")
local jmap = require("./lib/jmap.luau")
local monotonicMs = if os and os.clock
	then function()
		return math.floor(os.clock() * 1000)
	end
	else nil
local service = jmap.createService(noctalia, protocol, monotonicMs)

update = service.update
onSuspend = service.onSuspend
onResume = service.onResume
onConfigChanged = service.onConfigChanged
onIpc = service.onIpc
onNotificationAction = service.onNotificationAction
onExit = service.onExit

service.init()
