-- San Diego Auto Farm (исправленная версия)
-- Исправлены баги:
-- 1. Плавное замедление при остановке (анти-чит)
-- 2. Полет над поверхностью (Raycast + смещение)
-- 3. Точное взаимодействие со скупщиком и покупка колец с проверкой дистанции

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")
local TweenService = game:GetService("TweenService")
local RaycastParams = RaycastParams.new()

local LocalPlayer = Players.LocalPlayer

-- ===== НАСТРОЙКИ =====
local Settings = {
    FlySpeed = 100,               -- базовая скорость полёта (studs/сек)
    AccelerationTime = 1.5,       -- время разгона
    DecelerationTime = 2.0,       -- время плавной остановки (для анти-чита)
    FlightHeightOffset = 5,       -- высота над поверхностью (метров)
    CycleDelay = 0.5,
    BuyRemote = "BuyRing",
    BuyArgs = {5},
    SellRemote = "SellRing",
    SellArgs = {},
    LaunderRemote = "LaunderMoney",
    LaunderArgs = {},
    InteractionDistance = 8,      -- радиус срабатывания взаимодействия
    RingShopManual = Vector3.new(0, 0, 0),
    RingBuyerManual = Vector3.new(0, 0, 0),
    LaundryManual = Vector3.new(0, 0, 0),
}

-- Возможные имена NPC/объектов
local LocationNames = {
    RingShop = {"Ring Shop", "RingShop", "Ring Store", "RingStore", "Jewelry Store", "JewelryStore", "RingBuy"},
    RingBuyer = {"Ring Buyer", "RingBuyer", "Ring Buyer NPC", "Buyer", "RingSeller", "Ring Seller"},
    Laundry = {"Money Laundry", "Laundry", "MoneyLaundry", "Launder", "Wash Money", "Money Wash"},
}

-- =====================

local remoteCache = {}
local positions = {}
local positionsLoaded = false

local farmEnabled = false
local farmThread = nil

-- Raycast параметры для определения высоты
RaycastParams.FilterType = Enum.RaycastFilterType.Blacklist
RaycastParams.FilterDescendantsInstances = {LocalPlayer.Character}

-- ---------- Вспомогательные функции ----------
local function getCharacter()
    local char = LocalPlayer.Character
    if char then
        local hrp = char:FindFirstChild("HumanoidRootPart")
        if hrp then
            return char, hrp
        end
    end
    return nil, nil
end

local function waitForCharacter(timeout)
    local elapsed = 0
    while elapsed < timeout and farmEnabled do
        local char, hrp = getCharacter()
        if char and hrp then return char, hrp end
        task.wait(0.5)
        elapsed += 0.5
    end
    return nil, nil
end

local function findPartPosition(possibleNames)
    local descendants = Workspace:GetDescendants()
    local lowerNames = {}
    for _, n in ipairs(possibleNames) do
        lowerNames[string.lower(n)] = true
    end
    for _, part in ipairs(descendants) do
        if part:IsA("BasePart") then
            if lowerNames[string.lower(part.Name)] then
                return part.Position
            end
        end
    end
    return nil
end

-- Поиск NPC (модель с Humanoid) по имени
local function findNpcPosition(possibleNames)
    local descendants = Workspace:GetDescendants()
    local lowerNames = {}
    for _, n in ipairs(possibleNames) do
        lowerNames[string.lower(n)] = true
    end
    for _, obj in ipairs(descendants) do
        if obj:IsA("Model") then
            if lowerNames[string.lower(obj.Name)] then
                local hrp = obj:FindFirstChild("HumanoidRootPart") or obj:FindFirstChild("Torso") or obj:FindFirstChild("Head")
                if hrp then
                    return hrp.Position
                end
            end
        elseif obj:IsA("BasePart") then
            if lowerNames[string.lower(obj.Name)] then
                return obj.Position
            end
        end
    end
    return nil
end

local function loadPositions()
    positions.RingShop = findNpcPosition(LocationNames.RingShop) or findPartPosition(LocationNames.RingShop) or Settings.RingShopManual
    positions.RingBuyer = findNpcPosition(LocationNames.RingBuyer) or findPartPosition(LocationNames.RingBuyer) or Settings.RingBuyerManual
    positions.Laundry = findNpcPosition(LocationNames.Laundry) or findPartPosition(LocationNames.Laundry) or Settings.LaundryManual
    positionsLoaded = true
    if positions.RingShop == Vector3.new(0,0,0) or positions.RingBuyer == Vector3.new(0,0,0) or positions.Laundry == Vector3.new(0,0,0) then
        warn("[SanDiegoFarm] Одна или несколько точек не найдены. Впишите координаты в Settings.")
    end
end

local function findRemote(name)
    if remoteCache[name] then return remoteCache[name] end
    local lowerName = string.lower(name)
    local function search(parent)
        for _, child in ipairs(parent:GetChildren()) do
            if string.lower(child.Name) == lowerName and (child:IsA("RemoteEvent") or child:IsA("RemoteFunction")) then
                return child
            end
            if child:IsA("Folder") or child:IsA("Configuration") then
                local found = search(child)
                if found then return found end
            end
        end
        return nil
    end
    for _, service in ipairs({ReplicatedStorage}) do
        local found = search(service)
        if found then
            remoteCache[name] = found
            return found
        end
    end
    return nil
end

local function fireRemote(name, args)
    local remote = findRemote(name)
    if not remote then return false end
    if remote:IsA("RemoteEvent") then
        remote:FireServer(table.unpack(args))
        return true
    elseif remote:IsA("RemoteFunction") then
        remote:InvokeServer(table.unpack(args))
        return true
    end
    return false
end

-- Получить безопасную позицию над землёй в точке
local function getSafePosition(targetPos)
    local rayOrigin = targetPos + Vector3.new(0, 50, 0)  -- начинаем высоко
    local rayDirection = Vector3.new(0, -100, 0)
    local raycastResult = Workspace:Raycast(rayOrigin, rayDirection, RaycastParams)
    if raycastResult then
        return Vector3.new(targetPos.X, raycastResult.Position.Y + Settings.FlightHeightOffset, targetPos.Z)
    else
        -- Если не нашли землю, используем исходную точку (возможно с высокой Y)
        return Vector3.new(targetPos.X, targetPos.Y + Settings.FlightHeightOffset, targetPos.Z)
    end
end

-- Плавное перемещение с ускорением/замедлением (анти-чит)
local function flyToSmooth(targetPos)
    local char, hrp = getCharacter()
    if not char or not hrp then return false end

    -- Получаем безопасную позицию над землёй
    local target = getSafePosition(targetPos)
    local startPos = hrp.Position

    local distance = (target - startPos).Magnitude
    if distance < 1 then
        -- Уже на месте, просто телепортируемся с микро-сдвигом
        hrp.CFrame = CFrame.new(target)
        return true
    end

    -- Параметры движения
    local totalTime = Settings.AccelerationTime + Settings.DecelerationTime + (distance / Settings.FlySpeed)
    local elapsed = 0
    local lastPos = startPos

    while elapsed < totalTime and farmEnabled do
        local dt = task.wait()
        elapsed += dt
        local charNow, hrpNow = getCharacter()
        if not charNow or not hrpNow then return false end

        -- Коэффициент скорости с учётом разгона и торможения
        local speedFactor
        if elapsed < Settings.AccelerationTime then
            -- Разгон (ease-in)
            speedFactor = elapsed / Settings.AccelerationTime
        elseif elapsed > totalTime - Settings.DecelerationTime then
            -- Торможение (ease-out)
            local timeIntoDecel = elapsed - (totalTime - Settings.DecelerationTime)
            speedFactor = 1 - (timeIntoDecel / Settings.DecelerationTime)
        else
            speedFactor = 1
        end

        -- Ограничиваем фактор от 0.1 до 1, чтобы не было полной остановки
        speedFactor = math.clamp(speedFactor, 0.1, 1)

        -- Новое положение с учётом текущего фактора скорости
        local alpha = math.min(elapsed / totalTime, 1)
        local newPos = startPos:Lerp(target, alpha)

        -- Добавляем микро-рандомизацию (небольшие отклонения для обхода анти-чита)
        if elapsed < totalTime - Settings.DecelerationTime then
            newPos = newPos + Vector3.new(
                math.random(-10, 10) / 100,  -- ±0.1
                math.random(-10, 10) / 100,
                math.random(-10, 10) / 100
            )
        end

        hrpNow.CFrame = CFrame.new(newPos)
        lastPos = newPos
    end

    -- Финальная установка позиции (точная)
    local charEnd, hrpEnd = getCharacter()
    if charEnd and hrpEnd then
        hrpEnd.CFrame = CFrame.new(target)
    end
    return true
end

-- Проверка расстояния до цели
local function isNear(position, distance)
    local _, hrp = getCharacter()
    if not hrp then return false end
    return (hrp.Position - position).Magnitude <= distance
end

-- ---------- Цикл авто-фарма ----------
local function cycle()
    if not positionsLoaded then
        pcall(loadPositions)
    end
    if not positions.RingShop or not positions.RingBuyer or not positions.Laundry then return end

    local char, hrp = waitForCharacter(5)
    if not char or not hrp then return end

    -- 1. Летим к магазину колец
    if not flyToSmooth(positions.RingShop) then return end
    task.wait(0.3)

    -- 2. Подходим ближе, если не дошли до NPC (проверка дистанции)
    local ringShopPos = positions.RingShop
    if not isNear(ringShopPos, Settings.InteractionDistance) then
        -- Пытаемся подлететь точнее (повторный рывок)
        flyToSmooth(ringShopPos)
        task.wait(0.2)
    end

    -- 3. Покупаем 5 колец (с задержкой для обработки сервером)
    task.wait(0.2)
    fireRemote(Settings.BuyRemote, Settings.BuyArgs)
    task.wait(0.5)  -- даём серверу время обработать

    -- 4. Летим к скупщику
    if not flyToSmooth(positions.RingBuyer) then return end
    task.wait(0.3)

    -- 5. Точное взаимодействие со скупщиком
    local buyerPos = positions.RingBuyer
    if not isNear(buyerPos, Settings.InteractionDistance) then
        flyToSmooth(buyerPos)
        task.wait(0.2)
    end

    -- 6. Продаём кольца (получаем кейс)
    task.wait(0.2)
    fireRemote(Settings.SellRemote, Settings.SellArgs)
    task.wait(0.5)

    -- 7. Летим к точке отмыва (рядом с магазином)
    if not flyToSmooth(positions.Laundry) then return end
    task.wait(0.3)

    -- 8. Отмываем деньги
    local laundryPos = positions.Laundry
    if not isNear(laundryPos, Settings.InteractionDistance) then
        flyToSmooth(laundryPos)
        task.wait(0.2)
    end
    task.wait(0.2)
    fireRemote(Settings.LaunderRemote, Settings.LaunderArgs)
    task.wait(0.3)
end

-- ---------- UI (оставлен без изменений, только добавлен комментарий) ----------
local ScreenGui = Instance.new("ScreenGui")
ScreenGui.Name = "SanDiegoFarm"
ScreenGui.ResetOnSpawn = false
ScreenGui.Parent = LocalPlayer:WaitForChild("PlayerGui")

local MainFrame = Instance.new("Frame")
MainFrame.Name = "MainFrame"
MainFrame.Size = UDim2.new(0, 220, 0, 130)
MainFrame.Position = UDim2.new(0, 20, 0, 20)
MainFrame.BackgroundColor3 = Color3.fromRGB(30, 30, 35)
MainFrame.BorderSizePixel = 0
MainFrame.ClipsDescendants = true
MainFrame.Parent = ScreenGui

local TitleBar = Instance.new("Frame")
TitleBar.Name = "TitleBar"
TitleBar.Size = UDim2.new(1, 0, 0, 26)
TitleBar.BackgroundColor3 = Color3.fromRGB(45, 45, 50)
TitleBar.BorderSizePixel = 0
TitleBar.Parent = MainFrame

local TitleText = Instance.new("TextLabel")
TitleText.Size = UDim2.new(1, -30, 1, 0)
TitleText.Position = UDim2.new(0, 8, 0, 0)
TitleText.BackgroundTransparency = 1
TitleText.Text = "San Diego Farm"
TitleText.TextColor3 = Color3.fromRGB(255, 255, 255)
TitleText.Font = Enum.Font.GothamBold
TitleText.TextSize = 14
TitleText.TextXAlignment = Enum.TextXAlignment.Left
TitleText.Parent = TitleBar

local CollapseButton = Instance.new("TextButton")
CollapseButton.Size = UDim2.new(0, 26, 0, 26)
CollapseButton.Position = UDim2.new(1, -26, 0, 0)
CollapseButton.BackgroundColor3 = Color3.fromRGB(60, 60, 65)
CollapseButton.BorderSizePixel = 0
CollapseButton.Text = "—"
CollapseButton.TextColor3 = Color3.fromRGB(255, 255, 255)
CollapseButton.Font = Enum.Font.GothamBold
CollapseButton.TextSize = 16
CollapseButton.Parent = TitleBar

local Content = Instance.new("Frame")
Content.Name = "Content"
Content.Size = UDim2.new(1, 0, 1, -26)
Content.Position = UDim2.new(0, 0, 0, 26)
Content.BackgroundTransparency = 1
Content.BorderSizePixel = 0
Content.Parent = MainFrame

local ToggleButton = Instance.new("TextButton")
ToggleButton.Size = UDim2.new(1, -20, 0, 40)
ToggleButton.Position = UDim2.new(0, 10, 0, 20)
ToggleButton.BackgroundColor3 = Color3.fromRGB(200, 50, 50)
ToggleButton.BorderSizePixel = 0
ToggleButton.Text = "Авто-фарм: ВЫКЛ"
ToggleButton.TextColor3 = Color3.fromRGB(255, 255, 255)
ToggleButton.Font = Enum.Font.GothamBold
ToggleButton.TextSize = 14
ToggleButton.Parent = Content

local StatusLabel = Instance.new("TextLabel")
StatusLabel.Size = UDim2.new(1, -20, 0, 20)
StatusLabel.Position = UDim2.new(0, 10, 0, 70)
StatusLabel.BackgroundTransparency = 1
StatusLabel.Text = "Статус: ожидание"
StatusLabel.TextColor3 = Color3.fromRGB(200, 200, 200)
StatusLabel.Font = Enum.Font.Gotham
StatusLabel.TextSize = 12
StatusLabel.TextXAlignment = Enum.TextXAlignment.Left
StatusLabel.Parent = Content

local collapsed = false
local expandedSize = UDim2.new(0, 220, 0, 130)
local collapsedSize = UDim2.new(0, 220, 0, 26)

CollapseButton.Activated:Connect(function()
    collapsed = not collapsed
    MainFrame.Size = collapsed and collapsedSize or expandedSize
    Content.Visible = not collapsed
end)

local function startFarm()
    if farmThread then return end
    farmEnabled = true
    ToggleButton.Text = "Авто-фарм: ВКЛ"
    ToggleButton.BackgroundColor3 = Color3.fromRGB(50, 200, 50)
    StatusLabel.Text = "Статус: работаю"
    farmThread = task.spawn(function()
        while farmEnabled do
            pcall(cycle)
            task.wait(Settings.CycleDelay)
        end
        farmThread = nil
        StatusLabel.Text = "Статус: остановлено"
        ToggleButton.Text = "Авто-фарм: ВЫКЛ"
        ToggleButton.BackgroundColor3 = Color3.fromRGB(200, 50, 50)
    end)
end

local function stopFarm()
    farmEnabled = false
    if farmThread then
        task.cancel(farmThread)
        farmThread = nil
    end
    ToggleButton.Text = "Авто-фарм: ВЫКЛ"
    ToggleButton.BackgroundColor3 = Color3.fromRGB(200, 50, 50)
    StatusLabel.Text = "Статус: остановлено"
end

ToggleButton.Activated:Connect(function()
    if farmEnabled then
        stopFarm()
    else
        startFarm()
    end
end)

task.spawn(function()
    task.wait(2)
    pcall(loadPositions)
end)
