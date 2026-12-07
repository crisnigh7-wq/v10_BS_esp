--[[
    v10_bloxstrike_esp.luau  — v10 gradient ESP, BloxStrike edition
    ----------------------------------------------------------------
    Same drawing/visuals as v10 (gradient health bar, normal/corner box,
    filled box, name, distance+weapon, view angle, chams) but the ENTITY
    layer is BloxStrike's: it enumerates
        * live PLAYERS        (Players -> player.Character shell in workspace.Characters)
        * live BOTS           (workspace.Characters models with no player owner)
        * GHOSTS (culled)     (ReplicatedStorage._PVS_CulledCharacters, last-known pos + coast)
    Health / MaxHealth / Dead / Team are read from rig ATTRIBUTES (no Humanoid).
    Ghosts dim + age + coast like the old BloxStrike ESP.

    API unchanged from v10 (esp.enabled, esp.toggles, esp.box, esp.healthBar,
    esp.isEnemy(playerOrModel), esp.Unload, ...), PLUS:
        esp.ghosts     (bool) show culled last-known ghosts        default true
        esp.ghostHold  (bool) keep ghosts past ghostMax            default true
        esp.staleDim   (bool) gray-out ghosts                      default true
        esp.showBots   (bool) show bot combatants                  default true
        esp.ghostMax   (sec)  age after which ghosts drop (if not ghostHold) default 25
    esp.isEnemy receives the owning Player when known, else the rig Model
    (both answer :GetAttribute("Team")).
]]

-- ================================================================
-- Services & locals
-- ================================================================
local players  = game:GetService("Players")
local run      = game:GetService("RunService")
local ws       = game:GetService("Workspace")
local RS       = game:GetService("ReplicatedStorage")
local httpsvc  = game:GetService("HttpService")

local lp       = players.LocalPlayer

local drawingnew  = Drawing.new
local colornew    = Color3.fromRGB
local vec2        = Vector2.new
local vec3        = Vector3.new
local mathfloor   = math.floor
local mathclamp   = math.clamp
local mathmax     = math.max
local mathmin     = math.min
local mathtan     = math.tan
local mathrad     = math.rad
local tableinsert = table.insert
local ipairs      = ipairs
local pairs       = pairs
local osclock     = os.clock

local HEALTH_SLICES = 40

-- BloxStrike tuning
local STALE_EXTRAP   = 1.5
local SCAN_HZ        = 0.1
local MAX_COAST      = 60

-- ================================================================
-- Teardown registry
-- ================================================================
local teardown = { drawings = {}, connections = {}, instances = {} }
local function newDrawing(class, props)
    local h = drawingnew(class)
    for k, v in pairs(props or {}) do h[k] = v end
    tableinsert(teardown.drawings, h)
    return h
end
local function newCham(props)
    local h = Instance.new("Highlight")
    h.Parent = game:GetService("CoreGui")
    for k, v in pairs(props or {}) do h[k] = v end
    tableinsert(teardown.instances, h)
    return h
end
local function bindConn(conn) tableinsert(teardown.connections, conn); return conn end

-- ================================================================
-- ESP settings
-- ================================================================
local esp = {
    enabled  = true,
    maxDist  = 0,

    -- ghost / bot (BloxStrike)
    ghosts   = true,
    ghostHold= true,
    staleDim = true,
    showBots = true,
    ghostMax = 25,

    toggles = {
        box        = true,
        boxFill    = false,
        healthBar  = true,
        healthText = false,
        healthTextMatchBar = false,
        name       = true,
        distance   = true,
        weapon     = false,
        viewAngle  = false,
        chams      = false,
    },

    box          = { type = "Normal", color = colornew(255,255,255), thickness = 1, outline = true },
    filledBox    = { color = colornew(255,255,255), transparency = 0.6 },
    healthBar    = {
        outline   = true,
        position  = "Left",
        colorLow  = colornew(255,  0,  0),
        colorHigh = colornew(  0,255,  0),
    },
    healthText   = { color = colornew(255,255,255) },
    name         = { displayName = true, color = colornew(255,255,255) },
    distance     = { color = colornew(200,200,200) },
    weapon       = { color = colornew(255,220,80) },
    viewAngle    = { color = colornew(255,255,255), length = 10 },
    chams        = {
        visCheck            = false,
        fillColor           = colornew(255,255,255),
        outlineColor        = colornew(0,0,0),
        fillTransparency    = 0.4,
        outlineTransparency = 0,
    },
    fontSize = 13,
    font     = 2,
    isEnemy = function(inst) return true end,
}

-- v6-style back-compat proxies (esp.box.enabled etc -> esp.toggles.*)
do
    local function proxyEnable(subName, keymap)
        local t = esp[subName]
        setmetatable(t, {
            __index = function(tbl, k)
                local tk = keymap[k]
                if tk ~= nil then return esp.toggles[tk] end
                return rawget(tbl, k)
            end,
            __newindex = function(tbl, k, v)
                local tk = keymap[k]
                if tk ~= nil then esp.toggles[tk] = v else rawset(tbl, k, v) end
            end,
        })
    end
    proxyEnable("box",        { enabled = "box" })
    proxyEnable("filledBox",  { enabled = "boxFill" })
    proxyEnable("healthBar",  { enabled = "healthBar" })
    proxyEnable("healthText", { enabled = "healthText", matchGradient = "healthTextMatchBar" })
    proxyEnable("name",       { enabled = "name" })
    proxyEnable("distance",   { enabled = "distance" })
    proxyEnable("weapon",     { enabled = "weapon" })
    proxyEnable("viewAngle",  { enabled = "viewAngle" })
    proxyEnable("chams",      { enabled = "chams" })
end

-- ================================================================
-- Constants / gradient
-- ================================================================
local COLOR_BLACK     = colornew(0,0,0)
local STALE_COLOR     = colornew(150,150,150)
local COLOR_VIS_FILL  = colornew(0,255,0)
local COLOR_VIS_OUT   = colornew(0,180,0)
local COLOR_INVIS_FILL= colornew(255,0,0)
local COLOR_INVIS_OUT = colornew(180,0,0)
local color3fromHSV   = Color3.fromHSV
local color3toHSV     = Color3.toHSV
local function lerpGradColor(t, colorA, colorB)
    local h1, s1, v1 = color3toHSV(colorA)
    local h2, s2, v2 = color3toHSV(colorB)
    local dh = h2 - h1
    if dh >  0.5 then dh = dh - 1 end
    if dh < -0.5 then dh = dh + 1 end
    local h = (h1 + dh * t) % 1
    return color3fromHSV(h, s1 + (s2 - s1) * t, v1 + (v2 - v1) * t)
end
local CORNER_DEFS = {
    {0,0, 1,0},{0,0,0, 1},
    {1,0,-1,0},{1,0,0, 1},
    {0,1, 1,0},{0,1,0,-1},
    {1,1,-1,0},{1,1,0,-1},
}
local function drawCorners(corners, bx, by, bw, bh, color)
    local len = bw * 0.28
    for i = 1, 8 do
        local d  = CORNER_DEFS[i]
        local px = bx + d[1] * bw
        local py = by + d[2] * bh
        local ln = corners[i]
        ln.From = vec2(px, py)
        ln.To   = vec2(px + d[3]*len, py + d[4]*len)
        ln.Color = color
        ln.Visible = true
    end
end

-- ================================================================
-- Frame counter / heightScale cache
-- ================================================================
local _frame = 0
bindConn(run.Heartbeat:Connect(function() _frame = _frame + 1 end))
local _cachedVpY, _cachedFov, _cachedHeightScale

-- ================================================================
-- Visibility cache (chams vis check)
-- ================================================================
local _visCache = {}
local _losParams = RaycastParams.new()
_losParams.FilterType = Enum.RaycastFilterType.Exclude
local _losFilter = { nil, nil }
local function checkLOS(camera, model)
    local hrp = model:FindFirstChild("HumanoidRootPart")
    if not hrp then return false end
    _losFilter[1] = lp.Character
    _losFilter[2] = model
    _losParams.FilterDescendantsInstances = _losFilter
    local dir = hrp.Position - camera.CFrame.Position
    return ws:Raycast(camera.CFrame.Position, dir, _losParams) == nil
end
local function getVisible(id, camera, model)
    local cached = _visCache[id]
    if cached ~= nil then return cached end
    local result = checkLOS(camera, model)
    _visCache[id] = result
    return result
end

-- ================================================================
-- BloxStrike entity discovery
-- ================================================================
local function charsRoot() return ws:FindFirstChild("Characters") end
local function pvsRoot() return RS:FindFirstChild("_PVS_CulledCharacters") end

local function ownerOf(model)
    local uid = model:GetAttribute("PresentationOwnerUserId")
    if type(uid) == "number" then
        local p = players:GetPlayerByUserId(uid)
        if p then return p end
    end
    return nil
end

-- Combatants (bot attribute source) keyed by ActorId AND CombatantId
local combatById = {}
local lastCombatScan = 0
local function scanCombatants(now)
    if now - lastCombatScan < SCAN_HZ then return end
    lastCombatScan = now
    for k in pairs(combatById) do combatById[k] = nil end
    local folder = RS:FindFirstChild("Combatants")
    if not folder then return end
    for _, c in ipairs(folder:GetChildren()) do
        local a = c:GetAttribute("ActorId");     if a ~= nil then combatById["a"..tostring(a)] = c end
        local b = c:GetAttribute("CombatantId"); if b ~= nil then combatById["c"..tostring(b)] = c end
    end
end
local function combatFor(model)
    local a = model:GetAttribute("ActorId")
    if a ~= nil and combatById["a"..tostring(a)] then return combatById["a"..tostring(a)] end
    local b = model:GetAttribute("CombatantId")
    if b ~= nil and combatById["c"..tostring(b)] then return combatById["c"..tostring(b)] end
    return nil
end
local function idFor(model)
    local uid = model:GetAttribute("PresentationOwnerUserId")
    if type(uid) == "number" then return "p"..uid end
    local a = model:GetAttribute("ActorId");     if a ~= nil then return "a"..tostring(a) end
    local b = model:GetAttribute("CombatantId"); if b ~= nil then return "c"..tostring(b) end
    return "n"..model.Name
end

local shellById, lastShellScan = {}, 0
local lastSample, velById = {}, {}
local function scanShells(now)
    if now - lastShellScan < SCAN_HZ then return end
    lastShellScan = now
    for k in pairs(shellById) do shellById[k] = nil end

    -- live players (v6/v10 case) via player.Character
    for _, p in ipairs(players:GetPlayers()) do
        if p ~= lp then
            local char = p.Character
            if char and char.Parent then
                local id = "p"..p.UserId
                local liveInWs = char:IsDescendantOf(ws)   -- culled rigs sit in ReplicatedStorage -> ghost
                shellById[id] = {id=id, model=char, player=p, live=liveInWs, bot=false, hrp=char:FindFirstChild("HumanoidRootPart")}
            end
        end
    end
    -- live bots in workspace.Characters (no player owner)
    local root = charsRoot()
    if root then
        for _, m in ipairs(root:GetChildren()) do
            if m:IsA("Model") and m.Name ~= lp.Name then
                if ownerOf(m) == nil then
                    local id = idFor(m)
                    if not shellById[id] then
                        shellById[id] = {id=id, model=m, player=nil, live=true, bot=true, hrp=m:FindFirstChild("HumanoidRootPart")}
                    end
                end
            end
        end
    end
    -- ghosts (culled)
    local pvs = pvsRoot()
    if pvs then
        for _, m in ipairs(pvs:GetChildren()) do
            if m:IsA("Model") then
                local id = idFor(m)
                if not shellById[id] then
                    local owner = ownerOf(m)
                    shellById[id] = {id=id, model=m, player=owner, live=false, bot=(owner==nil), hrp=m:FindFirstChild("HumanoidRootPart")}
                end
            end
        end
    end
    -- velocity sample for live (coast ghosts briefly)
    for id, shell in pairs(shellById) do
        if shell.live and shell.hrp and shell.hrp.Parent then
            local p = shell.hrp.Position
            local s = lastSample[id]
            if s and now - s.t > 0.05 then
                local dtv = now - s.t
                local v = (p - s.p) / dtv
                velById[id] = v.Magnitude < MAX_COAST and v or vec3()
            end
            lastSample[id] = {p = p, t = now}
        end
    end
    for id in pairs(lastSample) do
        if not shellById[id] then lastSample[id] = nil; velById[id] = nil end
    end
end

local function healthOf(shell)
    local m, p, c = shell.model, shell.player, shell.combat
    local h = (p and p:GetAttribute("Health")) or (c and c:GetAttribute("Health")) or m:GetAttribute("Health")
    local mh = (p and p:GetAttribute("MaxHealth")) or (c and c:GetAttribute("MaxHealth")) or m:GetAttribute("MaxHealth")
    return (type(h)=="number" and h or nil), (type(mh)=="number" and mh or nil)
end
local function isDead(shell, health)
    local m, p, c = shell.model, shell.player, shell.combat
    if m:GetAttribute("Dead") == true then return true end
    if p and p:GetAttribute("Dead") == true then return true end
    if c and c:GetAttribute("Dead") == true then return true end
    if type(health)=="number" and health <= 0 then return true end
    return false
end
local function teamInst(shell)
    -- what esp.isEnemy gets: prefer the Player, else the rig model
    return shell.player or shell.model
end
local function nameOf(shell)
    local p, c, m = shell.player, shell.combat, shell.model
    local nm = (p and (esp.name.displayName and p.DisplayName or p.Name))
        or (c and c:GetAttribute("DisplayName"))
        or (m and m.Name) or "?"
    return nm
end
local function weaponOf(shell)
    local p, c = shell.player, shell.combat
    if p then
        local raw = p:GetAttribute("CurrentEquipped")
        if type(raw) == "string" and raw ~= "" then
            local ok, data = pcall(function() return httpsvc:JSONDecode(raw) end)
            if ok and type(data)=="table" and data.Name then return tostring(data.Name) end
        end
        return nil
    elseif c then
        return c:GetAttribute("WeaponName")
    end
    return nil
end

-- ================================================================
-- Entry pool (keyed by entity id string)
-- ================================================================
local _pool = {}
local function makeEntry()
    local e = {
        boxOutline  = newDrawing("Square", { Thickness = 3,  Visible = false, Color = COLOR_BLACK }),
        box         = newDrawing("Square", { Thickness = 1,  Visible = false }),
        filledBox   = newDrawing("Square", { Filled = true,  Visible = false }),
        corners     = {},
        healthOutline = newDrawing("Line", { Thickness = 3, Visible = false, Color = COLOR_BLACK }),
        healthGrad  = (function()
            local t = {}
            for i = 1, HEALTH_SLICES do tableinsert(t, newDrawing("Line", { Thickness = 2, Visible = false })) end
            return t
        end)(),
        name        = newDrawing("Text",   { Size = 13, Font = 2, Center = true, Outline = true, Visible = false }),
        healthText  = newDrawing("Text",   { Size = 13, Font = 2, Center = true, Outline = true, Visible = false }),
        infoText    = newDrawing("Text",   { Size = 13, Font = 2, Center = true, Outline = true, Visible = false }),
        viewAngle   = newDrawing("Line",   { Thickness = 1,  Visible = false }),
        cham        = newCham({ Enabled = false }),
        _hidden     = false, _fontSize = 13, _toolName = nil, _toolAt = 0, _goneAt = nil, _lastName = nil,
    }
    for i = 1, 8 do tableinsert(e.corners, newDrawing("Line", { Thickness = 2, Visible = false })) end
    return e
end
local function entryFor(id)
    local e = _pool[id]
    if not e then e = makeEntry(); _pool[id] = e end
    return e
end
local function release(id)
    local e = _pool[id]
    if not e then return end
    _pool[id] = nil
    for _, h in pairs(e) do
        if typeof(h) == "table" then
            for _, sub in ipairs(h) do pcall(function() sub:Remove() end) end
        elseif typeof(h) == "Instance" then
            pcall(function() h:Destroy() end)
        elseif typeof(h) == "userdata" then
            pcall(function() h:Remove() end)
        end
    end
end
local function hideEntry(e)
    if e._hidden then return end
    e._hidden = true
    e.name.Visible=false; e.boxOutline.Visible=false; e.box.Visible=false; e.filledBox.Visible=false
    e.healthOutline.Visible=false
    local hg = e.healthGrad
    for i = 1, HEALTH_SLICES do hg[i].Visible = false end
    e.healthText.Visible=false; e.infoText.Visible=false; e.viewAngle.Visible=false; e.cham.Enabled=false
    local cn = e.corners
    for i=1,8 do cn[i].Visible=false end
end

bindConn(lp.CharacterRemoving:Connect(function()
    for _, e in pairs(_pool) do hideEntry(e) end
end))

-- ================================================================
-- Main render loop
-- ================================================================
bindConn(run.RenderStepped:Connect(function()
    local isRenderFrame = (_frame % 2 == 0)
    if isRenderFrame then for k in pairs(_visCache) do _visCache[k] = nil end end

    local camera = ws.CurrentCamera
    if not camera then return end
    local now = osclock()
    scanCombatants(now)
    scanShells(now)

    -- local origin
    local localRoot
    do
        local char = lp.Character
        localRoot = char and char:FindFirstChild("HumanoidRootPart")
        if not localRoot then
            local root = charsRoot()
            local me = root and root:FindFirstChild(lp.Name)
            localRoot = me and me:FindFirstChild("HumanoidRootPart")
        end
    end

    local sTog, sBox, sFilled, sHealth, sHealthTxt, sName, sDist, sWeapon, sViewAngle, sChams
    local vpY, heightScale
    if isRenderFrame then
        sTog=esp.toggles; sBox=esp.box; sFilled=esp.filledBox; sHealth=esp.healthBar
        sHealthTxt=esp.healthText; sName=esp.name; sDist=esp.distance; sWeapon=esp.weapon
        sViewAngle=esp.viewAngle; sChams=esp.chams
        local curVpY = camera.ViewportSize.Y
        local curFov = camera.FieldOfView
        if curVpY ~= _cachedVpY or curFov ~= _cachedFov then
            _cachedVpY = curVpY; _cachedFov = curFov
            _cachedHeightScale = curVpY / (2 * mathtan(mathrad(curFov / 2)))
        end
        vpY = _cachedVpY; heightScale = _cachedHeightScale
    end

    local seen = {}
    for id, shell in pairs(shellById) do
        seen[id] = true
        local e = entryFor(id)
        shell.combat = shell.bot and combatFor(shell.model) or nil

        local model = shell.model
        local hrp   = shell.hrp or (model and model:FindFirstChild("HumanoidRootPart"))
        shell.hrp = hrp
        local health, maxHealth = healthOf(shell)
        health = health or e._lastHP or 100
        maxHealth = maxHealth or e._lastMaxHP or 100
        e._lastHP, e._lastMaxHP = health, maxHealth

        -- position (live vs ghost + coast)
        local worldPos, stale
        if shell.live and hrp and hrp.Parent then
            worldPos = hrp:GetRenderCFrame().Position
            e._goneAt = nil
        elseif hrp and hrp.Parent then
            if not e._goneAt then e._goneAt = now end
            worldPos = hrp.CFrame.Position
            local gone = now - e._goneAt
            local vel = velById[id]
            if vel and gone <= STALE_EXTRAP then worldPos = worldPos + vel * gone end
            stale = true
        end

        local renderable = esp.enabled and model and worldPos and hrp
            and (not isDead(shell, health))
            and esp.isEnemy(teamInst(shell))
        if renderable and shell.bot and not esp.showBots then renderable = false end
        if renderable and stale then
            local age = now - e._goneAt
            if (not esp.ghosts) or (age > esp.ghostMax and not esp.ghostHold) then renderable = false end
        end

        local dist = 0
        if renderable and localRoot then dist = (worldPos - localRoot.Position).Magnitude end
        if renderable and esp.maxDist > 0 and dist > esp.maxDist then renderable = false end

        if not renderable then hideEntry(e); continue end
        if not isRenderFrame then continue end

        local fs = esp.fontSize
        if e._fontSize ~= fs then
            e._fontSize = fs; e.name.Size = fs; e.healthText.Size = fs; e.infoText.Size = fs
        end

        local center, onScreen = camera:WorldToViewportPoint(worldPos)
        if not onScreen or center.Z < 0 then hideEntry(e); continue end
        e._hidden = false

        local age  = stale and (now - e._goneAt) or 0
        local dim  = stale and esp.staleDim
        local boxH = mathmax(6 * heightScale / center.Z * 0.92, 10)
        local boxW = mathfloor(boxH * 0.72)
        local boxX = mathfloor(center.X - boxW / 2)
        local boxY = mathfloor(center.Y - boxH / 2)
        local botY = boxY + boxH + 1

        -- chams (live only; culled rigs live in ReplicatedStorage and won't render)
        if sTog.chams and shell.live then
            e.cham.Adornee = model
            if sChams.visCheck then
                local vis = getVisible(id, camera, model)
                e.cham.FillColor    = vis and COLOR_VIS_FILL or COLOR_INVIS_FILL
                e.cham.OutlineColor = vis and COLOR_VIS_OUT  or COLOR_INVIS_OUT
            else
                e.cham.FillColor    = sChams.fillColor
                e.cham.OutlineColor = sChams.outlineColor
            end
            e.cham.FillTransparency    = sChams.fillTransparency
            e.cham.OutlineTransparency = sChams.outlineTransparency
            e.cham.Enabled = true
        else
            e.cham.Enabled = false
        end

        -- filled box
        if sTog.boxFill then
            e.filledBox.Size         = vec2(boxW - 2, boxH - 2)
            e.filledBox.Position     = vec2(boxX + 1, boxY + 1)
            e.filledBox.Color        = dim and STALE_COLOR or sFilled.color
            e.filledBox.Transparency = sFilled.transparency
            e.filledBox.Visible      = true
        else e.filledBox.Visible = false end

        -- box
        if sTog.box then
            if sBox.type == "Corner" then
                e.boxOutline.Visible = false; e.box.Visible = false
                drawCorners(e.corners, boxX, boxY, boxW, boxH, dim and STALE_COLOR or sBox.color)
            else
                local cn = e.corners; for i=1,8 do cn[i].Visible=false end
                e.boxOutline.Size=vec2(boxW,boxH); e.boxOutline.Position=vec2(boxX,boxY); e.boxOutline.Visible=sBox.outline
                e.box.Size=vec2(boxW,boxH); e.box.Position=vec2(boxX,boxY)
                e.box.Color = dim and STALE_COLOR or sBox.color
                e.box.Thickness = sBox.thickness; e.box.Visible = true
            end
        else
            e.boxOutline.Visible=false; e.box.Visible=false
            local cn = e.corners; for i=1,8 do cn[i].Visible=false end
        end

        -- health bar (gradient)
        local _ratio = mathclamp(health / mathmax(maxHealth,1), 0, 1)
        local _gradColor = lerpGradColor(_ratio, sHealth.colorLow, sHealth.colorHigh)
        local hg = e.healthGrad
        if sTog.healthBar then
            if sHealth.position == "Top" then
                local barY, barLeft, fullW = boxY - 6, boxX, boxW
                e.healthOutline.Thickness = 4
                e.healthOutline.From=vec2(barLeft-1,barY); e.healthOutline.To=vec2(barLeft+fullW+1,barY)
                e.healthOutline.Visible = sHealth.outline
                local N = mathclamp(mathfloor(fullW/3), 8, HEALTH_SLICES)
                for i=1,HEALTH_SLICES do
                    if i>N then hg[i].Visible=false
                    else
                        local tL=(i-1)/N; local tR=i/N
                        if tL>=_ratio then hg[i].Visible=false
                        else
                            local rF=mathmin(tR,_ratio); local seg=hg[i]
                            seg.Thickness=2; seg.From=vec2(barLeft+tL*fullW,barY); seg.To=vec2(barLeft+rF*fullW,barY)
                            seg.Color = dim and STALE_COLOR or lerpGradColor((tL+rF)*0.5, sHealth.colorLow, sHealth.colorHigh)
                            seg.Visible=true
                        end
                    end
                end
            else
                local barX, barBot, fullH = boxX - 6, boxY + boxH, boxH
                e.healthOutline.Thickness = 3
                e.healthOutline.From=vec2(barX,barBot+1); e.healthOutline.To=vec2(barX,boxY-1)
                e.healthOutline.Visible = sHealth.outline
                local N = mathclamp(mathfloor(fullH/3), 8, HEALTH_SLICES)
                for i=1,HEALTH_SLICES do
                    if i>N then hg[i].Visible=false
                    else
                        local tB=(i-1)/N; local tT=i/N
                        if tB>=_ratio then hg[i].Visible=false
                        else
                            local tF=mathmin(tT,_ratio); local seg=hg[i]
                            seg.Thickness=2; seg.From=vec2(barX,barBot-tB*fullH); seg.To=vec2(barX,barBot-tF*fullH)
                            seg.Color = dim and STALE_COLOR or lerpGradColor((tB+tF)*0.5, sHealth.colorLow, sHealth.colorHigh)
                            seg.Visible=true
                        end
                    end
                end
            end
        else
            e.healthOutline.Visible=false
            for i=1,HEALTH_SLICES do hg[i].Visible=false end
        end

        -- health text
        if sTog.healthText then
            local pct = mathfloor(_ratio*100 + 0.5)
            e.healthText.Text = pct .. "%"
            if sTog.healthBar and sHealth.position == "Top" then
                e.healthText.Position = vec2(boxX - 24, boxY - 6 - 1)
            else
                e.healthText.Position = vec2(boxX - 24, boxY)
            end
            e.healthText.Color = dim and STALE_COLOR or (sTog.healthTextMatchBar and _gradColor or sHealthTxt.color)
            e.healthText.Visible = true
        else e.healthText.Visible = false end

        -- name
        if sTog.name then
            local nameY = (sTog.healthBar and sHealth.position=="Top") and (boxY-6-fs-2) or (boxY-fs-3)
            local nm = nameOf(shell); e._lastName = nm
            if shell.bot then nm = "[BOT] "..tostring(nm) end
            if stale and age >= 1 then nm = nm .. string.format(" (%ds)", mathfloor(age)) end
            e.name.Text = nm
            e.name.Position = vec2(center.X, nameY)
            e.name.Color = dim and STALE_COLOR or sName.color
            e.name.Font = esp.font
            e.name.Visible = true
        else e.name.Visible = false end

        -- info: distance + weapon
        local fd = sTog.distance and mathfloor(dist) or nil
        local toolName = nil
        if sTog.weapon then
            if e._toolName == nil or _frame - e._toolAt >= 15 then
                e._toolName = weaponOf(shell) or ""
                e._toolAt = _frame
            end
            toolName = e._toolName ~= "" and e._toolName or nil
        end
        local infoStr
        if fd and toolName then infoStr = "["..fd.."m]\n"..toolName
        elseif fd then infoStr = "["..fd.."m]"
        elseif toolName then infoStr = toolName end
        if infoStr then
            e.infoText.Text = infoStr
            e.infoText.Position = vec2(center.X, botY)
            e.infoText.Color = dim and STALE_COLOR or (sTog.distance and sDist.color or sWeapon.color)
            e.infoText.Font = esp.font
            e.infoText.Visible = true
        else e.infoText.Visible = false end

        -- view angle (live, head)
        local head = model:FindFirstChild("Head")
        if sTog.viewAngle and head and shell.live then
            local hcf = head.CFrame
            local lookWorld = hcf.Position + hcf.LookVector * sViewAngle.length
            local lookPt = camera:WorldToViewportPoint(lookWorld)
            e.viewAngle.From = vec2(center.X, center.Y)
            e.viewAngle.To   = vec2(lookPt.X, lookPt.Y)
            e.viewAngle.Color = sViewAngle.color
            e.viewAngle.Visible = true
        else e.viewAngle.Visible = false end
    end

    -- drop entries no longer present
    for id in pairs(_pool) do
        if not seen[id] then
            -- keep for a moment as ghost? no: ghosts come from the culled folder scan.
            release(id)
        end
    end
end))

-- ================================================================
-- Unload
-- ================================================================
esp.Unload = function()
    for _, conn in ipairs(teardown.connections) do pcall(function() conn:Disconnect() end) end
    for _, h in ipairs(teardown.drawings) do pcall(function() h:Remove() end) end
    for _, h in ipairs(teardown.instances) do pcall(function() h:Destroy() end) end
    for id in pairs(_pool) do release(id) end
    teardown.connections = {}; teardown.drawings = {}; teardown.instances = {}
end

if type(getgenv().__vaultEspUnload) == "function" then pcall(getgenv().__vaultEspUnload) end
getgenv().__vaultEspUnload = esp.Unload
getgenv().esp = esp
return esp
