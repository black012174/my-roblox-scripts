-- Survive the Killer | モバイル用 (ESP / キラーESP / コイン回収 / 出口地点保存)

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local StarterGui = game:GetService("StarterGui")
local TextChatService = game:GetService("TextChatService")
local HttpService = game:GetService("HttpService")
local VirtualUser = game:GetService("VirtualUser")

local LocalPlayer = Players.LocalPlayer
local updateEsp = nil -- ESP更新関数 (後で定義)

local function Notify(title, text, duration)
    StarterGui:SetCore("SendNotification", {
        Title = title,
        Text = text,
        Duration = duration
    })
end

-- ワークスペースを少しずつたどる (GetDescendantsで巨大な配列を作らない)
local function forEachDescendant(root, fn)
    local stack = { root }
    local n = 0
    while #stack > 0 do
        local inst = table.remove(stack)
        local ok, children = pcall(function()
            return inst:GetChildren()
        end)
        if ok and children then
            for _, c in ipairs(children) do
                table.insert(stack, c)
                fn(c)
            end
        end
        n = n + 1
        if n % 300 == 0 then
            task.wait()
        end
    end
end

-- 二重実行防止
if getgenv().STK_Cleanup then
    pcall(getgenv().STK_Cleanup)
end

-- 状態
local State = {
    EspAll = false,
    EspKiller = false,
    AutoFarm = false,
    AutoReviveMove = false,
    AutoRescueSurvivors = false,
    AntiAfk = true,
    EspLoot = false,
    WalkSpeedEnabled = false,
    ExitPointRecording = false,
    KillAura = false,
    KillAll = false,
}

local connections = {}
local highlights = {}
local savedCFrame = nil
local farmToken = 0
local collectedAt = {}
local lockCFrame = nil
local lockConn = nil
local reviveToken = 0
local pausedFarmForRevive = false
local selectedTeleportPlayer = nil
local loopTeleportAlive = false
local playerListRefreshToken = 0

-- 出口地点記録（マップごとにJSON保存）
local exitPointRecording = false
local exitPointMapKey = nil
local exitPointFilePath = nil

-- 出現探索用キュー・監視管理
local spawnQueue = {}
local queuedSet = {}
local spawnConn = nil

-- GUIの親を取得
local function getGuiParent()
    local ok, h = pcall(function()
        return gethui()
    end)
    if ok and h then
        return h
    end
    local ok2, cg = pcall(function()
        return game:GetService("CoreGui")
    end)
    if ok2 and cg then
        return cg
    end
    return LocalPlayer:WaitForChild("PlayerGui")
end

local guiParent = getGuiParent()

-- ESP用フォルダ
local espFolder = Instance.new("Folder")
espFolder.Name = "STK_ESP"
espFolder.Parent = guiParent

-- キラー判定（チャット通知を最優先し、Team / Attribute / ValueObject も補助的に確認）
local announcedLocalRole = nil -- "killer" / "survivor" / nil

local function readRoleAnnouncement(messageText)
    if type(messageText) ~= "string" then
        return nil
    end
    local normalized = string.lower(messageText):gsub("[%p]", " ")
    normalized = normalized:gsub("%s+", " ")
    if string.find(normalized, "you are now on the killer team", 1, true) then
        return "killer"
    elseif string.find(normalized, "you are now on the survivor team", 1, true) then
        return "survivor"
    end
    return nil
end

local function applyRoleAnnouncement(messageText)
    local detectedRole = readRoleAnnouncement(messageText)
    if not detectedRole then
        return
    end
    local previousRole = announcedLocalRole
    announcedLocalRole = detectedRole
    if previousRole ~= detectedRole then
        if detectedRole == "killer" then
            Notify("役割判定", "チャット通知からキラーと判定しました", 4)
        else
            Notify("役割判定", "チャット通知から生存者と判定しました", 4)
        end
        task.defer(function()
            if State.EspAll or State.EspKiller then
                pcall(function() updateEsp() end)
            end
        end)
    end
end

-- 新旧チャットのシステムメッセージを監視
local roleChatConnection = nil
pcall(function()
    roleChatConnection = TextChatService.MessageReceived:Connect(function(message)
        if message and message.Text then
            applyRoleAnnouncement(message.Text)
        end
    end)
end)

local KILLER_ROLE_WORDS = { "killer", "slasher", "murderer", "キラー" }
local ROLE_FIELD_NAMES = { "role", "team", "class", "roundrole", "playerrole" }

local function containsAnyWord(value, words)
    if type(value) ~= "string" then
        return false
    end
    local lower = string.lower(value)
    for _, word in ipairs(words) do
        if string.find(lower, string.lower(word), 1, true) then
            return true
        end
    end
    return false
end

local function isKiller(plr)
    if not plr then
        return false
    end

    -- 自分自身はゲームのチャットによる役割通知を最優先
    if plr == LocalPlayer and announcedLocalRole ~= nil then
        return announcedLocalRole == "killer"
    end

    -- Team名
    local team = plr.Team
    if team and containsAnyWord(team.Name, KILLER_ROLE_WORDS) then
        return true
    end

    local char = plr.Character
    local holders = { plr }
    if char then
        table.insert(holders, char)
    end

    -- 明示的な属性と、Role系属性の文字列値
    for _, holder in ipairs(holders) do
        for name, value in pairs(holder:GetAttributes()) do
            local lowerName = string.lower(name)
            if (name == "Killer" or name == "IsKiller") and value == true then
                return true
            end
            if containsAnyWord(name, ROLE_FIELD_NAMES) and containsAnyWord(tostring(value), KILLER_ROLE_WORDS) then
                return true
            end
        end

        -- BoolValue / StringValue 等のロール情報（直下と1階層下のみ確認して負荷を抑える）
        for _, obj in ipairs(holder:GetChildren()) do
            local candidates = { obj }
            if obj:IsA("Folder") or obj:IsA("Configuration") then
                for _, nested in ipairs(obj:GetChildren()) do
                    table.insert(candidates, nested)
                end
            end
            for _, candidate in ipairs(candidates) do
                local lowerName = string.lower(candidate.Name)
                if (candidate:IsA("BoolValue") and candidate.Value == true and containsAnyWord(candidate.Name, KILLER_ROLE_WORDS))
                    or (containsAnyWord(lowerName, ROLE_FIELD_NAMES) and candidate:IsA("StringValue") and containsAnyWord(candidate.Value, KILLER_ROLE_WORDS)) then
                    return true
                end
            end
        end
    end

    return false
end

-- 自分の役割を監視し、ラウンド開始時の役割切替を通知
local killerDetectAlive = true
local lastLocalKillerState = nil
task.spawn(function()
    while killerDetectAlive do
        local nowKiller = isKiller(LocalPlayer)
        if lastLocalKillerState == nil then
            lastLocalKillerState = nowKiller
        elseif nowKiller ~= lastLocalKillerState then
            lastLocalKillerState = nowKiller
            if nowKiller then
                Notify("役割判定", "キラーになりました", 3)
            else
                Notify("役割判定", "キラーではなくなりました", 3)
            end
            if State.EspAll or State.EspKiller then
                updateEsp()
            end
        end
        task.wait(0.5)
    end
end)

-- ダウン状態判定 (属性・値オブジェクト・Humanoidの状態から総合判定。理由も返す)
local DOWN_WORDS = { "down", "knock", "crawl", "incap", "dying", "bleed" }

local function textHas(str, list)
    local lower = string.lower(str)
    for _, kw in ipairs(list) do
        if string.find(lower, kw, 1, true) then
            return true
        end
    end
    return false
end

local function isDowned(plr)
    plr = plr or LocalPlayer
    local char = plr.Character
    if not char then
        return false
    end

    -- 属性の総当たり (名前にdown/knock/crawlなどを含み、値がtrueまたは0以外)
    for _, holder in ipairs({ plr, char }) do
        for name, value in pairs(holder:GetAttributes()) do
            if textHas(name, DOWN_WORDS) and (value == true or (type(value) == "number" and value ~= 0)) then
                return true, "属性 " .. name
            end
        end
    end

    -- 値オブジェクト
    for _, c in ipairs(char:GetChildren()) do
        if c:IsA("BoolValue") and c.Value and textHas(c.Name, DOWN_WORDS) then
            return true, "値 " .. c.Name
        end
    end
    if char:FindFirstChild("Downed") or char:FindFirstChild("Knocked") then
        return true, "Downed/Knocked"
    end

    local hum = char:FindFirstChildOfClass("Humanoid")
    if hum then
        if hum.Health > 0 and hum.Health <= 25 then
            return true, "体力低下"
        end
        if hum.PlatformStand and hum.Health > 0 then
            return true, "PlatformStand"
        end
        local state = hum:GetState()
        if state == Enum.HumanoidStateType.PlatformStand or state == Enum.HumanoidStateType.FallingDown then
            if hum.Health > 0 then
                return true, "倒れ状態"
            end
        end
        if hum.Health > 0 and hum.WalkSpeed > 0 and hum.WalkSpeed <= 5 then
            return true, "移動速度低下"
        end
    end
    return false
end

-- キラーのHRP一覧取得
local function getKillerRoots()
    local roots = {}
    for _, plr in ipairs(Players:GetPlayers()) do
        if plr ~= LocalPlayer and isKiller(plr) then
            local c = plr.Character
            local r = c and c:FindFirstChild("HumanoidRootPart")
            if r then
                table.insert(roots, r)
            end
        end
    end
    return roots
end

-- 一番近いサバイバーのHRPを取得（ダウンしておらず生きている味方のうち、自分から一番近い相手）
local function getNearestSurvivorRoot()
    local char = LocalPlayer.Character
    local myRoot = char and char:FindFirstChild("HumanoidRootPart")
    if not myRoot then
        return nil
    end
    local bestRoot = nil
    local bestDist = math.huge

    for _, plr in ipairs(Players:GetPlayers()) do
        if plr ~= LocalPlayer and not isKiller(plr) and not isDowned(plr) then
            local pchar = plr.Character
            local hum = pchar and pchar:FindFirstChildOfClass("Humanoid")
            local root = pchar and pchar:FindFirstChild("HumanoidRootPart")
            if hum and hum.Health > 0 and root then
                local d = (root.Position - myRoot.Position).Magnitude
                if d < bestDist then
                    bestDist = d
                    bestRoot = root
                end
            end
        end
    end

    return bestRoot
end

-- ダウン時の回復補助（近くの回復プロンプト・イベントがあれば試行）
local lastHealScan = 0

local function healPrompt(d)
    if not d.Enabled then
        return
    end
    local txt = string.lower((d.ActionText or "") .. " " .. (d.ObjectText or "") .. " " .. d.Name)
    if string.find(txt, "heal", 1, true) or string.find(txt, "revive", 1, true) or string.find(txt, "help", 1, true) or string.find(txt, "recover", 1, true) then
        pcall(function()
            d.HoldDuration = 0
            d.RequiresLineOfSight = false
        end)
        pcall(function()
            fireproximityprompt(d)
        end)
    end
end

local function tryHealAction(hrp)
    if os.clock() - lastHealScan < 2 then
        return
    end
    lastHealScan = os.clock()
    local ok, parts = pcall(function()
        return workspace:GetPartBoundsInRadius(hrp.Position, 16)
    end)
    if not ok or not parts then
        return
    end
    for _, part in ipairs(parts) do
        for _, d in ipairs(part:GetChildren()) do
            if d:IsA("ProximityPrompt") then
                healPrompt(d)
            elseif d:IsA("Attachment") then
                for _, sub in ipairs(d:GetChildren()) do
                    if sub:IsA("ProximityPrompt") then
                        healPrompt(sub)
                    end
                end
            end
        end
    end
end

-- ダウン中の味方を探す。自分に一番近いダウン中のプレイヤーを最優先で救助対象にする。
-- ただし、キラーのすぐそば（15スタッド以内）にいる相手は、よほど他に対象がいない限り後回しにする。
local function getNearestDownedSurvivor()
    local killerRoots = getKillerRoots()
    local char = LocalPlayer.Character
    local myRoot = char and char:FindFirstChild("HumanoidRootPart")
    if not myRoot then
        return nil, nil
    end

    local bestPlayer, bestRoot, bestDist = nil, nil, math.huge
    local fallbackPlayer, fallbackRoot, fallbackDist = nil, nil, math.huge

    for _, plr in ipairs(Players:GetPlayers()) do
        if plr ~= LocalPlayer and not isKiller(plr) and isDowned(plr) then
            local pchar = plr.Character
            local hum = pchar and pchar:FindFirstChildOfClass("Humanoid")
            local root = pchar and pchar:FindFirstChild("HumanoidRootPart")
            if hum and hum.Health > 0 and root then
                local dist = (root.Position - myRoot.Position).Magnitude
                local nearestKiller = math.huge
                for _, kRoot in ipairs(killerRoots) do
                    local kd = (root.Position - kRoot.Position).Magnitude
                    if kd < nearestKiller then
                        nearestKiller = kd
                    end
                end
                if nearestKiller == math.huge or nearestKiller >= 15 then
                    if dist < bestDist then
                        bestDist = dist
                        bestPlayer, bestRoot = plr, root
                    end
                end
                if dist < fallbackDist then
                    fallbackDist = dist
                    fallbackPlayer, fallbackRoot = plr, root
                end
            end
        end
    end

    if bestPlayer then
        return bestPlayer, bestRoot
    end
    return fallbackPlayer, fallbackRoot
end

local function tryRescuePrompt(targetRoot)
    local ok, parts = pcall(function()
        return workspace:GetPartBoundsInRadius(targetRoot.Position, 12)
    end)
    if not ok or not parts then
        return false
    end

    for _, part in ipairs(parts) do
        local promptList = {}
        for _, d in ipairs(part:GetDescendants()) do
            if d:IsA("ProximityPrompt") then
                table.insert(promptList, d)
            end
        end
        for _, d in ipairs(part:GetChildren()) do
            if d:IsA("ProximityPrompt") then
                table.insert(promptList, d)
            end
        end
        for _, prompt in ipairs(promptList) do
            local txt = string.lower((prompt.ActionText or "") .. " " .. (prompt.ObjectText or "") .. " " .. prompt.Name)
            if prompt.Enabled and (string.find(txt, "revive", 1, true)
                or string.find(txt, "help", 1, true)
                or string.find(txt, "rescue", 1, true)
                or string.find(txt, "救助", 1, true)
                or string.find(txt, "蘇生", 1, true)) then
                pcall(function()
                    fireproximityprompt(prompt)
                end)
                return true
            end
        end
    end
    return false
end

-- ESP
local boxes = {}

local function getEspRoot(char)
    return char:FindFirstChild("HumanoidRootPart") or char.PrimaryPart or char:FindFirstChildWhichIsA("BasePart")
end

local function removeHighlight(plr)
    local h = highlights[plr]
    if h then
        h:Destroy()
        highlights[plr] = nil
    end
    local b = boxes[plr]
    if b then
        b:Destroy()
        boxes[plr] = nil
    end
end

local function clearAllHighlights()
    for plr, _ in pairs(highlights) do
        removeHighlight(plr)
    end
    for plr, _ in pairs(boxes) do
        removeHighlight(plr)
    end
end

function updateEsp()
    for _, plr in ipairs(Players:GetPlayers()) do
        if plr ~= LocalPlayer then
            local char = plr.Character
            local killer = isKiller(plr)
            local root = char and getEspRoot(char)
            local show = false
            if root then
                if killer then
                    show = State.EspKiller or State.EspAll
                else
                    show = State.EspAll
                end
            end

            if show then
                local color = Color3.fromRGB(0, 255, 0)
                if killer then
                    color = Color3.fromRGB(255, 0, 0)
                end

                local h = highlights[plr]
                if not h or h.Adornee ~= char then
                    if h then
                        h:Destroy()
                    end
                    h = Instance.new("Highlight")
                    h.Name = "STK_" .. plr.Name
                    h.Adornee = char
                    h.FillTransparency = 0.5
                    h.OutlineTransparency = 0
                    h.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
                    h.Parent = espFolder
                    highlights[plr] = h
                end
                h.FillColor = color
                h.OutlineColor = Color3.fromRGB(255, 255, 255)

                -- ロッカーなどでパーツが透明になっても見える枠
                local b = boxes[plr]
                if not b or b.Adornee ~= root then
                    if b then
                        b:Destroy()
                    end
                    b = Instance.new("BoxHandleAdornment")
                    b.Name = "STKBox_" .. plr.Name
                    b.Adornee = root
                    b.AlwaysOnTop = true
                    b.ZIndex = 5
                    b.Size = Vector3.new(4, 6, 2)
                    b.Transparency = 0.55
                    b.Parent = espFolder
                    boxes[plr] = b
                end
                b.Color3 = color
            else
                removeHighlight(plr)
            end
        end
    end
end

table.insert(connections, Players.PlayerRemoving:Connect(function(plr)
    removeHighlight(plr)
end))

-- 放置判定の対策 (マウス操作を送ると「PC」と判定されることがあるため、入力は送らず、Idledの待ち受けを無効化する)
local afkAlive = true
local afkDisabled = {}

local function setIdleBlocked(on)
    pcall(function()
        if on then
            for _, c in ipairs(getconnections(LocalPlayer.Idled)) do
                if c.Enabled then
                    c:Disable()
                    table.insert(afkDisabled, c)
                end
            end
        else
            for _, c in ipairs(afkDisabled) do
                c:Enable()
            end
            table.clear(afkDisabled)
        end
    end)
end

if State.AntiAfk then
    setIdleBlocked(true)
end

task.spawn(function()
    while afkAlive do
        task.wait(30)
        if State.AntiAfk then
            setIdleBlocked(true)
        end
    end
end)

-- コイン回収オートファーム (地面の上で回収)
local KEYWORDS = { "coin", "loot", "money", "cash", "treasure", "pickup", "collect" }
local TEXT_KEYWORDS = { "loot", "collect", "coin", "pick", "take", "grab", "search" }
local SURFACE_OFFSET = 3 -- アイテム表面より上に立つ高さ
local walkSpeedValue = 24 -- 移動速度アップがONのときに使う速度
local farmSpeed = 1.0 -- 回収テンポ倍率 (0.5～3.0)
local farmMode = "nearest" -- ファーム方式: "nearest"(近い順) / "random"(ランダム)
local waitCFrame = nil
local waitKind = "現在地"
local lobbyCFrame = nil
local matchCFrame = nil -- 試合中に自動記録する戻り先
local matchCaptureAlive = true

local function containsAny(str, list)
    local lower = string.lower(str)
    for _, kw in ipairs(list) do
        if string.find(lower, kw, 1, true) then
            return true
        end
    end
    return false
end

local function nameMatches(inst, maxDepth)
    maxDepth = maxDepth or 6
    if inst:IsA("ProximityPrompt") then
        if containsAny(inst.ActionText, TEXT_KEYWORDS) or containsAny(inst.ObjectText, TEXT_KEYWORDS) then
            return true
        end
    end
    local cur = inst
    local depth = 0
    while cur and cur ~= workspace and depth < maxDepth do
        if containsAny(cur.Name, KEYWORDS) then
            return true
        end
        cur = cur.Parent
        depth = depth + 1
    end
    return false
end

local function isCharacterPart(part)
    local model = part:FindFirstAncestorOfClass("Model")
    while model do
        if Players:GetPlayerFromCharacter(model) then
            return true
        end
        model = model:FindFirstAncestorOfClass("Model")
    end
    return false
end

local function isTouchClass(d)
    return d.ClassName == "TouchTransmitter" or d.ClassName == "TouchInterest" or d.Name == "TouchInterest"
end

local function evaluateCandidate(d, hrpPos, seenParts)
    if not d or not d.Parent then
        return nil
    end
    local kind = nil
    if d:IsA("ProximityPrompt") then
        kind = "prompt"
    elseif d:IsA("ClickDetector") then
        kind = "click"
    elseif isTouchClass(d) then
        kind = "touch"
    elseif d:IsA("BasePart") then
        kind = "part"
    end
    if not kind then
        return nil
    end

    local part = d
    if kind ~= "part" then
        part = d.Parent
        if part and part:IsA("Attachment") then
            part = part.Parent
        end
    end
    local depthLimit = 6
    if kind == "part" then
        depthLimit = 2
    end
    if part and part:IsA("BasePart") and not isCharacterPart(part) and nameMatches(d, depthLimit) then
        local enabled = true
        if kind == "prompt" then
            enabled = d.Enabled
        elseif kind == "part" then
            if part.Transparency >= 1 or not part.CanTouch then
                enabled = false
            end
        end
        local inst = d
        local targetKind = kind
        if enabled and (kind == "touch" or kind == "part") then
            targetKind = "touch"
            inst = part
            if seenParts then
                if seenParts[part] then
                    enabled = false
                else
                    seenParts[part] = true
                end
            end
        end
        if enabled then
            local refPos = hrpPos or part.Position
            return {
                inst = inst,
                kind = targetKind,
                part = part,
                dist = (part.Position - refPos).Magnitude,
            }
        end
    end
    return nil
end

local function enqueueSpawned(desc)
    if not desc or not desc.Parent or queuedSet[desc] then
        return
    end
    if #spawnQueue >= 300 then
        return
    end
    if desc:IsA("ProximityPrompt") or desc:IsA("ClickDetector") or isTouchClass(desc) or desc:IsA("BasePart") then
        local depth = 6
        if desc:IsA("BasePart") then
            depth = 2
        end
        if not nameMatches(desc, depth) then
            return
        end
        queuedSet[desc] = true
        table.insert(spawnQueue, desc)
    end
end

local function seedExistingTargets()
    forEachDescendant(workspace, function(d)
        if d:IsA("ProximityPrompt") or d:IsA("ClickDetector") or isTouchClass(d) or d:IsA("BasePart") then
            enqueueSpawned(d)
        end
    end)
end

local function startSpawnWatcher()
    if spawnConn then
        return
    end
    table.clear(spawnQueue)
    table.clear(queuedSet)
    spawnConn = workspace.DescendantAdded:Connect(function(desc)
        if State.AutoFarm then
            enqueueSpawned(desc)
        end
    end)
    task.spawn(seedExistingTargets)
end

local function stopSpawnWatcher()
    if spawnConn then
        spawnConn:Disconnect()
        spawnConn = nil
    end
    table.clear(spawnQueue)
    table.clear(queuedSet)
end

-- 回収順を並べ替える (近い順 / ランダム)
local function orderTargets(list)
    if farmMode == "random" then
        for k = #list, 2, -1 do
            local j = math.random(1, k)
            list[k], list[j] = list[j], list[k]
        end
    else
        table.sort(list, function(a, b)
            return a.dist < b.dist
        end)
    end
end

local function collectSpawnedTargets(hrp)
    local list = {}
    local seenParts = {}
    local count = #spawnQueue
    if count == 0 then
        return list
    end
    local batch = {}
    for i = 1, count do
        batch[i] = spawnQueue[i]
    end
    table.clear(spawnQueue)

    for _, d in ipairs(batch) do
        queuedSet[d] = nil
        local entry = evaluateCandidate(d, hrp.Position, seenParts)
        if entry then
            table.insert(list, entry)
        end
    end
    orderTargets(list)
    return list
end

local function scanTargets(hrp)
    local list = {}
    local seenParts = {}
    forEachDescendant(workspace, function(d)
        local entry = evaluateCandidate(d, hrp.Position, seenParts)
        if entry then
            table.insert(list, entry)
        end
    end)
    orderTargets(list)
    return list
end

-- 軽量化 (モバイル向け描画・エフェクト負荷軽減)
local function optimizePerformance()
    pcall(function()
        settings().Rendering.QualityLevel = Enum.QualityLevel.Level01
    end)
    pcall(function()
        workspace.StreamingEnabled = true
    end)
    local char = LocalPlayer.Character
    forEachDescendant(workspace, function(obj)
        if char and obj:IsDescendantOf(char) then
            -- 自分のキャラクターは対象外
        elseif obj:IsA("ParticleEmitter") or obj:IsA("Trail") or obj:IsA("Beam") or obj:IsA("Fire") or obj:IsA("Smoke") or obj:IsA("Sparkles") then
            obj.Enabled = false
        elseif obj:IsA("BasePart") then
            obj.CastShadow = false
            if obj.Material == Enum.Material.Glass or obj.Material == Enum.Material.ForceField then
                obj.Material = Enum.Material.SmoothPlastic
            end
        elseif obj:IsA("Decal") or obj:IsA("Texture") then
            obj.Transparency = math.max(obj.Transparency, 0.85)
        end
    end)
end

-- 位置固定 (落下防止・当たり判定オフ)
local function startLock()
    if lockConn then
        return
    end
    lockConn = RunService.Stepped:Connect(function()
        local ch = LocalPlayer.Character
        local root = ch and ch:FindFirstChild("HumanoidRootPart")
        if not root or not lockCFrame then
            return
        end
        root.AssemblyLinearVelocity = Vector3.zero
        root.AssemblyAngularVelocity = Vector3.zero
        root.CFrame = lockCFrame
        -- 地面上で回収できるよう、キャラクターの衝突判定は無効化しない
    end)
end

local function stopLock()
    if lockConn then
        lockConn:Disconnect()
        lockConn = nil
    end
    lockCFrame = nil
end

local function fireTarget(hrp, target, full)
    if target.kind == "prompt" then
        pcall(function()
            target.inst.HoldDuration = 0
            target.inst.RequiresLineOfSight = false
        end)
        pcall(function()
            fireproximityprompt(target.inst)
        end)
        pcall(function()
            target.inst:InputHoldBegin()
            task.wait(0.05)
            target.inst:InputHoldEnd()
        end)
    elseif target.kind == "click" then
        pcall(function()
            fireclickdetector(target.inst)
        end)
    elseif target.kind == "touch" then
        local ch = LocalPlayer.Character
        local parts = { hrp }
        if ch and full then
            for _, n in ipairs({ "Head", "UpperTorso", "Torso", "LowerTorso" }) do
                local p = ch:FindFirstChild(n)
                if p and p:IsA("BasePart") then
                    table.insert(parts, p)
                end
            end
        end
        for _, p in ipairs(parts) do
            pcall(function()
                firetouchinterest(p, target.part, 0)
            end)
        end
        task.wait(0.05)
        for _, p in ipairs(parts) do
            pcall(function()
                firetouchinterest(p, target.part, 1)
            end)
        end
    end
end

local function isDone(target)
    if not target.inst.Parent or not target.part.Parent then
        return true
    end
    if target.kind == "prompt" and not target.inst.Enabled then
        return true
    end
    return false
end

local function farmWait(seconds)
    task.wait(seconds / farmSpeed)
end

local function tryAt(hrp, target)
    -- アイテムの上面より少し上に立ち、地面の下へ潜らない
    local yOffset = target.part.Size.Y / 2 + SURFACE_OFFSET
    lockCFrame = CFrame.new(target.part.Position + Vector3.new(0, yOffset, 0))
    hrp.CFrame = lockCFrame
    farmWait(0.1)
    fireTarget(hrp, target, true)
    farmWait(0.15)
end

local lootMarkCollected = nil -- Loot ESP側で定義 (取得したLootの枠を消す)

local function collect(hrp, target)
    tryAt(hrp, target)
    -- 取得判定が反映されるまで少し待つ。地面下への再移動はしない。
    if not isDone(target) then
        farmWait(0.1)
    end
    -- 取得できたLootは、再出現するまでESPの枠を消す
    if lootMarkCollected then
        lootMarkCollected(target.part, isDone(target))
    end
end

-- ロビーの自動検出 (名前に lobby を含む大きな床パーツを探す)
local function findLobbyCFrame()
    local best = nil
    local bestArea = 0
    forEachDescendant(workspace, function(v)
        if v:IsA("BasePart") and containsAny(v.Name, { "lobby" }) and not containsAny(v.Name, { "trade" }) and not isCharacterPart(v) then
            local area = v.Size.X * v.Size.Z
            if v.CanCollide and area > bestArea then
                best = v
                bestArea = area
            end
        end
    end)
    if best then
        return CFrame.new(best.Position + Vector3.new(0, best.Size.Y / 2 + 4, 0))
    end
    return nil
end


-- 試合中の現在地を定期的に保存し、ロビーから戻れるようにする。
-- ロビー床から十分離れているときだけ試合地点として更新する。
task.spawn(function()
    while matchCaptureAlive do
        task.wait(2)
        local char = LocalPlayer.Character
        local hrp = char and char:FindFirstChild("HumanoidRootPart")
        if hrp then
            if not lobbyCFrame then
                lobbyCFrame = findLobbyCFrame()
            end
            if lobbyCFrame and (hrp.Position - lobbyCFrame.Position).Magnitude > 80 then
                matchCFrame = hrp.CFrame
            end
        end
    end
end)

local function teleportToLobby()
    local destination = lobbyCFrame or findLobbyCFrame()
    if not destination then
        Notify("ロビーテレポート", "ロビーの位置を検出できません。ロビーで現在地を登録してください", 4)
        return
    end
    lobbyCFrame = destination
    local char = LocalPlayer.Character
    local hrp = char and char:FindFirstChild("HumanoidRootPart")
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    if not hrp or not hum or hum.Health <= 0 then
        Notify("ロビーテレポート", "キャラクターを確認できません", 3)
        return
    end
    hrp.AssemblyLinearVelocity = Vector3.zero
    hrp.CFrame = destination
    Notify("ロビーテレポート", "ロビーへ移動しました", 3)
end

local function teleportToMatch()
    if not matchCFrame then
        Notify("試合テレポート", "試合地点がまだ記録されていません。試合中に少し待ってから押してください", 4)
        return
    end
    local char = LocalPlayer.Character
    local hrp = char and char:FindFirstChild("HumanoidRootPart")
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    if not hrp or not hum or hum.Health <= 0 then
        Notify("試合テレポート", "キャラクターを確認できません", 3)
        return
    end
    hrp.AssemblyLinearVelocity = Vector3.zero
    hrp.CFrame = matchCFrame
    Notify("試合テレポート", "最後に記録した試合地点へ移動しました", 3)
end

-- 待機中に少しだけ左右へ動いて「動いていない」判定を避ける
local function waitPose()
    local dx = 1.5
    if math.floor(os.clock() / 1.5) % 2 == 1 then
        dx = -1.5
    end
    return waitCFrame * CFrame.new(dx, 0, 0), dx
end

local function startAutoFarm()
    farmToken = farmToken + 1
    local myToken = farmToken

    local char = LocalPlayer.Character
    local hrp = char and char:FindFirstChild("HumanoidRootPart")
    if hrp and not savedCFrame then
        savedCFrame = hrp.CFrame
    end
    if hrp then
        if not waitCFrame then
            if not lobbyCFrame then
                lobbyCFrame = findLobbyCFrame()
            end
            if lobbyCFrame then
                waitCFrame = lobbyCFrame
                waitKind = "ロビー"
            else
                waitCFrame = hrp.CFrame
                waitKind = "現在地"
            end
        end
        lockCFrame = waitCFrame
    end
    startLock()
    startSpawnWatcher()

    task.spawn(function()
        local foundState = nil
        local notifiedWaiting = false
        local killerMode = false
        local lastWaitNotify = 0
        local lastFullScan = 0
        while State.AutoFarm and farmToken == myToken do
            local ch = LocalPlayer.Character
            local root = ch and ch:FindFirstChild("HumanoidRootPart")
            if root then
                -- 自分がキラーのとき: 止まっていると死ぬため、固定をやめて歩き続ける
                local killerNow = isKiller(LocalPlayer)
                if killerNow then
                    if not killerMode then
                        killerMode = true
                        notifiedWaiting = false
                        stopLock()
                        if savedCFrame then
                            root.AssemblyLinearVelocity = Vector3.zero
                            root.CFrame = savedCFrame
                        end
                        Notify("コイン回収", "キラーのため歩き続けます", 3)
                    end
                    local hum = ch:FindFirstChildOfClass("Humanoid")
                    if hum then
                        local dir = (math.floor(os.clock()) % 2 == 0) and 1 or -1
                        pcall(function()
                            hum:Move(Vector3.new(dir, 0, 0), false)
                        end)
                    end
                    task.wait(0.25)
                end
                if (not killerNow) and killerMode then
                    killerMode = false
                    lockCFrame = waitCFrame or root.CFrame
                    startLock()
                    Notify("コイン回収", "サバイバーに戻ったので回収を再開します", 3)
                end

                if not killerNow then
                    if not lockCFrame then
                        lockCFrame = root.CFrame
                    end
                    for inst, t in pairs(collectedAt) do
                        if not inst.Parent or os.clock() - t > 60 then
                            collectedAt[inst] = nil
                        end
                    end
                    local list = collectSpawnedTargets(root)
                    -- 初回キュー登録前に見落としたアイテムや、後から有効化された対象を定期的に再探索
                    if #list == 0 and os.clock() - lastFullScan >= 1.5 then
                        lastFullScan = os.clock()
                        list = scanTargets(root)
                    end
                    if #list == 0 then
                        if waitCFrame then
                            local pose, dx = waitPose()
                            lockCFrame = pose
                            local hum = ch:FindFirstChildOfClass("Humanoid")
                            if hum then
                                pcall(function()
                                    hum:Move(Vector3.new(dx > 0 and 1 or -1, 0, 0), false)
                                end)
                            end
                        end
                        if not notifiedWaiting then
                            notifiedWaiting = true
                            if os.clock() - lastWaitNotify > 20 then lastWaitNotify = os.clock(); Notify("コイン回収", "新規出現を待機中です（" .. waitKind .. "で待機）", 3) end
                        end
                        task.wait(0.25)
                    else
                        notifiedWaiting = false
                        if foundState ~= true then
                            foundState = true
                            Notify("コイン回収", "新規出現を " .. #list .. " 個検出しました", 3)
                        end
                        local attempted = 0
                        for _, target in ipairs(list) do
                            if not (State.AutoFarm and farmToken == myToken) then
                                break
                            end
                            local last = collectedAt[target.inst]
                            if target.inst.Parent and (not last or os.clock() - last > 15) then
                                collectedAt[target.inst] = os.clock()
                                local currentRoot = LocalPlayer.Character and LocalPlayer.Character:FindFirstChild("HumanoidRootPart")
                                if not currentRoot then
                                    break
                                end
                                attempted = attempted + 1
                                collect(currentRoot, target)
                                task.wait(0.1)
                            end
                        end
                        if waitCFrame then
                            lockCFrame = (waitPose())
                        end
                        if attempted == 0 then
                            task.wait(0.25)
                        end
                    end
                end
            else
                task.wait(0.5)
            end
            task.wait(0.1)
        end
    end)
end

local function stopAutoFarm()
    farmToken = farmToken + 1
    collectedAt = {}
    waitCFrame = nil
    stopSpawnWatcher()
    stopLock()
    local char = LocalPlayer.Character
    local hrp = char and char:FindFirstChild("HumanoidRootPart")
    if hrp then
        hrp.Anchored = false
    end
    if hrp and savedCFrame then
        hrp.AssemblyLinearVelocity = Vector3.zero
        hrp.CFrame = savedCFrame
    end
    savedCFrame = nil
end

-- ダウン時：一番安全なサバイバーへ移動して回復、回復後はそのままファーム再開
local function startAutoReviveMove()
    reviveToken = reviveToken + 1
    local myToken = reviveToken

    task.spawn(function()
        local lastNotify = 0
        local wasDown = false
        while State.AutoReviveMove and reviveToken == myToken do
            local char = LocalPlayer.Character
            local hrp = char and char:FindFirstChild("HumanoidRootPart")
            if hrp then
                local downNow, downWhy = isDowned(LocalPlayer)
                if downNow then
                    if not wasDown then
                        Notify("ダウン検出", tostring(downWhy), 3)
                    end
                    if State.AutoFarm and not pausedFarmForRevive then
                        pausedFarmForRevive = true
                        farmToken = farmToken + 1
                        stopSpawnWatcher()
                        stopLock()
                    end

                    local safeRoot = getNearestSurvivorRoot()
                    if safeRoot and safeRoot.Parent then
                        local targetCF = safeRoot.CFrame * CFrame.new(0, 0, -3)
                        if lockConn and lockCFrame then
                            lockCFrame = targetCF
                        end
                        hrp.AssemblyLinearVelocity = Vector3.zero
                        hrp.AssemblyAngularVelocity = Vector3.zero
                        hrp.CFrame = targetCF
                        tryHealAction(hrp)

                        if not wasDown or (os.clock() - lastNotify > 4) then
                            Notify("ダウン自動移動", "一番近いサバイバーの近くへ移動しました", 3)
                            lastNotify = os.clock()
                        end
                        wasDown = true
                    else
                        if not wasDown or (os.clock() - lastNotify > 5) then
                            Notify("ダウン自動移動", "近くにサバイバーが見つかりません", 3)
                            lastNotify = os.clock()
                        end
                        wasDown = true
                    end
                    task.wait(0.35)
                else
                    if (wasDown or pausedFarmForRevive) and State.AutoFarm then
                        pausedFarmForRevive = false
                        Notify("ダウン自動移動", "回復完了！コイン回収を再開します", 3)
                        startAutoFarm()
                    end
                    wasDown = false
                    task.wait(0.25)
                end
            else
                wasDown = false
                task.wait(0.5)
            end
        end
    end)
end

local function stopAutoReviveMove()
    reviveToken = reviveToken + 1
    if pausedFarmForRevive and State.AutoFarm then
        pausedFarmForRevive = false
        startAutoFarm()
    end
end


-- 他の生存者の自動救助
local autoRescueToken = 0
local function startAutoRescueSurvivors()
    autoRescueToken = autoRescueToken + 1
    local myToken = autoRescueToken

    task.spawn(function()
        local lastTarget = nil
        local lastAttempt = 0
        while State.AutoRescueSurvivors and autoRescueToken == myToken do
            local targetPlayer, targetRoot = getNearestDownedSurvivor()
            local myChar = LocalPlayer.Character
            local myRoot = myChar and myChar:FindFirstChild("HumanoidRootPart")
            if targetPlayer and targetRoot and myRoot then
                if (os.clock() - lastAttempt) >= 2 or lastTarget ~= targetPlayer then
                    lastAttempt = os.clock()
                    lastTarget = targetPlayer
                    myRoot.AssemblyLinearVelocity = Vector3.zero
                    myRoot.AssemblyAngularVelocity = Vector3.zero
                    myRoot.CFrame = targetRoot.CFrame * CFrame.new(0, 0, -3)
                    task.wait(0.25)
                    if targetRoot.Parent and isDowned(targetPlayer) then
                        local didPrompt = tryRescuePrompt(targetRoot)
                        if didPrompt then
                            Notify("自動救助", targetPlayer.Name .. " の救助を試しました", 3)
                        else
                            Notify("自動救助", "近くに救助プロンプトが見つかりません", 3)
                        end
                    end
                end
            else
                lastTarget = nil
            end
            task.wait(0.5)
        end
    end)
end

local function stopAutoRescueSurvivors()
    autoRescueToken = autoRescueToken + 1
end

-- 出口地点のマップ識別・保存・テレポート
local function getCurrentMapKey()
    local bestName = nil
    local bestCount = 0
    for _, child in ipairs(workspace:GetChildren()) do
        if (child:IsA("Model") or child:IsA("Folder")) and child ~= LocalPlayer.Character then
            local lower = string.lower(child.Name)
            if lower ~= "characters" and lower ~= "players" and lower ~= "effects" and lower ~= "debris" then
                local count = 0
                forEachDescendant(child, function(obj)
                    if obj:IsA("BasePart") and not isCharacterPart(obj) then count = count + 1 end
                end)
                if count > bestCount then bestCount = count; bestName = child.Name end
            end
        end
    end
    -- パーツ数は試合中に増減するためキーに含めない（記録時とTP時で不一致になる原因）
    local raw = tostring(bestName or "UnknownMap")
    raw = string.gsub(raw, "[^%w_%-]", "_")
    return tostring(game.PlaceId) .. "_" .. string.sub(raw, 1, 48)
end

local EXIT_POINT_FOLDER = "STK_ExitPoints"
local function exitPointPathFor(mapKey)
    return EXIT_POINT_FOLDER .. "/" .. mapKey .. ".json"
end

local function ensureExitPointFolder()
    if type(makefolder) ~= "function" then return false, "makefolderが使えません" end
    local ok, exists = pcall(function() return isfolder and isfolder(EXIT_POINT_FOLDER) end)
    if not ok or not exists then
        local made = pcall(function() makefolder(EXIT_POINT_FOLDER) end)
        if not made then return false, "保存フォルダを作れません" end
    end
    return true
end

local function saveExitPoint(pos, mapKey)
    if type(writefile) ~= "function" then return false, "writefileが使えません" end
    local folderOk, folderErr = ensureExitPointFolder()
    if not folderOk then return false, folderErr end
    local data = { version = 1, map = mapKey, savedAt = os.time(), point = { x = pos.X, y = pos.Y, z = pos.Z } }
    local ok = pcall(function() writefile(exitPointPathFor(mapKey), HttpService:JSONEncode(data)) end)
    return ok, ok and "出口地点を保存しました" or "保存に失敗しました"
end

local function loadExitPoint(mapKey)
    if type(readfile) ~= "function" or type(isfile) ~= "function" then return nil, "readfile/isfileが使えません" end
    local path = exitPointPathFor(mapKey)
    local ok, exists = pcall(function() return isfile(path) end)
    if not ok or not exists then return nil, "このマップの出口地点は未登録です" end
    local readOk, raw = pcall(function() return readfile(path) end)
    if not readOk or type(raw) ~= "string" then return nil, "保存データを読み込めません" end
    local decodeOk, data = pcall(function() return HttpService:JSONDecode(raw) end)
    local point = decodeOk and type(data) == "table" and data.point or nil
    if type(point) ~= "table" or type(point.x) ~= "number" or type(point.y) ~= "number" or type(point.z) ~= "number" then
        return nil, "保存データが正しくありません"
    end
    return Vector3.new(point.x, point.y, point.z)
end

-- ボタンを押した瞬間の現在地を出口地点として保存する
local function recordCurrentExitPoint()
    local char = LocalPlayer.Character
    local hrp = char and char:FindFirstChild("HumanoidRootPart")
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    if not hrp or not hum or hum.Health <= 0 then
        Notify("出口地点", "キャラクターを確認できません", 3)
        return
    end
    local mapKey = getCurrentMapKey()
    local ok, message = saveExitPoint(hrp.Position, mapKey)
    Notify("出口地点", message, 4)
end

local function stopExitPointRecording(saveIt)
    exitPointRecording = false
    State.ExitPointRecording = false
end

local function resetSavedExitPoint()
    if exitPointRecording then
        stopExitPointRecording(false)
    end
    local mapKey = getCurrentMapKey()
    local path = exitPointPathFor(mapKey)
    if type(isfile) ~= "function" or type(delfile) ~= "function" then
        Notify("出口地点", "保存データの削除機能が使えません", 4)
        return
    end
    local checkOk, exists = pcall(function() return isfile(path) end)
    if not checkOk or not exists then
        Notify("出口地点", "このマップには保存データがありません", 3)
        return
    end
    local deleteOk = pcall(function() delfile(path) end)
    Notify("出口地点", deleteOk and "出口地点の記録を初期化しました" or "初期化に失敗しました", 4)
end

local function teleportToSavedExitPoint()
    local mapKey = getCurrentMapKey()
    local pos, err = loadExitPoint(mapKey)
    if not pos then Notify("出口地点", err or "出口地点がありません", 4); return end
    local char = LocalPlayer.Character
    local hrp = char and char:FindFirstChild("HumanoidRootPart")
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    if not hrp or not hum or hum.Health <= 0 then Notify("出口地点", "キャラクターを確認できません", 3); return end
    local ok = pcall(function() hrp.CFrame = CFrame.new(pos + Vector3.new(0, 3, 0)) end)
    Notify("出口地点", ok and "保存した出口地点へ移動しました" or "テレポートできませんでした", 4)
end

-- ルートESP (取得したLootは再出現するまで非表示。消えた/見えなくなった個体をイベントで検知)
local LOOT_ESP_MAX = 60
local LOOT_RESPAWN_FALLBACK = 60 -- 触れて取得したが見た目が変わらない個体を、この秒数後に再表示
local lootBoxes = {}
local lootBoxCount = 0
local lootConn = nil
local lootToken = 0
local lootCollected = setmetatable({}, { __mode = "k" })   -- 取得済み (再出現まで非表示)
local lootCollectedAt = setmetatable({}, { __mode = "k" })
local lootGone = setmetatable({}, { __mode = "k" })        -- 取得後に一度消えた個体
local lootPending = setmetatable({}, { __mode = "k" })     -- 表示数の上限で待機中の個体
local lootBaseInvisible = setmetatable({}, { __mode = "k" }) -- 最初から透明な当たり判定用パーツか
local lootErrShown = false
local lootWatch = {}                                       -- 個体ごとの監視接続
local lootTouchConnections = {}
local lootRefresh = nil

-- 包帯はLoot ESPの対象外にする（モデル名・親名・Prompt表示名を確認）
local function isBandageLoot(inst)
    local cur = inst
    local depth = 0
    while cur and cur ~= workspace and depth < 8 do
        if string.find(string.lower(cur.Name or ""), "bandage", 1, true) then
            return true
        end
        if cur:IsA("ProximityPrompt") then
            local action = string.lower(cur.ActionText or "")
            local object = string.lower(cur.ObjectText or "")
            if string.find(action, "bandage", 1, true) or string.find(object, "bandage", 1, true) then
                return true
            end
        end
        cur = cur.Parent
        depth = depth + 1
    end
    return false
end

-- 接触したパーツから、ESPを付けているLoot本体まで親をたどる
local function findTrackedLootPart(hit)
    local cur = hit
    local depth = 0
    while cur and cur ~= workspace and depth < 10 do
        if lootBoxes[cur] or lootWatch[cur] then
            return cur
        end
        cur = cur.Parent
        depth = depth + 1
    end
    return nil
end

-- 今そのLootが取れる状態か (ワールドにあり、見えていて、Promptが無効化されていない)
local function lootAvailable(part)
    if not part.Parent or not part:IsDescendantOf(workspace) then
        return false
    end
    if not lootBaseInvisible[part] and part.Transparency >= 0.95 then
        return false
    end
    for _, c in ipairs(part:GetChildren()) do
        if c:IsA("ProximityPrompt") and not c.Enabled then
            return false
        end
    end
    return true
end

local function lootUnwatch(part)
    local conns = lootWatch[part]
    if conns then
        for _, c in ipairs(conns) do
            c:Disconnect()
        end
        lootWatch[part] = nil
    end
end

-- 見た目・有効状態・親の変化を監視 (全体の再スキャンをせずに取得/再出現を検知する)
local function lootWatchPart(part)
    if lootWatch[part] then
        return
    end
    local conns = {}
    table.insert(conns, part:GetPropertyChangedSignal("Transparency"):Connect(function()
        lootRefresh(part)
    end))
    table.insert(conns, part.AncestryChanged:Connect(function()
        lootRefresh(part)
    end))
    for _, c in ipairs(part:GetChildren()) do
        if c:IsA("ProximityPrompt") then
            table.insert(conns, c:GetPropertyChangedSignal("Enabled"):Connect(function()
                lootRefresh(part)
            end))
        end
    end
    lootWatch[part] = conns
end

local function lootEspAdd(part)
    if lootBoxes[part] or not part.Parent or lootCollected[part] then
        return
    end
    if part.Size.Magnitude > 20 then
        return
    end
    if lootBoxCount >= LOOT_ESP_MAX then
        lootPending[part] = true
        return
    end
    local b = Instance.new("BoxHandleAdornment")
    b.Name = "STKLoot"
    b.Adornee = part
    b.AlwaysOnTop = true
    b.ZIndex = 3
    b.Size = part.Size + Vector3.new(0.5, 0.5, 0.5)
    b.Transparency = 0.5
    b.Color3 = Color3.fromRGB(255, 215, 0)
    b.Parent = espFolder
    lootBoxes[part] = b
    lootBoxCount = lootBoxCount + 1
    lootWatchPart(part)
end

-- 枠に空きができたら、上限で待たせていた個体を表示する
local function lootEspPromote()
    for part in pairs(lootPending) do
        if lootBoxCount >= LOOT_ESP_MAX then
            break
        end
        lootPending[part] = nil
        if part.Parent and not lootCollected[part] and lootAvailable(part) then
            lootEspAdd(part)
        end
    end
end

local function lootEspRemove(part)
    local b = lootBoxes[part]
    if b then
        b:Destroy()
        lootBoxes[part] = nil
        lootBoxCount = math.max(0, lootBoxCount - 1)
        lootEspPromote()
    end
end

-- Lootの状態に合わせて枠を出し入れする
lootRefresh = function(part)
    if not State.EspLoot then
        return
    end
    if not part.Parent or not part:IsDescendantOf(workspace) then
        lootEspRemove(part)
        lootCollected[part] = nil
        lootCollectedAt[part] = nil
        lootGone[part] = nil
        lootPending[part] = nil
        lootUnwatch(part)
        return
    end
    local avail = lootAvailable(part)
    if lootCollected[part] then
        if not avail then
            lootGone[part] = true
        elseif lootGone[part] then
            -- 取得後に一度消えて、再び現れた = 再出現
            lootCollected[part] = nil
            lootCollectedAt[part] = nil
            lootGone[part] = nil
            lootEspAdd(part)
        end
        return
    end
    if avail then
        lootEspAdd(part)
    else
        -- 見えなくなった/無効になった = 取得されたとして非表示
        lootEspRemove(part)
        lootCollected[part] = true
        lootCollectedAt[part] = os.clock()
        lootGone[part] = true
    end
end

-- 触れて取得した個体 (見た目が変わらない場合は、時間経過か再出現で戻す)
local function lootMarkTouched(part)
    lootCollected[part] = true
    lootCollectedAt[part] = os.clock()
    lootGone[part] = nil
    lootEspRemove(part)
end

-- オートファームで取得した個体を、すぐに非表示にする
lootMarkCollected = function(part, confirmed)
    if not State.EspLoot then
        return
    end
    local p = part
    if not (lootBoxes[p] or lootWatch[p]) then
        p = findTrackedLootPart(part)
    end
    if not p then
        return
    end
    -- 取得を確認できた場合、またはすでに取れない状態になっている場合だけ非表示にする
    if not confirmed and lootAvailable(p) then
        return
    end
    lootCollected[p] = true
    lootCollectedAt[p] = os.clock()
    lootGone[p] = true
    lootEspRemove(p)
end

local function lootEspConsider(d)
    if not d or not d.Parent or isBandageLoot(d) then
        return
    end
    local part = nil
    local hitbox = false
    if d:IsA("BasePart") then
        if not nameMatches(d, 2) then
            return
        end
        part = d
    elseif isTouchClass(d) or d:IsA("ProximityPrompt") or d:IsA("ClickDetector") then
        if not nameMatches(d, 6) then
            return
        end
        part = d.Parent
        if part and part:IsA("Attachment") then
            part = part.Parent
        end
        if not (part and part:IsA("BasePart")) or isBandageLoot(part) then
            return
        end
        hitbox = true
    else
        return
    end
    if isCharacterPart(part) then
        return
    end
    if hitbox then
        lootBaseInvisible[part] = part.Transparency >= 0.95
    elseif lootBaseInvisible[part] == nil then
        lootBaseInvisible[part] = false
    end
    if lootCollected[part] then
        -- 取得済みの個体: 再出現していれば表示を戻す
        lootRefresh(part)
        return
    end
    if lootAvailable(part) then
        lootEspAdd(part)
    else
        -- まだ取れない状態の個体は監視だけして、取れる状態になったら表示する
        lootWatchPart(part)
    end
end

-- エラーで全体の処理が止まらないようにする (最初のエラーだけ通知)
local function safeConsider(d)
    local ok, err = pcall(lootEspConsider, d)
    if not ok and not lootErrShown then
        lootErrShown = true
        Notify("ルートESP エラー", tostring(err), 6)
    end
end

local function stopLootEsp()
    lootToken = lootToken + 1
    if lootConn then
        lootConn:Disconnect()
        lootConn = nil
    end
    for _, conn in ipairs(lootTouchConnections) do
        conn:Disconnect()
    end
    table.clear(lootTouchConnections)
    for part in pairs(lootWatch) do
        lootUnwatch(part)
    end
    for part, b in pairs(lootBoxes) do
        b:Destroy()
        lootBoxes[part] = nil
    end
    lootBoxCount = 0
    lootCollected = setmetatable({}, { __mode = "k" })
    lootCollectedAt = setmetatable({}, { __mode = "k" })
    lootGone = setmetatable({}, { __mode = "k" })
    lootPending = setmetatable({}, { __mode = "k" })
    lootBaseInvisible = setmetatable({}, { __mode = "k" })
    lootErrShown = false
end

local function startLootEsp()
    stopLootEsp()
    local myToken = lootToken

    lootConn = workspace.DescendantAdded:Connect(function(d)
        if not State.EspLoot then
            return
        end
        -- ワールドへ再追加された個体は再出現として扱う
        if d:IsA("BasePart") and lootCollected[d] then
            lootCollected[d] = nil
            lootCollectedAt[d] = nil
            lootGone[d] = nil
        end
        safeConsider(d)
    end)

    local function bindLootTouch(character)
        for _, obj in ipairs(character:GetDescendants()) do
            if obj:IsA("BasePart") then
                local conn = obj.Touched:Connect(function(hit)
                    -- Loot本体の子パーツに触れた場合も、親をたどって取得済みにする
                    if State.EspLoot and hit and hit:IsA("BasePart") then
                        local lootPart = findTrackedLootPart(hit)
                        if lootPart and not isBandageLoot(lootPart) then
                            lootMarkTouched(lootPart)
                        end
                    end
                end)
                table.insert(lootTouchConnections, conn)
            end
        end
    end

    if LocalPlayer.Character then
        bindLootTouch(LocalPlayer.Character)
    end
    table.insert(lootTouchConnections, LocalPlayer.CharacterAdded:Connect(function(character)
        task.wait(0.2)
        if State.EspLoot and lootToken == myToken then
            bindLootTouch(character)
        end
    end))

    -- 最初の1回だけマップを調べる (以後はイベントで検知するため、繰り返し全体を調べない)
    task.spawn(function()
        forEachDescendant(workspace, function(d)
            if State.EspLoot and lootToken == myToken then
                safeConsider(d)
            end
        end)
        if State.EspLoot and lootToken == myToken then
            local watched = 0
            for _ in pairs(lootWatch) do
                watched = watched + 1
            end
            Notify("ルートESP", "枠 " .. lootBoxCount .. "個 / 監視 " .. watched .. "個", 4)
        end
    end)

    -- 1秒ごとの軽い見回り (登録済みの個体だけを確認する)
    task.spawn(function()
        while State.EspLoot and lootToken == myToken do
            task.wait(1)
            for part in pairs(lootBoxes) do
                if not part.Parent then
                    lootRefresh(part)
                end
            end
            for part in pairs(lootCollected) do
                local at = lootCollectedAt[part]
                if at and not lootGone[part] and os.clock() - at > LOOT_RESPAWN_FALLBACK and part.Parent and lootAvailable(part) then
                    lootCollected[part] = nil
                    lootCollectedAt[part] = nil
                    lootEspAdd(part)
                else
                    lootRefresh(part)
                end
            end
            for part in pairs(lootWatch) do
                if not part.Parent then
                    lootUnwatch(part)
                end
            end
        end
    end)
end

-- 戦闘 (キルオーラ / キルオール) : KnifeSlashEvent を使い、自分がキラーのときだけ動作する
local AURA_RANGE = 15 -- キルオーラが届く距離 (スタッド)
local combatToken = 0
local killAllToken = 0
local killAllSavedCFrame = nil
local lastSlash = 0
local SLASH_INTERVAL = 0.12
local noKnifeNotified = false

-- 自分のナイフに付いている KnifeSlashEvent を取得する
local function getKnifeEvent()
    local char = LocalPlayer.Character
    if not char then
        return nil
    end
    local knife = char:FindFirstChild("Knife")
    if knife then
        local ev = knife:FindFirstChild("KnifeSlashEvent")
        if ev and ev:IsA("RemoteEvent") then
            return ev
        end
    end
    -- 念のため子孫からも探す
    for _, d in ipairs(char:GetDescendants()) do
        if d.Name == "KnifeSlashEvent" and d:IsA("RemoteEvent") then
            return d
        end
    end
    return nil
end

-- 攻撃対象の生存者一覧 (自分がキラーのときだけ有効)
local function combatTargets(range)
    local list = {}
    local char = LocalPlayer.Character
    local hrp = char and char:FindFirstChild("HumanoidRootPart")
    if not hrp then
        return list
    end
    for _, plr in ipairs(Players:GetPlayers()) do
        if plr ~= LocalPlayer and not isKiller(plr) and not isDowned(plr) then
            local tc = plr.Character
            local troot = tc and tc:FindFirstChild("HumanoidRootPart")
            local thum = tc and tc:FindFirstChildOfClass("Humanoid")
            if troot and thum and thum.Health > 0 then
                local dist = (troot.Position - hrp.Position).Magnitude
                if dist <= range then
                    table.insert(list, { plr = plr, root = troot, dist = dist })
                end
            end
        end
    end
    table.sort(list, function(a, b)
        return a.dist < b.dist
    end)
    return list
end

local function startKillAura()
    combatToken = combatToken + 1
    local myToken = combatToken
    task.spawn(function()
        while State.KillAura and combatToken == myToken do
            if isKiller(LocalPlayer) then
                local nearby = combatTargets(AURA_RANGE)
                if #nearby > 0 then
                    local ev = getKnifeEvent()
                    if ev then
                        noKnifeNotified = false
                        local now = os.clock()
                        if now - lastSlash >= SLASH_INTERVAL then
                            lastSlash = now
                            pcall(function()
                                ev:FireServer()
                            end)
                        end
                    elseif not noKnifeNotified then
                        noKnifeNotified = true
                        Notify("キルオーラ", "ナイフを装備してください", 4)
                    end
                end
            end
            task.wait(0.05)
        end
    end)
end

local function stopKillAura()
    combatToken = combatToken + 1
end

local function startKillAll()
    killAllToken = killAllToken + 1
    local myToken = killAllToken
    local char = LocalPlayer.Character
    local hrp = char and char:FindFirstChild("HumanoidRootPart")
    if hrp then
        killAllSavedCFrame = hrp.CFrame
    end

    task.spawn(function()
        while State.KillAll and killAllToken == myToken do
            if not isKiller(LocalPlayer) then
                if not noKnifeNotified then
                    noKnifeNotified = true
                    Notify("キルオール", "キラーのときだけ使えます", 4)
                end
                task.wait(0.5)
            else
                local ev = getKnifeEvent()
                if not ev then
                    if not noKnifeNotified then
                        noKnifeNotified = true
                        Notify("キルオール", "ナイフを装備してください", 4)
                    end
                    task.wait(0.5)
                else
                    noKnifeNotified = false
                    local targets = combatTargets(math.huge)
                    if #targets == 0 then
                        task.wait(0.5)
                    end
                    for _, t in ipairs(targets) do
                        if not (State.KillAll and killAllToken == myToken) then
                            break
                        end
                        local plr, troot = t.plr, t.root
                        local thum = plr.Character and plr.Character:FindFirstChildOfClass("Humanoid")
                        local started = os.clock()
                        -- 倒すか、2.5秒たつまで、相手の近くで斬り続ける
                        while State.KillAll and killAllToken == myToken and thum and thum.Health > 0 and troot.Parent and os.clock() - started < 2.5 do
                            local cr = LocalPlayer.Character and LocalPlayer.Character:FindFirstChild("HumanoidRootPart")
                            if not cr then
                                break
                            end
                            cr.AssemblyLinearVelocity = Vector3.zero
                            cr.CFrame = troot.CFrame * CFrame.new(0, 0, 3)
                            local now = os.clock()
                            if now - lastSlash >= SLASH_INTERVAL then
                                lastSlash = now
                                pcall(function()
                                    ev:FireServer()
                                end)
                            end
                            task.wait(0.1)
                        end
                    end
                end
            end
            task.wait(0.1)
        end
    end)
end

local function stopKillAll()
    killAllToken = killAllToken + 1
    local char = LocalPlayer.Character
    local hrp = char and char:FindFirstChild("HumanoidRootPart")
    if hrp and killAllSavedCFrame then
        hrp.AssemblyLinearVelocity = Vector3.zero
        hrp.CFrame = killAllSavedCFrame
    end
    killAllSavedCFrame = nil
end

-- メインループ (ESP更新)
local acc = 0
table.insert(connections, RunService.Heartbeat:Connect(function(dt)
    acc = acc + dt
    if State.WalkSpeedEnabled then
        local char = LocalPlayer.Character
        local hum = char and char:FindFirstChildOfClass("Humanoid")
        if hum and hum.Health > 0 then
            hum.WalkSpeed = walkSpeedValue
        end
    end
    if acc >= 0.3 then
        acc = 0
        if State.EspAll or State.EspKiller then
            updateEsp()
        end
    end
end))

-- GUI
local C = {
    bg = Color3.fromRGB(14, 14, 15),
    side = Color3.fromRGB(18, 18, 19),
    card = Color3.fromRGB(24, 24, 26),
    line = Color3.fromRGB(42, 42, 45),
    text = Color3.fromRGB(235, 235, 235),
    sub = Color3.fromRGB(135, 135, 140),
    accent = Color3.fromRGB(45, 150, 255),
    off = Color3.fromRGB(52, 52, 56),
}

local function addCorner(obj, r)
    local c = Instance.new("UICorner")
    c.CornerRadius = UDim.new(0, r)
    c.Parent = obj
end

local function addStroke(obj, color)
    local s = Instance.new("UIStroke")
    s.Color = color
    s.Thickness = 1
    s.Parent = obj
end

local function makeLabel(parent, text, size, color, font, pos, sz)
    local l = Instance.new("TextLabel")
    l.BackgroundTransparency = 1
    l.Text = text
    l.TextSize = size
    l.TextColor3 = color
    l.Font = font
    l.Position = pos
    l.Size = sz
    l.TextXAlignment = Enum.TextXAlignment.Left
    l.TextTruncate = Enum.TextTruncate.AtEnd
    l.Parent = parent
    return l
end

local screenGui = Instance.new("ScreenGui")
screenGui.Name = "STK_Gui"
screenGui.ResetOnSpawn = false
screenGui.IgnoreGuiInset = true
screenGui.Parent = guiParent

-- ウィンドウ本体
local frame = Instance.new("Frame")
frame.Size = UDim2.new(0, 480, 0, 290)
frame.Position = UDim2.new(0.5, -240, 0.5, -145)
frame.BackgroundColor3 = C.bg
frame.BorderSizePixel = 0
frame.ClipsDescendants = true
frame.Parent = screenGui
addCorner(frame, 10)
addStroke(frame, C.line)

-- サイドバー
local sidebar = Instance.new("Frame")
sidebar.Size = UDim2.new(0, 140, 1, 0)
sidebar.BackgroundColor3 = C.side
sidebar.BorderSizePixel = 0
sidebar.Parent = frame

local sideLine = Instance.new("Frame")
sideLine.Size = UDim2.new(0, 1, 1, 0)
sideLine.Position = UDim2.new(1, -1, 0, 0)
sideLine.BackgroundColor3 = C.line
sideLine.BorderSizePixel = 0
sideLine.Parent = sidebar

makeLabel(sidebar, "STK", 22, C.text, Enum.Font.GothamBold, UDim2.new(0, 14, 0, 10), UDim2.new(0, 110, 0, 26))
makeLabel(sidebar, "Survive the Killer", 11, C.sub, Enum.Font.Gotham, UDim2.new(0, 14, 0, 36), UDim2.new(0, 116, 0, 16))

local headLine = Instance.new("Frame")
headLine.Size = UDim2.new(1, 0, 0, 1)
headLine.Position = UDim2.new(0, 0, 0, 60)
headLine.BackgroundColor3 = C.line
headLine.BorderSizePixel = 0
headLine.Parent = sidebar

-- タブ一覧（プロフィール欄と重ならないよう、独立したスクロール領域にする）
local tabScroll = Instance.new("ScrollingFrame")
tabScroll.Name = "TabScroll"
tabScroll.Position = UDim2.new(0, 0, 0, 66)
tabScroll.Size = UDim2.new(1, 0, 1, -126)
tabScroll.BackgroundTransparency = 1
tabScroll.BorderSizePixel = 0
tabScroll.ScrollBarThickness = 3
tabScroll.CanvasSize = UDim2.new(0, 0, 0, 0)
tabScroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
tabScroll.ScrollingDirection = Enum.ScrollingDirection.Y
tabScroll.Parent = sidebar

-- プロフィール欄
local footLine = Instance.new("Frame")
footLine.Size = UDim2.new(1, 0, 0, 1)
footLine.Position = UDim2.new(0, 0, 1, -58)
footLine.BackgroundColor3 = C.line
footLine.BorderSizePixel = 0
footLine.Parent = sidebar

local avatar = Instance.new("ImageLabel")
avatar.Size = UDim2.new(0, 36, 0, 36)
avatar.Position = UDim2.new(0, 10, 1, -47)
avatar.BackgroundColor3 = C.card
avatar.BorderSizePixel = 0
avatar.Parent = sidebar
addCorner(avatar, 18)

makeLabel(sidebar, LocalPlayer.DisplayName, 13, C.text, Enum.Font.GothamBold, UDim2.new(0, 52, 1, -47), UDim2.new(0, 82, 0, 18))
makeLabel(sidebar, "@" .. LocalPlayer.Name, 11, C.sub, Enum.Font.Gotham, UDim2.new(0, 52, 1, -29), UDim2.new(0, 82, 0, 16))

task.spawn(function()
    local ok, img = pcall(function()
        return Players:GetUserThumbnailAsync(LocalPlayer.UserId, Enum.ThumbnailType.HeadShot, Enum.ThumbnailSize.Size100x100)
    end)
    if ok and img then
        avatar.Image = img
    end
end)

-- コンテンツ側
local content = Instance.new("Frame")
content.Size = UDim2.new(1, -140, 1, 0)
content.Position = UDim2.new(0, 140, 0, 0)
content.BackgroundTransparency = 1
content.Parent = frame

local topbar = Instance.new("Frame")
topbar.Size = UDim2.new(1, 0, 0, 44)
topbar.BackgroundTransparency = 1
topbar.Parent = content

local pageTitle = makeLabel(topbar, "メイン", 15, C.text, Enum.Font.GothamBold, UDim2.new(0, 16, 0, 0), UDim2.new(1, -64, 1, 0))

local topLine = Instance.new("Frame")
topLine.Size = UDim2.new(1, 0, 0, 1)
topLine.Position = UDim2.new(0, 0, 0, 44)
topLine.BackgroundColor3 = C.line
topLine.BorderSizePixel = 0
topLine.Parent = content

local closeBtn = Instance.new("TextButton")
closeBtn.Size = UDim2.new(0, 32, 0, 28)
closeBtn.Position = UDim2.new(1, -40, 0, 8)
closeBtn.BackgroundColor3 = C.card
closeBtn.Text = "X"
closeBtn.TextColor3 = C.text
closeBtn.TextSize = 14
closeBtn.Font = Enum.Font.GothamBold
closeBtn.Parent = topbar
addCorner(closeBtn, 7)
addStroke(closeBtn, C.line)

local pageHolder = Instance.new("Frame")
pageHolder.Size = UDim2.new(1, 0, 1, -45)
pageHolder.Position = UDim2.new(0, 0, 0, 45)
pageHolder.BackgroundTransparency = 1
pageHolder.Parent = content

-- 再表示ボタン
local openBtn = Instance.new("TextButton")
openBtn.Size = UDim2.new(0, 70, 0, 36)
openBtn.Position = UDim2.new(0.5, -35, 0, 8)
openBtn.BackgroundColor3 = C.bg
openBtn.Text = "開く"
openBtn.TextColor3 = C.text
openBtn.TextSize = 16
openBtn.Font = Enum.Font.GothamBold
openBtn.Visible = false
openBtn.Parent = screenGui
addCorner(openBtn, 8)
addStroke(openBtn, C.accent)

-- ドラッグ移動 (上部バーをつかんで動かす)
local dragging = false
local dragStart, startPos

topbar.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.Touch or input.UserInputType == Enum.UserInputType.MouseButton1 then
        dragging = true
        dragStart = input.Position
        startPos = frame.Position
        input.Changed:Connect(function()
            if input.UserInputState == Enum.UserInputState.End then
                dragging = false
            end
        end)
    end
end)

table.insert(connections, UserInputService.InputChanged:Connect(function(input)
    if dragging and (input.UserInputType == Enum.UserInputType.Touch or input.UserInputType == Enum.UserInputType.MouseMovement) then
        local delta = input.Position - dragStart
        frame.Position = UDim2.new(
            startPos.X.Scale, startPos.X.Offset + delta.X,
            startPos.Y.Scale, startPos.Y.Offset + delta.Y
        )
    end
end))

-- ページとタブ
local pages = {}
local tabButtons = {}

local function selectTab(name)
    for n, p in pairs(pages) do
        p.Visible = (n == name)
    end
    for n, b in pairs(tabButtons) do
        if n == name then
            b.BackgroundTransparency = 0
            b.TextColor3 = C.text
        else
            b.BackgroundTransparency = 1
            b.TextColor3 = C.sub
        end
    end
    pageTitle.Text = name
end

local function createPage(name, order)
    local page = Instance.new("ScrollingFrame")
    page.Size = UDim2.new(1, 0, 1, 0)
    page.BackgroundTransparency = 1
    page.BorderSizePixel = 0
    page.ScrollBarThickness = 3
    page.CanvasSize = UDim2.new(0, 0, 0, 0)
    page.AutomaticCanvasSize = Enum.AutomaticSize.Y
    page.Visible = false
    page.Parent = pageHolder

    local pad = Instance.new("UIPadding")
    pad.PaddingTop = UDim.new(0, 12)
    pad.PaddingBottom = UDim.new(0, 12)
    pad.PaddingLeft = UDim.new(0, 12)
    pad.PaddingRight = UDim.new(0, 12)
    pad.Parent = page

    local layout = Instance.new("UIListLayout")
    layout.Padding = UDim.new(0, 8)
    layout.SortOrder = Enum.SortOrder.LayoutOrder
    layout.Parent = page

    pages[name] = page

    local tab = Instance.new("TextButton")
    tab.Size = UDim2.new(1, -20, 0, 34)
    tab.Position = UDim2.new(0, 10, 0, 4 + (order - 1) * 40)
    tab.BackgroundColor3 = C.card
    tab.BackgroundTransparency = 1
    tab.Text = name
    tab.TextColor3 = C.sub
    tab.TextSize = 14
    tab.Font = Enum.Font.GothamMedium
    tab.TextXAlignment = Enum.TextXAlignment.Left
    tab.Parent = tabScroll
    addCorner(tab, 8)

    local tabPad = Instance.new("UIPadding")
    tabPad.PaddingLeft = UDim.new(0, 14)
    tabPad.Parent = tab

    tabButtons[name] = tab
    tab.MouseButton1Click:Connect(function()
        selectTab(name)
    end)

    return page
end

-- スイッチ付きの行を作成 (set関数でスイッチの見た目だけを変更できる)
local function createToggle(page, text, callback)
    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, 0, 0, 44)
    row.BackgroundColor3 = C.card
    row.BorderSizePixel = 0
    row.Parent = page
    addCorner(row, 8)
    addStroke(row, C.line)

    makeLabel(row, text, 14, C.text, Enum.Font.Gotham, UDim2.new(0, 14, 0, 0), UDim2.new(1, -80, 1, 0))

    local track = Instance.new("Frame")
    track.Size = UDim2.new(0, 44, 0, 22)
    track.Position = UDim2.new(1, -58, 0.5, -11)
    track.BackgroundColor3 = C.off
    track.BorderSizePixel = 0
    track.Parent = row
    addCorner(track, 11)

    local knob = Instance.new("Frame")
    knob.Size = UDim2.new(0, 18, 0, 18)
    knob.Position = UDim2.new(0, 2, 0.5, -9)
    knob.BackgroundColor3 = Color3.fromRGB(235, 235, 235)
    knob.BorderSizePixel = 0
    knob.Parent = track
    addCorner(knob, 9)

    local hit = Instance.new("TextButton")
    hit.Size = UDim2.new(1, 0, 1, 0)
    hit.BackgroundTransparency = 1
    hit.Text = ""
    hit.Parent = row

    local on = false
    local function applyVisual()
        if on then
            track.BackgroundColor3 = C.accent
            knob.Position = UDim2.new(1, -20, 0.5, -9)
        else
            track.BackgroundColor3 = C.off
            knob.Position = UDim2.new(0, 2, 0.5, -9)
        end
    end

    hit.MouseButton1Click:Connect(function()
        on = not on
        applyVisual()
        callback(on)
        Notify(text, on and "ONにしました" or "OFFにしました", 2)
    end)

    return {
        row = row,
        set = function(v)
            on = v
            applyVisual()
        end,
    }
end

-- タップするだけのボタン行
local function createButton(page, text, callback)
    local row = Instance.new("TextButton")
    row.Size = UDim2.new(1, 0, 0, 44)
    row.BackgroundColor3 = C.card
    row.BorderSizePixel = 0
    row.Text = text
    row.TextColor3 = C.text
    row.TextSize = 14
    row.Font = Enum.Font.Gotham
    row.Parent = page
    addCorner(row, 8)
    addStroke(row, C.line)
    row.MouseButton1Click:Connect(callback)
    return row
end

local mainPage = createPage("メイン", 1)
local espPage = createPage("ESP", 2)
local exitPointPage = createPage("出口地点", 3)
local combatPage = createPage("戦闘", 4)
local teleportPage = createPage("テレポート", 5)

local farmSwitch = nil
local killAllSwitch = nil

farmSwitch = createToggle(mainPage, "コイン回収", function(on)
    if on then
        if State.KillAll then
            State.KillAll = false
            stopKillAll()
            killAllSwitch.set(false)
        end
        State.AutoFarm = true
        startAutoFarm()
    else
        State.AutoFarm = false
        stopAutoFarm()
    end
end)

createButton(mainPage, "ファーム速度を上げる", function()
    farmSpeed = math.min(3.0, math.floor((farmSpeed + 0.25) * 100 + 0.5) / 100)
    Notify("ファーム速度", string.format("%.2fx", farmSpeed), 2)
end)

createButton(mainPage, "ファーム速度を下げる", function()
    farmSpeed = math.max(0.5, math.floor((farmSpeed - 0.25) * 100 + 0.5) / 100)
    Notify("ファーム速度", string.format("%.2fx", farmSpeed), 2)
end)


local farmModeBtn = nil
farmModeBtn = createButton(mainPage, "ファーム方式: 近い順", function()
    if farmMode == "nearest" then
        farmMode = "random"
        farmModeBtn.Text = "ファーム方式: ランダム"
    else
        farmMode = "nearest"
        farmModeBtn.Text = "ファーム方式: 近い順"
    end
    Notify("ファーム方式", (farmMode == "random") and "ランダム" or "近い順", 2)
end)

createButton(mainPage, "ロビーにテレポート", function()
    if State.AutoFarm then
        State.AutoFarm = false
        stopAutoFarm()
        if farmSwitch then farmSwitch.set(false) end
    end
    teleportToLobby()
end)

createButton(mainPage, "試合にテレポート", function()
    if State.AutoFarm then
        State.AutoFarm = false
        stopAutoFarm()
        if farmSwitch then farmSwitch.set(false) end
    end
    teleportToMatch()
end)

-- プレイヤーテレポートタブ
local selectedPlayerLabel = makeLabel(teleportPage, "選択中：なし", 13, C.text, Enum.Font.GothamBold, UDim2.new(), UDim2.new(1, 0, 0, 28))
local playerListFrame = Instance.new("Frame")
playerListFrame.Size = UDim2.new(1, 0, 0, 180)
playerListFrame.BackgroundColor3 = C.card
playerListFrame.BorderSizePixel = 0
playerListFrame.Parent = teleportPage
addCorner(playerListFrame, 8)
addStroke(playerListFrame, C.line)
local playerListScroll = Instance.new("ScrollingFrame")
playerListScroll.Size = UDim2.new(1, -10, 1, -10)
playerListScroll.Position = UDim2.new(0, 5, 0, 5)
playerListScroll.BackgroundTransparency = 1
playerListScroll.BorderSizePixel = 0
playerListScroll.ScrollBarThickness = 3
playerListScroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
playerListScroll.CanvasSize = UDim2.new(0, 0, 0, 0)
playerListScroll.Parent = playerListFrame
local playerListLayout = Instance.new("UIListLayout")
playerListLayout.Padding = UDim.new(0, 5)
playerListLayout.SortOrder = Enum.SortOrder.LayoutOrder
playerListLayout.Parent = playerListScroll

local function teleportNearPlayer(target)
    if not target or target == LocalPlayer or target.Parent ~= Players then
        Notify("プレイヤーテレポート", "対象プレイヤーが見つかりません", 3)
        return false
    end
    local targetChar = target.Character
    local targetRoot = targetChar and targetChar:FindFirstChild("HumanoidRootPart")
    local myChar = LocalPlayer.Character
    local myRoot = myChar and myChar:FindFirstChild("HumanoidRootPart")
    local myHum = myChar and myChar:FindFirstChildOfClass("Humanoid")
    if not targetRoot or not myRoot or not myHum or myHum.Health <= 0 then
        Notify("プレイヤーテレポート", "キャラクターの位置を取得できません", 3)
        return false
    end
    myRoot.AssemblyLinearVelocity = Vector3.zero
    myRoot.CFrame = targetRoot.CFrame * CFrame.new(0, 0, 4)
    return true
end

local function refreshPlayerList()
    playerListRefreshToken = playerListRefreshToken + 1
    for _, child in ipairs(playerListScroll:GetChildren()) do
        if child:IsA("TextButton") or child.Name == "EmptyPlayerList" then child:Destroy() end
    end
    local found = {}
    for _, plr in ipairs(Players:GetPlayers()) do
        if plr ~= LocalPlayer then table.insert(found, plr) end
    end
    table.sort(found, function(a, b) return string.lower(a.Name) < string.lower(b.Name) end)
    if #found == 0 then
        local empty = makeLabel(playerListScroll, "他のプレイヤーはいません", 12, C.sub, Enum.Font.Gotham, UDim2.new(), UDim2.new(1, -8, 0, 28))
        empty.Name = "EmptyPlayerList"
        return
    end
    for _, plr in ipairs(found) do
        local entry = Instance.new("TextButton")
        entry.Size = UDim2.new(1, -8, 0, 34)
        entry.BackgroundColor3 = C.bg
        entry.BorderSizePixel = 0
        entry.Text = plr.DisplayName .. "  (@" .. plr.Name .. ")"
        entry.TextColor3 = C.text
        entry.TextSize = 12
        entry.Font = Enum.Font.Gotham
        entry.Parent = playerListScroll
        addCorner(entry, 6)
        entry.MouseButton1Click:Connect(function()
            selectedTeleportPlayer = plr
            selectedPlayerLabel.Text = "選択中：" .. plr.DisplayName .. " (@" .. plr.Name .. ")"
            Notify("プレイヤー選択", plr.DisplayName .. " を選択しました", 2)
        end)
    end
end

createButton(teleportPage, "プレイヤーをスキャン／一覧を更新", refreshPlayerList)
local loopTeleportSwitch = nil
createButton(teleportPage, "選択した人の近くへテレポート", function()
    if loopTeleportAlive then
        loopTeleportAlive = false
        if loopTeleportSwitch then loopTeleportSwitch.set(false) end
    end
    if teleportNearPlayer(selectedTeleportPlayer) then
        Notify("プレイヤーテレポート", "選択した人の近くへ移動しました", 2)
    end
end)
loopTeleportSwitch = createToggle(teleportPage, "ループテレポート（1秒ごと）", function(on)
    loopTeleportAlive = on
    if on then
        if not selectedTeleportPlayer then
            loopTeleportAlive = false
            if loopTeleportSwitch then loopTeleportSwitch.set(false) end
            Notify("ループテレポート", "先に一覧からプレイヤーを選択してください", 3)
            return
        end
        task.spawn(function()
            while loopTeleportAlive do
                if not selectedTeleportPlayer or selectedTeleportPlayer.Parent ~= Players then
                    loopTeleportAlive = false
                    Notify("ループテレポート", "対象がサーバーから退出したため停止しました", 3)
                    break
                end
                teleportNearPlayer(selectedTeleportPlayer)
                task.wait(1)
            end
        end)
    end
end)

-- 出口地点タブ：すべて押すだけのボタン式
createButton(exitPointPage, "保存した出口地点へテレポート", function()
    if State.AutoFarm then
        State.AutoFarm = false
        stopAutoFarm()
        farmSwitch.set(false)
    end
    teleportToSavedExitPoint()
end)

createButton(exitPointPage, "出口地点の記録を初期化", function()
    resetSavedExitPoint()
end)

createButton(exitPointPage, "出口地点を記録", function()
    recordCurrentExitPoint()
end)

createToggle(mainPage, "ダウン時 自動移動", function(on)
    State.AutoReviveMove = on
    if on then
        startAutoReviveMove()
    else
        stopAutoReviveMove()
    end
end)


createToggle(mainPage, "ダウン生存者 自動救助", function(on)
    State.AutoRescueSurvivors = on
    if on then
        startAutoRescueSurvivors()
    else
        stopAutoRescueSurvivors()
    end
end)

createToggle(mainPage, "軽量化", function(on)
    if on then
        optimizePerformance()
    end
end)

-- 低負荷モード (3D描画を止め、FPSを下げて負荷を減らす)
local function setLowLoad(on)
    pcall(function()
        RunService:Set3dRenderingEnabled(not on)
    end)
    pcall(function()
        if setfpscap then
            if on then
                setfpscap(20)
            else
                setfpscap(60)
            end
        end
    end)
end

createToggle(mainPage, "低負荷モード(3D描画オフ)", function(on)
    setLowLoad(on)
end)

local afkSwitch = createToggle(mainPage, "Anti-AFK", function(on)
    State.AntiAfk = on
    setIdleBlocked(on)
end)
afkSwitch.set(true)

local walkToggle = nil
walkToggle = createToggle(mainPage, "移動速度アップ", function(on)
    State.WalkSpeedEnabled = on
    local char = LocalPlayer.Character
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    if hum then
        if on then
            hum.WalkSpeed = walkSpeedValue
        else
            hum.WalkSpeed = 16
        end
    end
    Notify("移動速度", on and ("速度を" .. walkSpeedValue .. "にしました") or "通常速度に戻しました", 2)
end)

createButton(mainPage, "歩行速度を上げる", function()
    walkSpeedValue = math.min(80, walkSpeedValue + 2)
    if State.WalkSpeedEnabled then
        local char = LocalPlayer.Character
        local hum = char and char:FindFirstChildOfClass("Humanoid")
        if hum then
            hum.WalkSpeed = walkSpeedValue
        end
    end
    Notify("歩行速度", "現在の速度: " .. walkSpeedValue .. (State.WalkSpeedEnabled and "" or " (OFF中。ONにすると反映されます)"), 2)
end)

createButton(mainPage, "歩行速度を下げる", function()
    walkSpeedValue = math.max(16, walkSpeedValue - 2)
    if State.WalkSpeedEnabled then
        local char = LocalPlayer.Character
        local hum = char and char:FindFirstChildOfClass("Humanoid")
        if hum then
            hum.WalkSpeed = walkSpeedValue
        end
    end
    Notify("歩行速度", "現在の速度: " .. walkSpeedValue .. (State.WalkSpeedEnabled and "" or " (OFF中。ONにすると反映されます)"), 2)
end)

createButton(mainPage, "現在地をロビー待機位置に登録", function()
    local char = LocalPlayer.Character
    local hrp = char and char:FindFirstChild("HumanoidRootPart")
    if not hrp then
        Notify("ロビー待機", "キャラクターが見つかりません", 3)
        return
    end
    lobbyCFrame = hrp.CFrame
    if State.AutoFarm then
        waitCFrame = lobbyCFrame
        waitKind = "ロビー"
    end
    Notify("ロビー待機", "現在地を登録しました", 3)
end)

createToggle(espPage, "全員ESP", function(on)
    State.EspAll = on
    if not State.EspAll and not State.EspKiller then
        clearAllHighlights()
    else
        updateEsp()
    end
end)

createToggle(espPage, "キラーESP", function(on)
    State.EspKiller = on
    if not State.EspAll and not State.EspKiller then
        clearAllHighlights()
    else
        updateEsp()
    end
end)

createToggle(espPage, "ルートESP", function(on)
    State.EspLoot = on
    if on then
        startLootEsp()
    else
        stopLootEsp()
    end
end)

createToggle(combatPage, "キルオーラ", function(on)
    State.KillAura = on
    if on then
        startKillAura()
    else
        stopKillAura()
    end
end)

killAllSwitch = createToggle(combatPage, "キルオール", function(on)
    if on then
        -- コイン回収と位置が競合するため、コイン回収は止める
        if State.AutoFarm then
            State.AutoFarm = false
            stopAutoFarm()
            farmSwitch.set(false)
        end
        State.KillAll = true
        startKillAll()
    else
        State.KillAll = false
        stopKillAll()
    end
end)

createButton(combatPage, "キルオーラ範囲を広げる", function()
    AURA_RANGE = math.min(60, AURA_RANGE + 5)
    Notify("キルオーラ範囲", AURA_RANGE .. " スタッド", 2)
end)

createButton(combatPage, "キルオーラ範囲を狭める", function()
    AURA_RANGE = math.max(5, AURA_RANGE - 5)
    Notify("キルオーラ範囲", AURA_RANGE .. " スタッド", 2)
end)

selectTab("メイン")

-- 開閉
closeBtn.MouseButton1Click:Connect(function()
    frame.Visible = false
    openBtn.Visible = true
end)

-- 「開く」ボタンのドラッグ移動 (少し動かした場合はタップ扱いにしない)
local openDragging = false
local openMoved = false
local openDragStart, openStartPos

openBtn.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.Touch or input.UserInputType == Enum.UserInputType.MouseButton1 then
        openDragging = true
        openMoved = false
        openDragStart = input.Position
        openStartPos = openBtn.Position
        input.Changed:Connect(function()
            if input.UserInputState == Enum.UserInputState.End then
                openDragging = false
            end
        end)
    end
end)

table.insert(connections, UserInputService.InputChanged:Connect(function(input)
    if openDragging and (input.UserInputType == Enum.UserInputType.Touch or input.UserInputType == Enum.UserInputType.MouseMovement) then
        local delta = input.Position - openDragStart
        if delta.Magnitude > 8 then
            openMoved = true
        end
        if openMoved then
            openBtn.Position = UDim2.new(
                openStartPos.X.Scale, openStartPos.X.Offset + delta.X,
                openStartPos.Y.Scale, openStartPos.Y.Offset + delta.Y
            )
        end
    end
end))

openBtn.MouseButton1Click:Connect(function()
    if openMoved then
        openMoved = false
        return
    end
    frame.Visible = true
    openBtn.Visible = false
end)

-- クリーンアップ (再実行時に前回分を消す)
local function cleanup()
    matchCaptureAlive = false
    loopTeleportAlive = false
    killerDetectAlive = false
    if roleChatConnection then
        pcall(function() roleChatConnection:Disconnect() end)
        roleChatConnection = nil
    end
    State.EspAll = false
    State.EspKiller = false
    State.AutoFarm = false
    State.AutoReviveMove = false
    State.AutoRescueSurvivors = false
    afkAlive = false
    setIdleBlocked(false)
    State.EspLoot = false
    State.WalkSpeedEnabled = false
    State.KillAura = false
    State.KillAll = false
    stopKillAura()
    stopKillAll()
    stopExitPointRecording(true)
    stopLootEsp()
    setLowLoad(false)
    stopAutoReviveMove()
    stopAutoRescueSurvivors()
    stopAutoFarm()
    clearAllHighlights()
    for _, c in ipairs(connections) do
        c:Disconnect()
    end
    connections = {}
    if espFolder then
        espFolder:Destroy()
    end
    if screenGui then
        screenGui:Destroy()
    end
    getgenv().STK_Cleanup = nil
end

getgenv().STK_Cleanup = cleanup

Notify("Survive the Killer", "読み込み完了", 3)
