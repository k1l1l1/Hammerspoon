--- === PostureTurtle ===
--- 매시 00, 05, 10, 15... 분 정각마다 5초간 자세 교정 말풍선과
--- 화면 중앙에서 걸어다니는 거북이 애니메이션(드래그 앤 드롭 가능)을 표시하는 독립 Spoon.
---
--- 다른 Mac에서 단독 사용하기:
---   1) PostureTurtle.spoon 폴더를 ~/.hammerspoon/Spoons/ 에 복사
---   2) ~/.hammerspoon/init.lua 에 아래 한 줄 추가:
---      hs.loadSpoon("PostureTurtle"):start()

local spoonPath = hs.spoons.scriptPath()
local bubble = dofile(spoonPath .. "bubble.lua")
local turtle = dofile(spoonPath .. "turtle.lua")

local obj = {}
obj.__index = obj

obj.name = "PostureTurtle"
obj.version = "1.0"
obj.author = "aa"
obj.license = "MIT"

-- 사용자 설정 가능 옵션
obj.intervalSeconds = 5 * 60
obj.duration = 5
obj.message = "자세 교정"
obj.emoji = "🐢"
obj.speakingEmoji = "🐢💬"
obj.turtleEnabled = true

-- 내부 상태
local scheduleTimer = nil
local hideTimer = nil
local wakeWatcher = nil
local ownMenu = nil
local externalAdapter = nil
local isSpeaking = false
local isPaused = false

local function secondsUntilNextMark(intervalSeconds)
    local now = hs.timer.secondsSinceEpoch()
    local remaining = intervalSeconds - (now % intervalSeconds)
    if remaining < 1 then
        remaining = remaining + intervalSeconds
    end
    return remaining
end

local function updateOwnMenuTitle()
    if not ownMenu then return end
    if isPaused then
        ownMenu:setTitle("⏸ " .. obj.emoji)
        ownMenu:setTooltip("자세 교정 알림 일시정지됨")
        return
    end
    ownMenu:setTitle(isSpeaking and obj.speakingEmoji or obj.emoji)
    ownMenu:setTooltip(string.format("%d분마다 자세 교정 알림 실행 중", math.floor(obj.intervalSeconds / 60)))
end

local function setSpeaking(speaking)
    isSpeaking = speaking == true
    if externalAdapter and externalAdapter.setSpeaking then
        externalAdapter.setSpeaking(isSpeaking)
    else
        updateOwnMenuTitle()
    end
end

local function activeMenu()
    if externalAdapter and externalAdapter.getMenu then
        return externalAdapter.getMenu()
    end
    return ownMenu
end

local function activeAnchorOffset()
    if externalAdapter and externalAdapter.getAnchorOffset then
        return externalAdapter.getAnchorOffset()
    end
    return 14
end

local function clearTimers()
    if hideTimer then
        hideTimer:stop()
        hideTimer = nil
    end
end

local function scheduleNext()
    if scheduleTimer then
        scheduleTimer:stop()
        scheduleTimer = nil
    end
    if isPaused then return end

    scheduleTimer = hs.timer.doAfter(secondsUntilNextMark(obj.intervalSeconds), function()
        obj:showNow()
        scheduleNext()
    end)
end

local function buildStandaloneMenu()
    local mins = math.max(1, math.floor(obj.intervalSeconds / 60))
    return {
        {
            title = isPaused
                and "상태: 일시정지됨"
                or string.format("상태: %d분마다 자세 교정 실행 중", mins),
            disabled = true,
        },
        { title = "-" },
        {
            title = "🐢 자세 교정 미리보기",
            fn = function() obj:showNow() end,
        },
        {
            title = "화면 거북이 애니메이션",
            checked = obj.turtleEnabled,
            fn = function() obj.turtleEnabled = not obj.turtleEnabled end,
        },
        {
            title = isPaused and "▶ 알림 재개" or "⏸ 알림 일시정지",
            fn = function()
                isPaused = not isPaused
                if isPaused then
                    if scheduleTimer then
                        scheduleTimer:stop()
                        scheduleTimer = nil
                    end
                    clearTimers()
                    bubble.clear(0)
                    turtle.stop(0)
                    setSpeaking(false)
                else
                    updateOwnMenuTitle()
                    scheduleNext()
                end
            end,
        },
    }
end

local function ensureOwnMenu()
    if externalAdapter then
        if ownMenu then
            ownMenu:delete()
            ownMenu = nil
        end
        return
    end
    if not ownMenu then
        ownMenu = hs.menubar.new(true, "PostureTurtle")
        if ownMenu then
            ownMenu:setMenu(buildStandaloneMenu)
        end
    end
    updateOwnMenuTitle()
end

--- 외부 메뉴 막대(예: 뽀모도로)에 거북이 말풍선을 연동할 때 사용합니다.
--- adapter = { getMenu = fn, setSpeaking = fn(bool), getAnchorOffset = fn() }
function obj:attach(adapter)
    externalAdapter = adapter
    if ownMenu then
        ownMenu:delete()
        ownMenu = nil
    end
    return self
end

--- 즉시 자세 교정 말풍선과 걷는 거북이 애니메이션을 실행합니다.
function obj:showNow()
    clearTimers()
    bubble.clear(0)
    setSpeaking(true)

    if obj.turtleEnabled then
        local ok, err = pcall(turtle.show, obj.duration)
        if not ok then
            print("[PostureTurtle] error: " .. tostring(err))
            if showStatusAlert then
                showStatusAlert("거북이 오류: " .. tostring(err), 4)
            end
        end
    end

    bubble.show(activeMenu(), obj.message, activeAnchorOffset())

    hideTimer = hs.timer.doAfter(obj.duration, function()
        hideTimer = nil
        setSpeaking(false)
        bubble.clear(0.25)
    end)
    return self
end

function obj:stop()
    if scheduleTimer then
        scheduleTimer:stop()
        scheduleTimer = nil
    end
    if wakeWatcher then
        wakeWatcher:stop()
        wakeWatcher = nil
    end
    clearTimers()
    bubble.clear(0)
    turtle.stop(0)
    isPaused = false
    setSpeaking(false)
    if ownMenu then
        ownMenu:delete()
        ownMenu = nil
    end
    return self
end

function obj:start()
    self:stop()
    ensureOwnMenu()
    scheduleNext()
    wakeWatcher = hs.caffeinate.watcher.new(function(eventType)
        if eventType == hs.caffeinate.watcher.systemDidWake then
            scheduleNext()
        end
    end):start()
    return self
end

return obj
