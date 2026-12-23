-- RGMercs User Module: Auto Forage
-- Author: Cannonballdex
--
-- Install:
--   1. Copy this file to: <MQ config dir>/rgmercs/modules/auto_forage.lua
--   2. RGMercs UserModules tab -> Refresh -> Enable "AutoForage"
--
-- Uses the Forage skill whenever it is ready and you aren't busy, then puts
-- what you find in your bags. Everything is kept unless you add it to the
-- destroy list, from the tab or with /rgl forage destroy <item name>.
-- It does nothing on a character without the Forage skill.

local mq      = require('mq')
local ImGui   = require('ImGui')
local Base    = require("modules.base")
local Config  = require('utils.config')
local Core    = require("utils.core")
local Globals = require("utils.globals")
local Logger  = require("utils.logger")
local Ui      = require("utils.ui")

local Module  = {
    _version = '1.0',
    _name    = "AutoForage",
    _author  = "Cannonballdex",
    _about   = "Forages whenever the skill is ready and you aren't busy. Keeps everything except items on your destroy list.",
}
Module.__index = Module
setmetatable(Module, { __index = Base, })

-- Don't forage, or touch the cursor, while any of these are open.
Module.BusyWindows = {
    "TradeWnd", "GiveWnd", "MerchantWnd", "BigBankWnd", "GuildBankWnd", "BarterWnd", "BazaarWnd",
    "LootWnd", "TradeskillWnd", "SpellBookWnd",
}

Module.FAQ = {
    {
        Question = "Why isn't AutoForage foraging?",
        Answer   = "The Status line on the AutoForage tab says what it is waiting for. It waits while you are in combat, moving, " ..
            "casting, sitting or feigned, while something is on your cursor, while a trade, bank, loot or tradeskill " ..
            "window is open, and when your bags are nearly full. It also stops while RGMercs is paused.",
        Settings_Used = "AFGEnabled,AFGMinFreeSlots,AFGStandToForage",
    },
    {
        Question = "Will AutoForage destroy anything I didn't ask it to?",
        Answer   = "Only items on your destroy list are destroyed, matched by full name, and only right after a successful forage. " ..
            "The list starts empty, so everything is kept until you add to it.",
        Settings_Used = "AFGDestroyList",
    },
    {
        Question = "Can I use AutoForage and the MQ2AutoForage plugin together?",
        Answer   = "Use one or the other, since both would use the same skill and handle the same cursor. " ..
            "Type /stopforage to turn the plugin's foraging off.",
        Settings_Used = "AFGEnabled",
    },
}

Module.DefaultConfig = {
    [string.format("%s_Popped", Module._name)] = {
        DisplayName = Module._name .. " Popped",
        Type = "Custom",
        Default = false,
    },
    ['AFGEnabled'] = {
        DisplayName = "Enable Auto Forage",
        Category = Module._name,
        Index = 1,
        Tooltip = "Use the Forage skill whenever it is ready and you aren't busy.",
        Default = true,
    },
    ['AFGMinFreeSlots'] = {
        DisplayName = "Keep Free Bag Slots",
        Category = Module._name,
        Index = 2,
        Tooltip = "Stop foraging when you have this many free bag slots or fewer.",
        Default = 2,
        Min = 1,
        Max = 100,
    },
    ['AFGStandToForage'] = {
        DisplayName = "Stand Up To Forage",
        Category = Module._name,
        Index = 3,
        Tooltip = "You have to be standing to forage. On: stand up, forage and sit back down. Off: only forage when already standing.",
        Default = false,
    },
    ['AFGShowTab'] = {
        DisplayName = "Show AutoForage Tab",
        Category = Module._name,
        Index = 4,
        Tooltip = "Add an AutoForage tab to the main window. Turn off to have it run quietly.",
        Default = true,
    },
    ['AFGDestroyList'] = {
        DisplayName = "Forage Destroy List",
        Type = "Custom",
        Default = {},
    },
}

Module.CommandHandlers = {
    forage = {
        usage = "/rgl forage <on|off|list|destroy <item name>|keep <item name>>",
        about = "Turn Auto Forage on or off, or choose which foraged items are destroyed.",
        handler = function(self, action, ...)
            action = (action or ""):lower()
            local itemName = table.concat({ ..., }, " ")

            if action == "on" or action == "off" then
                Config:SetSetting('AFGEnabled', action == "on")
                Logger.log_info("\ayAutoForage: \awforaging is now \at%s\aw.", action)
            elseif action == "list" then
                local list = Config:GetSetting('AFGDestroyList') or {}
                Logger.log_info("\ayAutoForage: \awdestroying \at%s", #list > 0 and table.concat(list, ", ") or "nothing")
            elseif (action == "destroy" or action == "keep") and itemName ~= "" then
                self:SetDestroy(itemName, action == "destroy")
            else
                Logger.log_error("\arUsage: %s", Module.CommandHandlers.forage.usage)
            end
            return true
        end,
    },
}

function Module:New()
    return Base.New(self)
end

function Module:Init()
    self.status        = "Starting"
    self.lastTick      = 0
    self.lastForageAt  = false -- when we last used the skill
    self.waiting       = false -- skill used, result message not seen yet
    self.handling      = false -- foraged item being cleared from the cursor
    self.wasSitting    = false
    self.camping       = false
    self.warnedOther   = false
    self.forageCount   = 0
    self.found         = {} -- { name, count, destroying, } in the order first found
    self.pendingChange = {} -- keep/destroy clicks from the tab, applied in GiveTime

    Base.Init(self)
    self:RefreshDestroyList()

    -- also matches "You have luckily scrounged up"
    mq.event('RGMercsAutoForageFound', "#*#You have#*#scrounged up#*#", function() self:OnForageFound() end)
    mq.event('RGMercsAutoForageFailed', "#*#You fail to locate#*#", function() self.waiting = false end)
    mq.event('RGMercsAutoForageCamping', "#*#seconds to prepare your camp#*#", function() self.camping = true end)
    mq.event('RGMercsAutoForageCampEnd', "#*#You abandon your preparations to camp#*#", function() self.camping = false end)
end

function Module:Shutdown()
    mq.unevent('RGMercsAutoForageFound')
    mq.unevent('RGMercsAutoForageFailed')
    mq.unevent('RGMercsAutoForageCamping')
    mq.unevent('RGMercsAutoForageCampEnd')
    Base.Shutdown(self)
end

function Module:ShouldRender()
    return Config:GetSetting('AFGShowTab') and true or false
end

function Module:OnZone()
    self.waiting, self.handling, self.wasSitting, self.camping = false, false, false, false
end

--- Saves what the tab draws, so nothing is looked up per frame.
function Module:RefreshDestroyList()
    self.destroyList = Config:GetSetting('AFGDestroyList') or {}
    for _, entry in ipairs(self.found) do entry.destroying = self:IsOnDestroyList(entry.name) end
end

--- True if this item is on the destroy list. Full name only, ignoring case.
---@param itemName string?
---@return boolean
function Module:IsOnDestroyList(itemName)
    if not itemName or itemName == "" then return false end
    for _, listed in ipairs(Config:GetSetting('AFGDestroyList') or {}) do
        if listed:lower() == itemName:lower() then return true end
    end
    return false
end

--- Adds an item to the destroy list, or takes it off.
---@param itemName string
---@param destroy boolean
function Module:SetDestroy(itemName, destroy)
    local newList = {}
    for _, listed in ipairs(Config:GetSetting('AFGDestroyList') or {}) do
        if listed:lower() ~= itemName:lower() then table.insert(newList, listed) end
    end
    if destroy then table.insert(newList, itemName) end
    table.sort(newList)

    Config:SetSetting('AFGDestroyList', newList)
    self:RefreshDestroyList()
    Logger.log_info("\ayAutoForage: \awwill %s \at%s\aw.", destroy and "destroy" or "keep", itemName)
end

function Module:OnForageFound()
    local now = Globals.GetTimeSeconds()
    self.waiting = false

    -- Not ours: a manual forage or the plugin. Leave that item alone.
    if not self.lastForageAt or now - self.lastForageAt > 15 then
        if Config:GetSetting('AFGEnabled') and not self.warnedOther then
            self.warnedOther = true
            Logger.log_warn("\ayAutoForage: something else is foraging too. If it's the MQ2AutoForage plugin, type /stopforage.")
        end
        return
    end

    self.handling = { since = now, nextAt = now + 0.3, attempts = 0, }
end

function Module:RecordFound(itemName)
    for _, entry in ipairs(self.found) do
        if entry.name == itemName then
            entry.count = entry.count + 1
            return
        end
    end
    table.insert(self.found, { name = itemName, count = 1, destroying = self:IsOnDestroyList(itemName), })
end

function Module:AnyBusyWindowOpen()
    for _, wnd in ipairs(Module.BusyWindows) do
        if mq.TLO.Window(wnd).Open() then return true end
    end
    return false
end

--- Why we shouldn't forage right now, or nil if it's fine to.
---@return string?
function Module:GetBlocker()
    local me = mq.TLO.Me

    if me.Hovering() or me.Dead() then return "dead" end
    if Globals.CurrentState == "Combat" or me.Combat() or me.CombatState() == "COMBAT" then return "in combat" end
    if self.camping and me.Sitting() then return "camping out" end
    if me.Feigning() then return "feigned" end
    if me.Stunned() then return "stunned" end
    if me.Moving() then return "moving" end
    -- bards can use skills while singing
    if me.Casting() and me.Class.ShortName() ~= "BRD" then return "casting" end
    if me.Sitting() and not Config:GetSetting('AFGStandToForage') then return "sitting" end
    if mq.TLO.Cursor.ID() then return "cursor holds an item" end
    if (me.FreeInventory() or 0) <= Config:GetSetting('AFGMinFreeSlots') then return "bags nearly full" end
    if self:AnyBusyWindowOpen() then return "a window is open" end
    return nil
end

--- Keeps or destroys what the last forage put on the cursor. A forage can give more than one item.
---@param now number
function Module:HandleCursor(now)
    local handling = self.handling
    if not handling then return end
    local itemName = mq.TLO.Cursor.Name()

    if not itemName then
        -- cleared, or it never showed up; wait a moment since a second item can land after the first
        if now - handling.since > 2 and now >= handling.nextAt + 0.5 then self.handling = false end
        return
    end

    if handling.attempts >= 5 or now - handling.since > 10 then
        Logger.log_warn("\ayAutoForage: couldn't clear \at%s\ay from the cursor, leaving it there.", itemName)
        self.handling = false
        return
    end

    if now < handling.nextAt or self:AnyBusyWindowOpen() then return end
    handling.nextAt = now + 0.5
    handling.attempts = handling.attempts + 1

    if self:IsOnDestroyList(itemName) then
        self.status = "Destroying " .. itemName
        Core.DoCmd("/destroy")
    else
        self.status = "Keeping " .. itemName
        Core.DoCmd("/autoinv")
    end
    mq.delay(500, function() return mq.TLO.Cursor.Name() ~= itemName end)

    if mq.TLO.Cursor.Name() ~= itemName then self:RecordFound(itemName) end
end

function Module:Forage()
    if mq.TLO.Me.Sitting() then
        Core.DoCmd("/stand")
        mq.delay(1000, function() return mq.TLO.Me.Standing() == true end)
        if not mq.TLO.Me.Standing() then return end
        self.wasSitting = true
    end

    self.status       = "Foraging"
    self.forageCount  = self.forageCount + 1
    self.lastForageAt = Globals.GetTimeSeconds()
    self.waiting      = true
    Core.DoCmd('/doability "Forage"')
end

function Module:GiveTime()
    local now = Globals.GetTimeSeconds()
    if now - self.lastTick < 0.25 then return end
    self.lastTick = now

    if #self.pendingChange > 0 then
        local changes = self.pendingChange
        self.pendingChange = {}
        for _, change in ipairs(changes) do self:SetDestroy(change.name, change.destroy) end
    end

    -- finish with an item we already foraged, even if foraging was just turned off
    if self.handling then
        self:HandleCursor(now)
        return
    end

    if self.waiting then
        if now - self.lastForageAt < 3 then return end
        self.waiting = false
    end

    if self.wasSitting then
        self.wasSitting = false
        if not self:GetBlocker() and mq.TLO.Me.Standing() then Core.DoCmd("/sit") end
        return
    end

    if not Config:GetSetting('AFGEnabled') then
        self.status = "Off"
        return
    end

    if (mq.TLO.Me.Skill("Forage")() or 0) <= 0 then
        self.status = "Inactive: this character doesn't have the Forage skill"
        return
    end

    if not mq.TLO.Me.AbilityReady("Forage")() then
        self.status = "Waiting for Forage to refresh"
        return
    end

    -- the skill can still read as ready for a moment after use
    if self.lastForageAt and now - self.lastForageAt < 5 then return end

    local blocker = self:GetBlocker()
    if blocker then
        self.status = "Waiting: " .. blocker
        return
    end

    self:Forage()
end

function Module:Render()
    Base.Render(self)

    if not self.ModuleLoaded then return end

    ImGui.Text("Status:")
    ImGui.SameLine()
    ImGui.TextColored(ImVec4(0.6, 0.9, 1.0, 1.0), self.status or "")
    ImGui.Text(string.format("Forage attempts this session: %d", self.forageCount or 0))

    ImGui.SeparatorText("Found This Session")
    if #self.found == 0 then ImGui.TextDisabled("Nothing yet") end
    for idx, entry in ipairs(self.found) do
        ImGui.PushID("##_afg_found_" .. idx)
        local destroying = entry.destroying
        if ImGui.SmallButton(destroying and "Keep" or "Destroy") then
            table.insert(self.pendingChange, { name = entry.name, destroy = not destroying, })
        end
        Ui.Tooltip(destroying and "Keep this item from now on." or "Destroy this item every time it's foraged from now on.")
        ImGui.SameLine()
        ImGui.Text(string.format("%s x%d", entry.name, entry.count))
        ImGui.PopID()
    end

    ImGui.SeparatorText("Destroy List")
    if #self.destroyList == 0 then ImGui.TextDisabled("Empty: everything is kept") end
    for idx, itemName in ipairs(self.destroyList) do
        ImGui.PushID("##_afg_destroy_" .. idx)
        if ImGui.SmallButton("Remove") then
            table.insert(self.pendingChange, { name = itemName, destroy = false, })
        end
        Ui.Tooltip("Take this item off the destroy list.")
        ImGui.SameLine()
        ImGui.Text(itemName)
        ImGui.PopID()
    end
end

return Module
