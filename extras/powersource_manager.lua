-- RGMercs User Module: Power Source Manager
-- Author: Cannonballdex
--
-- Install:
--   1. Copy this file to: <MQ config dir>/rgmercs/modules/powersource_manager.lua
--   2. RGMercs UserModules tab -> Refresh -> Enable "PowerSourceManager"
--
-- Watches your equipped Power Source slot. When it depletes, destroys the
-- spent item and equips a fresh one from your inventory - so it doesn't just
-- sit there empty after the old one runs out.
--
-- Which item counts as "the" Power Source is set with a drop target on the
-- Options panel (gear icon on this tab) - the same "Drop Here" control
-- RGMercs uses for Mount Item / Shrink Item.

local mq       = require('mq')
local ImGui    = require('ImGui')
local Icons    = require('mq.ICONS')
local Base     = require("modules.base")
local Config   = require('utils.config')
local Core     = require("utils.core")
local Globals  = require("utils.globals")
local Logger   = require("utils.logger")
local Ui       = require("utils.ui")

local Module   = {
    _version = '1.0',
    _name    = "PowerSourceManager",
    _author  = "Cannonballdex",
    _about   = "Destroys a depleted Power Source and equips a fresh one from inventory automatically.",
}
Module.__index = Module
setmetatable(Module, { __index = Base, })

Module.FAQ = {
    {
        Question = "Why didn't it equip a replacement?",
        Answer   = "It only replaces a spent Power Source with a charged one of the same kind. A spent one stays " ..
            "equipped until a charged copy is in your bags, so the slot is never left empty and it never switches " ..
            "kinds on its own. With the slot empty it uses the item set on the Power Source Item control (Options " ..
            "panel, gear icon on this tab); the Equip Power Source button takes any charged one.",
        Settings_Used = "PSMItemName,PSMAutoReplace",
    },
    {
        Question = "Why was my dropped item rejected?",
        Answer   = "Only items that can actually be worn in the Power Source slot are accepted - anything else is " ..
            "rejected and the previous value is kept, so a stray drag-and-drop can't accidentally point this module " ..
            "at, say, a food item.",
        Settings_Used = "PSMItemName",
    },
    {
        Question = "Why is my equipped Power Source shown in yellow?",
        Answer   = "Green means it suits your class's role (tank, melee, caster or healer). Yellow means it is made for " ..
            "another role, or is one this module doesn't know. Hover the name to see which. The color is only a " ..
            "reminder - it never swaps the item for you.",
        Settings_Used = "",
    },
}

--- Checks whether a resolved item TLO can be worn in the Power Source slot.
--- @param item any The item TLO to check (e.g. mq.TLO.Cursor or a mq.TLO.FindItem() result).
--- @return boolean isPowerSource True if the item can be equipped in the Power Source slot.
local function ItemIsPowerSource(item)
    return item ~= nil and item() ~= nil and item.WornSlot("powersource")() == true
end

--- Resolves an item by name to a TLO reference, preferring what's on the cursor
--- (since a just-dropped item is still there when this fires) and falling back
--- to an exact-name inventory search.
--- @param itemName string
--- @return any item
local function ResolveItemByName(itemName)
    if mq.TLO.Cursor() and mq.TLO.Cursor.Name() == itemName then
        return mq.TLO.Cursor
    end
    return mq.TLO.FindItem(string.format("=%s", itemName))
end

--- Finds a Power Source in your bags that still has charge. With a name, only that kind counts;
--- without one, any Power Source does. Goes by the slot an item fits and returns where it sits,
--- so a spent copy with the same name is never picked up instead.
--- @param name string|nil
--- @return any item, number|nil pack, number|nil slot  (slot is nil when the item sits in the pack slot itself)
local function FindChargedPowerSource(name)
    if name == "" then name = nil end
    for pack = 1, (mq.TLO.Me.NumBagSlots() or 10) do
        local bag = mq.TLO.Me.Inventory('pack' .. pack)
        if bag() ~= nil then
            local candidates = {}
            local slots = bag.Container() or 0
            if slots > 0 then
                for slot = 1, slots do
                    candidates[#candidates + 1] = { item = bag.Item(slot), slot = slot, }
                end
            else
                candidates[1] = { item = bag, slot = nil, }
            end
            for _, c in ipairs(candidates) do
                if ItemIsPowerSource(c.item) and (c.item.Power() or 0) > 0
                    and (not name or c.item.Name() == name) then
                    return c.item, pack, c.slot
                end
            end
        end
    end
    return nil
end

--- Picks up the item at a bag position found by FindChargedPowerSource.
local function PickUpFromBag(pack, slot)
    if slot then
        Core.DoCmd('/nomodkey /itemnotify in pack%d %d leftmouseup', pack, slot)
    else
        Core.DoCmd('/nomodkey /itemnotify pack%d leftmouseup', pack)
    end
    mq.delay(1000, function() return mq.TLO.Cursor.ID() ~= nil end)
end

-- Which power sources suit which class, by role (tank, melee, caster, healer).
-- Same data as the easy and ps_tracker scripts: when a new set comes out, add it in all three.

-- Named sets are "<Set> <Role word> Source"
local SETS = {
    ['Riven Arcana'] = true,
    ['Unparalleled'] = true,
    ['Emberquartz'] = true,
    ['Luclinite'] = true,
    ['Shadowstone'] = true,
}

local ROLE_WORDS = {
    Slayer = 'melee', Attacker = 'melee',
    Protector = 'tank', Defender = 'tank',
    Conjuror = 'caster', Convoker = 'caster',
    Wayfarer = 'healer', Mendicant = 'healer',
}

-- One-off sources that suit every class
local ANY_ROLE = {
    ["Xorbb's Caged Hatred"] = true,
    ['Thaell Ew Totem'] = true,
    ['Ocean Purification Stone'] = true,
    ['Geomantic Steelstone'] = true,
    ['Combine Power Shard'] = true,
    ['Cliff Stone'] = true,
    ['Enchanted Dragon Scale'] = true,
    ['Scorpikis Worry Stone'] = true,
    ['Magma Stone'] = true,
}

local CLASS_ROLE = {
    WAR = 'tank', PAL = 'tank', SHD = 'tank',
    BER = 'melee', ROG = 'melee', MNK = 'melee',
    RNG = 'melee', BST = 'melee', BRD = 'melee',
    WIZ = 'caster', MAG = 'caster', NEC = 'caster', ENC = 'caster',
    CLR = 'healer', DRU = 'healer', SHM = 'healer',
}

--- Decides whether a power source suits a class.
--- @param name string|nil Equipped power source name.
--- @param class string|nil Class short name.
--- @return boolean suits
--- @return string note Text for the tooltip.
local function PowerSourceRole(name, class)
    local classRole = CLASS_ROLE[class or '']
    if not name or not classRole then return false, 'Power source not checked' end
    if ANY_ROLE[name] then return true, 'Correct power source (suits every class)' end

    local set, word = name:match('^(.-) (%a+) Source$')
    local role = set and SETS[set] and ROLE_WORDS[word]
    if not role then
        return false, 'Unknown power source, this character needs a ' .. classRole .. ' one'
    end
    if role == classRole then return true, 'Correct power source (' .. role .. ')' end
    return false, 'Wrong power source: this is a ' .. role .. ' one, this character needs a ' .. classRole .. ' one'
end

Module.DefaultConfig = {
    [string.format("%s_Popped", Module._name)] = {
        DisplayName = Module._name .. " Popped",
        Type = "Custom",
        Default = false,
    },
    ['PSMEnabled'] = {
        DisplayName = "Enable Power Source Management",
        Category = Module._name,
        Index = 1,
        Tooltip = "Master toggle for automatically destroying depleted Power Sources and equipping replacements.",
        Default = true,
    },
    ['PSMDestroyDepleted'] = {
        DisplayName = "Destroy Depleted Power Source",
        Category = Module._name,
        Index = 2,
        Tooltip = "Automatically destroy the equipped Power Source once it hits 0 charge.",
        Default = true,
    },
    ['PSMAutoReplace'] = {
        DisplayName = "Auto-Equip Replacement",
        Category = Module._name,
        Index = 3,
        Tooltip = "Automatically equip a fresh Power Source from inventory when the slot is empty or depleted.",
        Default = true,
    },
    ['PSMItemName'] = {
        DisplayName = "Power Source Item",
        Category = Module._name,
        Index = 4,
        Tooltip = "Drop your Power Source item here. Only items that can be worn in the Power Source slot are accepted.",
        Type = "ClickyItem",
        Default = "",
        OnChange = function(oldValue, newValue)
            if newValue == nil or newValue == "" then return end

            if not ItemIsPowerSource(ResolveItemByName(newValue)) then
                Logger.log_error("\arPowerSourceManager: \at%s\ar can't be worn in the Power Source slot - rejected.", newValue)
                Config:SetSetting('PSMItemName', oldValue or "", false, true)
            end
        end,
    },
    ['PSMCheckIntervalSec'] = {
        DisplayName = "Check Interval (Seconds)",
        Category = Module._name,
        Index = 5,
        Tooltip = "How often to check the Power Source slot. It's cheap, but there's no need to check every frame.",
        Default = 5,
        Min = 1,
        Max = 60,
    },
    ['PSMShowTab'] = {
        DisplayName = "Show PowerSourceManager Tab",
        Category = Module._name,
        Index = 6,
        Tooltip = "Add a PowerSourceManager tab to the main window. Turn off if you don't need the status display and just want it running quietly.",
        Default = true,
    },
}

Module.CommandHandlers = {
    powersource = {
        usage = "/rgl powersource check",
        about = "Force an immediate Power Source check, bypassing the check interval.",
        handler = function(self, sub)
            if (sub or ""):lower() == "check" then
                self.lastCheck = 0
                self:CheckPowerSource()
                Logger.log_info("\ayPowerSourceManager: forced check complete.")
            end
            return true
        end,
    },
}

function Module:New()
    return Base.New(self)
end

function Module:Init()
    Base.Init(self)
    self.lastCheck = 0
    self.lastAction = nil
end

function Module:ShouldRender()
    return Config:GetSetting('PSMShowTab') and true or false
end

--- Picks up whatever is in the Power Source slot right now and puts it on the cursor.
--- @return string|nil name The item name that was in the slot, or nil if the slot was empty.
function Module:PullSlotToCursor()
    local slot = mq.TLO.Me.Inventory('powersource')
    local name = slot() ~= nil and slot.Name() or nil
    if not name then return nil end

    Core.DoCmd('/ctrl /itemnotify powersource leftmouseup')
    mq.delay(1000, function() return mq.TLO.Cursor.ID() ~= nil end)
    return name
end

--- Puts back / stashes whatever is currently on the cursor.
function Module:ClearCursor()
    if not mq.TLO.Cursor.ID() then return end
    Core.DoCmd('/autoinv')
    mq.delay(1000, function() return mq.TLO.Cursor.ID() == nil end)
end

--- Destroys the equipped Power Source if it's fully depleted.
--- @return boolean destroyed True if a depleted Power Source was destroyed.
function Module:DestroyDepleted()
    local slot = mq.TLO.Me.Inventory('powersource')
    if slot() == nil then return false end

    local name = slot.Name()
    local power = slot.Power() or 0
    if power > 0 then
        self.warnedSpentName = nil
        return false
    end

    if not FindChargedPowerSource(name) then
        -- warn once per spent item, not every check
        if self.warnedSpentName ~= name then
            self.warnedSpentName = name
            self.lastAction = string.format("Keeping spent Power Source until a charged one of the same kind is in your bags: %s", name)
            Logger.log_warn("\ayPowerSourceManager: spent \at%s\ay kept - no charged one of the same kind in your bags.", name)
        end
        return false
    end

    self.warnedSpentName = nil

    local pulledName = self:PullSlotToCursor()
    if not pulledName then return false end

    if mq.TLO.Cursor.Name() ~= pulledName or (mq.TLO.Cursor.Power() or 0) ~= 0 then
        -- Didn't get the item we expected, or it's not actually empty. Don't risk destroying the wrong thing.
        self:ClearCursor()
        return false
    end

    Core.DoCmd('/destroy')
    mq.delay(1000, function() return mq.TLO.Cursor.ID() == nil end)

    -- remembered so the replacement is the same kind
    self.lastDestroyedName = name
    self.lastAction = string.format("Destroyed spent Power Source: %s", name)
    Logger.log_info("\arPowerSourceManager: \apDestroyed spent Power Source: %s", name)
    return true
end

--- Equips a fresh Power Source from inventory if the slot is empty or depleted.
--- @return boolean equipped True if a replacement was equipped.
function Module:EquipReplacement()
    local slot = mq.TLO.Me.Inventory('powersource')
    if slot() ~= nil and (slot.Power() or 0) > 0 then return false end

    -- Same kind as the spent one (still worn, or just destroyed); with nothing to go on, the configured item
    local kind = (slot() ~= nil and slot.Name()) or self.lastDestroyedName or Config:GetSetting('PSMItemName')
    local newSource, pack, bagSlot = FindChargedPowerSource(kind)
    if not newSource then return false end

    local newName = newSource.Name()

    PickUpFromBag(pack, bagSlot)

    if mq.TLO.Cursor.Name() == newName then
        Core.DoCmd('/ctrl /itemnotify powersource leftmouseup')
        mq.delay(1000, function() return mq.TLO.Me.Inventory('powersource').Name() == newName end)
    end

    if mq.TLO.Window('ConfirmationDialogBox').Open() then
        mq.TLO.Window('ConfirmationDialogBox').Child('CD_Yes_Button').LeftMouseUp()
        mq.delay(500)
    end

    self:ClearCursor()

    local equipped = mq.TLO.Me.Inventory('powersource').Name() == newName
    if equipped then
        self.lastDestroyedName = nil
        self.lastAction = string.format("Equipped Power Source: %s", newName)
        Logger.log_info("\agPowerSourceManager: \atEquipped Power Source: %s", newName)
    end
    return equipped
end

--- Equips the first usable Power Source found anywhere in inventory, but only when
--- the Power Source slot is empty. Independent of the configured Power Source Item.
--- @return boolean equipped True if a Power Source was equipped.
function Module:EquipAnyPowerSource()
    if mq.TLO.Me.Inventory('powersource')() ~= nil then
        Logger.log_info("\ayPowerSourceManager: a Power Source is already equipped - nothing to do.")
        return false
    end

    local newSource, pack, bagSlot = FindChargedPowerSource(nil)
    if not newSource then
        self.lastAction = "No Power Source found in inventory"
        Logger.log_warn("\arPowerSourceManager: no Power Source with charge found in inventory.")
        return false
    end

    local newName = newSource.Name()
    PickUpFromBag(pack, bagSlot)

    if mq.TLO.Cursor.Name() == newName then
        Core.DoCmd('/ctrl /itemnotify powersource leftmouseup')
        mq.delay(1000, function() return mq.TLO.Me.Inventory('powersource').Name() == newName end)
    end

    if mq.TLO.Window('ConfirmationDialogBox').Open() then
        mq.TLO.Window('ConfirmationDialogBox').Child('CD_Yes_Button').LeftMouseUp()
        mq.delay(500)
    end

    self:ClearCursor()

    local equipped = mq.TLO.Me.Inventory('powersource').Name() == newName
    if equipped then
        self.lastAction = string.format("Equipped Power Source from inventory: %s", newName)
        Logger.log_info("\agPowerSourceManager: \atEquipped Power Source: %s", newName)
    else
        self.lastAction = string.format("Failed to equip Power Source: %s", newName)
        Logger.log_error("\arPowerSourceManager: failed to equip \at%s", newName)
    end
    return equipped
end

--- If no Power Source Item is configured, adopts whatever's currently equipped as the
--- configured item. Self-heals from the setting ever being empty (a fresh install, a
--- lost/never-saved value, etc.) without needing the user to re-drop it manually.
function Module:LearnEquippedItemIfUnset()
    if Config:GetSetting('PSMItemName') ~= "" then return end

    local slot = mq.TLO.Me.Inventory('powersource')
    local name = slot() ~= nil and slot.Name() or nil
    if not name then return end

    Config:SetSetting('PSMItemName', name)
    self.lastAction = string.format("Learned Power Source from equipped item: %s", name)
    Logger.log_info("\agPowerSourceManager: \ayNo Power Source Item was configured - learned it from your currently equipped item: \at%s", name)
end

--- Runs one full destroy-then-replace pass, ignoring the check interval.
function Module:CheckPowerSource()
    if Config:GetSetting('PSMDestroyDepleted') then
        self:DestroyDepleted()
    end

    if Config:GetSetting('PSMAutoReplace') then
        self:EquipReplacement()
    end
end

function Module:GiveTime()
    -- Render() can't mq.delay(), so the button just raises a flag that's serviced here.
    if self.equipAnyRequested then
        self.equipAnyRequested = false
        self:EquipAnyPowerSource()
    end

    if not Config:GetSetting('PSMEnabled') then return end

    self:LearnEquippedItemIfUnset()

    local now = Globals.GetTimeSeconds()
    local interval = Config:GetSetting('PSMCheckIntervalSec') or 5
    if now - self.lastCheck < interval then return end
    self.lastCheck = now

    self:CheckPowerSource()
end

function Module:Render()
    Base.Render(self)

    if not self.ModuleLoaded then return end

    local slot = mq.TLO.Me.Inventory('powersource')
    local name = slot() ~= nil and slot.Name() or nil
    local power = slot() ~= nil and slot.Power() or nil

    ImGui.Text("Equipped Power Source:")
    ImGui.SameLine()
    if not name then
        Ui.RenderColoredText(Globals.Constants.Colors.ConditionFailColor, "None")
    else
        -- Green when it suits this class, yellow when it does not
        local suits, note = PowerSourceRole(name, mq.TLO.Me.Class.ShortName())
        local nameColor = suits and Globals.Constants.Colors.ConditionPassColor or Globals.Constants.Colors.ConditionMidColor
        if (power or 0) > 0 then
            Ui.RenderColoredText(nameColor, "%s (%d)", name, power)
            Ui.Tooltip(note)
        else
            Ui.RenderColoredText(nameColor, "%s", name)
            Ui.Tooltip(note)
            ImGui.SameLine()
            Ui.RenderColoredText(Globals.Constants.Colors.ConditionFailColor, "(Depleted)")
        end
    end

    if self.lastAction then
        ImGui.Spacing()
        Ui.RenderColoredText(Globals.Constants.Colors.ConditionMidColor, "Last action: %s", self.lastAction)
    end

    ImGui.Text("Power Source Item:")
    local newItemName, _, itemPressed = Ui.RenderOption("ClickyItem", Config:GetSetting('PSMItemName'), "PSMItemName_tab", false)
    if itemPressed then
        Config:SetSetting('PSMItemName', newItemName)

        -- Dropping an item here is a direct request to use it now, not just a preference for later.
        -- GiveTime() runs on the main script loop and can safely mq.delay(); Render() runs inside
        -- ImGui's draw pass and CANNOT - so just wake the interval check instead of equipping here.
        self.lastCheck = 0
    end
    Ui.Tooltip("Pick up your Power Source item, then click here to drop it in and equip it immediately.")

    ImGui.Spacing()
    if ImGui.SmallButton(Icons.MD_REFRESH .. " Check Now") then
        self.lastCheck = 0
    end
    Ui.Tooltip("Runs a check immediately instead of waiting for the check interval.")

    if not name then
        ImGui.SameLine()
        if ImGui.SmallButton(Icons.MD_BATTERY_CHARGING_FULL .. " Equip Power Source") then
            self.equipAnyRequested = true
        end
        Ui.Tooltip("No Power Source is equipped. Searches your inventory and bags and equips the first Power Source with charge it finds.")
    end
end

return Module
