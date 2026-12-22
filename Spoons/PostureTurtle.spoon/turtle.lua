-- 화면 중앙 부근에서 5초간 걸어다니는 거북이 애니메이션 (마우스 드래그 앤 드롭 지원)

local Turtle = {}

local DEFAULT_DURATION = 5
local FPS = 30
local FRAME_INTERVAL = 1 / FPS
local CANVAS_W = 140
local CANVAS_H = 100
local CENTER_X = 70
local BASE_Y = 64
local WALK_SPEED = 62
local WALK_PHASE_SPEED = 7.5
local DRAG_PHASE_SPEED = 16.0
local FADE_IN_DURATION = 0.20
local FADE_OUT_DURATION = 0.35

local COLORS = {
    shadow = { white = 0, alpha = 0.16 },
    shadowLifted = { white = 0, alpha = 0.09 },
    legBack = { red = 0.26, green = 0.52, blue = 0.28, alpha = 1 },
    legFront = { red = 0.40, green = 0.72, blue = 0.38, alpha = 1 },
    skin = { red = 0.43, green = 0.75, blue = 0.40, alpha = 1 },
    skinStroke = { red = 0.17, green = 0.40, blue = 0.19, alpha = 1 },
    cheek = { red = 0.96, green = 0.58, blue = 0.58, alpha = 0.60 },
    eye = { red = 0.10, green = 0.14, blue = 0.10, alpha = 1 },
    eyeHighlight = { white = 1, alpha = 0.95 },
    transparent = { white = 1, alpha = 0 },
    plastron = { red = 0.91, green = 0.85, blue = 0.63, alpha = 1 },
    plastronStroke = { red = 0.52, green = 0.45, blue = 0.28, alpha = 1 },
    shell = { red = 0.18, green = 0.53, blue = 0.28, alpha = 1 },
    shellStroke = { red = 0.11, green = 0.34, blue = 0.17, alpha = 1 },
    scute = { red = 0.27, green = 0.64, blue = 0.36, alpha = 0.85 },
    scuteStroke = { red = 0.13, green = 0.39, blue = 0.20, alpha = 0.70 },
    highlight = { white = 1, alpha = 0.18 },
}

local IDX = {
    shadow = 1,
    backRearLeg = 2,
    backFrontLeg = 3,
    tail = 4,
    neck = 5,
    head = 6,
    cheek = 7,
    eye = 8,
    eyeHighlight = 9,
    smile = 10,
    plastron = 11,
    shell = 12,
    scuteCenter = 13,
    scuteBack = 14,
    scuteFront = 15,
    shellHighlight = 16,
    frontRearLeg = 17,
    frontFrontLeg = 18,
}

local activeCanvas = nil
local animTimer = nil
local hideTimer = nil
local dragTap = nil
local lastStartDir = -1

local state = {
    x = 0,
    y = 0,
    baseY = 0,
    dir = 1,
    phase = 0,
    elapsed = 0,
    walkElapsed = 0,
    isDragging = false,
    pendingHide = false,
    dragOffsetX = 0,
    dragOffsetY = 0,
    screenFrame = nil,
}

local function centeredFrame(cx, cy, w, h)
    return {
        x = cx - w / 2,
        y = cy - h / 2,
        w = w,
        h = h,
    }
end

local function findScreenFrame(x, y)
    for _, screen in ipairs(hs.screen.allScreens()) do
        local f = screen:frame()
        if x >= f.x and x <= f.x + f.w and y >= f.y and y <= f.y + f.h then
            return f
        end
    end
    local current = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
    return current and current:frame() or nil
end

local function buildShellDome(cx, baseY)
    local coords = {}
    local rx = 34
    local ry = 31
    local steps = 14
    for i = 0, steps do
        local theta = (i / steps) * math.pi
        table.insert(coords, {
            x = cx + rx * math.cos(theta),
            y = baseY - ry * math.sin(theta),
        })
    end
    table.insert(coords, { x = cx - rx * 0.72, y = baseY + 2 })
    table.insert(coords, { x = cx, y = baseY + 3 })
    table.insert(coords, { x = cx + rx * 0.72, y = baseY + 2 })
    return coords
end

local function buildPolygon(cx, cy, dir, points)
    local coords = {}
    for _, pt in ipairs(points) do
        table.insert(coords, {
            x = cx + dir * pt[1],
            y = cy + pt[2],
        })
    end
    return coords
end

local function legFrame(anchorX, anchorY, dir, phase, isDragging)
    local dx, dy
    if isDragging then
        dx = math.sin(phase) * 5.0 * dir
        dy = math.cos(phase) * 3.5
    else
        dx = math.sin(phase) * 7.5 * dir
        dy = -math.max(0, math.cos(phase)) * 4.5
    end
    return centeredFrame(anchorX + dx, anchorY + dy, 16, 17)
end

local function computePose()
    local dir = state.dir
    local phase = state.phase
    local dragging = state.isDragging
    local bobY = dragging and -4.5 or (-math.abs(math.sin(phase)) * 2.5)
    local headBob = bobY * 0.9 + math.sin(phase * 0.5) * (dragging and 1.8 or 1.0)
    local shellBaseY = BASE_Y + bobY
    local legOffsetY = dragging and -2 or 0

    local blinkCycle = state.elapsed % 2.9
    local isBlinking = blinkCycle > 2.78 and blinkCycle < 2.90
    local tailWag = math.sin(phase * 1.4) * (dragging and 3.5 or 2.0)

    return {
        shadowFrame = dragging
            and centeredFrame(CENTER_X, BASE_Y + 23, 66, 10)
            or centeredFrame(CENTER_X, BASE_Y + 18, 78, 13),
        shadowColor = dragging and COLORS.shadowLifted or COLORS.shadow,
        backRearLeg = legFrame(CENTER_X - dir * 19, BASE_Y + 7 + legOffsetY, dir, phase + math.pi, dragging),
        backFrontLeg = legFrame(CENTER_X + dir * 18, BASE_Y + 7 + legOffsetY, dir, phase, dragging),
        tail = {
            { x = CENTER_X - dir * 29, y = shellBaseY - 7 },
            { x = CENTER_X - dir * 43, y = shellBaseY - 2 + tailWag },
            { x = CENTER_X - dir * 29, y = shellBaseY + 2 },
        },
        neck = centeredFrame(CENTER_X + dir * 32, shellBaseY - 9, 20, 14),
        head = centeredFrame(CENTER_X + dir * 45, BASE_Y - 14 + headBob, 28, 23),
        cheek = centeredFrame(CENTER_X + dir * 48, BASE_Y - 10 + headBob, 7, 4.5),
        eye = centeredFrame(CENTER_X + dir * 49, BASE_Y - 17 + headBob, 5.4, isBlinking and 1.6 or 5.4),
        eyeHighlight = centeredFrame(CENTER_X + dir * 50.2, BASE_Y - 18.2 + headBob, 2.0, 2.0),
        eyeHighlightColor = isBlinking and COLORS.transparent or COLORS.eyeHighlight,
        smile = {
            { x = CENTER_X + dir * 49, y = BASE_Y - 7.5 + headBob },
            { x = CENTER_X + dir * 53.5, y = BASE_Y - 6.8 + headBob },
            { x = CENTER_X + dir * 57, y = BASE_Y - 9.0 + headBob },
        },
        plastron = centeredFrame(CENTER_X, shellBaseY + 2.5, 62, 10),
        shell = buildShellDome(CENTER_X, shellBaseY),
        scuteCenter = buildPolygon(CENTER_X, shellBaseY, dir, {
            { -9, -24 }, { 9, -24 }, { 14, -14 }, { 9, -5 }, { -9, -5 }, { -14, -14 },
        }),
        scuteBack = buildPolygon(CENTER_X, shellBaseY, dir, {
            { -25, -16 }, { -16, -21 }, { -15, -6 }, { -27, -4 },
        }),
        scuteFront = buildPolygon(CENTER_X, shellBaseY, dir, {
            { 16, -21 }, { 25, -16 }, { 27, -4 }, { 15, -6 },
        }),
        shellHighlight = centeredFrame(CENTER_X + dir * 9, shellBaseY - 21, 18, 7),
        frontRearLeg = legFrame(CENTER_X - dir * 18, BASE_Y + 9 + legOffsetY, dir, phase, dragging),
        frontFrontLeg = legFrame(CENTER_X + dir * 19, BASE_Y + 9 + legOffsetY, dir, phase + math.pi, dragging),
    }
end

local function updateCanvasGeometry(canvas)
    local p = computePose()
    canvas:elementAttribute(IDX.shadow, "frame", p.shadowFrame)
    canvas:elementAttribute(IDX.shadow, "fillColor", p.shadowColor)
    canvas:elementAttribute(IDX.backRearLeg, "frame", p.backRearLeg)
    canvas:elementAttribute(IDX.backFrontLeg, "frame", p.backFrontLeg)
    canvas:elementAttribute(IDX.tail, "coordinates", p.tail)
    canvas:elementAttribute(IDX.neck, "frame", p.neck)
    canvas:elementAttribute(IDX.head, "frame", p.head)
    canvas:elementAttribute(IDX.cheek, "frame", p.cheek)
    canvas:elementAttribute(IDX.eye, "frame", p.eye)
    canvas:elementAttribute(IDX.eyeHighlight, "frame", p.eyeHighlight)
    canvas:elementAttribute(IDX.eyeHighlight, "fillColor", p.eyeHighlightColor)
    canvas:elementAttribute(IDX.smile, "coordinates", p.smile)
    canvas:elementAttribute(IDX.plastron, "frame", p.plastron)
    canvas:elementAttribute(IDX.shell, "coordinates", p.shell)
    canvas:elementAttribute(IDX.scuteCenter, "coordinates", p.scuteCenter)
    canvas:elementAttribute(IDX.scuteBack, "coordinates", p.scuteBack)
    canvas:elementAttribute(IDX.scuteFront, "coordinates", p.scuteFront)
    canvas:elementAttribute(IDX.shellHighlight, "frame", p.shellHighlight)
    canvas:elementAttribute(IDX.frontRearLeg, "frame", p.frontRearLeg)
    canvas:elementAttribute(IDX.frontFrontLeg, "frame", p.frontFrontLeg)
end

local function createCanvas(x, y)
    local p = computePose()
    local canvas = hs.canvas.new({ x = x, y = y, w = CANVAS_W, h = CANVAS_H })
    canvas:level(hs.canvas.windowLevels.overlay or hs.canvas.windowLevels.popUpMenu)
    canvas:behavior({ "canJoinAllSpaces", "stationary", "ignoresCycle", "fullScreenAuxiliary" })
    canvas:clickActivating(false)

    canvas:appendElements(
        { type = "oval", action = "fill", fillColor = p.shadowColor, frame = p.shadowFrame },
        { type = "oval", action = "strokeAndFill", fillColor = COLORS.legBack, strokeColor = COLORS.skinStroke, strokeWidth = 1.5, frame = p.backRearLeg },
        { type = "oval", action = "strokeAndFill", fillColor = COLORS.legBack, strokeColor = COLORS.skinStroke, strokeWidth = 1.5, frame = p.backFrontLeg },
        { type = "segments", action = "strokeAndFill", closed = true, fillColor = COLORS.skin, strokeColor = COLORS.skinStroke, strokeWidth = 1.4, coordinates = p.tail },
        { type = "oval", action = "strokeAndFill", fillColor = COLORS.skin, strokeColor = COLORS.skinStroke, strokeWidth = 1.4, frame = p.neck },
        { type = "oval", action = "strokeAndFill", fillColor = COLORS.skin, strokeColor = COLORS.skinStroke, strokeWidth = 1.6, frame = p.head },
        { type = "oval", action = "fill", fillColor = COLORS.cheek, frame = p.cheek },
        { type = "oval", action = "fill", fillColor = COLORS.eye, frame = p.eye },
        { type = "oval", action = "fill", fillColor = p.eyeHighlightColor, frame = p.eyeHighlight },
        { type = "segments", action = "stroke", closed = false, strokeColor = COLORS.skinStroke, strokeWidth = 1.5, coordinates = p.smile },
        { type = "rectangle", action = "strokeAndFill", roundedRectRadii = { xRadius = 5, yRadius = 5 }, fillColor = COLORS.plastron, strokeColor = COLORS.plastronStroke, strokeWidth = 1.3, frame = p.plastron },
        { type = "segments", action = "strokeAndFill", closed = true, fillColor = COLORS.shell, strokeColor = COLORS.shellStroke, strokeWidth = 2.0, coordinates = p.shell },
        { type = "segments", action = "strokeAndFill", closed = true, fillColor = COLORS.scute, strokeColor = COLORS.scuteStroke, strokeWidth = 1.2, coordinates = p.scuteCenter },
        { type = "segments", action = "strokeAndFill", closed = true, fillColor = COLORS.scute, strokeColor = COLORS.scuteStroke, strokeWidth = 1.2, coordinates = p.scuteBack },
        { type = "segments", action = "strokeAndFill", closed = true, fillColor = COLORS.scute, strokeColor = COLORS.scuteStroke, strokeWidth = 1.2, coordinates = p.scuteFront },
        { type = "oval", action = "fill", fillColor = COLORS.highlight, frame = p.shellHighlight },
        { type = "oval", action = "strokeAndFill", fillColor = COLORS.legFront, strokeColor = COLORS.skinStroke, strokeWidth = 1.5, frame = p.frontRearLeg },
        { type = "oval", action = "strokeAndFill", fillColor = COLORS.legFront, strokeColor = COLORS.skinStroke, strokeWidth = 1.5, frame = p.frontFrontLeg }
    )

    return canvas
end

local function isPointInTurtle(pos)
    return pos.x >= state.x + 8
        and pos.x <= state.x + CANVAS_W - 8
        and pos.y >= state.y + 8
        and pos.y <= state.y + CANVAS_H - 6
end

local function stopTimersAndTap()
    if animTimer then
        animTimer:stop()
        animTimer = nil
    end
    if hideTimer then
        hideTimer:stop()
        hideTimer = nil
    end
    if dragTap then
        dragTap:stop()
        dragTap = nil
    end
    state.isDragging = false
    state.pendingHide = false
end

function Turtle.stop(fadeOut)
    stopTimersAndTap()
    if not activeCanvas then return end

    local canvas = activeCanvas
    activeCanvas = nil
    fadeOut = fadeOut or 0
    if fadeOut > 0 then
        canvas:hide(fadeOut)
        hs.timer.doAfter(fadeOut + 0.06, function()
            canvas:delete()
        end)
    else
        canvas:delete()
    end
end

local function finishDrop()
    state.isDragging = false
    state.baseY = state.y
    state.walkElapsed = 0
    state.screenFrame = findScreenFrame(state.x + CANVAS_W / 2, state.y + CANVAS_H / 2)

    if state.pendingHide then
        Turtle.stop(FADE_OUT_DURATION)
    end
end

local function startDragTap()
    dragTap = hs.eventtap.new({
        hs.eventtap.event.types.leftMouseDown,
        hs.eventtap.event.types.leftMouseDragged,
        hs.eventtap.event.types.leftMouseUp,
    }, function(event)
        if not activeCanvas then return false end

        local eventType = event:getType()
        local pos = event:location()

        if eventType == hs.eventtap.event.types.leftMouseDown then
            if state.isDragging then
                finishDrop()
                return true
            end
            if isPointInTurtle(pos) then
                state.isDragging = true
                state.dragOffsetX = pos.x - state.x
                state.dragOffsetY = pos.y - state.y
                updateCanvasGeometry(activeCanvas)
                return true
            end
            return false
        end

        if eventType == hs.eventtap.event.types.leftMouseDragged then
            if not state.isDragging then return false end
            state.x = pos.x - state.dragOffsetX
            state.y = pos.y - state.dragOffsetY
            activeCanvas:topLeft({ x = state.x, y = state.y })
            return true
        end

        if eventType == hs.eventtap.event.types.leftMouseUp then
            if not state.isDragging then return false end
            finishDrop()
            return true
        end

        return false
    end):start()
end

local function onFrame()
    if not activeCanvas then return end

    state.elapsed = state.elapsed + FRAME_INTERVAL
    if state.elapsed <= FADE_IN_DURATION + FRAME_INTERVAL then
        activeCanvas:alpha(math.min(1, state.elapsed / FADE_IN_DURATION))
    end

    if state.isDragging then
        state.phase = state.phase + DRAG_PHASE_SPEED * FRAME_INTERVAL
        updateCanvasGeometry(activeCanvas)
        return
    end

    state.phase = state.phase + WALK_PHASE_SPEED * FRAME_INTERVAL
    state.walkElapsed = state.walkElapsed + FRAME_INTERVAL
    state.x = state.x + state.dir * WALK_SPEED * FRAME_INTERVAL
    state.y = state.baseY + math.sin(state.walkElapsed * 2.2) * 8

    local sf = state.screenFrame
    if sf then
        local minX = sf.x + 16
        local maxX = sf.x + sf.w - CANVAS_W - 16
        if state.x <= minX then
            state.x = minX
            state.dir = 1
        elseif state.x >= maxX then
            state.x = maxX
            state.dir = -1
        end
        local minY = sf.y + 12
        local maxY = sf.y + sf.h - CANVAS_H - 12
        state.y = math.max(minY, math.min(maxY, state.y))
    end

    activeCanvas:topLeft({ x = state.x, y = state.y })
    updateCanvasGeometry(activeCanvas)
end

function Turtle.show(duration)
    Turtle.stop(0)

    local screen = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
    if not screen then return end
    local sf = screen:frame()

    lastStartDir = -lastStartDir
    local dir = lastStartDir
    local centerX = sf.x + (sf.w - CANVAS_W) / 2
    local centerY = sf.y + (sf.h - CANVAS_H) / 2
    local startX = centerX - dir * math.min(140, math.floor(sf.w * 0.14))
    startX = math.max(sf.x + 20, math.min(sf.x + sf.w - CANVAS_W - 20, startX))

    state.x = startX
    state.y = centerY
    state.baseY = centerY
    state.dir = dir
    state.phase = 0
    state.elapsed = 0
    state.walkElapsed = 0
    state.isDragging = false
    state.pendingHide = false
    state.screenFrame = sf

    local canvas = createCanvas(state.x, state.y)
    activeCanvas = canvas
    canvas:alpha(0.15)
    canvas:show()

    startDragTap()
    animTimer = hs.timer.doEvery(FRAME_INTERVAL, onFrame)
    hideTimer = hs.timer.doAfter(duration or DEFAULT_DURATION, function()
        hideTimer = nil
        if state.isDragging then
            state.pendingHide = true
        else
            Turtle.stop(FADE_OUT_DURATION)
        end
    end)
end

return Turtle
