--!nonstrict

local protocol = require("./lib/protocol.luau")
local jmap = require("./lib/jmap.luau")
local service = jmap.createService(noctalia, protocol)

service.init()

function update()
	service.update()
end

function onSuspend()
	service.onSuspend()
end

function onResume()
	service.onResume()
end

function onConfigChanged()
	service.onConfigChanged()
end

function onIpc(event, _payload)
	service.onIpc(event)
end

function onNotificationAction(actionId, context)
	service.onNotificationAction(actionId, context)
end

function onExit(_signal, _reason)
	service.onExit()
end
