-- 메뉴 막대 다음 일정 (맥 캘린더). 예: "📅 14:00 팀 주간회의"
-- init.lua에서 `nextEvent = require("next_event")`로 로드해 전역 변수에 보관합니다.
-- 일정은 calendar_helper/CalendarHelper.app이 읽어 JSON으로 저장하고, 여기서는 표시만 합니다.

local M = {}

--------------------------------------------------------------------------------
-- 상수 정의
--------------------------------------------------------------------------------
local TITLE_CHARS = 10            -- 메뉴 막대에 보이는 제목 길이
local STARTED_GRACE = 5 * 60      -- 시작한 일정을 이만큼 더 보여준 뒤 다음 일정으로 넘어감
local POLL_SECONDS = 5
local HELPER_CHECK_SECONDS = 60
local MENU_LIMIT = 25

local HELPER_ID = "local.hammerspoon.calendarhelper"
local HELPER_APP = hs.configdir .. "/calendar_helper/CalendarHelper.app"
local EVENTS_FILE = os.getenv("HOME") .. "/Library/Caches/" .. HELPER_ID .. "/events.json"
local PRIVACY_URL = "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars"
local WEEKDAYS = { "일", "월", "화", "수", "목", "금", "토" }

--------------------------------------------------------------------------------
-- 내부 상태
--------------------------------------------------------------------------------
local menubar, pollTimer, helperTimer
local status, events = "waiting", {}
local lastRaw, lastTitle, lastTooltip

--------------------------------------------------------------------------------
-- 유틸리티
--------------------------------------------------------------------------------
local function shorten(s, n)
    local cut = utf8.len(s) and utf8.offset(s, n + 1)
    if cut and cut <= #s then return s:sub(1, cut - 1) .. "…" end
    return s
end

local function dayStart(ts, offset)
    local d = os.date("*t", ts)
    return os.time({ year = d.year, month = d.month, day = d.day + (offset or 0), hour = 0 })
end

local function eventTitle(e)
    local title = tostring(e.title or ""):gsub("[\0-\31\127]", " ")
    return title ~= "" and title or "(제목 없음)"
end

local function dayLabel(day0, now)
    local date = string.format("%s (%s)", os.date("%m/%d", day0), WEEKDAYS[os.date("*t", day0).wday])
    if day0 == dayStart(now) then return "오늘 " .. date end
    if day0 == dayStart(now, 1) then return "내일 " .. date end
    return date
end

-- 오늘은 "14:00", 내일은 "내일 14:00", 그 뒤는 "12/25 14:00"
local function startText(ts, now)
    local day0 = dayStart(ts)
    if day0 <= dayStart(now) then return os.date("%H:%M", ts) end
    if day0 == dayStart(now, 1) then return "내일 " .. os.date("%H:%M", ts) end
    return os.date("%m/%d %H:%M", ts)
end

--------------------------------------------------------------------------------
-- 일정 읽기
--------------------------------------------------------------------------------
local function startHelper()
    -- open으로 실행해야 권한 요청이 Hammerspoon이 아닌 보조 앱 이름으로 처리됨 (이미 실행 중이면 그대로 둠)
    M._task = hs.task.new("/usr/bin/open", nil, { "-g", HELPER_APP })
    if M._task then M._task:start() end
end

local function ensureHelper()
    -- 권한이 거부된 상태에서는 반복 실행하지 않고, 메뉴를 열 때만 다시 시도
    if status ~= "denied" and #hs.application.applicationsForBundleID(HELPER_ID) == 0 then startHelper() end
end

local function readEvents()
    local f = io.open(EVENTS_FILE, "r")
    if not f then return end
    local raw = f:read("a")
    f:close()
    if raw == lastRaw then return end
    lastRaw = raw
    local ok, data = pcall(hs.json.decode, raw)
    if ok and type(data) == "table" and type(data.events) == "table" then
        status, events = data.status, data.events
    end
end

-- 다음 일정과, 같은 시각에 시작하는 다른 일정 수를 돌려줌
-- 종일 일정은 시각이 없으므로 메뉴 막대에는 띄우지 않음
local function findNext(list, now)
    local found, others = nil, 0
    for _, e in ipairs(list) do
        if not e.allDay and (e.start > now or (now < e.start + STARTED_GRACE and now < e["end"])) then
            if not found then
                found = e
            elseif e.start == found.start then
                others = others + 1
            end
        end
    end
    return found, others
end

--------------------------------------------------------------------------------
-- 메뉴 막대
--------------------------------------------------------------------------------
local function titleText(now)
    if status == "denied" then return "📅 권한 필요", "캘린더 접근 권한이 필요합니다" end
    if status ~= "ok" then return "📅 …", "캘린더 권한을 기다리는 중" end
    local e, others = findNext(events, now)
    if not e then return "📅 일정 없음", "앞으로 7일 안에 시각이 정해진 일정이 없습니다" end
    local when, title = startText(e.start, now), eventTitle(e)
    local more = others > 0 and string.format(" 외 %d", others) or ""
    return string.format("📅 %s %s%s", when, shorten(title, TITLE_CHARS), more),
        string.format("%s~%s\n%s%s", when, os.date("%H:%M", e["end"]), title, more)
end

local function update()
    if not menubar then return end
    readEvents()
    local title, tooltip = titleText(os.time())
    if title ~= lastTitle then
        menubar:setTitle(title)
        lastTitle = title
    end
    if tooltip ~= lastTooltip then
        menubar:setTooltip(tooltip)
        lastTooltip = tooltip
    end
end

local function openCalendar()
    hs.application.launchOrFocusByBundleID("com.apple.iCal")
end

local function buildMenu()
    update()
    local now = os.time()
    local menu = {}
    if status ~= "ok" then
        startHelper()                    -- 방금 권한을 켰다면 바로 다시 읽음
        menu[1] = { title = "캘린더 접근 권한이 필요합니다", disabled = true }
        menu[2] = { title = "⚙️ 캘린더 권한 설정 열기", fn = function() hs.urlevent.openURL(PRIVACY_URL) end }
        return menu
    end

    local today = dayStart(now)
    local byDay, days, shown = {}, {}, 0
    for _, e in ipairs(events) do
        if shown >= MENU_LIMIT then break end
        local day0 = math.max(today, dayStart(e.start))
        if not byDay[day0] then
            byDay[day0] = {}
            days[#days + 1] = day0
        end
        table.insert(byDay[day0], e)
        shown = shown + 1
    end
    table.sort(days)

    local nextOne = findNext(events, now)
    if days[1] ~= today then
        menu[#menu + 1] = { title = dayLabel(today, now), disabled = true }
        menu[#menu + 1] = { title = "일정 없음", indent = 1, disabled = true }
    end
    for _, day0 in ipairs(days) do
        if #menu > 0 then menu[#menu + 1] = { title = "-" } end
        menu[#menu + 1] = { title = dayLabel(day0, now), disabled = true }
        for _, e in ipairs(byDay[day0]) do
            local when = e.allDay and "종일" or (os.date("%H:%M", e.start) .. "~" .. os.date("%H:%M", e["end"]))
            menu[#menu + 1] = {
                title = when .. "  " .. shorten(eventTitle(e), 40), indent = 1,
                checked = e == nextOne,
                disabled = not e.allDay and e["end"] <= now,      -- 끝난 일정은 흐리게
                tooltip = e.calendar,
                fn = openCalendar,
            }
        end
    end
    menu[#menu + 1] = { title = "-" }
    menu[#menu + 1] = { title = "캘린더 열기", fn = openCalendar }
    return menu
end

--------------------------------------------------------------------------------
-- 초기화
--------------------------------------------------------------------------------
menubar = hs.menubar.new(true, "nextEvent")
if menubar then menubar:setMenu(buildMenu) end
pollTimer = hs.timer.doEvery(POLL_SECONDS, update)
helperTimer = hs.timer.doEvery(HELPER_CHECK_SECONDS, ensureHelper)
M._keep = { menubar, pollTimer, helperTimer }
update()
startHelper()

-- 테스트용
M._titleText = titleText
M._menu = buildMenu
M._title = function() return lastTitle, status end

return M
