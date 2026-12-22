-- 메뉴 막대 아이콘 아래 '자세 교정' 말풍선 렌더링 모듈

local Bubble = {}

local DEFAULT_MESSAGE = "자세 교정"
local TEXT_FONT = ".AppleSystemUIFontBold"
local TEXT_SIZE = 15

local delayShowTimer = nil
local activeCanvas = nil

local function findScreenFrame(x, y)
    for _, screen in ipairs(hs.screen.allScreens()) do
        local f = screen:fullFrame()
        if x >= f.x and x <= f.x + f.w and y >= f.y and y <= f.y + f.h then
            return f
        end
    end
    local main = hs.screen.mainScreen()
    return main and main:fullFrame() or nil
end

function Bubble.clear(fadeOut)
    if delayShowTimer then
        delayShowTimer:stop()
        delayShowTimer = nil
    end
    if not activeCanvas then return end

    local canvas = activeCanvas
    activeCanvas = nil
    fadeOut = fadeOut or 0
    if fadeOut > 0 then
        canvas:hide(fadeOut)
        hs.timer.doAfter(fadeOut + 0.05, function()
            canvas:delete()
        end)
    else
        canvas:delete()
    end
end

local function buildCanvas(menu, message, anchorOffset)
    if not menu or not menu.frame then return nil end
    local ok, menuFrame = pcall(function() return menu:frame() end)
    if not ok or not menuFrame or menuFrame.w <= 0 then return nil end

    local screenFull = findScreenFrame(menuFrame.x, menuFrame.y)
    if not screenFull then return nil end

    local text = message or DEFAULT_MESSAGE
    local textMeasure = hs.drawing.getTextDrawingSize(text, {
        font = TEXT_FONT,
        size = TEXT_SIZE,
    })
    local textW = math.ceil(textMeasure.w)
    local textH = math.ceil(textMeasure.h)

    local pad = 10
    local topPad = 2
    local bodyW = textW + 28
    local bodyH = textH + 14
    local tailH = 8
    local tailHalfW = 7
    local radius = 10

    local offsetFromLeft = anchorOffset or math.floor(menuFrame.w / 2)
    local anchorX = menuFrame.x + math.min(offsetFromLeft, math.floor(menuFrame.w / 2))
    local anchorY = menuFrame.y + menuFrame.h + 1

    local bodyScreenX = math.floor(anchorX - bodyW / 2)
    local minX = screenFull.x + 8
    local maxX = screenFull.x + screenFull.w - bodyW - 8
    bodyScreenX = math.max(minX, math.min(maxX, bodyScreenX))

    local canvasX = bodyScreenX - pad
    local canvasY = anchorY - topPad
    local canvasW = bodyW + pad * 2
    local canvasH = topPad + tailH + bodyH + pad

    local tailTipX = anchorX - canvasX
    tailTipX = math.max(pad + radius + tailHalfW, math.min(pad + bodyW - radius - tailHalfW, tailTipX))

    local canvas = hs.canvas.new({ x = canvasX, y = canvasY, w = canvasW, h = canvasH })
    canvas:level(hs.canvas.windowLevels.popUpMenu)
    canvas:behavior({ "canJoinAllSpaces", "stationary", "ignoresCycle" })
    canvas:clickActivating(false)

    canvas:appendElements(
        {
            type = "rectangle",
            action = "strokeAndFill",
            frame = { x = pad, y = topPad + tailH, w = bodyW, h = bodyH },
            roundedRectRadii = { xRadius = radius, yRadius = radius },
            fillColor = { white = 1, alpha = 0.97 },
            strokeColor = { white = 0, alpha = 0.20 },
            strokeWidth = 1,
            withShadow = true,
            shadow = {
                blurRadius = 8,
                color = { white = 0, alpha = 0.25 },
                offset = { h = -2, w = 0 },
            },
        },
        {
            type = "segments",
            action = "stroke",
            closed = false,
            coordinates = {
                { x = tailTipX - tailHalfW, y = topPad + tailH + 0.5 },
                { x = tailTipX, y = topPad },
                { x = tailTipX + tailHalfW, y = topPad + tailH + 0.5 },
            },
            strokeColor = { white = 0, alpha = 0.20 },
            strokeWidth = 1,
        },
        {
            type = "segments",
            action = "fill",
            closed = true,
            coordinates = {
                { x = tailTipX - tailHalfW + 0.6, y = topPad + tailH + 1.5 },
                { x = tailTipX, y = topPad + 1.2 },
                { x = tailTipX + tailHalfW - 0.6, y = topPad + tailH + 1.5 },
            },
            fillColor = { white = 1, alpha = 0.97 },
        },
        {
            type = "text",
            text = text,
            textFont = TEXT_FONT,
            textSize = TEXT_SIZE,
            textColor = { red = 0.11, green = 0.12, blue = 0.14, alpha = 1 },
            textAlignment = "center",
            frame = {
                x = pad,
                y = topPad + tailH + math.floor((bodyH - textH) / 2),
                w = bodyW,
                h = textH + 2,
            },
        }
    )

    return canvas
end

function Bubble.show(menu, message, anchorOffset)
    Bubble.clear(0)
    delayShowTimer = hs.timer.doAfter(0.03, function()
        delayShowTimer = nil
        local canvas = buildCanvas(menu, message, anchorOffset)
        if canvas then
            activeCanvas = canvas
            canvas:show(0.15)
        end
    end)
end

return Bubble
