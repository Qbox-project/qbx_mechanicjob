local config = require 'config.server'
local clientConfig = require 'config.client'
local sharedConfig = require 'config.shared'
local vehicleStatus = {}
local vehicleDrivingDistance = {}
local stash = {
    id = 'mechanicstash',
    label = locale('labels.stash'),
    slots = 500,
    weight = 4000000,
    owner = false,
    groups = {mechanic = 0},
    coords = sharedConfig.locations.stash
}
exports.ox_inventory:RegisterStash(stash.id, stash.label, stash.slots, stash.weight, stash.owner, stash.groups, stash.coords)

-- Functions

---@param plate any
---@return boolean
local function isPlate(plate)
    return type(plate) == 'string' and #plate <= 15
end

---@param value any
---@return boolean
local function isFiniteNumber(value)
    return type(value) == 'number' and value == value and value ~= math.huge and value ~= -math.huge
end

---@param part any
---@param level any
---@return boolean
local function isPartLevel(part, level)
    return sharedConfig.maxStatusValues[part] ~= nil and isFiniteNumber(level)
end

---Keeps the known parts and uses the maximum for every value that is not a number.
---@param status table
---@return table<string, number>
local function getCheckedStatus(status)
    local checkedStatus = {}
    for part, maxLevel in pairs(sharedConfig.maxStatusValues) do
        checkedStatus[part] = isPartLevel(part, status[part]) and status[part] or maxLevel
    end
    return checkedStatus
end

local function getVehicleStatus(plate)
    local result = MySQL.query.await('SELECT status FROM player_vehicles WHERE plate = ?', {plate})
    if result[1] and result[1].status then
        return json.decode(result[1].status)
    end
end

---@param source number
---@param plate string
---@return {plate: string, vehicle: string}? row if the player owns the vehicle, sits in it or left it last
local function getSavableVehicle(source, plate)
    local ped = GetPlayerPed(source)
    local vehicle = GetVehiclePedIsIn(ped, false)
    if vehicle == 0 then vehicle = GetVehiclePedIsIn(ped, true) end

    local trimmedPlate = qbx.string.trim(plate)
    local isInVehicle = vehicle ~= 0 and qbx.getVehiclePlate(vehicle) == trimmedPlate
    local citizenId = exports.qbx_core:GetPlayer(source)?.PlayerData.citizenid
    -- Older versions of qbx_vehicles stored short plates with the spaces the game adds
    return MySQL.single.await('SELECT plate, vehicle FROM player_vehicles WHERE plate IN (?, ?) AND (citizenid = ? OR ?) ORDER BY CHAR_LENGTH(plate)', {trimmedPlate, plate, citizenId or '', isInVehicle})
end

---@param source number
---@param coords vector4
---@return boolean
local function isMechanicNear(source, coords)
    local job = exports.qbx_core:GetPlayer(source)?.PlayerData.job
    return job?.type == 'mechanic' and job.onduty and #(GetEntityCoords(GetPlayerPed(source)) - coords.xyz) <= 20.0
end

---@param k integer
---@param netId integer | false
local function setAttachedVehicle(k, netId)
    sharedConfig.plates[k].AttachedVehicle = netId
    TriggerClientEvent('qb-vehicletuning:client:SetAttachedVehicle', -1, netId, k)
end

---@param netId integer
local function releaseLifts(netId)
    for i = 1, #sharedConfig.plates do
        if sharedConfig.plates[i].AttachedVehicle == netId then
            setAttachedVehicle(i, false)
        end
    end
end

local function isAuthorized(citizenId)
    for i = 1, #config.authorizedIds do
        if config.authorizedIds[i] == citizenId then
            return true
        end
    end
    return false
end

-- Callbacks

lib.callback.register('qb-vehicletuning:server:GetDrivingDistances', function()
    return vehicleDrivingDistance
end)

lib.callback.register('qb-vehicletuning:server:IsVehicleOwned', function(_, plate)
    if not isPlate(plate) then return end

    return MySQL.scalar.await('SELECT 1 from player_vehicles WHERE plate = ?', {plate})
end)

lib.callback.register('qb-vehicletuning:server:GetAttachedVehicle', function()
    return sharedConfig.plates
end)

lib.callback.register('qbx_mechanicjob:server:spawnVehicle', function(source, vehicleName)
    local coords = sharedConfig.locations.vehicle
    if not clientConfig.vehicles[vehicleName] or not isMechanicNear(source, coords) then return end

    local netId = qbx.spawnVehicle({
        model = vehicleName,
        spawnSource = coords,
        warp = GetPlayerPed(source)
    })
    return netId
end)

lib.callback.register('qbx_mechanicjob:server:checkForItems', function(source, part)
    local cost = sharedConfig.repairCostAmount[part]
    return cost ~= nil and exports.ox_inventory:Search(source, 'count', cost.item) >= cost.costs
end)

lib.callback.register('qbx_mechanicjob:server:takeItems', function(source, part)
    local cost = sharedConfig.repairCostAmount[part]
    return cost ~= nil and exports.ox_inventory:RemoveItem(source, cost.item, cost.costs)
end)

-- Events

RegisterNetEvent('qb-vehicletuning:server:SaveVehicleProps', function(vehicleProps) -- Used by vehicle shops and garages made for QBCore
    if type(vehicleProps) ~= 'table' or not isPlate(vehicleProps.plate) then return end

    local ownedVehicle = getSavableVehicle(source, vehicleProps.plate)
    if not ownedVehicle then return end

    vehicleProps.model = joaat(ownedVehicle.vehicle)
    -- Applied before the plate on spawn, so another type would make every spawn of the vehicle fail
    if type(vehicleProps.extras) ~= 'table' then vehicleProps.extras = nil end
    MySQL.update.await('UPDATE player_vehicles SET mods = ? WHERE plate = ?', {json.encode(vehicleProps), ownedVehicle.plate})
end)

RegisterNetEvent('vehiclemod:server:setupVehicleStatus', function(plate, engineHealth, bodyHealth)
    if not isPlate(plate) then return end

    local statusInfo = vehicleStatus[plate] or getCheckedStatus(getVehicleStatus(plate) or {engine = engineHealth, body = bodyHealth})
    vehicleStatus[plate] = statusInfo
    TriggerClientEvent("vehiclemod:client:setVehicleStatus", -1, plate, statusInfo)
end)

RegisterNetEvent('qb-vehicletuning:server:UpdateDrivingDistance', function(amount, plate)
    if not isPlate(plate) or not isFiniteNumber(amount) then return end

    vehicleDrivingDistance[plate] = amount
    TriggerClientEvent('qb-vehicletuning:client:UpdateDrivingDistance', -1, vehicleDrivingDistance[plate], plate)
    local result = MySQL.query.await('SELECT plate FROM player_vehicles WHERE plate = ?', {plate})
    if not result[1] then return end

    MySQL.update.await('UPDATE player_vehicles SET drivingdistance = ? WHERE plate = ?', {amount, plate})
end)

RegisterNetEvent('qb-vehicletuning:server:LoadStatus', function(status, plate) -- Used in old qb-garages
    if not isPlate(plate) or type(status) ~= 'table' then return end

    vehicleStatus[plate] = getCheckedStatus(status)
    TriggerClientEvent("vehiclemod:client:setVehicleStatus", -1, plate, vehicleStatus[plate])
end)

local function setPartLevel(plate, part, level)
    if not vehicleStatus[plate] or not isPartLevel(part, level) then return end

    local maxLevel = (part == "engine" or part == "body") and 1000 or 100
    vehicleStatus[plate][part] = level < 0 and 0 or level > maxLevel and maxLevel or level
    TriggerClientEvent("vehiclemod:client:setVehicleStatus", -1, plate, vehicleStatus[plate])
end

RegisterNetEvent('vehiclemod:server:updatePart', setPartLevel)

RegisterNetEvent('qb-vehicletuning:server:SetPartLevel', setPartLevel)

RegisterNetEvent('vehiclemod:server:fixEverything', function(plate)
    if not vehicleStatus[plate] then return end

    for k, v in pairs(sharedConfig.maxStatusValues) do
        vehicleStatus[plate][k] = v
    end

    TriggerClientEvent("vehiclemod:client:setVehicleStatus", -1, plate, vehicleStatus[plate])
end)

RegisterNetEvent('vehiclemod:server:saveStatus', function(plate) -- Used in old qb-garages
    if not vehicleStatus[plate] then return end

    MySQL.update.await('UPDATE player_vehicles SET status = ? WHERE plate = ?', { json.encode(vehicleStatus[plate]), plate })
end)

RegisterNetEvent('qb-vehicletuning:server:SetAttachedVehicle', function(k, isAttached)
    local plate = sharedConfig.plates[k]
    if not plate or not isMechanicNear(source, plate.coords) then return end

    local coords = plate.coords
    if isAttached then
        local vehicle = GetVehiclePedIsIn(GetPlayerPed(source), false)
        if vehicle == 0 or plate.AttachedVehicle then return end

        SetEntityCoords(vehicle, coords.x, coords.y, coords.z, false, false, false, false)
        SetEntityHeading(vehicle, coords.w)
        FreezeEntityPosition(vehicle, true)
        local netId = NetworkGetNetworkIdFromEntity(vehicle)
        releaseLifts(netId)
        setAttachedVehicle(k, netId)
    elseif plate.AttachedVehicle then
        local vehicle = NetworkGetEntityFromNetworkId(plate.AttachedVehicle)
        if DoesEntityExist(vehicle) then
            FreezeEntityPosition(vehicle, false)
            if #(GetEntityCoords(vehicle) - coords.xyz) < 5.0 then
                SetEntityCoords(vehicle, coords.x, coords.y, coords.z, false, false, false, false)
                SetEntityHeading(vehicle, coords.w)
            end
        end
        setAttachedVehicle(k, false)
    end
end)

RegisterNetEvent('qbx_mechanicjob:server:repairVehicle', function(k, part)
    local plate = sharedConfig.plates[k]
    if not plate?.AttachedVehicle or not isMechanicNear(source, plate.coords) then return end

    local vehicle = NetworkGetEntityFromNetworkId(plate.AttachedVehicle)
    TriggerClientEvent('qbx_mechanicjob:client:repairVehicle', NetworkGetEntityOwner(vehicle), plate.AttachedVehicle, part)
end)

AddEventHandler('entityRemoved', function(entity)
    releaseLifts(NetworkGetNetworkIdFromEntity(entity))
end)

-- Commands

lib.addCommand('setvehiclestatus', {
    help = 'Set Vehicle Status',
    params = {
        {
            name = 'part',
            type = 'string',
            help = 'Type The Part You Want To Edit',
        },
        {
            name = 'amount',
            type = 'number',
            help = 'The Percentage Fixed',
        },
    },
    restricted = 'group.god'
}, function(source, args)
    local part = args.part:lower()
    local level = args.amount
    TriggerClientEvent("vehiclemod:client:setPartLevel", source, part, level)
end)

lib.addCommand('setmechanic', {
    help = 'Give Someone The Mechanic job',
    params = {
        {
            name = 'target',
            type = 'playerId',
            help = 'ID Of The Player',
        },
    },
}, function(source, args)
    local player = exports.qbx_core:GetPlayer(source)

    if isAuthorized(player.PlayerData.citizenid) then
        if args.target then
            local targetData = exports.qbx_core:GetPlayer(args.target)
            if targetData then
                targetData.Functions.SetJob("mechanic")
                TriggerClientEvent('QBCore:Notify', targetData.PlayerData.source, "You Were Hired As An Autocare Employee!")
                TriggerClientEvent('QBCore:Notify', source, "You have (" .. targetData.PlayerData.charinfo.firstname .. ") Hired As An Autocare Employee!")
            end
        else
            TriggerClientEvent('QBCore:Notify', source, "You Must Provide A Player ID!")
        end
    else
        TriggerClientEvent('QBCore:Notify', source, "You Cannot Do This!", "error")
    end
end)

lib.addCommand('firemechanic', {
    help = 'Fire A Mechanic',
    params = {
        {
            name = 'target',
            type = 'playerId',
            help = 'ID Of The Player',
        },
    },
}, function(source, args)
    local player = exports.qbx_core:GetPlayer(source)

    if isAuthorized(player.PlayerData.citizenid) then
        if args.target then
            local TargetData = exports.qbx_core:GetPlayer(args.target)
            if TargetData then
                if TargetData.PlayerData.job.name == "mechanic" then
                    TargetData.Functions.SetJob("unemployed")
                    TriggerClientEvent('QBCore:Notify', TargetData.PlayerData.source,  "You Were Fired As An Autocare Employee!")
                    TriggerClientEvent('QBCore:Notify', source, "You have (" .. TargetData.PlayerData.charinfo.firstname .. ") Fired As Autocare Employee!")
                else
                    TriggerClientEvent('QBCore:Notify', source, "Youre Not An Employee of Autocare!", "error")
                end
            end
        else
            TriggerClientEvent('QBCore:Notify', source, "You Must Provide A Player ID!", "error")
        end
    else
        TriggerClientEvent('QBCore:Notify', source, "You Cannot Do This!", "error")
    end
end)