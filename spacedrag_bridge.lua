local M = {}

local eventName = "spacedrag-control"
local expectedToken = "spacedrag-local-v1"
local leaseSeconds = 4
local defaultTriggerKeyCode = 49
local mode = "off"
local dragging = false
local triggerKeyCode = defaultTriggerKeyCode
local triggerKeyIsDown = false
local leaseTimer = nil
local spaceDragWatcher = nil
local baseMouseWatcherShouldRun = mouseWatcherShouldRun
local log = hs.logger.new("SpaceDragBridge", "info")

local eventTypes = hs.eventtap.event.types

local function stopLeaseTimer()
    if not leaseTimer then return end
    leaseTimer:stop()
    leaseTimer = nil
end

local function syncOriginalWatcher()
    if type(syncMouseWatcherState) == "function" then
        syncMouseWatcherState()
    end
end

local function postMouseEvent(eventType)
    local position = hs.mouse.absolutePosition()
    hs.eventtap.event.newMouseEvent(eventType, position):post()
end

local function releaseCurrentDrag(reason)
    if not dragging then return end
    postMouseEvent(eventTypes.leftMouseUp)
    dragging = false
    log.i("Current-engine drag released: " .. (reason or "requested"))
end

local function releaseNativeDragSafety(reason)
    postMouseEvent(eventTypes.leftMouseUp)
    log.i("Native-engine mouse-up safety: " .. (reason or "requested"))
end

local function beginCurrentDrag()
    if dragging then return end
    postMouseEvent(eventTypes.leftMouseDown)
    dragging = true
    log.i("Current-engine drag started")
end

local function toggleCurrentDrag()
    if dragging then
        releaseCurrentDrag("trigger key")
    else
        beginCurrentDrag()
    end
end

local function handleCurrentEngineEvent(event)
    if mode ~= "current" then return false end

    local eventType = event:getType()

    if eventType == eventTypes.mouseMoved then
        if dragging then
            event:setType(eventTypes.leftMouseDragged)
        end
        return false
    end

    if event:getKeyCode() ~= triggerKeyCode then
        return false
    end

    if eventType == eventTypes.keyDown then
        if not triggerKeyIsDown then
            triggerKeyIsDown = true
            toggleCurrentDrag()
        end
        return true
    end

    if eventType == eventTypes.keyUp then
        triggerKeyIsDown = false
        return true
    end

    return false
end

local function ensureCurrentWatcher()
    if not spaceDragWatcher then
        spaceDragWatcher = hs.eventtap.new({
            eventTypes.keyDown,
            eventTypes.keyUp,
            eventTypes.mouseMoved
        }, handleCurrentEngineEvent)
    end

    if not spaceDragWatcher:isEnabled() then
        spaceDragWatcher:start()
    end
end

local function stopCurrentWatcher()
    if spaceDragWatcher and spaceDragWatcher:isEnabled() then
        spaceDragWatcher:stop()
    end
end

local function disable(reason)
    stopLeaseTimer()

    local previousMode = mode
    if previousMode == "current" then
        releaseCurrentDrag(reason)
    elseif previousMode == "native" then
        releaseNativeDragSafety(reason)
    end

    triggerKeyIsDown = false
    dragging = false
    mode = "off"
    stopCurrentWatcher()
    syncOriginalWatcher()

    if previousMode ~= "off" then
        log.i("SpaceDrag disabled; original watcher restored: "
            .. (reason or "requested"))
    end
end

local function renewLease()
    stopLeaseTimer()
    leaseTimer = hs.timer.doAfter(leaseSeconds, function()
        leaseTimer = nil
        if mode == "off" then return end
        disable("heartbeat expired")
        log.w("SpaceDrag heartbeat expired; safe state restored")
    end)
end

local function validatedKeyCode(value)
    local number = tonumber(value)
    if not number or number < 0 or number > 255 then
        return nil
    end
    return math.floor(number)
end

local function prepareMode(nextMode)
    local previousMode = mode
    if previousMode == nextMode then return false end

    if previousMode == "current" then
        releaseCurrentDrag("engine changed")
    elseif previousMode == "native" then
        releaseNativeDragSafety("engine changed")
    end

    triggerKeyIsDown = false
    dragging = false
    stopCurrentWatcher()
    mode = nextMode

    if type(resetDragLockState) == "function" then
        resetDragLockState()
    end
    syncOriginalWatcher()
    return true
end

local function enableCurrent(params)
    local requestedKeyCode = validatedKeyCode(params and params.keycode)
        or triggerKeyCode

    if requestedKeyCode ~= triggerKeyCode then
        releaseCurrentDrag("trigger key changed")
        triggerKeyIsDown = false
        triggerKeyCode = requestedKeyCode
        log.i("Trigger key updated: " .. tostring(triggerKeyCode))
    end

    local changed = prepareMode("current")
    ensureCurrentWatcher()
    renewLease()

    if changed then
        log.i("Current Hammerspoon engine enabled; key code: "
            .. tostring(triggerKeyCode))
    end
end

local function enableNativeGuard()
    local changed = prepareMode("native")
    stopCurrentWatcher()
    renewLease()

    if changed then
        log.i("Native SpaceDrag 1.0 engine selected; original watcher suppressed")
    end
end

function mouseWatcherShouldRun()
    return mode == "off" and baseMouseWatcherShouldRun()
end

hs.urlevent.bind(eventName, function(_, params)
    if not params or params.token ~= expectedToken then
        log.w("Ignored SpaceDrag request with an invalid token")
        return
    end

    if params.state == "current" or params.state == "on" then
        enableCurrent(params)
    elseif params.state == "native" then
        enableNativeGuard()
    elseif params.state == "off" then
        disable("SpaceDrag app requested OFF")
    elseif params.state == "status" then
        log.i(string.format(
            "Status mode=%s dragging=%s keycode=%d originalWatcher=%s currentWatcher=%s",
            mode,
            tostring(dragging),
            triggerKeyCode,
            tostring(mouseWatcher and mouseWatcher:isEnabled() or false),
            tostring(spaceDragWatcher and spaceDragWatcher:isEnabled() or false)
        ))
    end
end)

function M.status()
    return {
        mode = mode,
        dragging = dragging,
        triggerKeyCode = triggerKeyCode,
        originalWatcherEnabled = mouseWatcher and mouseWatcher:isEnabled() or false,
        currentWatcherEnabled = spaceDragWatcher
            and spaceDragWatcher:isEnabled() or false,
        leaseSeconds = leaseSeconds
    }
end

function M.disable()
    disable("manual restore")
end

return M
