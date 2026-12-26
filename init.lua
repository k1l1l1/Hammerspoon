-- 전역 변수 설정 (Local 문제 해결)
dragTimer = nil
dragAlertTimer = nil
dragAlertDrawings = nil
isDragLocked = false
ignoreNextUp = false
releaseNextUp = false
dragFeatureEnabled = true
selectionClipboardCopyDragLockActive = false
selectionClipboardCopyDragLockUsed = false
selectionClipboardCopyDragLockTimer = nil
keyBuffer = ""
dragAlertStyle = {
    textSize = 16,
    textFont = ".AppleSystemUIFont",
    textColor = { white = 1, alpha = 1 },
    fillColor = { white = 0, alpha = 0.8 },
    strokeColor = { white = 1, alpha = 0.15 },
    strokeWidth = 1,
    radius = 8,
    paddingX = 14,
    paddingY = 10,
    marginX = 20,
    marginY = 20,
    duration = 0.2
}
karabinerChromeProfile = "chrome"
karabinerCliPath = "/Library/Application Support/org.pqrs/Karabiner-Elements/bin/karabiner_cli"
karabinerConfigPath = os.getenv("HOME") .. "/.config/karabiner/karabiner.json"
karabinerPreviousProfile = nil
karabinerDidChangeProfile = false
remoteDesktopActive = false
parsecHostConnected = false
parsecLogPath = os.getenv("HOME") .. "/.parsec/log.txt"
parsecLogMaxBytes = 128 * 1024
parsecFpsFreshnessSeconds = 15
parsecConnectedFreshnessSeconds = 60
copyKeyCode = hs.keycodes.map.c
selectedAreaClipboardCopyKeyCode = hs.keycodes.map["4"]
escapeKeyCode = hs.keycodes.map.escape
selectionClipboardCopyDragLockTimeout = 30

function clearStatusAlert()
    if dragAlertTimer then
        dragAlertTimer:stop()
        dragAlertTimer = nil
    end

    if not dragAlertDrawings then return end

    for _, drawing in ipairs(dragAlertDrawings) do
        drawing:delete()
    end

    dragAlertDrawings = nil
end

function showStatusAlert(message, duration)
    clearStatusAlert()

    local screen = hs.screen.mainScreen()
    if not screen then return end

    local screenFrame = screen:frame()
    local textSize = dragAlertStyle.textSize or 16
    local textFont = dragAlertStyle.textFont or ".AppleSystemUIFont"
    local textFrame = hs.drawing.getTextDrawingSize(message, { font = textFont, size = textSize })
    local strokeWidth = dragAlertStyle.strokeWidth or 1
    local paddingX = dragAlertStyle.paddingX or 14
    local paddingY = dragAlertStyle.paddingY or 10
    local marginX = dragAlertStyle.marginX or 20
    local marginY = dragAlertStyle.marginY or 20
    local boxWidth = math.ceil(textFrame.w) + paddingX * 2 + strokeWidth * 2
    local boxHeight = math.ceil(textFrame.h) + paddingY * 2 + strokeWidth * 2
    local boxX = screenFrame.x + screenFrame.w - boxWidth - marginX
    local boxY = screenFrame.y + screenFrame.h - boxHeight - marginY

    local background = hs.drawing.rectangle({
        x = boxX,
        y = boxY,
        w = boxWidth,
        h = boxHeight
    })
        :setStroke(true)
        :setStrokeWidth(strokeWidth)
        :setStrokeColor(dragAlertStyle.strokeColor)
        :setFill(true)
        :setFillColor(dragAlertStyle.fillColor)
        :setRoundedRectRadii(dragAlertStyle.radius, dragAlertStyle.radius)

    local text = hs.drawing.text({
        x = boxX + paddingX,
        y = boxY + paddingY,
        w = boxWidth - paddingX * 2,
        h = boxHeight - paddingY * 2
    }, message)
        :setTextFont(textFont)
        :setTextSize(textSize)
        :setTextColor(dragAlertStyle.textColor)
        :orderAbove(background)

    dragAlertDrawings = { background, text }

    background:show()
    text:show()

    dragAlertTimer = hs.timer.doAfter(duration or dragAlertStyle.duration or 0.2, function()
        clearStatusAlert()
    end)
end

function containsIgnoreCase(text, pattern)
    if not text or not pattern then return false end
    return string.find(string.lower(text), string.lower(pattern), 1, true) ~= nil
end

function getSelectedKarabinerProfile()
    if not hs.fs.attributes(karabinerConfigPath) then return nil end

    local karabinerConfig = hs.json.read(karabinerConfigPath)
    if not karabinerConfig or not karabinerConfig.profiles then return nil end

    for _, profile in ipairs(karabinerConfig.profiles) do
        if profile.selected then
            return profile.name
        end
    end

    return nil
end

function selectKarabinerProfile(profileName)
    if not profileName or not hs.fs.attributes(karabinerCliPath) then return end

    hs.task.new(karabinerCliPath, nil, {
        "--select-profile",
        profileName
    }):start()
end

function syncKarabinerProfile(isRemoteDesktopEnabled)
    local selectedProfile = getSelectedKarabinerProfile()

    if isRemoteDesktopEnabled then
        if selectedProfile and selectedProfile ~= karabinerChromeProfile then
            karabinerPreviousProfile = selectedProfile
            karabinerDidChangeProfile = true
        else
            karabinerPreviousProfile = nil
            karabinerDidChangeProfile = false
        end

        if selectedProfile ~= karabinerChromeProfile then
            selectKarabinerProfile(karabinerChromeProfile)
        end
        return
    end

    if karabinerDidChangeProfile
        and karabinerPreviousProfile
        and selectedProfile == karabinerChromeProfile then
        selectKarabinerProfile(karabinerPreviousProfile)
    end
    karabinerPreviousProfile = nil
    karabinerDidChangeProfile = false
end

function resetDragLockState()
    if dragTimer then
        dragTimer:stop()
        dragTimer = nil
    end

    local wasDragLocked = isDragLocked
    isDragLocked = false
    ignoreNextUp = false
    releaseNextUp = false

    if wasDragLocked then
        local pos = hs.mouse.absolutePosition()
        hs.eventtap.event.newMouseEvent(hs.eventtap.event.types.leftMouseUp, pos):post()
    end
end

function mouseWatcherShouldRun()
    return dragFeatureEnabled or selectionClipboardCopyDragLockActive
end

function syncMouseWatcherState()
    if not mouseWatcher then return end

    if mouseWatcherShouldRun() then
        mouseWatcher:start()
        return
    end

    mouseWatcher:stop()
end

function setDragFeatureEnabled(enabled)
    if dragFeatureEnabled == enabled then
        syncMouseWatcherState()
        return
    end

    dragFeatureEnabled = enabled

    if not enabled and not selectionClipboardCopyDragLockActive then
        resetDragLockState()
    end

    syncMouseWatcherState()
end

function stopSelectionClipboardCopyDragLockTimer()
    if selectionClipboardCopyDragLockTimer then
        selectionClipboardCopyDragLockTimer:stop()
        selectionClipboardCopyDragLockTimer = nil
    end
end

function finishSelectionClipboardCopyDragLock()
    if not selectionClipboardCopyDragLockActive then return end

    stopSelectionClipboardCopyDragLockTimer()
    selectionClipboardCopyDragLockActive = false
    selectionClipboardCopyDragLockUsed = false

    if not dragFeatureEnabled then
        resetDragLockState()
    end

    syncMouseWatcherState()
end

function beginSelectionClipboardCopyDragLock()
    selectionClipboardCopyDragLockActive = true
    selectionClipboardCopyDragLockUsed = false

    stopSelectionClipboardCopyDragLockTimer()
    selectionClipboardCopyDragLockTimer = hs.timer.doAfter(selectionClipboardCopyDragLockTimeout, function()
        finishSelectionClipboardCopyDragLock()
    end)

    syncMouseWatcherState()
end

function isSelectedAreaClipboardCopyShortcut(event, flags, isAutoRepeat)
    return not isAutoRepeat
        and event:getKeyCode() == selectedAreaClipboardCopyKeyCode
        and flags.cmd
        and flags.ctrl
        and flags.shift
        and not flags.alt
end

function getFrontChromeURL()
    local ok, result = hs.osascript.applescript([[
        tell application "Google Chrome"
            if (count of windows) = 0 then return ""
            return URL of active tab of front window
        end tell
    ]])

    if ok and type(result) == "string" then
        return result
    end

    return ""
end

function isChromeRemoteDesktopActive()
    local frontApp = hs.application.frontmostApplication()
    if not frontApp then return false end

    local appName = frontApp:name() or ""
    local bundleID = frontApp:bundleID() or ""
    local frontWindow = hs.window.frontmostWindow()
    local windowTitle = frontWindow and frontWindow:title() or ""

    if containsIgnoreCase(appName, "Chrome Remote Desktop")
        or containsIgnoreCase(appName, "Chrome 원격 데스크톱")
        or containsIgnoreCase(bundleID, "chromoting") then
        return true
    end

    if appName ~= "Google Chrome" then
        return false
    end

    if containsIgnoreCase(windowTitle, "Chrome Remote Desktop")
        or containsIgnoreCase(windowTitle, "Chrome 원격 데스크톱") then
        return true
    end

    local currentURL = string.lower(getFrontChromeURL())
    return string.find(currentURL, "remotedesktop.google.com", 1, true) ~= nil
        or string.find(currentURL, "chromoting", 1, true) ~= nil
        or string.find(currentURL, "chrome%-remote%-desktop") ~= nil
end

function readFileTail(path, maxBytes)
    local file = io.open(path, "r")
    if not file then return nil end

    local size = file:seek("end")
    local offset = math.max((size or 0) - maxBytes, 0)
    file:seek("set", offset)
    local text = file:read("*a")
    file:close()

    return text
end

function parseParsecLogTimestamp(line)
    local year, month, day, hour, min, sec = string.match(
        line,
        "^%[[A-Z] (%d%d%d%d)%-(%d%d)%-(%d%d) (%d%d):(%d%d):(%d%d)%]"
    )

    if not year then return nil end

    return os.time({
        year = tonumber(year),
        month = tonumber(month),
        day = tonumber(day),
        hour = tonumber(hour),
        min = tonumber(min),
        sec = tonumber(sec)
    })
end

function isParsecLogLineFresh(line, maxAgeSeconds)
    local timestamp = parseParsecLogTimestamp(line)
    if not timestamp then return false end

    local age = os.difftime(os.time(), timestamp)
    return age >= -60 and age <= maxAgeSeconds
end

function isParsecHostConnected()
    local logText = readFileTail(parsecLogPath, parsecLogMaxBytes)
    if not logText then return false end

    local lastState = nil
    local lastLine = nil

    for line in string.gmatch(logText, "[^\r\n]+") do
        if string.match(line, "%] %[0%] FPS:") then
            lastState = "streaming"
            lastLine = line
        elseif string.match(line, "%] .+#%d+ connected%.$") then
            lastState = "connected"
            lastLine = line
        elseif string.match(line, "%] .+#%d+ disconnected%.$")
            or string.match(line, "%] .+#%d+ failed to connect") then
            lastState = "disconnected"
            lastLine = line
        end
    end

    if lastState == "streaming" then
        return isParsecLogLineFresh(lastLine, parsecFpsFreshnessSeconds)
    end

    if lastState == "connected" then
        return isParsecLogLineFresh(lastLine, parsecConnectedFreshnessSeconds)
    end

    return false
end

function refreshRemoteDesktopState()
    local isChromeActive = isChromeRemoteDesktopActive()
    local isParsecActive = isParsecHostConnected()

    if remoteDesktopActive ~= isChromeActive then
        remoteDesktopActive = isChromeActive
        syncKarabinerProfile(isChromeActive)
    end

    parsecHostConnected = isParsecActive
    setDragFeatureEnabled(not (isChromeActive or isParsecActive))
end

-- 설정 자동 리로드
hs.alert.show("Hammerspoon 설정 로드됨")
function reloadConfig(files)
    local doReload = false
    for _, file in pairs(files) do
        if file:sub(-4) == ".lua" then doReload = true end
    end
    if doReload then hs.reload() end
end
configWatcher = hs.pathwatcher.new(os.getenv("HOME") .. "/.hammerspoon/", reloadConfig):start()

--------------------------------------------------------------------------------
-- 1. 텍스트 대치: 'qst'/'ㅂㄴㅅ' -> '?', 'trg'/'ㅅㄱㅎ' -> '()'
--------------------------------------------------------------------------------
textWatcher = hs.eventtap.new({hs.eventtap.event.types.keyDown}, function(event)
    local char = event:getCharacters()
    local flags = event:getFlags()
    local isAutoRepeat = event:getProperty(hs.eventtap.event.properties.keyboardEventAutorepeat) == 1

    if isSelectedAreaClipboardCopyShortcut(event, flags, isAutoRepeat) then
        beginSelectionClipboardCopyDragLock()
    elseif selectionClipboardCopyDragLockActive
        and event:getKeyCode() == escapeKeyCode then
        finishSelectionClipboardCopyDragLock()
    end

    if event:getKeyCode() == copyKeyCode
        and flags.cmd
        and not (flags.ctrl or flags.alt or flags.fn or flags.shift)
        and not isAutoRepeat then
        hs.timer.doAfter(0.05, function()
            showStatusAlert("복사 성공")
        end)
    end

    -- Cmd, Ctrl, Alt가 눌리지 않은 상태만 체크
    if not (flags.cmd or flags.ctrl or flags.alt) and char then
        keyBuffer = keyBuffer .. char
        
        -- [수정됨] 한글 3글자(9바이트)를 담기 위해 버퍼 크기를 20바이트로 넉넉하게 늘림
        if #keyBuffer > 20 then 
            keyBuffer = string.sub(keyBuffer, -20) 
        end

        -- 텍스트 대치 감지
        if string.match(keyBuffer, "qst$") or string.match(keyBuffer, "ㅂㄴㅅ$") then
            -- 백스페이스 3번 빠르게 전송
            hs.eventtap.event.newKeyEvent({}, "delete", true):post()
            hs.eventtap.event.newKeyEvent({}, "delete", false):post()
            hs.eventtap.event.newKeyEvent({}, "delete", true):post()
            hs.eventtap.event.newKeyEvent({}, "delete", false):post()
            hs.eventtap.event.newKeyEvent({}, "delete", true):post()
            hs.eventtap.event.newKeyEvent({}, "delete", false):post()

            -- '?' 입력
            hs.eventtap.event.newKeyEvent({"shift"}, "/", true):post()
            hs.eventtap.event.newKeyEvent({"shift"}, "/", false):post()

            keyBuffer = ""
        elseif string.match(keyBuffer, "trg$") or string.match(keyBuffer, "ㅅㄱㅎ$") then
            -- 백스페이스 3번 빠르게 전송
            hs.eventtap.event.newKeyEvent({}, "delete", true):post()
            hs.eventtap.event.newKeyEvent({}, "delete", false):post()
            hs.eventtap.event.newKeyEvent({}, "delete", true):post()
            hs.eventtap.event.newKeyEvent({}, "delete", false):post()
            hs.eventtap.event.newKeyEvent({}, "delete", true):post()
            hs.eventtap.event.newKeyEvent({}, "delete", false):post()

            -- '()' 입력
            hs.eventtap.event.newKeyEvent({"shift"}, "9", true):post()
            hs.eventtap.event.newKeyEvent({"shift"}, "9", false):post()
            hs.eventtap.event.newKeyEvent({"shift"}, "0", true):post()
            hs.eventtap.event.newKeyEvent({"shift"}, "0", false):post()
            -- 커서를 소괄호 안으로 이동
            hs.eventtap.event.newKeyEvent({}, "left", true):post()
            hs.eventtap.event.newKeyEvent({}, "left", false):post()

            keyBuffer = ""
        end
    end
    return false
end):start()

--------------------------------------------------------------------------------
-- 2. 마우스 드래그 락 (순간이동 해결 버전)
--------------------------------------------------------------------------------
mouseWatcher = hs.eventtap.new({
    hs.eventtap.event.types.leftMouseDown,
    hs.eventtap.event.types.leftMouseUp,
    hs.eventtap.event.types.mouseMoved
}, function(event)
    local type = event:getType()

    -- [1] 마우스 이동 감지 (MouseMoved)
    if type == hs.eventtap.event.types.mouseMoved then
        if isDragLocked then
            -- 물리 버튼은 떨어져 있지만(Moved), 시스템에는 드래그 중(Dragged)이라고 속여야 함
            -- 기존 이벤트를 차단하지 않고 '타입만 변경'하여 시스템 부하를 줄이고 반응속도 UP
            event:setType(hs.eventtap.event.types.leftMouseDragged)
            return false -- 변경된 이벤트(Dragged)를 시스템으로 통과시킴
        end
        return false -- 일반 이동은 그냥 통과

    -- [2] 마우스 누름 (MouseDown)
    elseif type == hs.eventtap.event.types.leftMouseDown then
        if isDragLocked then
            -- 이미 락 상태에서 클릭 -> 해제 로직
            isDragLocked = false
            releaseNextUp = true -- 해제를 위한 클릭의 Up 무시 플래그
            
            -- 강제로 마우스 업 이벤트를 발생시켜 드래그 종료 알림
            local pos = event:location()
            hs.eventtap.event.newMouseEvent(hs.eventtap.event.types.leftMouseUp, pos):post()
            showStatusAlert("드래그 해제")
            return true -- 이번 하드웨어 클릭은 무시
        else
            if selectionClipboardCopyDragLockActive
                and not selectionClipboardCopyDragLockUsed then
                if dragTimer then
                    dragTimer:stop()
                    dragTimer = nil
                end

                isDragLocked = true
                ignoreNextUp = true
                selectionClipboardCopyDragLockUsed = true
                showStatusAlert("캡처 드래그 고정")
                return false
            end

            -- 일반 클릭 -> 0.5초 타이머 시작
            dragTimer = hs.timer.doAfter(0.25, function()
                isDragLocked = true
                ignoreNextUp = true
                showStatusAlert("드래그 고정")
            end)
            return false
        end

    -- [3] 마우스 뗌 (MouseUp)
    elseif type == hs.eventtap.event.types.leftMouseUp then
        if dragTimer then
            dragTimer:stop()
            dragTimer = nil
        end

        if ignoreNextUp then
            -- 드래그 락 시작 직후의 물리적 뗌 -> 무시 (시스템은 계속 눌린 것으로 인식)
            ignoreNextUp = false
            return true
        end

        if releaseNextUp then
            -- 해제 클릭의 물리적 뗌 -> 무시
            releaseNextUp = false
            if selectionClipboardCopyDragLockActive then
                finishSelectionClipboardCopyDragLock()
            end
            return true
        end
        
        return false
    end
end):start()

-- SpaceDrag는 활성화된 동안 위 드래그 watcher만 lease 방식으로 일시 중지합니다.
-- 다른 Hammerspoon watcher와 자동화는 계속 동작합니다.
spaceDragBridge = require("spacedrag_bridge")

remoteDesktopWatcher = hs.timer.doEvery(1, refreshRemoteDesktopState)
refreshRemoteDesktopState()

-- Finder Cmd+V clipboard-image paste
require("finder_paste")

-- 저메모리 메뉴 막대 뽀모도로 타이머
pomodoro = require("pomodoro")
-- ⌃⌥⌘P: 뽀모도로 ON/OFF (OFF면 메뉴 막대 아이콘·타이머 모두 해제, 상태는 리로드 후에도 유지)
pomodoroToggleHotkey = hs.hotkey.bind({ "ctrl", "alt", "cmd" }, "P", function()
    pomodoro.toggle()
end)

-- 자세 교정 거북이 (Spoons/PostureTurtle.spoon)
postureTurtle = hs.loadSpoon("PostureTurtle")
if postureTurtle then
    postureTurtle:start()
end

-- 24시간 시간 기록 스톱워치 (⌃⌥⌘T: 제목 바꾸기, ⌃⌥⌘Esc: 답하지 않고 확인 창 닫기)
-- 숨김: 다시 쓰려면 아래 줄의 주석(--)만 지우면 됨
-- timelog = require("timelog")

-- 등록한 웹사이트·프로그램·파일 창을 주기마다 띄우는 알리미
windowRemind = require("window_remind")

-- 메뉴 막대 다음 일정 (맥 캘린더, calendar_helper/CalendarHelper.app이 읽어 옴)
nextEvent = require("next_event")
