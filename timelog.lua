-- 24시간 시간 기록 스톱워치 (멈추지 않는 기록 + 주기 확인 + 수면 방해금지)
-- init.lua에서 `timelog = require("timelog")`로 로드해 전역 변수에 보관합니다.
-- 기록 위치: ~/TimeLog/YYYY-MM-DD.csv

local M = {}

--------------------------------------------------------------------------------
-- 상수 정의
--------------------------------------------------------------------------------
local cfg = {
    tick = 3,                    -- 상태 점검 간격(초)
    stage2After = 60,            -- 무응답 1분: 화면 가운데로 확대
    snooze = 5 * 60,             -- 미루기 길이
    away = 10 * 60,              -- 자리 비움으로 보는 무입력 시간
    confirmGrace = 5 * 60,       -- 확인 주기를 이만큼 넘긴 꼬리는 "미확인"
    sleepMinOverlap = 30 * 60,   -- 수면으로 자동 기록할 최소 겹침
    sleepEdge = 60 * 60,         -- 수면 시간대 앞뒤로 함께 수면으로 볼 여유
    dir = os.getenv("HOME") .. "/TimeLog",
}
M._cfg = cfg

local KEY_LIVE = "timelogLive"
local KEY_RECENTS = "timelogRecents"
local KEY_INTERVAL = "timelogIntervalMinutes"
local KEY_SLEEP = "timelogSleepWindow"
local KEY_SOUND = "timelogSoundEnabled"

local UNSET = "미지정"
local AWAY_TITLE = "자리 비움"
local SLEEP_TITLE = "수면"
local ST_OK, ST_UNKNOWN, ST_AUTO = "확인", "미확인", "자동"
-- "초"는 엑셀에서 합계를 내기 위한 숫자, "누적"은 그날 같은 제목의 합계
local CSV_HEADER = "날짜,시작,종료,경과,제목,상태,초,누적"
local CSV_HEADER_START = "날짜,시작,종료,"      -- 예전 형식의 머리글도 알아봄
local BOM = "\239\187\191"
local HOTKEY_MODS = { "ctrl", "alt", "cmd" }
local INTERVAL_PRESETS = { 15, 30, 60 }
local INTERVAL_MAX = 24 * 60                    -- 직접 입력할 수 있는 최대 확인 주기(분)
-- 확인 시점의 기준(자정). 여기서부터 주기만큼씩 떨어진 시각에만 물어봄 (15분이면 매시 00·15·30·45분)
local GRID_BASE = os.time({ year = 2026, month = 1, day = 1, hour = 0, min = 0, sec = 0 })

--------------------------------------------------------------------------------
-- 내부 상태
--------------------------------------------------------------------------------
local live                       -- 진행 중인 기록 (hs.settings에 저장)
local recents = {}
local intervalMinutes = 15
local sleepWindow = { enabled = true, from = 23 * 60 + 30, to = 7 * 60 }  -- 자정 기준 분
local soundEnabled = true

local menubar, tickTimer, clockTimer, powerWatcher, switchHotkey, dismissHotkey
local lastMenuTitle
local lastTick, lastSaved = nil, 0
local screensAsleep = false
local lastMouse, lastMouseMoved = nil, 0
local meetingCache = { at = -math.huge, value = false }
local lastCurrentPos = 0
local ui = nil                   -- 현재 떠 있는 창
local uiSerial = 0

--------------------------------------------------------------------------------
-- 유틸리티
--------------------------------------------------------------------------------
local function now()
    return math.floor(hs.timer.secondsSinceEpoch())
end

local function hhmm(ts)
    return os.date("%H:%M", ts)
end

local function minutesToText(m)
    return string.format("%02d:%02d", math.floor(m / 60), m % 60)
end

-- 스톱워치 표기: 60분 미만은 MM:SS, 60분부터 HH:MM:SS
local function stopwatchText(sec)
    sec = math.floor(math.max(0, sec))
    local h, m, s = math.floor(sec / 3600), math.floor(sec / 60) % 60, sec % 60
    if h > 0 then return string.format("%02d:%02d:%02d", h, m, s) end
    return string.format("%02d:%02d", m, s)
end

-- 문장 안에서 쓰는 표기 (시각과 헷갈리지 않도록 단위를 붙임)
local function durationText(sec)
    sec = math.floor(math.max(0, sec))
    local h, m, s = math.floor(sec / 3600), math.floor(sec / 60) % 60, sec % 60
    if h > 0 then return string.format("%d시간 %d분 %d초", h, m, s) end
    if m > 0 then return string.format("%d분 %d초", m, s) end
    return string.format("%d초", s)
end

local function dayStart(ts, offset)
    local d = os.date("*t", ts)
    return os.time({ year = d.year, month = d.month, day = d.day + (offset or 0), hour = 0, min = 0, sec = 0 })
end

local function cleanTitle(s)
    -- %s, %c는 로캘에 따라 한글 바이트까지 걸리므로 ASCII만 직접 지정
    s = tostring(s or ""):gsub("[\0-\31\127]", " "):gsub("^ +", ""):gsub(" +$", "")
    local cut = utf8.len(s) and utf8.offset(s, 61)
    if cut then s = s:sub(1, cut - 1) end
    return s
end

local function shorten(s, n)
    local cut = utf8.len(s) and utf8.offset(s, n + 1)
    if cut and cut <= #s then return s:sub(1, cut - 1) .. "…" end
    return s
end

local function toast(text, sec)
    hs.alert.show(text, sec or 2.5)
end

local function playSound(name)
    if not soundEnabled then return end
    local s = hs.sound.getByName(name)
    if s then s:play() end
end

local function saveLive()
    lastSaved = now()
    hs.settings.set(KEY_LIVE, live)
end

--------------------------------------------------------------------------------
-- CSV 저장 (날짜별 파일, 해석할 수 없는 줄은 그대로 보존)
--------------------------------------------------------------------------------
local function dayPath(day0)
    return cfg.dir .. "/" .. os.date("%Y-%m-%d", day0) .. ".csv"
end

local function csvSplit(line)
    local out, i = {}, 1
    while true do
        if line:sub(i, i) == '"' then
            local buf, j = {}, i + 1
            while true do
                local q = line:find('"', j, true)
                if not q then return nil end
                buf[#buf + 1] = line:sub(j, q - 1)
                if line:sub(q + 1, q + 1) == '"' then
                    buf[#buf + 1] = '"'
                    j = q + 2
                else
                    i = q + 1
                    break
                end
            end
            out[#out + 1] = table.concat(buf)
        else
            local c = line:find(",", i, true) or (#line + 1)
            out[#out + 1] = line:sub(i, c - 1)
            i = c
        end
        if i > #line then return out end
        i = i + 1   -- 쉼표 건너뛰기
    end
end

local function csvField(s)
    if s:find('[",]') then return '"' .. s:gsub('"', '""') .. '"' end
    return s
end

local function parseClock(s, day0)
    local h, m, sec = tostring(s or ""):match("^%s*(%d+):(%d+):?(%d*)%s*$")
    if not h then return nil end
    local d = os.date("*t", day0)
    return os.time({ year = d.year, month = d.month, day = d.day, hour = tonumber(h), min = tonumber(m), sec = tonumber(sec) or 0 })
end

local function clockText(ts, day0)
    if ts >= dayStart(day0, 1) then return "24:00:00" end
    return os.date("%H:%M:%S", ts)
end

-- 파일이 없으면 빈 목록, 읽을 수 없으면 nil (덮어쓰기 방지)
local function readDay(day0)
    local f, err, code = io.open(dayPath(day0), "rb")
    if not f then
        if code == 2 then return {} end
        return nil, err
    end
    local text = f:read("a")
    f:close()
    if not text then return nil, "read failed" end
    if text:sub(1, 3) == BOM then text = text:sub(4) end

    local rows = {}
    for line in text:gmatch("[^\r\n]+") do
        if line:sub(1, #CSV_HEADER_START) ~= CSV_HEADER_START then
            local c = csvSplit(line)
            local a = c and parseClock(c[2], day0)
            local b = c and parseClock(c[3], day0)
            if a and b and c[5] then
                rows[#rows + 1] = { a = a, b = b, title = c[5], status = c[6] or "" }
            else
                rows[#rows + 1] = { raw = line }
            end
        end
    end
    return rows
end

local function writeDay(day0, rows)
    local out = { BOM .. CSV_HEADER }
    local sums = {}
    for _, r in ipairs(rows) do
        if r.raw then
            out[#out + 1] = r.raw
        else
            local sec = math.floor(r.b - r.a)
            sums[r.title] = (sums[r.title] or 0) + sec
            out[#out + 1] = table.concat({
                os.date("%Y-%m-%d", day0), clockText(r.a, day0), clockText(r.b, day0),
                stopwatchText(sec), csvField(r.title), csvField(r.status),
                tostring(sec), stopwatchText(sums[r.title]),
            }, ",")
        end
    end
    hs.fs.mkdir(cfg.dir)
    local path = dayPath(day0)
    local tmp = path .. ".tmp"
    local f, err = io.open(tmp, "wb")
    if not f then return false, err end
    local ok, werr = f:write(table.concat(out, "\n"), "\n")
    local closed, cerr = f:close()
    if not ok or not closed then
        os.remove(tmp)
        return false, werr or cerr
    end
    return os.rename(tmp, path)
end

local sumsCache                  -- 오늘 파일에 저장된 제목별 합계 { day0, sums }

local function savedSums(day0)
    if not sumsCache or sumsCache.day0 ~= day0 then
        local sums = {}
        for _, r in ipairs(readDay(day0) or {}) do
            if r.a then sums[r.title] = (sums[r.title] or 0) + r.b - r.a end
        end
        for _, p in ipairs(live.pending or {}) do      -- 아직 저장하지 못한 기록도 포함
            if p.a >= day0 then sums[p.title] = (sums[p.title] or 0) + p.b - p.a end
        end
        sumsCache = { day0 = day0, sums = sums }
    end
    return sumsCache.sums
end

-- 스톱워치 값: 오늘 같은 제목으로 쌓인 시간 + 지금 진행 중인 시간
local function currentTotal(t)
    local day0 = dayStart(t)
    return (savedSums(day0)[live.title] or 0) + math.max(0, t - math.max(live.start, day0))
end

local function mergeRows(rows)
    local out = {}
    for _, r in ipairs(rows) do
        local p = out[#out]
        -- "자리 비움"은 나중에 구간별로 답을 채워야 하므로 합치지 않음
        if p and p.a and r.a and p.b == r.a and p.title == r.title and p.status == r.status and r.title ~= AWAY_TITLE then
            p.b = r.b
        else
            out[#out + 1] = r
        end
    end
    return out
end

local function insertInDay(day0, row)
    local rows, err = readDay(day0)
    if not rows then return false, err end
    local pos = #rows + 1
    while pos > 1 and rows[pos - 1].a and rows[pos - 1].a > row.a do pos = pos - 1 end
    table.insert(rows, pos, row)
    return writeDay(day0, mergeRows(rows))
end

-- 저장에 실패한 기록은 live.pending에 남겨 두고 다음 기회에 다시 시도
local function flushPending()
    if not live.pending or #live.pending == 0 then return true end
    local left, failure = {}, nil
    for _, p in ipairs(live.pending) do
        local ok, err = false, failure
        if not failure then
            ok, err = insertInDay(dayStart(p.a), { a = p.a, b = p.b, title = p.title, status = p.status })
        end
        if not ok then
            failure = err or "unknown"
            left[#left + 1] = p
        end
    end
    live.pending = left
    sumsCache = nil
    saveLive()
    if failure then
        print("[timelog] 저장 실패: " .. tostring(failure))
        return false
    end
    return true
end

local function record(title, a, b, status)
    live.pending = live.pending or {}
    while a < b do
        local stop = math.min(b, dayStart(a, 1))
        table.insert(live.pending, { a = a, b = stop, title = title, status = status })
        sumsCache = nil
        a = stop
    end
    if not flushPending() then
        toast("⚠️ 시간 기록 파일을 저장하지 못했습니다. 다시 시도합니다.", 4)
    end
end

local function relabel(a, b, title, status)
    flushPending()
    local day0, allOk = dayStart(a), true
    while day0 < b do
        local rows = readDay(day0)
        if rows then
            for _, r in ipairs(rows) do
                if r.a and r.a >= a and r.b <= b then
                    r.title, r.status = title, status
                end
            end
            allOk = writeDay(day0, mergeRows(rows)) and allOk
        else
            allOk = false
        end
        day0 = dayStart(day0, 1)
    end
    sumsCache = nil
    if not allOk then toast("⚠️ 기록을 고치지 못했습니다. 파일이 열려 있는지 확인하세요.", 4) end
    return allOk
end

--------------------------------------------------------------------------------
-- 수면 방해금지
--------------------------------------------------------------------------------
local function sleepBounds(ts, offset)
    local d = os.date("*t", ts)
    local nextDay = sleepWindow.to <= sleepWindow.from and 1 or 0
    local day = d.day + offset
    return os.time({ year = d.year, month = d.month, day = day, hour = 0, min = sleepWindow.from, sec = 0 }),
        os.time({ year = d.year, month = d.month, day = day + nextDay, hour = 0, min = sleepWindow.to, sec = 0 })
end

local function inSleepWindow(ts)
    if not sleepWindow.enabled then return false end
    for offset = -1, 0 do
        local ws, we = sleepBounds(ts, offset)
        if ts >= ws and ts < we then return true end
    end
    return false
end

-- 자리 비움 [a, b]를 수면 구간과 나머지 구간으로 나눔
local function splitAway(a, b)
    local pieces, cursor = {}, a
    if sleepWindow.enabled then
        local offset = -1
        while true do
            local ws, we = sleepBounds(a, offset)
            if ws >= b then break end
            local s, e = math.max(a, ws), math.min(b, we)
            if e - s >= cfg.sleepMinOverlap then
                if ws - a > 0 and ws - a <= cfg.sleepEdge then s = a end
                if b - we > 0 and b - we <= cfg.sleepEdge then e = b end
                s = math.max(s, cursor)
                if s > cursor then pieces[#pieces + 1] = { a = cursor, b = s } end
                pieces[#pieces + 1] = { a = s, b = e, sleep = true }
                cursor = e
            end
            offset = offset + 1
        end
    end
    if cursor < b then pieces[#pieces + 1] = { a = cursor, b = b } end
    return pieces
end

--------------------------------------------------------------------------------
-- 진행 중인 기록
--------------------------------------------------------------------------------
local function touchRecent(title)
    if title == UNSET or title == AWAY_TITLE then return end
    for i = #recents, 1, -1 do
        if recents[i] == title then table.remove(recents, i) end
    end
    table.insert(recents, 1, title)
    while #recents > 20 do table.remove(recents) end
    hs.settings.set(KEY_RECENTS, recents)
end

-- 마지막 확인까지는 "확인", 그 뒤는 "미확인"으로 나눠 기록
local function recordUnconfirmed(t)
    local mark = math.max(live.start, math.min(live.confirmedAt, t))
    if mark - live.start < 60 then mark = live.start end    -- 몇 초짜리 조각은 남기지 않음
    record(live.title, live.start, mark, ST_OK)
    record(live.title, mark, t, ST_UNKNOWN)
end

-- 현재 기록을 t에서 닫아 파일로 옮김 (live.start는 호출한 쪽에서 새로 정함)
local function closeCurrent(t, confirmed)
    if t <= live.start then return end
    if live.title == UNSET then
        record(UNSET, live.start, t, ST_UNKNOWN)
        return
    end
    if confirmed or t - live.confirmedAt <= intervalMinutes * 60 + cfg.confirmGrace then
        record(live.title, live.start, t, ST_OK)
    else
        recordUnconfirmed(t)
    end
end

-- 가장 최근에 지나간 확인 시점. 제목을 바꾸거나 답한 시각과 무관하게 고정됨
local function lastCheckpoint(t)
    local step = intervalMinutes * 60
    return t - (t - GRID_BASE) % step
end

local function checkDue(t)
    return live.forceCheck or lastCheckpoint(t) > math.max(live.confirmedAt, live.gridFrom or 0)
end

local function nextCheckAt(t)
    local at = checkDue(t) and t or lastCheckpoint(t) + intervalMinutes * 60
    return math.max(at, live.snoozeUntil or 0)
end

local function clearPromptState()
    live.promptSince = nil
    live.snoozeUntil = nil
    live.snoozed = nil
end

local function confirmCurrent(t)
    live.confirmedAt = t
    live.forceCheck = nil
    clearPromptState()
    saveLive()
end

local function switchTitle(title, from)
    local t = now()
    from = math.max(live.start, math.min(from or t, t))
    closeCurrent(from, true)
    live.title = title
    live.start = from
    touchRecent(title)
    confirmCurrent(t)
end

--------------------------------------------------------------------------------
-- 회의(마이크·카메라) 및 입력 감지
--------------------------------------------------------------------------------
local function detectMeeting()
    -- 출력 겸용 장치는 음악 재생만으로도 사용 중이 되므로 입력 전용 장치만 봄
    for _, dev in ipairs(hs.audiodevice.allInputDevices() or {}) do
        if not dev:isOutputDevice() and dev:inUse() then return true end
    end
    for _, cam in ipairs(hs.camera.allCameras() or {}) do
        if cam:isInUse() then return true end
    end
    return false
end

local function inMeeting(t)
    if math.abs(t - meetingCache.at) >= 10 then
        local ok, value = pcall(detectMeeting)
        meetingCache.at = t
        meetingCache.value = ok and value or false
    end
    return meetingCache.value
end

local function isLocked()
    local p = hs.caffeinate.sessionProperties()
    return p ~= nil and p.CGSSessionScreenIsLocked == true
end

-- 원격 제어 입력은 HID 유휴 시간에 잡히지 않을 수 있어 마우스 이동도 함께 봄
local function idleSeconds(t)
    local p = hs.mouse.absolutePosition()
    if p then
        if lastMouse and (p.x ~= lastMouse.x or p.y ~= lastMouse.y) then lastMouseMoved = t end
        lastMouse = { x = p.x, y = p.y }
    end
    return math.max(0, math.floor(math.min(hs.host.idleTime(), t - lastMouseMoved)))
end

--------------------------------------------------------------------------------
-- 확인 창 (평소에는 존재하지 않고, 물어볼 때만 만들었다가 지움)
--------------------------------------------------------------------------------
local HTML = [==[<!DOCTYPE html><html lang="ko"><head><meta charset="utf-8"><style>
:root{--bg:#fff;--fg:#1d1d1f;--sub:#6e6e73;--line:#d2d2d7;--row:#f5f5f7;--hot:#0a66d6;--hotfg:#fff}
@media (prefers-color-scheme:dark){:root{--bg:#1e1e20;--fg:#f5f5f7;--sub:#a1a1a6;--line:#48484a;--row:#2c2c2e;--hot:#3b8cff;--hotfg:#fff}}
*{box-sizing:border-box}html,body{margin:0;background:transparent;overflow:hidden;cursor:default;-webkit-user-select:none}
body{font:13px/1.4 -apple-system,"Apple SD Gothic Neo",sans-serif;color:var(--fg)}
#card{width:340px;padding:14px;background:var(--bg);border:1px solid var(--line);border-radius:12px}
h1{font-size:15px;margin:0 0 2px;word-break:keep-all;overflow-wrap:anywhere}
#sub{color:var(--sub);font-size:12px;margin-bottom:10px}#sub:empty{display:none}
button{font:inherit;color:inherit;border:0;background:none}
.opt{display:flex;gap:9px;align-items:center;width:100%;text-align:left;padding:6px 8px;margin-bottom:4px;border-radius:7px;background:var(--row)}
.opt span:last-child{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.opt:hover{background:var(--hot);color:var(--hotfg)}.opt:hover .k{color:var(--hotfg)}
.k{flex:none;width:14px;text-align:center;font-weight:600;color:var(--sub);font-variant-numeric:tabular-nums}
input{width:100%;font:inherit;color:inherit;padding:7px 9px;margin-top:4px;border:1px solid var(--line);border-radius:7px;background:var(--bg);outline:none}
input:focus{border-color:var(--hot);box-shadow:0 0 0 2px color-mix(in srgb,var(--hot) 30%,transparent)}
#foot{display:flex;justify-content:space-between;align-items:center;gap:8px;margin-top:9px;color:var(--sub);font-size:11px}
#foot button:hover{color:var(--hot)}
</style></head><body><div id="card"><h1 id="h"></h1><div id="sub"></div><div id="opts"></div>
<input id="in" maxlength="60" autocomplete="off" spellcheck="false"><div id="foot"><span id="hint"></span><button id="act"></button></div></div>
<script>
const D=__DATA__, $=id=>document.getElementById(id);
let step=1, picked=null, list=[], done=false;
const send=m=>webkit.messageHandlers.timelog.postMessage(Object.assign({id:D.id},m));
const size=type=>send({type,height:$('card').offsetHeight});
function finish(m){if(done)return;done=true;send(m)}
function render(){
  $('h').textContent=step===1?D.heading:'“'+picked+'” 언제부터 했나요?';
  $('sub').textContent=step===1?D.sub:'숫자키로 고르세요. Enter는 지금부터입니다.';
  list=step===1?D.options:D.times;
  $('opts').replaceChildren(...list.map((o,i)=>{
    const b=document.createElement('button'),k=document.createElement('span'),t=document.createElement('span');
    b.className='opt';k.className='k';k.textContent=i+1;t.textContent=o.label;b.append(k,t);b.onclick=()=>choose(i);return b}));
  $('in').style.display='';
  $('in').value='';$('in').placeholder=step===1?'다른 일이면 여기에 입력 후 Enter':'몇 분 전인지 직접 입력하려면 m 다음에 숫자';
  $('hint').textContent=step===1?D.hint:'';
  $('act').textContent=step===2?'뒤로':D.action;
  $('in').focus();
}
function setTitle(t){
  if(D.times.length===0||(D.current&&t===D.current)){finish({type:'answer',title:t});return}
  picked=t;step=2;render();size('resize');
}
function choose(i){
  if(done)return;const o=list[i];if(!o)return;
  if(step===1){if(o.keep)finish({type:'answer',keep:true});else setTitle(o.title)}
  else finish({type:'answer',title:picked,ago:o.ago,at:o.at});
}
function submit(){
  if(done)return;const v=$('in').value.trim();
  if(step===2){const m=v.match(/^[mㅡ]?\s*(\d+)$/i);
    if(v===''||m)finish({type:'answer',title:picked,ago:m?m[1]*60:0});return}
  if(v)setTitle(v);
}
document.addEventListener('keydown',e=>{
  if(e.key==='Escape'){if(step===2){step=1;render();size('resize')}else if(D.cancelable)finish({type:'cancel'});return}
  const n=e.code.match(/^(?:Digit|Numpad)([1-9])$/);
  if(n&&$('in').value===''&&!e.isComposing&&!e.metaKey&&!e.ctrlKey&&!e.altKey&&!e.shiftKey){e.preventDefault();if(!e.repeat)choose(n[1]-1);return}
  if(e.key==='Enter'||e.code==='Enter'||e.code==='NumpadEnter'){
    if(e.repeat)return;
    if(e.isComposing||e.keyCode===229)setTimeout(submit,40);else{e.preventDefault();submit()}
  }
});
document.addEventListener('mouseup',()=>setTimeout(()=>$('in').focus(),0));
$('act').onclick=()=>{if(step===2){step=1;render();size('resize')}else if(D.action)finish({type:D.cancelable?'cancel':'snooze'})};
window.setScale=z=>{document.body.style.zoom=z;$('in').focus()};
render();size('ready');
</script></body></html>]==]

local onUiMessage   -- 아래에서 정의

local function closeUi()
    if dismissHotkey then dismissHotkey:disable() end
    if ui then
        local view = ui.view
        ui = nil
        view:delete()
    end
end

local function focusUi()
    if not ui or not ui.shown then return end
    -- 앱을 전환하지 않고 이 창만 키보드 입력을 받게 함 (닫으면 쓰던 앱으로 바로 돌아감)
    ui.view:show()
end

local function layoutUi()
    local z = ui.stage == 1 and 1 or 1.4
    local f = hs.screen.mainScreen():frame()
    local w, h = 340 * z, (ui.height or 300) * z
    local rect
    if ui.stage == 1 and not ui.centered then
        rect = { x = f.x + f.w - w - 14, y = f.y + 14, w = w, h = h }
    else
        rect = { x = f.x + (f.w - w) / 2, y = f.y + (f.h - h) / 2.4, w = w, h = h }
    end
    ui.view:frame(rect)
end

local function applyStage(stage)
    local changed = ui.stage ~= stage
    ui.stage = stage
    if not ui.ready then return end
    if changed or not ui.shown then
        ui.view:evaluateJavaScript(stage == 1 and "setScale(1)" or "setScale(1.4)")
        layoutUi()
        ui.view:level(hs.canvas.windowLevels.popUpMenu)
    end
    if not ui.shown then
        ui.shown = true
        -- show()는 키보드 입력까지 가져오므로, 띄우는 순간에만 입력을 막아 쓰던 앱의 포커스를 지킴
        local view = ui.view
        view:allowTextEntry(false)
        view:show()
        view:allowTextEntry(true)
    end
    if ui.grabFocus then
        ui.grabFocus = false             -- 포커스는 한 번만 가져옴
        focusUi()
    end
end

local function openUi(kind, data, opts)
    closeUi()
    uiSerial = uiSerial + 1
    data.id = uiSerial
    local json = hs.json.encode(data):gsub("</", "<\\/")
    local html = HTML:gsub("__DATA__", function() return json end)

    local content = hs.webview.usercontent.new("timelog")
    content:setCallback(function(msg)
        local body = msg.body
        -- 콜백 안에서 자기 창을 지우지 않도록 다음 틱으로 미룸
        hs.timer.doAfter(0, function()
            if ui and type(body) == "table" and tonumber(body.id) == ui.id then onUiMessage(body) end
        end)
    end)
    local view = hs.webview.new({ x = 0, y = 0, w = 340, h = 300 }, {}, content)
    view:windowStyle({ "borderless", "nonactivating" })
    view:allowTextEntry(true)
    view:transparent(true)
    view:shadow(true)
    view:behaviorAsLabels({ "canJoinAllSpaces", "stationary", "fullScreenAuxiliary" })
    ui = {
        id = uiSerial, kind = kind, view = view, stage = opts.stage or 1, openedAt = now(),
        centered = opts.centered, grabFocus = opts.grabFocus, onAnswer = opts.onAnswer,
    }
    view:windowCallback(function(action, v, state)
        if action == "focusChange" and ui and ui.view == v then ui.focused = state end
    end)
    view:html(html)
    if dismissHotkey then dismissHotkey:enable() end
end

--------------------------------------------------------------------------------
-- 메뉴 막대
--------------------------------------------------------------------------------
local function updateMenubar()
    if not menubar then return end
    local t = now()
    local icon = inSleepWindow(t) and "🌙" or "●"
    local text = string.format("%s %s %s", icon, shorten(live.title, 14), stopwatchText(currentTotal(t)))
    local alarm = ui ~= nil and (ui.kind == "check" or ui.kind == "question") and ui.stage >= 2
    local key = text .. tostring(alarm)
    if key == lastMenuTitle then return end
    lastMenuTitle = key
    if alarm then
        menubar:setTitle(hs.styledtext.new(text, { color = { red = 1, green = 0.23, blue = 0.19, alpha = 1 } }))
    else
        menubar:setTitle(text)
    end
end

--------------------------------------------------------------------------------
-- 질문 만들기와 답 처리
--------------------------------------------------------------------------------
local function otherTitles(limit, skip)
    local out = {}
    for _, r in ipairs(recents) do
        if #out >= limit then break end
        if not skip[r] then out[#out + 1] = r end
    end
    return out
end

-- 현재 제목을 매번 다른 번호에 섞어 넣음 (습관적으로 누르는 것 방지)
local function checkOptions()
    local options = {}
    for _, t in ipairs(otherTitles(5, { [live.title] = true })) do
        options[#options + 1] = { title = t, label = t }
    end
    if live.title ~= UNSET then
        local pos = math.random(#options + 1)
        if pos == lastCurrentPos and #options > 0 then pos = pos % (#options + 1) + 1 end
        lastCurrentPos = pos
        table.insert(options, pos, { title = live.title, label = live.title })
    end
    return options
end

local function timeOptions()
    local t = now()
    local times = { { label = "지금부터", ago = 0 } }
    for _, m in ipairs({ 5, 10, 20, 30 }) do
        if t - live.start > m * 60 then times[#times + 1] = { label = m .. "분 전부터", ago = m * 60 } end
    end
    if live.confirmedAt > live.start and t - live.confirmedAt > 60 then
        times[#times + 1] = { label = "마지막 확인(" .. hhmm(live.confirmedAt) .. ")부터", at = live.confirmedAt }
    end
    times[#times + 1] = { label = "이 기록의 시작(" .. hhmm(live.start) .. ")부터", at = live.start }
    return times
end

local function answerTime(msg)
    if tonumber(msg.at) then return math.floor(tonumber(msg.at)) end
    return now() - math.floor(tonumber(msg.ago) or 0)
end

local function answerCheck(msg)
    local title = cleanTitle(msg.title)
    if title == "" then return end
    if title == live.title then
        confirmCurrent(now())
        touchRecent(title)
    else
        switchTitle(title, answerTime(msg))
        toast("● " .. title, 1.2)
    end
end

local function questionSpan(q)
    local first, last, total = q.pieces[1].a, q.pieces[#q.pieces].b, 0
    for _, p in ipairs(q.pieces) do total = total + p.b - p.a end
    local fmt = dayStart(first) == dayStart(now()) and "%H:%M" or "%m/%d %H:%M"
    local endFmt = dayStart(first) == dayStart(last) and "%H:%M" or "%m/%d %H:%M"
    return os.date(fmt, first) .. "~" .. os.date(endFmt, last), total
end

local function answerQuestion(msg)
    local q = table.remove(live.questions, 1)
    if not q then return end
    local title = msg.keep and q.prevTitle or cleanTitle(msg.title)
    if title ~= "" then
        for _, p in ipairs(q.pieces) do relabel(p.a, p.b, title, ST_OK) end
        touchRecent(title)
    end
    clearPromptState()
    saveLive()
end

local function snoozeAction()
    return live.snoozed and "" or "5분 미루기"
end

local function openCheck()
    openUi("check", {
        heading = "지금 뭐 하고 있나요?",
        sub = live.title == UNSET and "시간 기록을 시작합니다."
            or string.format("마지막 확인 %s · %s 지남", hhmm(live.confirmedAt), durationText(now() - live.confirmedAt)),
        options = checkOptions(), times = timeOptions(), current = live.title,
        hint = "클릭 또는 ⌃⌥⌘T 후 숫자키", action = snoozeAction(), cancelable = false,
    }, { onAnswer = answerCheck })
end

local function openQuestion()
    local q = live.questions[1]
    local span, total = questionSpan(q)
    local options, skip = {}, { [q.prevTitle] = true }
    if q.prevTitle ~= UNSET then
        options[1] = { keep = true, label = "하던 일 계속 (" .. q.prevTitle .. ")" }
    end
    for _, t in ipairs({ "휴식", "식사", SLEEP_TITLE }) do
        if not skip[t] then options[#options + 1] = { title = t, label = t } end
        skip[t] = true
    end
    for _, t in ipairs(otherTitles(4, skip)) do options[#options + 1] = { title = t, label = t } end
    openUi("question", {
        heading = durationText(total) .. " 동안 무엇을 했나요?",
        sub = span .. (#q.pieces > 1 and string.format(" 중 수면을 뺀 %d개 구간", #q.pieces) or " 자리 비움"),
        options = options, times = {}, hint = "클릭 또는 ⌃⌥⌘T 후 숫자키", action = snoozeAction(), cancelable = false,
    }, { onAnswer = answerQuestion })
end

local function openSwitch()
    -- 확인 창이 이미 떠 있으면 새로 만들지 않고 그 창으로 이동
    if ui and (ui.kind == "check" or ui.kind == "question") then
        if ui.shown then focusUi() else ui.grabFocus = true end
        return
    end
    local options = {}
    for _, t in ipairs(otherTitles(7, { [live.title] = true })) do options[#options + 1] = { title = t, label = t } end
    openUi("switch", {
        heading = "무엇을 시작하나요?",
        sub = string.format("지금: %s · %s", live.title, stopwatchText(currentTotal(now()))),
        options = options, times = timeOptions(), current = live.title,
        hint = "숫자로 시작하는 제목은 스페이스 먼저", action = "취소", cancelable = true,
    }, { centered = true, grabFocus = true, onAnswer = answerCheck })
end

local function openEdit(row)
    local options = {}
    for _, t in ipairs(otherTitles(7, {})) do options[#options + 1] = { title = t, label = t } end
    openUi("edit", {
        heading = "이 시간에 무엇을 했나요?",
        sub = string.format("%s~%s · 지금 기록: %s", hhmm(row.a), hhmm(row.b), row.title),
        options = options, times = {}, hint = "", action = "취소", cancelable = true,
    }, {
        centered = true, grabFocus = true,
        onAnswer = function(msg)
            local title = cleanTitle(msg.title)
            if title ~= "" and relabel(row.a, row.b, title, ST_OK) then
                touchRecent(title)
                toast("기록을 고쳤습니다: " .. title)
            end
        end,
    })
end

onUiMessage = function(msg)
    if msg.type == "ready" or msg.type == "resize" then
        ui.height = tonumber(msg.height)
        if msg.type == "ready" then
            ui.ready = true
            applyStage(ui.stage)
        else
            layoutUi()
        end
        return
    end
    local onAnswer = ui.onAnswer
    closeUi()
    if msg.type == "answer" then
        onAnswer(msg)
    elseif msg.type == "snooze" and not live.snoozed then
        live.promptSince = nil
        live.snoozeUntil = now() + cfg.snooze
        live.snoozed = true
        saveLive()
    end
    updateMenubar()
end

-- 답하지 않고 닫기: 확인하지 못한 구간은 "미확인"으로 남김
local function dismissPrompt()
    local kind = ui and ui.kind
    closeUi()
    if kind == "check" then
        local t = now()
        if live.title ~= UNSET then
            recordUnconfirmed(t)
            live.start = t
        end
        confirmCurrent(t)
        toast("이 구간은 미확인으로 남깁니다")
    elseif kind == "question" then
        table.remove(live.questions, 1)     -- 파일에는 이미 "자리 비움/미확인"으로 있음
        clearPromptState()
        saveLive()
        toast("이 구간은 미확인으로 남깁니다")
    end
    updateMenubar()
end

--------------------------------------------------------------------------------
-- 자리 비움
--------------------------------------------------------------------------------
local function beginAway(since)
    live.awayStart = since
    closeUi()
    saveLive()
end

local function finishAway(b)
    local a = math.max(live.awayStart, live.start)
    live.awayStart = nil
    live.lastActive = b
    if b - a < cfg.away then
        saveLive()
        return
    end

    local prevTitle = live.title
    local pieces = splitAway(a, b)
    closeCurrent(a)
    clearPromptState()
    live.start, live.confirmedAt = b, b

    local gaps, slept = {}, nil
    for _, p in ipairs(pieces) do
        if p.sleep then
            slept = p
            record(SLEEP_TITLE, p.a, p.b, ST_AUTO)
        else
            gaps[#gaps + 1] = { a = p.a, b = p.b }
            record(AWAY_TITLE, p.a, p.b, ST_UNKNOWN)
        end
    end

    -- 수면 시간대에 잠깐 비운 것은 묻지 않고 미확인으로만 남김
    if #gaps > 0 and (slept or not inSleepWindow(b)) then
        live.questions = live.questions or {}
        local groups = #gaps > 3 and { gaps } or {}
        if #groups == 0 then
            for _, g in ipairs(gaps) do groups[#groups + 1] = { g } end
        end
        for _, g in ipairs(groups) do
            table.insert(live.questions, { pieces = g, prevTitle = prevTitle })
        end
    end
    if slept then
        live.forceCheck = true
        toast(string.format("🌙 수면 %s~%s 기록", hhmm(slept.a), hhmm(slept.b)), 4)
    end
    saveLive()
end

--------------------------------------------------------------------------------
-- 주기 점검
--------------------------------------------------------------------------------
local function evaluatePrompt(t)
    if ui and (ui.kind == "switch" or ui.kind == "edit") then
        if t - ui.openedAt < 120 then return end
        closeUi()
    end

    local wanted
    if live.questions and #live.questions > 0 then
        wanted = "question"
    elseif checkDue(t) then
        wanted = "check"
    end
    if live.snoozeUntil and t < live.snoozeUntil then return end
    if not wanted or inSleepWindow(t) or inMeeting(t) then
        if ui then closeUi() end
        if live.promptSince then
            live.promptSince = nil
            saveLive()
        end
        return
    end

    if not live.promptSince then
        live.promptSince = t
        live.snoozeUntil = nil
        saveLive()
    end
    local waited = t - live.promptSince
    local stage = waited >= cfg.stage2After and 2 or 1
    if ui and not ui.ready and t - ui.openedAt > 15 then closeUi() end
    if not ui or ui.kind ~= wanted then
        if wanted == "question" then openQuestion() else openCheck() end
        ui.stage = stage
        playSound("Glass")
    else
        if stage > ui.stage then playSound("Hero") end
        applyStage(stage)
    end
end

local function tick()
    local t = now()
    local gap = t - (lastTick or t)
    lastTick = t
    if gap < 0 then                      -- 시계가 뒤로 간 경우
        live.start = math.min(live.start, t)
        live.confirmedAt = math.min(live.confirmedAt, t)
        live.lastActive = math.min(live.lastActive, t)
        live.gridFrom = live.gridFrom and math.min(live.gridFrom, t)
        gap = 0
    end

    local idle = idleSeconds(t)
    local absent = isLocked() or screensAsleep
    if not live.awayStart then
        if absent or gap >= cfg.away then
            beginAway(live.lastActive)
        elseif idle < cfg.away then
            live.lastActive = math.max(live.lastActive, t - idle)
        elseif inMeeting(t) then
            live.lastActive = t          -- 입력이 없어도 회의 중이면 자리에 있음
        else
            beginAway(t - idle)
        end
    end
    if live.awayStart and not absent and idle < 10 then
        finishAway(t - idle)
    end

    if not live.awayStart then evaluatePrompt(t) end
    if t - lastSaved >= 60 then
        if live.pending and #live.pending > 0 then flushPending() else saveLive() end
    end
    updateMenubar()
end

local function safeTick()
    local ok, err = xpcall(tick, debug.traceback)
    if not ok then
        print("[timelog] " .. tostring(err))
        closeUi()
    end
end

local function onPower(event)
    local w = hs.caffeinate.watcher
    if event == w.screensDidSleep or event == w.systemWillSleep then
        screensAsleep = true
        safeTick()
    elseif event == w.screensDidWake or event == w.systemDidWake or event == w.screensDidUnlock then
        screensAsleep = false
    elseif event == w.systemWillPowerOff then
        saveLive()
    end
end

--------------------------------------------------------------------------------
-- 메뉴
--------------------------------------------------------------------------------
local function setInterval(m)
    local t = now()
    -- 주기를 바꾼 직후 이미 지나간 시점 때문에 바로 묻지 않고, 다음 시점부터 물어봄
    if not checkDue(t) then live.gridFrom = t end
    intervalMinutes = m
    hs.settings.set(KEY_INTERVAL, m)
    saveLive()
end

-- "25" 또는 "25분" → 25 (1분~24시간의 정수만)
local function parseInterval(text)
    local s = tostring(text or ""):gsub("분%s*$", "")
    local m = math.tointeger(tonumber(s:match("^%s*(%d+)%s*$")))
    if m and m >= 1 and m <= INTERVAL_MAX then return m end
    return nil
end

local function askInterval()
    local value, message = tostring(intervalMinutes), "몇 분마다 확인할까요? 1~" .. INTERVAL_MAX .. " 사이의 숫자를 입력하세요."
    while true do
        hs.focus()
        local button, text = hs.dialog.textPrompt("확인 주기", message, value, "저장", "취소")
        if button ~= "저장" then return end
        local m = parseInterval(text)
        if m then
            setInterval(m)
            toast(string.format("확인 주기 %d분 · 다음 확인 %s", m, hhmm(nextCheckAt(now()))))
            return
        end
        value, message = text, "1~" .. INTERVAL_MAX .. " 사이의 숫자(분)만 입력하세요. 예: 25"
    end
end

local function parseSleepText(text)
    local h1, m1, h2, m2 = tostring(text):match("^%s*(%d%d?):(%d%d)%s*[-~]%s*(%d%d?):(%d%d)%s*$")
    if not h1 then return nil end
    h1, m1, h2, m2 = tonumber(h1), tonumber(m1), tonumber(h2), tonumber(m2)
    if h1 > 23 or h2 > 23 or m1 > 59 or m2 > 59 then return nil end
    local from, to = h1 * 60 + m1, h2 * 60 + m2
    if from == to then return nil end
    return from, to
end

local function saveSleep()
    hs.settings.set(KEY_SLEEP, sleepWindow)
    lastMenuTitle = nil
    updateMenubar()
end

local function sleepText()
    return minutesToText(sleepWindow.from) .. "~" .. minutesToText(sleepWindow.to)
end

local function askSleepWindow()
    local value, message = sleepText(), "시작~종료를 24시간 형식으로 입력하세요. 예: 23:30~07:00"
    while true do
        hs.focus()
        local button, text = hs.dialog.textPrompt("수면 방해금지 시간", message, value, "저장", "취소")
        if button ~= "저장" then return end
        local from, to = parseSleepText(text)
        if from then
            sleepWindow = { enabled = true, from = from, to = to }
            saveSleep()
            toast("🌙 수면 방해금지 " .. sleepText())
            return
        end
        value, message = text, "형식이 맞지 않습니다. 23:30~07:00처럼 입력하세요."
    end
end

local function dayRows(day0)
    local rows = {}
    for _, r in ipairs(readDay(day0) or {}) do
        if r.a then rows[#rows + 1] = r end
    end
    return rows
end

local function rowsMenu(day0)
    local items = {}
    for _, r in ipairs(dayRows(day0)) do
        local mark = r.status == ST_UNKNOWN and "⚠️ " or ""
        items[#items + 1] = {
            title = string.format("%s%s~%s  %s (%s)", mark, clockText(r.a, day0), clockText(r.b, day0), r.title, stopwatchText(r.b - r.a)),
            fn = function() openEdit(r) end,
        }
    end
    if #items == 0 then items[1] = { title = "기록 없음", disabled = true } end
    return items
end

local function totals(day0)
    local sums, order = {}, {}
    local function add(title, sec)
        if sec <= 0 then return end
        if not sums[title] then order[#order + 1] = title end
        sums[title] = (sums[title] or 0) + sec
    end
    for title, sec in pairs(savedSums(day0)) do add(title, sec) end
    add(live.title, now() - math.max(live.start, day0))
    table.sort(order, function(x, y)
        if sums[x] == sums[y] then return x < y end
        return sums[x] > sums[y]
    end)
    return order, sums
end

-- 합계 목록에서 고른 제목을 지금부터 이어서 기록 (이미 하던 제목이면 확인한 것으로 처리)
local function resumeTitle(title)
    if ui and ui.kind ~= "question" then closeUi() end
    if title == live.title then
        confirmCurrent(now())
    else
        switchTitle(title)
        toast("● " .. title .. " 이어서 기록", 1.2)
    end
    updateMenubar()
end

local function buildMenu()
    local t = now()
    sumsCache = nil                      -- 파일을 직접 고쳤을 수 있으므로 다시 읽음
    local today = dayStart(t)
    local status
    if inSleepWindow(t) then
        status = "🌙 수면 방해금지 중 (기록은 계속됨)"
    elseif inMeeting(t) then
        status = "🎙 마이크·카메라 사용 중: 확인 보류"
    else
        status = "다음 확인 " .. hhmm(nextCheckAt(t))
    end

    local menu = {
        { title = string.format("● %s · 오늘 %s (이번 %s부터)", live.title, stopwatchText(currentTotal(t)), os.date("%H:%M:%S", live.start)), disabled = true },
        { title = status, disabled = true },
        { title = "-" },
        { title = "✏️ 다른 일로 바꾸기 (⌃⌥⌘T)", fn = openSwitch },
        { title = "-" },
        { title = "오늘 합계 (눌러서 이어 하기)", disabled = true },
    }
    local order, sums = totals(today)
    for i, title in ipairs(order) do
        if i > 20 then break end
        menu[#menu + 1] = {
            title = string.format("%s  %s", title, stopwatchText(sums[title])), indent = 1,
            checked = title == live.title,
            disabled = title == UNSET or title == AWAY_TITLE,
            fn = function() resumeTitle(title) end,
        }
    end
    menu[#menu + 1] = { title = "-" }
    menu[#menu + 1] = { title = "오늘 기록 (눌러서 고치기)", menu = rowsMenu(today) }
    menu[#menu + 1] = { title = "어제 기록 (눌러서 고치기)", menu = rowsMenu(dayStart(t, -1)) }
    menu[#menu + 1] = { title = "📂 기록 폴더 열기", fn = function()
        hs.fs.mkdir(cfg.dir)
        hs.open(cfg.dir)
    end }
    menu[#menu + 1] = { title = "-" }

    local intervals, custom = {}, true
    for _, m in ipairs(INTERVAL_PRESETS) do
        if intervalMinutes == m then custom = false end
        intervals[#intervals + 1] = { title = m .. "분", checked = intervalMinutes == m, fn = function() setInterval(m) end }
    end
    intervals[#intervals + 1] = { title = "-" }
    intervals[#intervals + 1] = {
        title = custom and string.format("직접 입력… (지금 %d분)", intervalMinutes) or "직접 입력…",
        checked = custom, fn = function() hs.timer.doAfter(0, askInterval) end,
    }
    menu[#menu + 1] = { title = string.format("확인 주기 (%d분)", intervalMinutes), menu = intervals }
    menu[#menu + 1] = { title = "🌙 수면 방해금지 " .. sleepText(), checked = sleepWindow.enabled, fn = function()
        sleepWindow.enabled = not sleepWindow.enabled
        saveSleep()
    end }
    menu[#menu + 1] = { title = "수면 시간 바꾸기…", indent = 1, fn = function() hs.timer.doAfter(0, askSleepWindow) end }
    menu[#menu + 1] = { title = "🔔 알림 소리", checked = soundEnabled, fn = function()
        soundEnabled = not soundEnabled
        hs.settings.set(KEY_SOUND, soundEnabled)
    end }
    return menu
end

--------------------------------------------------------------------------------
-- 초기화
--------------------------------------------------------------------------------
local function loadSettings()
    recents = hs.settings.get(KEY_RECENTS)
    if type(recents) ~= "table" then recents = { "휴식", "식사" } end
    intervalMinutes = parseInterval(string.format("%.0f", tonumber(hs.settings.get(KEY_INTERVAL)) or 15)) or 15
    soundEnabled = hs.settings.get(KEY_SOUND) ~= false
    local s = hs.settings.get(KEY_SLEEP)
    if type(s) == "table" and tonumber(s.from) and tonumber(s.to) then
        sleepWindow = { enabled = s.enabled ~= false, from = math.floor(s.from), to = math.floor(s.to) }
    end

    local t = now()
    local saved = hs.settings.get(KEY_LIVE)
    if type(saved) == "table" and type(saved.title) == "string" and tonumber(saved.start) then
        live = saved
        live.titleStart = nil            -- 예전 버전에서 쓰던 값
        for _, k in ipairs({ "start", "confirmedAt", "lastActive" }) do
            live[k] = math.min(t, math.floor(tonumber(live[k]) or live.start))
        end
        -- 꺼져 있던 시간이 길면 자리 비움으로 처리
        if not live.awayStart and t - live.lastActive >= cfg.away then live.awayStart = live.lastActive end
    else
        live = { title = UNSET, start = t, confirmedAt = t, lastActive = t, forceCheck = true }
    end
end

local function init()
    math.randomseed(now())
    loadSettings()
    lastMouseMoved = 0
    menubar = hs.menubar.new(true, "timelog")
    if menubar then menubar:setMenu(buildMenu) end
    switchHotkey = hs.hotkey.bind(HOTKEY_MODS, "T", openSwitch)
    dismissHotkey = hs.hotkey.new(HOTKEY_MODS, "escape", dismissPrompt)
    powerWatcher = hs.caffeinate.watcher.new(onPower)
    powerWatcher:start()
    tickTimer = hs.timer.doEvery(cfg.tick, safeTick)
    clockTimer = hs.timer.doEvery(1, updateMenubar)
    M._keep = { menubar, switchHotkey, dismissHotkey, powerWatcher, tickTimer, clockTimer }
    saveLive()
    updateMenubar()
end

M.switch = function() openSwitch() end
M.release = dismissPrompt
M._tick = safeTick
M._message = function(msg) onUiMessage(msg) end
M._state = function()
    return { live = live, ui = ui, recents = recents, sleep = sleepWindow, meeting = meetingCache.value }
end
M._splitAway = splitAway
M._inSleepWindow = inSleepWindow
M._parseSleepText = parseSleepText
M._parseInterval = parseInterval
M._setInterval = setInterval
M._nextCheckAt = nextCheckAt
M._setSleep = function(enabled, from, to) sleepWindow = { enabled = enabled, from = from, to = to } end
M._readDay = readDay
M._menu = buildMenu
M._total = function() return currentTotal(now()) end
M._stopwatchText = stopwatchText

init()

return M
