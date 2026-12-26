-- 창 알리미: 등록한 웹사이트·프로그램·파일을 고정된 주기마다 앞으로 띄움 (꺼져 있으면 새로 엶)
-- init.lua에서 `windowRemind = require("window_remind")`로 로드해 전역 변수에 보관합니다.
-- 등록된 항목이 하나도 없으면 등록 창을 띄우고, 무엇이든 등록할 때까지 닫지 못하게 합니다.

local M = {}

--------------------------------------------------------------------------------
-- 상수 정의
--------------------------------------------------------------------------------
local TICK_SECONDS = 3
local LATE_LIMIT = 60             -- 잠자기 등으로 이만큼 늦으면 건너뛰고 다음 시점을 기다림
local STEP_DELAY = 0.8            -- 여러 항목을 띄울 때 항목 사이 간격
local LANDED_DELAY = 10           -- 새로 연 탭의 최종 주소를 확인하기까지 기다리는 시간
local SCRIPT_TIMEOUT = 60
local INTERVAL_PRESETS = { 15, 30, 60 }
local INTERVAL_MAX = 24 * 60
-- 알림 시점의 기준(자정). 여기서부터 주기만큼씩 떨어진 시각에만 띄움 (15분이면 매시 00·15·30·45분)
local GRID_BASE = os.time({ year = 2026, month = 1, day = 1, hour = 0, min = 0, sec = 0 })

local KEY_ITEMS = "windowRemindItems"
local KEY_INTERVAL = "windowRemindIntervalMinutes"
local ICONS = { url = "🌐", app = "🖥", file = "📄" }

-- 열려 있는 탭을 찾을 수 있는 브라우저 (true: 크롬 계열)
local BROWSERS = {
    ["com.citrolabs.ego.lite"] = true, ["com.google.Chrome"] = true, ["com.microsoft.edgemac"] = true,
    ["com.brave.Browser"] = true, ["com.naver.Whale"] = true, ["com.apple.Safari"] = false,
}

--------------------------------------------------------------------------------
-- 내부 상태
--------------------------------------------------------------------------------
local items = {}                  -- { kind = "url"|"app"|"file", value, name, landed }
local intervalMinutes = 15
local lastHandled                 -- 마지막으로 처리한 알림 시점
local menubar, tickTimer, powerWatcher
local screensAsleep = false
local ui                          -- 등록 창 { view, ready }
local picking = false             -- 파일 선택 창이 떠 있는 동안
local showing = false
local tasks = {}                  -- 실행 중인 osascript (가비지 컬렉션 방지)

--------------------------------------------------------------------------------
-- 유틸리티
--------------------------------------------------------------------------------
local function now()
    return math.floor(hs.timer.secondsSinceEpoch())
end

local function toast(text, sec)
    hs.alert.show(text, sec or 2)
end

local function saveItems()
    hs.settings.set(KEY_ITEMS, items)
end

local function lastCheckpoint(t)
    return t - (t - GRID_BASE) % (intervalMinutes * 60)
end

local function nextCheckpoint(t)
    return lastCheckpoint(t) + intervalMinutes * 60
end

local function nextText()
    return os.date("%H:%M", nextCheckpoint(now()))
end

-- "25" 또는 "25분" → 25 (1분~24시간의 정수만)
local function parseInterval(text)
    local s = tostring(text or ""):gsub("분%s*$", "")
    local m = math.tointeger(tonumber(s:match("^%s*(%d+)%s*$")))
    if m and m >= 1 and m <= INTERVAL_MAX then return m end
    return nil
end

local function makeItem(kind, value)
    local name
    if kind == "url" then
        name = value:gsub("^https?://", ""):gsub("^www%.", ""):gsub("/$", "")
    else
        value = value:gsub("(.)/+$", "%1")
        name = value:match("([^/]+)$") or value
        if kind == "app" then name = name:gsub("%.app$", "") end
    end
    return { kind = kind, value = value, name = name }
end

local function addItem(kind, value)
    local item = makeItem(kind, value)
    for _, it in ipairs(items) do
        if it.kind == kind and it.value == item.value then return false end
    end
    items[#items + 1] = item
    saveItems()
    return true
end

--------------------------------------------------------------------------------
-- 창 띄우기
--------------------------------------------------------------------------------
-- 열린 탭을 찾아 앞으로 가져오고, 없으면 기본 브라우저에 새 탭을 만듦
local TAB_SCRIPT = [==[
function norm(u){
  u=String(u||'').replace(/#.*$/,'').replace(/^https?:\/\/(www\.)?/i,'').replace(/\/$/,'');
  try{u=decodeURIComponent(u)}catch(e){}
  return u.normalize('NFC');
}
function score(tab,want){
  if(!want)return 0;
  if(tab===want)return 2;
  return tab.startsWith(want)&&'/?&'.includes(tab[want.length])?1:0;
}
function run(argv){
  const a=JSON.parse(argv[0]),out={};
  if(a.tab){
    for(const w of Application(a.app).windows()){
      const i=w.tabs.id().map(String).indexOf(String(a.tab));
      if(i>=0)return JSON.stringify({url:w.tabs[i].url()});
    }
    return '{}';
  }
  const wants=a.urls.map(norm);let best=null;
  for(const b of a.browsers){
    try{
      for(const w of Application(b.id).windows())w.tabs.url().forEach((u,i)=>{
        const s=Math.max(...wants.map(x=>score(norm(u),x)));
        if(s>(best?best.s:0))best={s,b,w,i};
      });
    }catch(e){if(e.errorNumber===-1743)out.denied=true}
  }
  if(best){
    const app=Application(best.b.id),w=best.w;
    if(best.b.chromium){try{w.minimized=false}catch(e){}w.activeTabIndex=best.i+1}
    else{try{w.miniaturized=false}catch(e){}w.currentTab=w.tabs[best.i]}
    w.index=1;app.activate();out.result='focused';
  }else if(a.openIn){
    try{
      const app=Application(a.openIn);
      if(app.windows.length>0){
        const w=app.windows[0];
        w.tabs.push(app.Tab({url:a.urls[0]}));
        w.activeTabIndex=w.tabs.length;
        try{w.minimized=false}catch(e){}
        app.activate();out.result='opened';out.app=a.openIn;out.tab=String(w.activeTab.id());
      }
    }catch(e){if(e.errorNumber===-1743)out.denied=true}
  }
  return JSON.stringify(out);
}
]==]

-- 브라우저가 응답하지 않아도 Hammerspoon이 멈추지 않도록 별도 프로세스에서 실행
local function runTabScript(arg, callback)
    local task, timer
    task = hs.task.new("/usr/bin/osascript", function(code, stdout, stderr)
        tasks[task] = nil
        if timer then timer:stop() end
        local ok, data = pcall(hs.json.decode, stdout or "")
        if code ~= 0 then print("[window_remind] " .. tostring(stderr)) end
        callback(code == 0 and ok and type(data) == "table" and data or {})
    end, { "-l", "JavaScript", "-e", TAB_SCRIPT, hs.json.encode(arg) })
    if not task or not task:start() then return callback({}) end
    timer = hs.timer.doAfter(SCRIPT_TIMEOUT, function() task:terminate() end)
    tasks[task] = timer
end

local function defaultBrowser()
    return hs.urlevent.getDefaultHandler("http")
end

-- 로그인 등으로 주소가 바뀌는 사이트는 최종 주소를 기억해 다음에 같은 탭을 찾음
local function rememberLanded(item, app, tab)
    hs.timer.doAfter(LANDED_DELAY, function()
        runTabScript({ app = app, tab = tab }, function(r)
            if type(r.url) == "string" and r.url:find("^https?://") and r.url ~= item.value then
                item.landed = r.url
                saveItems()
            end
        end)
    end)
end

local function showUrl(item, url, done)
    local default, browsers = defaultBrowser(), {}
    for id, chromium in pairs(BROWSERS) do
        if #hs.application.applicationsForBundleID(id) > 0 then
            table.insert(browsers, id == default and 1 or #browsers + 1, { id = id, chromium = chromium })
        end
    end
    local openIn = browsers[1] and browsers[1].id == default and browsers[1].chromium and default or nil
    local function openNew()
        if item.kind == "file" then hs.open(item.value) else hs.urlevent.openURL(url) end
    end
    if #browsers == 0 then
        openNew()
        return done()
    end
    runTabScript({ urls = { url, item.landed }, browsers = browsers, openIn = openIn }, function(r)
        if r.denied then
            toast("⚠️ 시스템 설정 › 개인정보 보호 › 자동화에서 Hammerspoon의 브라우저 제어를 허용하면 열린 탭을 찾아 띄웁니다", 6)
        end
        if not r.result then openNew() end
        if r.result == "opened" and item.kind == "url" then rememberLanded(item, r.app, r.tab) end
        done()
    end)
end

local function fileUrl(path)
    -- %w는 로캘에 따라 한글 바이트까지 문자로 보므로 ASCII만 직접 지정
    return "file://" .. path:gsub("[^A-Za-z0-9%-%._~/]", function(c) return string.format("%%%02X", c:byte()) end)
end

local function itemExists(item)
    return item.kind == "url" or hs.fs.attributes(item.value) ~= nil
end

local function showItem(item, done)
    if item.kind == "url" then return showUrl(item, item.value, done) end
    if item.kind == "file" then
        -- 브라우저로 열리는 파일(html 등)은 열 때마다 탭이 늘지 않도록 열린 탭부터 찾음
        local uti = hs.fs.fileUTI(item.value)
        local app = uti and hs.application.defaultAppForUTI(uti)
        if app and BROWSERS[app] ~= nil then return showUrl(item, fileUrl(item.value), done) end
    end
    -- 이미 열려 있으면 그 창을 앞으로, 아니면 새로 엶
    if not hs.open(item.value) then toast("⚠️ 열지 못했습니다: " .. item.name, 4) end
    done()
end

local openUi                      -- 아래에서 정의

-- 목록의 첫 항목이 맨 앞에 오도록 뒤에서부터 차례로 띄움
local function showItems(list)
    if showing then return end
    showing = true
    local queue, names, missing = {}, {}, false
    for _, it in ipairs(list) do
        if itemExists(it) then
            queue[#queue + 1] = it
            names[#names + 1] = it.name
        else
            missing = true
        end
    end
    if #names > 0 then toast("🔔 " .. table.concat(names, "\n🔔 ")) end
    local function step()
        local it = table.remove(queue)
        if not it then
            showing = false
            if missing then openUi() end      -- 옮기거나 지운 파일은 다시 등록하게 함
            return
        end
        local ok, err = pcall(showItem, it, function() hs.timer.doAfter(#queue > 0 and STEP_DELAY or 0, step) end)
        if not ok then
            print("[window_remind] " .. tostring(err))
            hs.timer.doAfter(0, step)
        end
    end
    step()
end

--------------------------------------------------------------------------------
-- 등록 창
--------------------------------------------------------------------------------
local HTML = [==[<!DOCTYPE html><html lang="ko"><head><meta charset="utf-8"><style>
:root{--bg:#fff;--fg:#1d1d1f;--sub:#6e6e73;--line:#d2d2d7;--row:#f5f5f7;--hot:#0a66d6;--bad:#c9252d}
@media (prefers-color-scheme:dark){:root{--bg:#1e1e20;--fg:#f5f5f7;--sub:#a1a1a6;--line:#48484a;--row:#2c2c2e;--hot:#2f7cf0;--bad:#ff6961}}
*{box-sizing:border-box}html,body{margin:0;height:100%;background:var(--bg);cursor:default;-webkit-user-select:none}
body{font:13px/1.45 -apple-system,"Apple SD Gothic Neo",sans-serif;color:var(--fg);padding:18px;display:flex;flex-direction:column}
h1{font-size:16px;margin:0 0 3px}#sub{color:var(--sub);margin-bottom:12px;word-break:keep-all}
#list{flex:1;min-height:0;overflow-y:auto;margin-bottom:12px}
#empty{height:100%;display:flex;align-items:center;justify-content:center;color:var(--sub);border:1px dashed var(--line);border-radius:8px}
.row{display:flex;align-items:center;gap:9px;padding:7px 9px;margin-bottom:5px;border-radius:8px;background:var(--row)}
.txt{flex:1;min-width:0}.txt div{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.val{color:var(--sub);font-size:11px}.missing .val{color:var(--bad)}
button{font:inherit;color:inherit;padding:6px 11px;border:1px solid var(--line);border-radius:7px;background:var(--bg)}
button:hover:enabled{border-color:var(--hot)}button:disabled{opacity:.4}
.row button{padding:2px 8px;font-size:12px}
#go{background:var(--hot);border-color:var(--hot);color:#fff}
.line{display:flex;gap:7px;margin-bottom:8px}
input{flex:1;min-width:0;font:inherit;color:inherit;padding:6px 9px;border:1px solid var(--line);border-radius:7px;background:var(--bg);outline:none}
input:focus{border-color:var(--hot)}
#err{color:var(--bad);font-size:12px;min-height:18px}.sp{flex:1}
</style></head><body><h1 id="h"></h1><div id="sub"></div><div id="list"></div>
<div class="line"><input id="url" placeholder="웹사이트 주소 (예: notion.so)" autocomplete="off" spellcheck="false"><button id="add">추가</button></div>
<div id="err"></div>
<div class="line" style="margin:0"><button id="file">파일·폴더 고르기…</button><button id="app">프로그램 고르기…</button><span class="sp"></span><button id="go">완료</button></div>
<script>
const $=id=>document.getElementById(id),send=m=>webkit.messageHandlers.windowRemind.postMessage(m);
const el=(tag,cls,text)=>{const e=document.createElement(tag);if(cls)e.className=cls;if(text)e.textContent=text;return e};
window.render=d=>{
  const items=Array.from(d.items||[]);
  $('h').textContent=items.length?'주기마다 띄울 창':'띄울 창을 하나 이상 등록하세요';
  $('sub').textContent=items.length?d.interval+'분마다 앞으로 띄웁니다. 꺼져 있으면 새로 엽니다.':'등록하기 전에는 이 창을 닫을 수 없습니다.';
  $('list').replaceChildren(...(items.length?items.map((it,i)=>{
    const r=el('div','row'+(it.missing?' missing':'')),t=el('div','txt'),b=el('button','','삭제');
    t.append(el('div','',it.name),el('div','val',it.missing?'찾을 수 없음: '+it.value:it.value));
    b.onclick=()=>send({type:'remove',index:i+1});r.append(el('span','',it.icon),t,b);return r}):[]));
  if(!items.length){const e=el('div','','등록된 항목이 없습니다');e.id='empty';$('list').append(e)}
  $('go').disabled=!items.length;
};
function add(){
  const v=$('url').value.trim();$('err').textContent='';if(!v)return;
  let u=null;try{u=new URL(/^[a-z][a-z0-9+.-]*:\/\//i.test(v)?v:'https://'+v)}catch(e){}
  if(!u||!/^https?:$/.test(u.protocol)||/\s/.test(v)||!(u.hostname.includes('.')||u.hostname==='localhost')){
    $('err').textContent='웹사이트 주소 형식이 아닙니다. 예: notion.so';return}
  $('url').value='';send({type:'url',url:u.href});
}
$('add').onclick=add;$('file').onclick=()=>send({type:'file'});$('app').onclick=()=>send({type:'app'});$('go').onclick=()=>send({type:'done'});
$('url').addEventListener('keydown',e=>{if(e.key==='Enter'&&!e.isComposing&&e.keyCode!==229){e.preventDefault();add()}});
$('url').focus();send({type:'ready'});
</script></body></html>]==]

local function renderUi()
    if not ui or not ui.ready then return end
    local list = {}
    for i, it in ipairs(items) do
        list[i] = { name = it.name, value = it.value, icon = ICONS[it.kind], missing = not itemExists(it) }
    end
    ui.view:evaluateJavaScript("render(" .. hs.json.encode({ items = list, interval = intervalMinutes }) .. ")")
end

-- 등록된 항목이 없으면 닫지 않음
local function closeUi()
    if not ui or #items == 0 then return false end
    local view = ui.view
    ui = nil
    view:delete()
    return true
end

local function pick(kind)
    if picking then return end
    picking = true
    hs.focus()
    local isApp = kind == "app"
    local ok, chosen = pcall(hs.dialog.chooseFileOrFolder,
        isApp and "주기마다 띄울 프로그램을 고르세요" or "주기마다 띄울 파일이나 폴더를 고르세요",
        isApp and "/Applications" or os.getenv("HOME"), true, not isApp, true, isApp and { "app" } or {}, true)
    picking = false
    if not ok then print("[window_remind] " .. tostring(chosen)) end
    for _, path in pairs(ok and type(chosen) == "table" and chosen or {}) do
        addItem(path:find("%.app/?$") and "app" or "file", path)
    end
    renderUi()
end

local function onMessage(msg)
    if type(msg) ~= "table" or not ui then return end
    if msg.type == "ready" then
        ui.ready = true
    elseif msg.type == "url" and type(msg.url) == "string" and msg.url:find("^https?://") then
        addItem("url", msg.url)
    elseif msg.type == "file" or msg.type == "app" then
        return pick(msg.type)
    elseif msg.type == "remove" and items[math.tointeger(msg.index) or 0] then
        table.remove(items, math.tointeger(msg.index))
        saveItems()
    elseif msg.type == "done" then
        if closeUi() then toast("🔔 다음 알림 " .. nextText()) end
        return
    end
    renderUi()
end

openUi = function()
    if ui then
        ui.view:show()
        renderUi()
        hs.focus()
        return
    end
    local content = hs.webview.usercontent.new("windowRemind")
    content:setCallback(function(msg)
        local body = msg.body
        hs.timer.doAfter(0, function() onMessage(body) end)   -- 콜백 안에서 자기 창을 지우지 않도록 미룸
    end)
    local f = hs.screen.mainScreen():frame()
    local w, h = 460, 400
    local view = hs.webview.new({ x = f.x + (f.w - w) / 2, y = f.y + (f.h - h) / 2.4, w = w, h = h }, {}, content)
    view:windowStyle({ "titled" })            -- 닫기 버튼이 동작하지 않음 ("완료"로만 닫음)
    view:windowTitle("창 알리미")
    view:allowTextEntry(true)
    view:level(hs.canvas.windowLevels.floating)
    view:behaviorAsLabels({ "canJoinAllSpaces", "fullScreenAuxiliary" })
    ui = { view = view }
    view:html(HTML)
    view:show()
    hs.focus()
end

--------------------------------------------------------------------------------
-- 주기 점검
--------------------------------------------------------------------------------
local function isAbsent()
    local p = hs.caffeinate.sessionProperties()
    return screensAsleep or (p ~= nil and p.CGSSessionScreenIsLocked == true)
end

local function tick()
    local t = now()
    if #items == 0 then
        lastHandled = lastCheckpoint(t)
        -- 숨기거나(⌘H) 사라져도 등록할 때까지 다시 띄움
        if not picking and not isAbsent() and (not ui or not ui.view:isVisible()) then openUi() end
        return
    end
    local slot = lastCheckpoint(t)
    if slot == lastHandled then return end
    lastHandled = slot
    if t - slot < LATE_LIMIT and not picking and not isAbsent() then showItems(items) end
end

local function safeTick()
    local ok, err = xpcall(tick, debug.traceback)
    if not ok then print("[window_remind] " .. tostring(err)) end
end

local function onPower(event)
    local w = hs.caffeinate.watcher
    if event == w.screensDidSleep or event == w.systemWillSleep then
        screensAsleep = true
    elseif event == w.screensDidWake or event == w.systemDidWake or event == w.screensDidUnlock then
        screensAsleep = false
    end
end

--------------------------------------------------------------------------------
-- 메뉴
--------------------------------------------------------------------------------
local function setInterval(m)
    intervalMinutes = m
    hs.settings.set(KEY_INTERVAL, m)
    lastHandled = lastCheckpoint(now())      -- 바꾼 직후가 아니라 다음 시점부터 띄움
    renderUi()
end

local function askInterval()
    local value, message = tostring(intervalMinutes), "몇 분마다 띄울까요? 1~" .. INTERVAL_MAX .. " 사이의 숫자를 입력하세요."
    while true do
        hs.focus()
        local button, text = hs.dialog.textPrompt("알림 주기", message, value, "저장", "취소")
        if button ~= "저장" then return end
        local m = parseInterval(text)
        if m then
            setInterval(m)
            toast(string.format("알림 주기 %d분 · 다음 알림 %s", m, nextText()))
            return
        end
        value, message = text, "1~" .. INTERVAL_MAX .. " 사이의 숫자(분)만 입력하세요. 예: 25"
    end
end

local function buildMenu()
    local status = #items == 0 and "등록된 항목이 없습니다"
        or "다음 알림 " .. nextText()
    local menu = { { title = status, disabled = true }, { title = "-" } }
    for _, it in ipairs(items) do
        menu[#menu + 1] = {
            title = ICONS[it.kind] .. " " .. it.name .. (itemExists(it) and "" or " (찾을 수 없음)"),
            tooltip = it.value, fn = function() showItems({ it }) end,
        }
    end
    if #items > 0 then menu[#menu + 1] = { title = "-" } end
    menu[#menu + 1] = { title = "✏️ 등록 항목 바꾸기…", fn = function() openUi() end }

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
    menu[#menu + 1] = { title = string.format("알림 주기 (%d분)", intervalMinutes), menu = intervals }
    return menu
end

--------------------------------------------------------------------------------
-- 초기화
--------------------------------------------------------------------------------
local function init()
    for _, it in ipairs(hs.settings.get(KEY_ITEMS) or {}) do
        if type(it) == "table" and ICONS[it.kind] and type(it.value) == "string" and type(it.name) == "string" then
            items[#items + 1] = it
        end
    end
    intervalMinutes = parseInterval(string.format("%.0f", tonumber(hs.settings.get(KEY_INTERVAL)) or 15)) or 15
    lastHandled = lastCheckpoint(now())
    menubar = hs.menubar.new(true, "windowRemind")
    if menubar then
        menubar:setTitle("🔔")
        menubar:setMenu(buildMenu)
    end
    powerWatcher = hs.caffeinate.watcher.new(onPower)
    powerWatcher:start()
    tickTimer = hs.timer.doEvery(TICK_SECONDS, safeTick)
    M._keep = { menubar, powerWatcher, tickTimer }
    safeTick()
end

M.edit = function() openUi() end
-- 테스트용
M._tick = safeTick
M._message = onMessage
M._menu = buildMenu
M._setInterval = setInterval
M._parseInterval = parseInterval
M._fileUrl = fileUrl
M._state = function() return { items = items, ui = ui, showing = showing } end

init()

return M
