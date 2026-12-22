-- 저메모리 메뉴 막대 뽀모도로 타이머 (자동 초과 집중 + 100분 주기 비례 휴식 적립)
-- init.lua에서 `pomodoro = require("pomodoro")`로 로드해 전역 변수에 보관합니다.

local M = {}

--------------------------------------------------------------------------------
-- 상수 정의
--------------------------------------------------------------------------------
local MILESTONE_INTERVAL_SECONDS = 25 * 60    -- 마일스톤 간격: 25분 (1500초)
local CYCLE_SECONDS = 100 * 60                -- 휴식 적립 1주기: 100분 (6000초)
local CYCLE_PHASE1_SECONDS = 75 * 60          -- 1구간 경계: 75분 (4500초)
local CYCLE_PHASE1_BREAK_SECONDS = 15 * 60    -- 1구간 최대 적립 휴식: 15분 (900초)
local CYCLE_TOTAL_BREAK_SECONDS = 30 * 60     -- 1주기 총 적립 휴식: 30분 (1800초)
local SLOPE_PHASE1 = 0.2                      -- 0~75분 기울기 (5분 집중 -> +1분 휴식)
local SLOPE_PHASE2 = 0.6                      -- 75~100분 기울기 (5분 집중 -> +3분 휴식)
local MIN_RECORD_FOCUS_SECONDS = 60           -- 일일 기록 최소 집중 시간: 1분

local SETTINGS_LIVE_STATE_KEY = "pomodoroLiveState"
local SETTINGS_DAILY_STATS_KEY = "pomodoroDailyStats"
local SETTINGS_SOUND_ENABLED_KEY = "pomodoroSoundEnabled"
local SETTINGS_ENABLED_KEY = "pomodoroEnabled"

local SOUND_MILESTONE = "Glass"
local SOUND_BREAK_END = "Hero"
local TOAST_DURATION_SECONDS = 2

--------------------------------------------------------------------------------
-- 내부 상태
--------------------------------------------------------------------------------
local state = "idle"            -- "idle" | "focus" | "break"
local running = false
local segmentStart = nil        -- hs.timer.secondsSinceEpoch()
local accumulatedFocus = 0      -- 현재 세그먼트 이전 누적 집중 초
local breakResetFocus = 0       -- 휴식 시간 리셋 기준 집중 초
local breakDuration = 0         -- 현재 휴식 목표 초
local accumulatedBreak = 0      -- 현재 세그먼트 이전 누적 휴식 초
local notifiedMilestone = 0     -- 마지막으로 알림을 보낸 25분 단위 마일스톤 번호

local soundEnabled = true
local enabled = false           -- 기능 ON/OFF (OFF면 메뉴 막대·타이머·감시자 모두 해제)
local menubar = nil
local tickTimer = nil
local sleepWatcher = nil
local lastTitle = nil
local lastTooltip = nil

--------------------------------------------------------------------------------
-- 유틸리티 & 계산 함수
--------------------------------------------------------------------------------
local function nowEpoch()
    return hs.timer.secondsSinceEpoch()
end

local function formatMMSS(totalSeconds)
    local secs = math.max(0, math.floor(totalSeconds))
    local mins = math.floor(secs / 60)
    local remSecs = secs % 60
    return string.format("%02d:%02d", mins, remSecs)
end

local function formatKoreanDuration(totalSeconds)
    local secs = math.max(0, math.floor(totalSeconds))
    local totalMins = math.floor(secs / 60)
    if totalMins >= 60 then
        local hours = math.floor(totalMins / 60)
        local mins = totalMins % 60
        return string.format("%d시간 %d분", hours, mins)
    end
    return string.format("%d분", totalMins)
end

-- 100분 주기 반복 비례 휴식 계산 공식 (초 단위 연속 계산)
local function calculateBreakSeconds(focusSeconds, resetFocus)
    local breakBasis = math.max(0, (focusSeconds or 0) - (resetFocus or 0))
    local fullCycles = math.floor(breakBasis / CYCLE_SECONDS)
    local rem = breakBasis % CYCLE_SECONDS
    local remBreak
    if rem <= CYCLE_PHASE1_SECONDS then
        remBreak = rem * SLOPE_PHASE1
    else
        remBreak = CYCLE_PHASE1_BREAK_SECONDS + (rem - CYCLE_PHASE1_SECONDS) * SLOPE_PHASE2
    end
    return math.floor(fullCycles * CYCLE_TOTAL_BREAK_SECONDS + remBreak + 0.5)
end

local function getCurrentSlope(focusSeconds, resetFocus)
    local breakBasis = math.max(0, (focusSeconds or 0) - (resetFocus or 0))
    local rem = breakBasis % CYCLE_SECONDS
    if rem >= CYCLE_PHASE1_SECONDS then
        return SLOPE_PHASE2
    end
    return SLOPE_PHASE1
end

local function formatSlope(slope)
    return string.format("%.1fx", slope)
end

local function getRawFocusSeconds(nowTs)
    if state ~= "focus" then
        return 0
    end
    if running and segmentStart then
        local elapsed = math.max(0, (nowTs or nowEpoch()) - segmentStart)
        return math.max(0, accumulatedFocus + elapsed)
    end
    return math.max(0, accumulatedFocus)
end

local function getDisplayFocusSeconds(nowTs)
    -- macOS 타이머 지터(1~10ms 조기 깨어남)로 인한 초 건너뜀 방지
    return math.floor(getRawFocusSeconds(nowTs) + 0.01)
end

local function getRawBreakElapsedSeconds(nowTs)
    if state ~= "break" then
        return 0
    end
    if running and segmentStart then
        local elapsed = math.max(0, (nowTs or nowEpoch()) - segmentStart)
        return math.max(0, accumulatedBreak + elapsed)
    end
    return math.max(0, accumulatedBreak)
end

local function getDisplayBreakRemainingSeconds(nowTs)
    local elapsed = math.floor(getRawBreakElapsedSeconds(nowTs) + 0.01)
    return math.max(0, breakDuration - elapsed)
end

--------------------------------------------------------------------------------
-- 설정 / 통계 영속화 (hs.settings)
--------------------------------------------------------------------------------
local function getTodayDateString()
    return os.date("%Y-%m-%d")
end

local function loadSoundSetting()
    local saved = hs.settings.get(SETTINGS_SOUND_ENABLED_KEY)
    if saved == nil then
        soundEnabled = true
    else
        soundEnabled = (saved == true)
    end
end

local function setSoundEnabled(enabled)
    soundEnabled = (enabled == true)
    hs.settings.set(SETTINGS_SOUND_ENABLED_KEY, soundEnabled)
end

local function loadDailyStats()
    local today = getTodayDateString()
    local saved = hs.settings.get(SETTINGS_DAILY_STATS_KEY)
    if type(saved) == "table" and saved.date == today then
        return {
            date = today,
            focusSeconds = math.max(0, math.floor(tonumber(saved.focusSeconds) or 0)),
            sessions = math.max(0, math.floor(tonumber(saved.sessions) or 0)),
        }
    end
    return {
        date = today,
        focusSeconds = 0,
        sessions = 0,
    }
end

local function saveDailyStats(stats)
    hs.settings.set(SETTINGS_DAILY_STATS_KEY, {
        date = stats.date or getTodayDateString(),
        focusSeconds = math.max(0, math.floor(stats.focusSeconds or 0)),
        sessions = math.max(0, math.floor(stats.sessions or 0)),
    })
end

local function recordFocusSession(focusSeconds)
    local secs = math.floor(focusSeconds or 0)
    if secs < MIN_RECORD_FOCUS_SECONDS then
        return false
    end
    local stats = loadDailyStats()
    stats.focusSeconds = stats.focusSeconds + secs
    stats.sessions = stats.sessions + 1
    saveDailyStats(stats)
    return true
end

-- 상태 변경 시에만 저장 (매초 디스크 쓰기 방지)
local function saveLiveState()
    if state == "idle" then
        hs.settings.clear(SETTINGS_LIVE_STATE_KEY)
        return
    end
    hs.settings.set(SETTINGS_LIVE_STATE_KEY, {
        state = state,
        running = running,
        segmentStart = segmentStart,
        accumulatedFocus = accumulatedFocus,
        breakResetFocus = breakResetFocus,
        breakDuration = breakDuration,
        accumulatedBreak = accumulatedBreak,
        notifiedMilestone = notifiedMilestone,
    })
end

--------------------------------------------------------------------------------
-- 알림 및 효과음
--------------------------------------------------------------------------------
local function showToast(message)
    if type(_G.showStatusAlert) == "function" then
        _G.showStatusAlert(message, TOAST_DURATION_SECONDS)
    else
        hs.alert.show(message, TOAST_DURATION_SECONDS)
    end
end

local function playSound(soundName)
    if not soundEnabled or not soundName then
        return
    end
    local sound = hs.sound.getByName(soundName)
    if sound then
        sound:play()
    end
end

local function sendNotification(title, body, soundName, toastMessage)
    showToast(toastMessage or (title .. " · " .. body))
    local notification = hs.notify.new(nil, {
        title = title,
        informativeText = body,
        withdrawAfter = 5,
    })
    if notification then
        notification:send()
    end
    if soundName then
        playSound(soundName)
    end
end

--------------------------------------------------------------------------------
-- 타이머 및 잠자기 감시 생명주기 (실행 중일 때만 활성 유지)
--------------------------------------------------------------------------------
local onTick
local pauseTimer

local function onCaffeinateEvent(eventType)
    if eventType == hs.caffeinate.watcher.systemWillSleep
        or eventType == hs.caffeinate.watcher.systemWillPowerOff then
        if state == "focus" and running then
            pauseTimer()
        end
    end
end

local function syncSleepWatcher()
    if state == "focus" and running then
        if not sleepWatcher then
            sleepWatcher = hs.caffeinate.watcher.new(onCaffeinateEvent)
            M._sleepWatcher = sleepWatcher
        end
        if sleepWatcher then
            sleepWatcher:start()
        end
    else
        if sleepWatcher then
            sleepWatcher:stop()
        end
    end
end

local function stopTickTimer()
    if tickTimer then
        tickTimer:stop()
        tickTimer = nil
        M._timer = nil
    end
    syncSleepWatcher()
end

local function startTickTimer()
    if tickTimer then
        tickTimer:stop()
        tickTimer = nil
        M._timer = nil
    end
    tickTimer = hs.timer.doEvery(1, onTick)
    M._timer = tickTimer
    syncSleepWatcher()
end

--------------------------------------------------------------------------------
-- 메뉴 막대 UI 갱신
--------------------------------------------------------------------------------
local function updateMenubar(nowTs)
    if not menubar then
        return
    end

    local title
    local tooltip

    if state == "idle" then
        local stats = loadDailyStats()
        title = "🍅"
        tooltip = string.format(
            "뽀모도로 대기 중\n오늘 누적: %s (%d세션)",
            formatKoreanDuration(stats.focusSeconds),
            stats.sessions
        )
    elseif state == "focus" then
        local focusSec = getDisplayFocusSeconds(nowTs)
        local earnedBreakSec = calculateBreakSeconds(focusSec, breakResetFocus)
        local slopeText = formatSlope(getCurrentSlope(focusSec, breakResetFocus))

        local focusDisplay = formatMMSS(focusSec)

        local breakDisplay = formatMMSS(earnedBreakSec)
        if running then
            title = string.format("🍅 %s / ☕ %s", focusDisplay, breakDisplay)
        else
            title = string.format("⏸ 🍅 %s / ☕ %s", focusDisplay, breakDisplay)
        end

        local statusLabel = running and "집중 중" or "집중 일시정지"
        tooltip = string.format(
            "🍅 %s\n누적 집중: %s\n적립 휴식: %s\n현재 기울기: %s",
            statusLabel,
            formatMMSS(focusSec),
            breakDisplay,
            slopeText
        )
    elseif state == "break" then
        local remSec = getDisplayBreakRemainingSeconds(nowTs)
        local remDisplay = formatMMSS(remSec)
        if running then
            title = string.format("☕ %s", remDisplay)
        else
            title = string.format("⏸ ☕ %s", remDisplay)
        end

        local statusLabel = running and "휴식 중" or "휴식 일시정지"
        tooltip = string.format(
            "☕ %s\n남은 휴식: %s / 전체 %s",
            statusLabel,
            remDisplay,
            formatMMSS(breakDuration)
        )
    end

    if title ~= lastTitle then
        menubar:setTitle(title)
        lastTitle = title
    end
    if tooltip ~= lastTooltip then
        menubar:setTooltip(tooltip)
        lastTooltip = tooltip
    end
end

--------------------------------------------------------------------------------
-- 상태 전이 로직
--------------------------------------------------------------------------------
local function resetToIdle()
    stopTickTimer()
    state = "idle"
    running = false
    segmentStart = nil
    accumulatedFocus = 0
    breakResetFocus = 0
    breakDuration = 0
    accumulatedBreak = 0
    notifiedMilestone = 0
    saveLiveState()
    updateMenubar()
end

local function checkMilestone(focusSec)
    local milestone = math.floor(focusSec / MILESTONE_INTERVAL_SECONDS)
    if milestone <= 0 or milestone <= notifiedMilestone then
        return
    end

    notifiedMilestone = milestone
    saveLiveState()

    local focusMins = milestone * 25
    local breakBasis = math.max(0, focusSec - breakResetFocus)
    local breakMins = math.floor(breakBasis / 60)
    local earnedBreakSec = calculateBreakSeconds(focusSec, breakResetFocus)
    local breakDisplay = formatMMSS(earnedBreakSec)

    local extraNote = nil
    if breakMins > 0 and (breakMins % 100 == 75) then
        extraNote = "이후 휴식 3배 적립 (0.6x)"
    elseif breakMins > 0 and (breakMins % 100 == 0) then
        extraNote = "100분 주기 완료"
    end

    local title = string.format("🍅 집중 %d분 달성", focusMins)
    local body
    local toastMessage
    if extraNote then
        body = string.format("적립 휴식 %s · %s", breakDisplay, extraNote)
        toastMessage = string.format("🍅 %d분 달성! ☕ %s · %s", focusMins, breakDisplay, extraNote)
    else
        body = string.format("적립 휴식 %s (계속 집중하거나 메뉴에서 휴식 시작)", breakDisplay)
        toastMessage = string.format("🍅 %d분 달성! ☕ %s", focusMins, breakDisplay)
    end

    sendNotification(title, body, SOUND_MILESTONE, toastMessage)
end

local function completeBreak()
    resetToIdle()
    sendNotification(
        "☕ 휴식 종료",
        "휴식이 끝났습니다. 메뉴에서 다음 집중을 시작할 수 있습니다.",
        SOUND_BREAK_END,
        "☕ 휴식 종료! 대기 상태로 복귀"
    )
end

onTick = function()
    local nowTs = nowEpoch()
    if state == "focus" and running then
        local focusSec = getDisplayFocusSeconds(nowTs)
        checkMilestone(focusSec)
        updateMenubar(nowTs)
    elseif state == "break" and running then
        local remSec = getDisplayBreakRemainingSeconds(nowTs)
        if remSec <= 0 then
            completeBreak()
            return
        end
        updateMenubar(nowTs)
    else
        stopTickTimer()
        updateMenubar(nowTs)
    end
end

local function startFocus()
    local nowTs = nowEpoch()
    state = "focus"
    running = true
    segmentStart = nowTs
    accumulatedFocus = 0
    breakResetFocus = 0
    breakDuration = 0
    accumulatedBreak = 0
    notifiedMilestone = 0
    saveLiveState()
    startTickTimer()
    updateMenubar(nowTs)
    showToast("🍅 집중 시작")
end

pauseTimer = function()
    if not running or (state ~= "focus" and state ~= "break") then
        return
    end
    local nowTs = nowEpoch()
    if state == "focus" then
        accumulatedFocus = getRawFocusSeconds(nowTs)
    elseif state == "break" then
        accumulatedBreak = getRawBreakElapsedSeconds(nowTs)
        if accumulatedBreak >= breakDuration then
            completeBreak()
            return
        end
    end
    running = false
    segmentStart = nil
    stopTickTimer()
    saveLiveState()
    updateMenubar(nowTs)
end

local function resumeTimer()
    if running or (state ~= "focus" and state ~= "break") then
        return
    end
    local nowTs = nowEpoch()
    running = true
    segmentStart = nowTs
    saveLiveState()
    startTickTimer()
    updateMenubar(nowTs)
end

local function resetBreakOnly()
    if state ~= "focus" then
        return
    end
    local nowTs = nowEpoch()
    local focusSec = getDisplayFocusSeconds(nowTs)
    breakResetFocus = focusSec
    saveLiveState()
    updateMenubar(nowTs)
    showToast("↺ 휴식 시간 리셋 (☕ 00:00)")
end

local function startBreak()
    if state ~= "focus" then
        return
    end
    local nowTs = nowEpoch()
    local focusSec = getDisplayFocusSeconds(nowTs)
    local earnedBreakSec = calculateBreakSeconds(focusSec, breakResetFocus)
    if earnedBreakSec <= 0 then
        showToast("적립된 휴식 시간이 없습니다")
        return
    end

    recordFocusSession(focusSec)

    state = "break"
    running = true
    segmentStart = nowTs
    accumulatedFocus = 0
    breakResetFocus = 0
    breakDuration = earnedBreakSec
    accumulatedBreak = 0
    notifiedMilestone = 0
    saveLiveState()
    startTickTimer()
    updateMenubar(nowTs)
    showToast(string.format("☕ 휴식 시작 (%s)", formatMMSS(earnedBreakSec)))
end

local function finishFocusWithoutBreak()
    if state ~= "focus" then
        return
    end
    local nowTs = nowEpoch()
    local focusSec = getDisplayFocusSeconds(nowTs)
    if focusSec < MIN_RECORD_FOCUS_SECONDS then
        return
    end
    recordFocusSession(focusSec)
    resetToIdle()
    showToast(string.format("✅ 집중 기록 완료 (%s)", formatMMSS(focusSec)))
end

local function cancelTimer()
    resetToIdle()
    showToast("🍅 뽀모도로 초기화")
end

local function endBreakEarly()
    if state ~= "break" then
        return
    end
    resetToIdle()
    showToast("☕ 휴식 종료")
end

local function resetDailyStats()
    saveDailyStats({
        date = getTodayDateString(),
        focusSeconds = 0,
        sessions = 0,
    })
    updateMenubar()
    showToast("🗑 오늘 집중 기록 초기화")
end

--------------------------------------------------------------------------------
-- 리로드 시 상태 자동 복원
--------------------------------------------------------------------------------
local function restoreLiveState()
    local saved = hs.settings.get(SETTINGS_LIVE_STATE_KEY)
    if type(saved) ~= "table" then
        return
    end

    local savedState = saved.state
    if savedState ~= "focus" and savedState ~= "break" then
        hs.settings.clear(SETTINGS_LIVE_STATE_KEY)
        return
    end

    local nowTs = nowEpoch()
    state = savedState
    running = (saved.running == true)
    segmentStart = tonumber(saved.segmentStart)
    accumulatedFocus = math.max(0, tonumber(saved.accumulatedFocus) or 0)
    breakResetFocus = math.max(0, tonumber(saved.breakResetFocus) or 0)
    breakDuration = math.max(0, math.floor(tonumber(saved.breakDuration) or 0))
    accumulatedBreak = math.max(0, tonumber(saved.accumulatedBreak) or 0)
    notifiedMilestone = math.max(0, math.floor(tonumber(saved.notifiedMilestone) or 0))

    if state == "focus" then
        if running then
            if not segmentStart or segmentStart > nowTs + 60 then
                segmentStart = nowTs
            end
            local focusSec = getDisplayFocusSeconds(nowTs)
            -- breakResetFocus가 누적 집중 초보다 크지 않도록 보정
            if breakResetFocus > focusSec then
                breakResetFocus = focusSec
            end
            checkMilestone(focusSec)
            startTickTimer()
        else
            segmentStart = nil
            local focusSec = getDisplayFocusSeconds(nowTs)
            if breakResetFocus > focusSec then
                breakResetFocus = focusSec
            end
            stopTickTimer()
        end
    elseif state == "break" then
        if breakDuration <= 0 then
            resetToIdle()
            return
        end
        if running then
            if not segmentStart or segmentStart > nowTs + 60 then
                segmentStart = nowTs
            end
            local remSec = getDisplayBreakRemainingSeconds(nowTs)
            if remSec <= 0 then
                -- 이미 휴식 시간이 지난 경우 자동으로 대기 상태로 정리
                resetToIdle()
                return
            end
            startTickTimer()
        else
            segmentStart = nil
            stopTickTimer()
            if accumulatedBreak >= breakDuration then
                resetToIdle()
                return
            end
        end
    end
end

--------------------------------------------------------------------------------
-- 드롭다운 메뉴 구성 (클릭 시 지연 생성)
--------------------------------------------------------------------------------
local function buildMenu()
    local nowTs = nowEpoch()
    local stats = loadDailyStats()
    local menu = {}

    if state == "idle" then
        table.insert(menu, { title = "🍅 대기 중 (25분 단위 알림)", disabled = true })
        table.insert(menu, { title = "-" })
        table.insert(menu, { title = "▶ 집중 시작", fn = startFocus })
    elseif state == "focus" then
        local focusSec = getDisplayFocusSeconds(nowTs)
        local earnedBreakSec = calculateBreakSeconds(focusSec, breakResetFocus)
        local slopeText = formatSlope(getCurrentSlope(focusSec, breakResetFocus))
        local breakBasis = math.max(0, focusSec - breakResetFocus)

        local headerStatus = running and "🍅 집중 중" or "⏸ 집중 일시정지"
        table.insert(menu, {
            title = string.format("%s · 누적 %s", headerStatus, formatMMSS(focusSec)),
            disabled = true,
        })
        table.insert(menu, {
            title = string.format("☕ 적립 휴식 %s · 현재 기울기 %s", formatMMSS(earnedBreakSec), slopeText),
            disabled = true,
        })
        table.insert(menu, { title = "-" })

        if running then
            table.insert(menu, { title = "⏸ 일시정지", fn = pauseTimer })
        else
            table.insert(menu, { title = "▶ 재개", fn = resumeTimer })
        end

        table.insert(menu, {
            title = string.format("☕ 휴식 시작 (%s)", formatMMSS(earnedBreakSec)),
            disabled = (earnedBreakSec <= 0),
            fn = startBreak,
        })

        table.insert(menu, {
            title = "↺ 휴식 시간만 리셋 (☕ → 00:00)",
            disabled = (breakBasis < 1),
            fn = resetBreakOnly,
        })

        if focusSec >= MIN_RECORD_FOCUS_SECONDS then
            table.insert(menu, {
                title = "✅ 휴식 없이 집중 기록 종료",
                fn = finishFocusWithoutBreak,
            })
        end

        table.insert(menu, {
            title = "✕ 전체 취소 / 리셋",
            fn = cancelTimer,
        })
    elseif state == "break" then
        local remSec = getDisplayBreakRemainingSeconds(nowTs)
        local headerStatus = running and "☕ 휴식 중" or "⏸ 휴식 일시정지"
        table.insert(menu, {
            title = string.format("%s · 남은 %s / 전체 %s", headerStatus, formatMMSS(remSec), formatMMSS(breakDuration)),
            disabled = true,
        })
        table.insert(menu, { title = "-" })

        if running then
            table.insert(menu, { title = "⏸ 일시정지", fn = pauseTimer })
        else
            table.insert(menu, { title = "▶ 재개", fn = resumeTimer })
        end

        table.insert(menu, {
            title = "🍅 바로 다음 집중 시작",
            fn = startFocus,
        })

        table.insert(menu, {
            title = "⏹ 휴식 종료",
            fn = endBreakEarly,
        })
    end

    table.insert(menu, { title = "-" })
    table.insert(menu, {
        title = string.format("📊 오늘 누적: %s (%d세션)", formatKoreanDuration(stats.focusSeconds), stats.sessions),
        disabled = true,
    })
    table.insert(menu, {
        title = "🗑 오늘 기록 초기화",
        disabled = (stats.focusSeconds == 0 and stats.sessions == 0),
        fn = resetDailyStats,
    })

    table.insert(menu, { title = "-" })
    table.insert(menu, {
        title = "🔔 알림 소리",
        checked = soundEnabled,
        fn = function()
            setSoundEnabled(not soundEnabled)
            showToast(soundEnabled and "🔔 뽀모도로 알림 소리 켜짐" or "🔕 뽀모도로 알림 소리 꺼짐")
        end,
    })
    table.insert(menu, {
        title = "⏻ 뽀모도로 끄기 (⌃⌥⌘P로 다시 켜기)",
        fn = function()
            -- 메뉴 콜백 안에서 자기 자신(메뉴 막대)을 지우지 않도록 다음 틱으로 미룸
            hs.timer.doAfter(0, M.disable)
        end,
    })

    return menu
end

--------------------------------------------------------------------------------
-- 초기화 및 모듈 내보내기
--------------------------------------------------------------------------------
local function loadEnabledSetting()
    local saved = hs.settings.get(SETTINGS_ENABLED_KEY)
    -- 저장값이 없으면 기존 동작대로 켜진 상태로 시작
    return saved == nil or saved == true
end

local function activate()
    if enabled then
        return
    end
    enabled = true

    menubar = hs.menubar.new(true, "pomodoro")
    if menubar then
        menubar:setMenu(buildMenu)
    end
    M._menubar = menubar
    lastTitle = nil
    lastTooltip = nil

    restoreLiveState()
    updateMenubar()
end

local function deactivate()
    if not enabled then
        return
    end
    -- 꺼져 있는 동안 시간이 흐르지 않도록 실행 중이면 일시정지 상태로 저장
    if running then
        pauseTimer()
    end
    enabled = false

    stopTickTimer()
    if sleepWatcher then
        sleepWatcher:stop()
        sleepWatcher = nil
        M._sleepWatcher = nil
    end
    if menubar then
        menubar:delete()
        menubar = nil
        M._menubar = nil
    end
    lastTitle = nil
    lastTooltip = nil
end

function M.enable()
    hs.settings.set(SETTINGS_ENABLED_KEY, true)
    if not enabled then
        activate()
        showToast("🍅 뽀모도로 켜짐")
    end
end

function M.disable()
    hs.settings.set(SETTINGS_ENABLED_KEY, false)
    if enabled then
        deactivate()
        showToast("🍅 뽀모도로 꺼짐")
    end
end

function M.toggle()
    if enabled then
        M.disable()
    else
        M.enable()
    end
end

function M.isEnabled()
    return enabled
end

local function init()
    loadSoundSetting()
    if loadEnabledSetting() then
        activate()
    end
end

-- 꺼져 있을 때는 타이머 조작 API를 무시 (메뉴 막대 없이 타이머가 도는 것 방지)
local function whenEnabled(fn)
    return function(...)
        if enabled then
            return fn(...)
        end
    end
end

-- 외부 디버깅/테스트용 공개 API
M.calculateBreakSeconds = calculateBreakSeconds
M.getCurrentSlope = getCurrentSlope
M.startFocus = whenEnabled(startFocus)
M.pause = whenEnabled(pauseTimer)
M.resume = whenEnabled(resumeTimer)
M.startBreak = whenEnabled(startBreak)
M.resetBreakOnly = whenEnabled(resetBreakOnly)
M.finishFocusWithoutBreak = whenEnabled(finishFocusWithoutBreak)
M.cancel = whenEnabled(cancelTimer)
M.endBreak = whenEnabled(endBreakEarly)
M.getDailyStats = loadDailyStats
M.resetDailyStats = resetDailyStats
M.setSoundEnabled = setSoundEnabled
M.isSoundEnabled = function() return soundEnabled end
M.getState = function()
    return {
        state = state,
        running = running,
        segmentStart = segmentStart,
        accumulatedFocus = accumulatedFocus,
        breakResetFocus = breakResetFocus,
        breakDuration = breakDuration,
        accumulatedBreak = accumulatedBreak,
        notifiedMilestone = notifiedMilestone,
    }
end

init()

return M
