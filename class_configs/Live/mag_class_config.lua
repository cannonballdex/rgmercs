local mq        = require('mq')
local Config    = require('utils.config')
local Globals   = require("utils.globals")
local Core      = require("utils.core")
local Targeting = require("utils.targeting")
local Casting   = require("utils.casting")
local Combat    = require("utils.combat")
local Comms     = require("utils.comms")
local ItemManager = require("utils.item_manager")
local DanNet    = require('lib.dannet.helpers')
local Logger    = require("utils.logger")

-- HelperFunctions may not always be attached to self.ClassConfig by the loader.
-- Fall back to the module-level _ClassConfig table so MAG custom functions can still run.
local function ClassHelpers(self)
    if self and self.ClassConfig and self.ClassConfig.HelperFunctions then
        return self.ClassConfig.HelperFunctions
    end
    if _ClassConfig and _ClassConfig.HelperFunctions then
        return _ClassConfig.HelperFunctions
    end
    return {}
end

-- Mod rods / modulation shards are LORE. Never summon if the target already has one.
-- Spell Base(1) item IDs are unreliable across ranks, so also check common names.
local MOD_ROD_ITEM_NAMES = {
    -- Live summoned rods (common ranks)
    "Summoned: Modulation Rod IX",
    "Summoned: Modulation Rod VIII",
    "Summoned: Modulation Rod VII",
    "Summoned: Modulation Rod VI",
    "Summoned: Modulation Rod V",
    "Summoned: Modulation Rod IV",
    "Summoned: Modulation Rod III",
    "Summoned: Modulation Rod II",
    "Summoned: Modulation Rod",
    "Summoned: Modulating Rod",
    "Modulating Rod",
    "Modulation Shard",
    "Rod of Mystical Transvergence",
    "Rod of Ethereal Transvergence",
    "Rod of Prime Transvergence",
    "Wand of Dark Modulation",
    "Wand of Frozen Modulation",
    "Wand of Burning Modulation",
    "Wand of Phantasmal Modulation",
    "Sickle of Umbral Modulation",
    "Rod of Courageous Modulation",
    "Rod of Shattered Modulation",
}

-- Broad name match for any "Summoned: Modulation Rod ..." rank the list might miss
local function nameLooksLikeModRod(itemName)
    if not itemName then return false end
    local n = itemName:lower()
    if n:find("modulation rod", 1, true) then return true end
    if n:find("modulating rod", 1, true) then return true end
    if n:find("modulation shard", 1, true) then return true end
    if n:find("transvergence", 1, true) and n:find("rod", 1, true) then return true end
    return false
end

local function inventoryCountById(itemId)
    itemId = tonumber(itemId) or 0
    if itemId <= 0 then return 0 end
    return tonumber(mq.TLO.FindItemCount(itemId)()) or 0
end

local function inventoryCountByName(itemName)
    if not itemName or itemName == "" then return 0 end
    return tonumber(mq.TLO.FindItemCount(string.format("=%s", itemName))()) or 0
end

local PET_ITEM_TIERS = { "Exigent", "Imperious", "Mutinous", "Insurgent", "Imperative", "Forbearing", "Valorous", "Arcane", }
local SPELL_RANK_SUFFIXES = { "", " Rk. II", " Rk. III", }
local summonSetItemIds = {}

local function summonItemIdsForSet(setName)
    if summonSetItemIds[setName] then return summonSetItemIds[setName] end
    local names = _ClassConfig and _ClassConfig.AbilitySets and _ClassConfig.AbilitySets[setName]
    if not names or #names == 0 then return {} end
    local ids, seen = {}, {}
    for i = #names, 1, -1 do
        for _, suffix in ipairs(SPELL_RANK_SUFFIXES) do
            local id = mq.TLO.Spell(names[i] .. suffix).Base(1)() or 0
            if id > 0 and not seen[id] then
                seen[id] = true
                table.insert(ids, id)
            end
        end
    end
    summonSetItemIds[setName] = ids
    return ids
end

local function findSummonedItem(setName, currentItemId, kind)
    if (currentItemId or 0) > 0 then
        local item = mq.TLO.FindItem(currentItemId)
        if item() then return item end
    end
    for _, id in ipairs(summonItemIdsForSet(setName)) do
        local item = mq.TLO.FindItem(id)
        if item() then return item end
    end
    if kind then
        for _, tier in ipairs(PET_ITEM_TIERS) do
            local item = mq.TLO.FindItem(string.format("Summoned: %s %s", tier, kind))
            if item() then return item end
        end
    end
    return nil
end

local function selfHasModRod(itemId)
    if inventoryCountById(itemId) > 0 then return true end
    for _, name in ipairs(MOD_ROD_ITEM_NAMES) do
        if inventoryCountByName(name) > 0 then return true end
    end
    -- Scan main inventory slots for any Modulation Rod rank
    for slot = 1, 32 do
        local ok, n = pcall(function() return mq.TLO.Me.Inventory(slot).Name() end)
        if ok and nameLooksLikeModRod(n) then return true end
        local bagSize = 0
        pcall(function() bagSize = mq.TLO.Me.Inventory(slot).Container() or 0 end)
        if bagSize and bagSize > 0 then
            for b = 1, bagSize do
                local ok2, bn = pcall(function() return mq.TLO.Me.Inventory(slot).Item(b).Name() end)
                if ok2 and nameLooksLikeModRod(bn) then return true end
            end
        end
    end
    return false
end

local function peerItemCount(peerName, query)
    local ok, result = pcall(function()
        return DanNet.query(peerName, query, 1000)
    end)
    if not ok or result == nil then return nil end
    local s = tostring(result):lower()
    if s == "" or s == "null" or s == "nil" then return nil end
    return tonumber(result)
end

local function peerHasModRod(peerName, itemId)
    if not peerName or peerName == "" then return true end -- fail closed: assume has rod

    itemId = tonumber(itemId) or 0
    if itemId > 0 then
        local c = peerItemCount(peerName, string.format("FindItemCount[%d]", itemId))
        if c and c > 0 then return true end
    end

    for _, name in ipairs(MOD_ROD_ITEM_NAMES) do
        local c = peerItemCount(peerName, string.format("FindItemCount[=%s]", name))
        if c and c > 0 then return true end
    end

    -- Partial name queries catch ranks not in the static list
    for _, partial in ipairs({ "Summoned: Modulation Rod", "Modulation Rod", "Modulating Rod", "Modulation Shard" }) do
        local c = peerItemCount(peerName, string.format("FindItemCount[%s]", partial))
        if c and c > 0 then return true end
    end

    -- If DanNet is down / queries fail, do not summon (avoids LORE duplicate spam)
    if itemId > 0 then
        local c = peerItemCount(peerName, string.format("FindItemCount[%d]", itemId))
        if c == nil then return true end
        return c > 0
    end
    return true
end

--- Returns true only when it is safe to summon a mod rod for this target.
local function targetNeedsModRod(target, itemId)
    if not (target and target()) then return false end
    if target.ID() == mq.TLO.Me.ID() then
        return not selfHasModRod(itemId)
    end
    local peerName = target.CleanName() or target.DisplayName()
    return not peerHasModRod(peerName, itemId)
end

-- From the magician cauldrons. Hits everything within 30 feet of us.
local LIGHTNING_ROD = "Summoned: Lightning Rod"
local LIGHTNING_ROD_RADIUS = 30

--- True when enough mobs that hate us are in reach of the Lightning Rod and none of them look mezzed.
local function okToUseLightningRod()
    -- the shared AE check looks out to 80 feet: target counts, and neutral mobs if AE Proximity Check is on
    if not Combat.AETargetCheck(true) then return false end

    local inReach = 0
    for _, id in ipairs(Targeting.GetXTHaterIDs()) do
        local mob = mq.TLO.Spawn(id)
        if (mob.Distance3D() or 999) <= LIGHTNING_ROD_RADIUS then
            if not Config:GetSetting('AllowMezBreak') and not Globals.Constants.RGNotMezzedAnims:contains(mob.Animation()) then return false end
            inReach = inReach + 1
        end
    end
    return inReach >= Config:GetSetting('AETargetCnt')
end

-- From the magician cauldrons. A one-charge pet focus that only affects pet spells of these levels.
local MINION_EMBLEM = "Summoned: Kaleine's Emblem"
local MINION_EMBLEM_MIN_LEVEL, MINION_EMBLEM_MAX_LEVEL = 121, 140

--- Uses the pet focus emblem, if we have one, right before a pet is summoned.
---@param petSpell any
local function useMinionEmblem(petSpell)
    if not Config:GetSetting('DoMinionEmblem') then return end

    local petLevel = petSpell.Level() or 0
    if petLevel < MINION_EMBLEM_MIN_LEVEL or petLevel > MINION_EMBLEM_MAX_LEVEL then return end

    -- partial match, since the full name may be longer than the item window shows
    local emblemName = mq.TLO.FindItem(MINION_EMBLEM).Name()
    if not emblemName or not Casting.ItemReady(emblemName) then return end

    local focus = Casting.GetClickySpell(emblemName)
    local focusName = focus and focus.Name()
    if not focusName or Casting.IHaveBuff(focusName) then return end

    Logger.log_info("Using %s (%s) before summoning a pet.", emblemName, focusName)
    Casting.UseItem(emblemName, mq.TLO.Me.ID())
    mq.delay(1000, function() return Casting.IHaveBuff(focusName) end)
end

--- True when we're at or below the percent set for a cauldron tonic. 0 turns that tonic off.
---@param setting string
---@param current number?
---@return boolean
local function tonicNeeded(setting, current)
    local pct = Config:GetSetting(setting)
    return pct > 0 and (current or 100) <= pct
end

_ClassConfig    = {
    _version              = "1.5.3 - Live",
    _author               = "Derple, Morisato, Algar, Cannonballdex",
    ['ModeChecks']        = {
        IsTanking = function() return Core.IsModeActive("PetTank") end,
    },
    ['Modes']             = {
        'DPS',
        'PetTank',
    },
    ['OnModeChange']      = function(self, mode)
        if mode == "PetTank" then
            Core.DoCmd("/pet taunt on")
            Core.DoCmd("/pet resume on")
            -- leaving these here to show people what they may need to change when they change modes... you should use a hotbutton.
            -- RGMercs will no longer be changing others settings with abandon.
            -- Config:SetSetting('DoPetCommands', true)
            -- Config:SetSetting('AutoAssistAt', 100)
            -- Config:SetSetting('StayOnTarget', false)
            -- Config:SetSetting('DoAutoEngage', true)
            -- Config:SetSetting('DoAutoTarget', true)
            -- Config:SetSetting('AllowMezBreak', true)
        else
            Core.DoCmd("/pet taunt off")
            -- if Config:GetSetting('AutoAssistAt') == 100 then
            --     Config:SetSetting('AutoAssistAt', 98)
            -- end
        end
    end,
    ['ItemSets']          = {
        ['Epic'] = {
            "Focus of Primal Elements",
            "Staff of Elemental Essence",
        },
    },
    ['AbilitySets']       = { --TODO: Look into new TOB item summons (Boiling Orb?)
        --- Nukes
        ['SwarmPet'] = {
            -- Swarm Pet* >= LVL 70
            "Raging Servant XIII",
            "Ravening Servant",
            "Roiling Servant",
            "Riotous Servant",
            "Reckless Servant",
            "Remorseless Servant",
            "Relentless Servant",
            "Ruthless Servant",
            "Ruinous Servant",
            "Rumbling Servant",
            "Rancorous Servant",
            "Rampaging Servant",
            "Raging Servant",
            "Rage of Zomm",
        },
        ['SpearNuke'] = {
            -- Spear Nuke* >= LVL 70
            "Spear of Ro X",
            "Spear of Molten Dacite",
            "Spear of Molten Luclinite",
            "Spear of Molten Komatiite",
            "Spear of Molten Arcronite",
            "Spear of Molten Shieldstone",
            "Spear of Blistersteel",
            "Spear of Molten Steel",
            "Spear of Magma",
            "Spear of Ro",
        },
        ['ChaoticNuke'] = {
            -- Chaotic Nuke with Beneficial Effect >= LVL69
            "Chaotic Fire VI",
            "Chaotic Magma",
            "Chaotic Calamity",
            "Chaotic Pyroclasm",
            "Chaotic Inferno",
            "Chaotic Fire",
            "Fickle Magma",
            "Fickle Flames",
            "Fickle Flare",
            "Fickle Blaze",
            "Fickle Pyroclasm",
            "Fickle Inferno",
            "Fickle Fire",
        },
        -- ['FireNuke'] = {
        --     -- Fire Nuke 1 <= LVL <= 70
        --     "Burning Sands XIV",
        --     "Cremating Sands",
        --     "Ravaging Sands",
        --     "Incinerating Sands",
        --     "Crash of Sand",
        --     "Blistering Sands",
        --     "Searing Sands",
        --     "Broiling Sands",
        --     "Blast of Sand",
        --     "Burning Sands",
        --     "Burst of Sand",
        --     "Strike of Sand",
        --     "Torrid Sands",
        --     "Scorching Sands",
        --     "Scalding Sands",
        --     "Sun Vortex",
        --     "Star Strike",
        --     "Ancient: Nova Strike",
        --     "Burning Sand",
        --     "Shock of Fiery Blades",
        --     "Char",
        --     "Blaze",
        --     "Shock of Flame",
        --     "Burn",
        --     "Burst of Flame",
        -- },
        -- ['FireBoltNuke'] = {
        --     "Bolt of Flame XVIII",
        --     "Bolt of Molten Dacite",
        --     "Bolt of Molten Olivine",
        --     "Bolt of Molten Komatiite",
        --     "Bolt of Skyfire",
        --     "Bolt of Molten Shieldstone",
        --     "Bolt of Molten Magma",
        --     "Bolt of Molten Steel",
        --     "Bolt of Rhyolite",
        --     "Bolt of Molten Scoria",
        --     "Bolt of Molten Dross",
        --     "Bolt of Molten Slag",
        --     "Bolt of Jerikor",
        --     "Firebolt of Tallon",
        --     "Seeking Flame of Seukor",
        --     "Scars of Sigil",
        --     "Lava Bolt",
        --     "Cinder Bolt",
        --     "Bolt of Flame",
        --     "Flame Bolt",
        -- },
        -- ['MagicNuke'] = {
        --     -- Nuke 1 <= LVL <= 69
        --     "Shock of Blades XIX",
        --     "Shock of Memorial Steel",
        --     "Shock of Carbide Steel",
        --     "Shock of Burning Steel",
        --     "Shock of Arcronite Steel",
        --     "Shock of Darksteel",
        --     "Shock of Blistersteel",
        --     "Shock of Argathian Steel",
        --     "Shock of Ethereal Steel",
        --     "Shock of Discordant Steel",
        --     "Shock of Cineral Steel",
        --     "Shock of Silvered Steel",
        --     "Blade Strike",
        --     "Rock of Taelosia",
        --     "Black Steel",
        --     "Shock of Steel",
        --     "Shock of Swords",
        --     "Shock of Spikes",
        --     "Shock of Blades",
        -- },
        -- ['MagicBolt'] = {
        --     -- Magic Bolt Nukes
        --     "Voidstone Bolt",
        --     "Luclinite Bolt",
        --     "Komatiite Bolt",
        --     "Korascian Bolt",
        --     "Meteoric Bolt",
        --     "Iron Bolt",
        -- },
        ['FireDD'] = { --Mix of Fire Nukes and Bolts appropriate for use at lower levels.
            "Burning Sand",
            "Scars of Sigil",
            "Lava Bolt",
            "Cinder Bolt",
            "Bolt of Flame",
            "Shock of Flame",
            "Flame Bolt",
            "Burn",
            "Burst of Flame",
        },
        ['BigFireDD'] = { -- Longer cast time bolts we can use when mobs are at higher health.
            "Bolt of Jerikor",
            "Firebolt of Tallon",
            "Seeking Flame of Seukor",
        },
        ['MagicDD'] = { -- Magic does not have any faster casts like Fire, we have only these.
            "Blade Strike",
            "Rock of Taelosia",
            "Black Steel",
            "Shock of Steel",
            "Shock of Swords",
            "Shock of Spikes",
            "Shock of Blades",
        },
        ['TwinCast'] = {
            "Twincast",
        },
        ['BeamNuke'] = {
            -- Beam Frontal AOE Spell*
            "Beam of Molten Slag XII",
            "Beam of Molten Dacite",
            "Beam of Molten Olivine",
            "Beam of Molten Komatiite",
            "Beam of Molten Rhyolite",
            "Beam of Molten Shieldstone",
            "Beam of Brimstone",
            "Beam of Molten Steel",
            "Beam of Rhyolite",
            "Beam of Molten Scoria",
            "Beam of Molten Dross",
            "Beam of Molten Slag",
        },
        ['RainNuke'] = {
            --- Rain AOE Spell*
            "Rain of Fire XVI",
            "Rain of Molten Dacite",
            "Rain of Molten Olivine",
            "Rain of Molten Komatiite",
            "Rain of Molten Rhyolite",
            "Coronal Rain",
            "Rain of Blistersteel",
            "Rain of Molten Steel",
            "Rain of Rhyolite",
            "Rain of Molten Scoria",
            "Rain of Molten Dross",
            "Rain of Molten Slag",
            "Rain of Jerikor",
            "Sun Storm",
            "Sirocco",
            "Rain of Lava",
            "Rain of Fire",
        },
        ['MagicRainNuke'] = {
            "Rain of Blades XVII",
            "Rain of Kukris",
            "Rain of Falchions",
            "Rain of Blades",
            "Rain of Spikes",
            "Rain Of Swords",
            "ManaStorm",
            "Maelstrom of Electricity",
            "Maelstrom of Thunder",
        },
        ['VolleyNuke'] = {
            -- Volley Nuke - Pet buff*
            "Shock of Many XI",
            "Fusillade of Many",
            "Barrage of Many",
            "Shockwave of Many",
            "Volley of Many",
            "Storm of Many",
            "Salvo of Many",
            "Strike of Many",
            "Clash of Many",
            "Jolt of Many",
            "Shock of Many",
        },
        ['SummonedNuke'] = {
            -- Unnatural Nukes >70
            "Expunge the Unnatural",
            "Dismantle the Unnatural",
            "Unmend the Unnatural",
            "Obliterate the Unnatural",
            "Repudiate the Unnatural",
            "Eradicate the Unnatural",
            "Exterminate the Unnatural",
            "Abolish the Divergent",
            "Annihilate the Divergent",
            "Annihilate the Anomalous",
            "Annihilate the Aberrant",
            "Annihilate the Unnatural",
        },
        ['MaloNuke'] = {
            -- Shock/Malo Combo Line
            "Shock of Malaise VII",
            "Memorial Steel Malosinera",
            "Carbide Malosinetra",
            "Blistersteel Malosenia",
            "Darksteel Malosenete",
            "Arcronite Malosinata",
            "Burning Malosinara",
        },
        --- Buffs
        ['SelfShield'] = {
            "Shielding XXIII",
            "Shield of Memories",
            "Shield of Shadow",
            "Shield of Restless Ice",
            "Shield of Scales",
            "Shield of the Pellarus",
            "Shield of the Dauntless",
            "Shield of Bronze",
            "Shield of Dreams",
            "Shield of the Void",
            "Prime Guard",
            "Prime Shielding",
            "Elemental Aura",
            "Shield of Maelin",
            "Shield of the Arcane",
            "Shield of the Magi",
            "Arch Shielding",
            "Greater Shielding",
            "Major Shielding",
            "Shielding",
            "Lesser Shielding",
            "Minor Shielding",
        },
        ['ShortDurDmgShield'] = {
            -- Use at the start of the DPS loop
            "Searing Skin XI",
            "Boiling Skin",
            "Scorching Skin",
            "Burning Skin",
            "Blistering Skin",
            "Coronal Skin",
            "Infernal Skin",
            "Molten Skin",
            "Blazing Skin",
            "Torrid Skin",
            "Brimstoneskin",
            "Searing Skin",
            "Scorching Skin",
            "Ancient: Veil of Pyrilonus",
            "Pyrilen Skin",
        },
        ['LongDurDmgShield'] = {
            -- Preferring group buffs for ease. Included all Single target Now as well.
            "Circle of Fireskin XVI",
            "Circle of Forgefire Coat",
            "Forgefire Coat",
            "Circle of Emberweave Coat",
            "Emberweave Coat",
            "Circle of Igneous Skin",
            "Igneous Coat",
            "Circle of the Inferno",
            "Inferno Coat",
            "Circle of Flameweaving",
            "Flameweave Coat",
            "Circle of Flameskin",
            "Flameskin",
            "Circle of Embers",
            "Embercoat",
            "Circle of Dreamfire",
            "Dreamfire Coat",
            "Circle of Brimstoneskin",
            "Brimstoneskin",
            "Circle of Lavaskin",
            "Lavaskin",
            "Circle of Magmaskin",
            "Magmaskin",
            "Circle of Fireskin",
            "Fireskin",
            "Maelstrom of Ro",
            "FlameShield of Ro",
            "Aegis of Ro",
            "Cadeau of Flame",
            "Boon of Immolation",
            "Shield of Lava",
            "Barrier of Combustion",
            "Inferno Shield",
            "Shield of Flame",
            "Shield of Fire",
        },
        ['ManaRegenBuff'] = {
            -- LVL58 (Transon's Phantasmal Protection) and up to avoid reagent usage
            "Eidolic Guardian XVII",
            "Courageous Guardian",
            "Relentless Guardian",
            "Restless Guardian",
            "Burning Guardian",
            "Praetorian Guardian",
            "Phantasmal Guardian",
            "Splendrous Guardian",
            "Cognitive Guardian",
            "Empyrean Guardian",
            "Eidolic Guardian",
            "Phantasmal Warden",
            "Phantom Shield",
            "Xegony's Phantasmal Guard",
            "Transon's Phantasmal Protection",
        },
        ['AllianceBuff'] = {
            "Firebound Pact",        -- Level 130
            "Firebound Covariance",
            "Firebound Conjunction",
            "Firebound Coalition",
            "Firebound Covenant",
            "Firebound Alliance",
        },
        ['SurgeDS1'] = {
            -- ShortDuration DS (Slot 4)
            "Surge of Shadow",
            "Surge of Arcanum",
            "Surge of Shadowflares",
            "Surge of Thaumacretion",
        },
        ['SurgeDS2'] = {
            -- ShortDuration DS (Slot 4)
            "Surge of Shadow",
            "Surge of Arcanum",
            "Surge of Shadowflares",
            "Surge of Thaumacretion",
        },
        ['PetAura'] = {
            -- Mage Pet Aura
            "Arcane Distillect",
        },
        --not used
        --[[ ['SingleDS'] = {
            -- Single target Dmg Shields For Pets
            "Forgefire Coat",
            "Emberweave Coat",
            "Igneous Coat",
            "Inferno Coat",
            "Flameweave Coat",
            "Flameskin",
            "Embercoat",
            "Dreamfire Coat",
            "Brimstoneskin",
            "Lavaskin",
            "Magmaskin",
            "Fireskin",
            "FlameShield of Ro",
            "Cadeau of Flame",
            "Shield of Lava",
            "Barrier of Combustion",
            "Inferno Shield",
            "Shield of Flame",
            "Shield of Fire",
        },]] --
        ['FireShroud'] = {
            -- Defensive Proc 3-6m Buff
            "Burning Veil X",
            "Igneous Veil",
            "Volcanic Veil",
            "Exothermic Veil",
            "Skyfire Veil",
            "Magmatic Veil",
            "Molten Veil",
            "Burning Veil",
            "Burning Pyroshroud",
            "Burning Brimbody",
            "Burning Aura",
        },
        ['PetBodyGuard'] = {
            "Hulking Bodyguard X",
            "ValorForged Bodyguard",
            "Ophiolite Bodyguard",
            "Pyroxenite Bodyguard",
            "Rhyolitic Bodyguard",
            "Shieldstone Bodyguard",
            "Groundswell Bodyguard",
            "Steelbound Bodyguard",
            "Tellurian Bodyguard",
            "Hulking Bodyguard",
        },
        ['GatherMana'] = {
            "Gather Potential VIII",
            "Gather Zeal",
            "Gather Vigor",
            "Gather Potency",
            "Gather Capability",
            "Gather Magnitude",
            "Gather Capacity",
            "Gather Potential",
        },
        -- Pet Spells Pets & Spells Affecting them
        ['MeleeGuard  '] = {
            "Shield of Fate VII",
            "Shield of Inescapability",
            "Shield of Inevitability",
            "Shield of Destiny",
            "Shield of Order",
            "Shield of Consequence",
            "Shield of Fate",
        },
        ['DichoSpell'] = {
            -- Dicho Spell*
            "Diametric Companion", -- Level 126
            "Reciprocal Companion",
            "Ecliptic Companion",
            "Composite Companion",
            "Dissident Companion",
            "Dichotomic Companion",
        },
        ['PetHealSpell'] = {
            -- Pet Heal*
            "Renewal of Magmath",
            "Renewal of Shoru",
            "Renewal of Iilivina ",
            "Renewal of Evreth",
            "Renewal of Ioulin",
            "Renewal of Calix",
            "Renewal of Hererra",
            "Renewal of Sirqo",
            "Renewal of Volark",
            "Renewal of Cadwin",
            "Revival of Aenro",
            "Renewal of Aenda",
            "Renewal of Jerikor",
            "Planar Renewal",
            "Transon's Elemental Renewal",
            "Transon's Elemental Infusion",
            "Refresh Summoning",
            "Renew Summoning",
            "Renew Elements",
        },
        ['PetPromisedSpell'] = {
            ---Pet Promised*
            "Promised Mending XII",
            "Promised Reconstitution",
            "Promised Relief",
            "Promised Healing",
            "Promised Alleviation",
            "Promised Invigoration",
            "Promised Amelioration",
            "Promised Amendment",
            "Promised Wardmending",
            "Promised Rejuvenation",
            "Promised Recovery",
        },
        ['PetStanceSpell'] = {
            ---Pet Stance*
            "Omphacite Stance",
            "Kanoite Stance",
            "Pyroxene Stance",
            "Rhyolite Stance",
            "Shieldstone Stance",
            "Groundswell Stance",
            "Steelstance",
            "Tellurian Stance",
            "Earthen Stance",
            "Grounded Stance",
            "Granite Stance",
        },
        ['PetManaConv'] = {
            "Valiant Symbiosis",
            "Relentless Symbiosis",
            "Restless Symbiosis",
            "Burning Symbiosis",
            "Dark Symbiosis",
            "Phantasmal Symbiosis",
            "Arcane Symbiosis",
            "Spectral Symbiosis",
            "Ethereal Symbiosis",
            "Prime Symbiosis",
            "Elemental Symbiosis",
            "Elemental Simulacrum",
            "Elemental Siphon",
            "Elemental Draw",
        },
        ['PetHaste'] = {
            "Burnout XVII",
            "Burnout XVI",
            "Burnout XV",
            "Burnout XIV",
            "Burnout XIII",
            "Burnout XII",
            "Burnout XI",
            "Burnout XI",
            "Burnout IX",
            "Burnout VIII",
            "Burnout VII",
            "Burnout VI",
            "Elemental Fury",
            "Burnout V",
            "Burnout IV",
            "Elemental Empathy",
            "Burnout III",
            "Burnout II",
            "Burnout",
        },
        ['PetIceFlame'] = {
            "Iceflame Guard XII",
            "IceFlame Palisade",
            "Iceflame Barricade ",
            "Iceflame Rampart",
            "Iceflame Keep",
            "Iceflame Armaments",
            "Iceflame Eminence",
            "Iceflame Armor",
            "Iceflame Ward",
            "Iceflame Efflux",
            "Iceflame Tenement",
            "Iceflame Body",
            "Iceflame Guard",
        },
        ['EarthPetSpell'] = {
            "Earth Elemental XXVI",
            "Recruitment of Earth",
            "Conscription of Earth",
            "Manifestation of Earth",
            "Embodiment of Earth",
            "Convocation of Earth",
            "Shard of Earth",
            "Facet of Earth",
            "Construct of Earth",
            "Aspect of Earth",
            "Core of Earth",
            "Essence of Earth",
            "Child of Earth",
            "Greater Vocaration: Earth",
            "Vocarate: Earth",
            "Greater Conjuration: Earth",
            "Conjuration: Earth",
            "Lesser Conjuration: Earth",
            "Minor Conjuration: Earth",
            "Greater Summoning: Earth",
            "Summoning: Earth",
            "Lesser Summoning: Earth",
            "Minor Summoning: Earth",
            "Elemental: Earth",
            "Elementaling: Earth",
            "Elementalkin: Earth",
        },
        ['WaterPetSpell'] = {
            "Water Elemental XXVI",
            "Recruitment of Water",
            "Conscription of Water",
            "Manifestation of Water",
            "Embodiment of Water",
            "Convocation of Water",
            "Shard of Water",
            "Facet of Water",
            "Construct of Water",
            "Aspect of Water",
            "Core of Water",
            "Essence of Water",
            "Child of Water",
            "Servant of Marr",
            "Greater Vocaration: Water",
            "Vocarate: Water",
            "Greater Conjuration: Water",
            "Conjuration: Water",
            "Lesser Conjuration: Water",
            "Minor Conjuration: Water",
            "Greater Summoning: Water",
            "Summoning: Water",
            "Lesser Summoning: Water",
            "Minor Summoning: Water",
            "Elemental: Water",
            "Elementaling: Water",
            "Elementalkin: Water",
        },
        ['AirPetSpell'] = {
            "Air Elemental XXVI",
            "Recruitment of Air",
            "Conscription of Air",
            "Manifestation of Air",
            "Embodiment of Air",
            "Convocation of Air",
            "Shard of Air",
            "Facet of Air",
            "Construct of Air",
            "Aspect of Air",
            "Core of Air",
            "Essence of Air",
            "Child of Wind",
            "Ward of Xegony",
            "Greater Vocaration: Air",
            "Vocarate: Air",
            "Greater Conjuration: Air",
            "Conjuration: Air",
            "Lesser Conjuration: Air",
            "Minor Conjuration: Air",
            "Greater Summoning: Air",
            "Summoning: Air",
            "Lesser Summoning: Air",
            "Minor Summoning: Air",
            "Elemental: Air",
            "Elementaling: Air",
            "Elementalkin: Air",
        },
        ['FirePetSpell'] = {
            "Fire Elemental XXVI",
            "Recruitment of Fire",
            "Conscription of Fire",
            "Manifestation of Fire",
            "Embodiment of Fire",
            "Convocation of Fire",
            "Shard of Fire",
            "Facet of Fire",
            "Construct of Fire",
            "Aspect of Fire",
            "Core of Fire",
            "Essence of Fire",
            "Child of Fire",
            "Child of Ro",
            "Greater Vocaration: Fire",
            "Vocarate: Fire",
            "Greater Conjuration: Fire",
            "Conjuration: Fire",
            "Lesser Conjuration: Fire",
            "Minor Conjuration: Fire",
            "Greater Summoning: Fire",
            "Summoning: Fire",
            "Lesser Summoning: Fire",
            "Minor Summoning: Fire",
            "Elemental: Fire",
            "Elementaling: Fire",
            "Elementalkin: Fire",
        },
        ['AegisBuff'] = {
            ---Pet Aegis Shield Buff (Short Duration)*
            "Auspice of Usira",
            "Auspice of Shadows VII", -- Level 127
            "Aegis of Valorforged",
            "Auspice of Valia",
            "Aegis of Rumblecrush",
            "Auspice of Kildrukaun",
            "Aegis of Orfur",
            "Auspice of Esianti",
            "Aegis of Zeklor",
            "Aegis of Japac",
            "Auspice of Eternity",
            "Aegis of Nefori",
            "Auspice of Shadows",
            "Aegis of Kildrukaun",
            "Aegis of Calliav",
            "Bulwark of Calliav",
            "Protection of Calliav",
            "Guard of Calliav",
            "Ward of Calliav",
        },
        ['PetManaNuke'] = {
            --- PetManaNuke
            "Thaumatize Pet",
        },
        -- - Summoned item Spells
        ['PetArmorSummon'] = {
            -- >=LVL71
            "Grant Arcane Plate",
            "Grant The Alloy's Plate",
            "Grant the Centien's Plate",
            "Grant Ocoenydd's Plate",
            "Grant Wirn's Plate",
            "Grant Thassis' Plate",
            "Grant Frightforged Plate",
            "Grant Manaforged Plate",
            "Grant Spectral Plate",
            "Summon Plate of the Prime",
            "Summon Plate of the Elements",
        },
        ['PetWeaponSummon'] = {
            "Grant Arcane Armaments",
            "Grant Goliath's Armaments",
            "Grant Shak Dathor's Armaments",
            "Grant Yalrek's Armaments",
            "Grant Wirn's Armaments",
            "Grant Thassis' Armaments",
            "Grant Frightforged Armaments",
            "Grant Manaforged Armaments",
            "Grant Spectral Armaments",
            "Summon Ethereal Armaments",
            "Summon Prime Armaments",
            "Summon Elemental Armaments",
        },
        ['PetHeirloomSummon'] = {
            "Grant Arcane Heirlooms",
            "Grant Ankexfen's Heirlooms",
            "Grant the Diabo's Heirlooms",
            "Summon Nastel's Heirlooms",
            "Summon Zabella's Heirlooms",
            "Grant Enibik's Heirlooms",
            "Grant Atleris' Heirlooms",
            "Grant Nint's Heirlooms",
            "Grant Calix's Heirlooms",
            "Grant Ioulin's Heirlooms",
            "Grant Crystasia's Heirlooms",
        },
        ['IceOrbSummon'] = {
            "Grant Frostbound Paradox",
            "Grant Icebound Paradox",
            "Grant Frostrift Paradox",
            "Grant Glacial Paradox",
            "Summon Frigid Paradox",
            "Summon Gelid Paradox",
            "Summon Wintry Paradox",
        },
        ['FireOrbSummon'] = {
            "Summon Orb of Flame XVIII",   -- Level 130
            "Summon Molten Dacite Orb",
            "Summon Molten Komatiite Orb",
            "Summon Firebound Orb",
            "Summon Blazing Orb",
            "Summon: Molten Orb",
            "Summon: Lava Orb",
        },
        ['EarthPetItemSummon'] = {
            "Summon Arcane Servant",
            "Summon Valorous Servant",
            "Summon Forbearing Servant",
            "Summon Imperative Servant",
            "Summon Insurgent Servant",
            "Summon Mutinous Servant",
            "Summon Imperious Servant",
            "Summon Exigent Servant",
        },
        ['FirePetItemSummon'] = {
            "Summon Arcane Minion",
            "Summon Valorous Minion",
            "Summon Forbearing Minion",
            "Summon Imperative Minion",
            "Summon Insurgent Minion",
            "Summon Mutinous Minion",
            "Summon Imperious Minion",
            "Summon Exigent Minion",
        },
        ['ManaRodSummon'] = { -- Level 44 - 105
            --- Single-target only. Mass Transvergence gives a rod to the whole group and
            --- spams "Duplicate items not allowed" on anyone who already has a LORE rod.
            "Modulating Rod",
        },
        ['SelfManaRodSummon'] = {
            ---, - Focuses on self mana rod summon separate from other timers. >95
            "Rod of Shattered Modulation",
            "Rod of Courageous Modulation",
            "Sickle of Umbral Modulation",
            "Wand of Frozen Modulation",
            "Wand of Burning Modulation",
            "Wand of Dark Modulation",
            "Wand of Phantasmal Modulation",
        },
        -- - Debuffs
        ['MaloDebuff'] = {
            -- line < LVL 75 @ LVL75 use the AA
            "Malaise XVI",
            "Malosinera",
            "Malosinetra",
            "Malosinara",
            "Malosinata",
            "Malosenete",
            "Malosenia",
            "Maloseneta",
            "Malosene",
            "Malosenea",
            "Malosinatia",
            "Malosinise",
            "Malosinia",
            "Mala",
            "Malosini",
            "Malosi",
            "Malaisement",
            "Malaise",
        },
        ['SingleCotH'] = {
            "Call of the Hero",
        },
        ['GroupCotH'] = {
            "Call of the Heroes",
        },
    },
    ['HealRotationOrder'] = {

    },
    ['RotationOrder']     = {
        { --Summon pet even when buffs are off on emu
            name = 'PetSummon',
            targetId = function(self) return { mq.TLO.Me.ID(), } end,
            cond = function(self, combat_state)
                return combat_state == "Downtime" and Casting.OkayToPetBuff() and (mq.TLO.Me.Pet.ID() == 0 or Config:GetSetting('DoPocketPet')) and Casting.AmIBuffable()
            end,
        },
        {
            name = 'PetHealSpell',
            state = 1,
            steps = 1,
            doFullRotation = true,
            load_cond = function() return Config:GetSetting('DoPetHealSpell') end,
            targetId = function(self) return mq.TLO.Me.Pet.ID() > 0 and { mq.TLO.Me.Pet.ID(), } or {} end,
            cond = function(self, target) return (mq.TLO.Me.Pet.PctHPs() or 100) < Config:GetSetting('PetHealPct') end,
        },
        {
            name = 'Downtime',
            targetId = function(self) return { mq.TLO.Me.ID(), } end,
            cond = function(self, combat_state)
                return combat_state == "Downtime" and Casting.OkayToBuff() and Casting.AmIBuffable()
            end,
        },
        { --Pet Buffs if we have one, timer because we don't need to constantly check this. Timer lowered for mage due to high volume of actions
            name = 'PetBuff',
            timer = 30,
            targetId = function(self) return mq.TLO.Me.Pet.ID() > 0 and { mq.TLO.Me.Pet.ID(), } or {} end,
            cond = function(self, combat_state)
                return combat_state == "Downtime" and mq.TLO.Me.Pet.ID() > 0 and Casting.OkayToPetBuff()
            end,
        },
        {
            name = 'GroupBuff',
            timer = 60, -- only run every 60 seconds top.
            targetId = function(self)
                return Casting.GetBuffableGroupIDs()
            end,
            cond = function(self, combat_state)
                return combat_state == "Downtime" and Casting.OkayToBuff()
            end,
        },
        { --Mythic Glyph line: which glyph fires (and its trigger) is chosen via GlyphType
            name = 'EmergencyGlyph',
            state = 1,
            steps = 1,
            doFullRotation = true,
            targetId = function(self) return { mq.TLO.Me.ID(), } end,
            cond = function(self, combat_state)
                return Casting.MythicGlyphShouldFire(Config:GetSetting('GlyphType'), combat_state, Config:GetSetting('GlyphHPThreshold'), Config:GetSetting('GlyphManaThreshold'))
            end,
        },
        { --Cauldron tonics, always used on ourselves
            name = 'Tonics',
            state = 1,
            steps = 1,
            doFullRotation = true,
            targetId = function(self) return { mq.TLO.Me.ID(), } end,
            cond = function(self, combat_state)
                return combat_state == "Combat" and
                    (tonicNeeded('HealingTonicPct', mq.TLO.Me.PctHPs()) or tonicNeeded('ClarityTonicPct', mq.TLO.Me.PctMana()))
            end,
        },
        {
            name = 'Burn',
            state = 1,
            steps = 4,
            targetId = function(self) return Targeting.CheckForAutoTargetID() end,
            cond = function(self, combat_state)
                return combat_state == "Combat" and Casting.BurnCheck()
            end,
        },
        {
            name = 'Malo',
            state = 1,
            steps = 1,
            load_cond = function() return Config:GetSetting('DoMalo') or Config:GetSetting('DoAEMalo') end,
            targetId = function(self) return Targeting.CheckForAutoTargetID() end,
            cond = function(self, combat_state)
                return combat_state == "Combat" and Casting.OkayToDebuff()
            end,
        },
        {
            name = 'Combat Pocket Pet',
            state = 1,
            steps = 1,
            load_cond = function() return Config:GetSetting('DoPocketPet') end,
            targetId = function(self) return { mq.TLO.Me.ID(), } end,
            cond = function(self, combat_state)
                return combat_state == "Combat"
            end,
        },
        {
            name = 'DPS PET',
            state = 1,
            steps = 1,
            load_cond = function() return Core.IsModeActive("PetTank") end,
            targetId = function(self) return Targeting.CheckForAutoTargetID() end,
            cond = function(self, combat_state)
                return combat_state == "Combat"
            end,
        },
        {
            name = 'Weaves',
            state = 1,
            steps = 1,
            targetId = function(self) return Targeting.CheckForAutoTargetID() end,
            cond = function(self, combat_state)
                return combat_state == "Combat" and mq.TLO.Me.SpellInCooldown()
            end,
        },
        {
            name = 'DPS(LowLevel)',
            state = 1,
            steps = 1,
            load_cond = function(self) return not self:GetResolvedActionMapItem('ChaoticNuke') end,
            targetId = function(self) return Targeting.CheckForAutoTargetID() end,
            cond = function(self, combat_state)
                return combat_state == "Combat"
            end,
        },
        {
            name = 'DPS',
            state = 1,
            steps = 1,
            load_cond = function(self) return self:GetResolvedActionMapItem('ChaoticNuke') end,
            targetId = function(self) return Targeting.CheckForAutoTargetID() end,
            cond = function(self, combat_state)
                return combat_state == "Combat"
            end,
        },
        {
            name = 'Summon ModRods',
            timer = 120, --this will only be checked once every 2 minutes
            state = 1,
            steps = 2,
            load_cond = function() return Config:GetSetting('SummonModRods') and Core.GetResolvedActionMapItem("ManaRodSummon") end,
            targetId = function(self)
                local groupIds = {}
                if not Core.OnEMU() or mq.TLO.Me.Inventory("MainHand")() then
                    table.insert(groupIds, mq.TLO.Me.ID())
                end
                local count = mq.TLO.Group.Members()
                for i = 1, count do
                    local mainHand = DanNet.query(mq.TLO.Group.Member(i).DisplayName(), "Me.Inventory[MainHand]", 1000)
                    if Core.OnEMU() and (mainHand and mainHand:lower() == "null") then
                        groupIds = {}
                        Logger.log_debug("%s has no weapon equipped, aborting ModRod summon to avoid corpse-looting conflicts.", mq.TLO.Group.Member(i).DisplayName())
                        break
                    else
                        table.insert(groupIds, mq.TLO.Group.Member(i).ID())
                    end
                end
                return groupIds
            end,
            cond = function(self, combat_state)
                local downtime = combat_state == "Downtime" and Casting.OkayToBuff()
                local pct = Config:GetSetting('GroupManaPct')
                local combat = combat_state == "Combat" and Config:GetSetting('CombatModRod') and (mq.TLO.Group.LowMana(pct)() or -1) >= Config:GetSetting('GroupManaCt')
                return downtime or combat
            end,
        },
    },
    -- Really the meat of this class.
    ['HelperFunctions']   = {
        user_tu_spell = function(self, aaName)
            local shroudSpell = self.ResolvedActionMap['ShroudSpell']
            local aaSpell = Casting.GetAASpell(aaName)
            if not shroudSpell or not shroudSpell() or not aaSpell or not aaSpell() or not Casting.CanUseAA(aaName) then return false end
            -- do we need to lookup the spell basename here? I dont think so but if this doesn't fire right take a look.
            if shroudSpell.Level() > aaSpell.Level() then return false end
            return true
        end,
        give_pet_toys = function(self, petId)
            if Config:GetSetting('DoPetWeapons') then
                ClassHelpers(self).summon_pet_toy(self, "Weapon", petId)
            end
            if Config:GetSetting('DoPetArmor') then
                ClassHelpers(self).summon_pet_toy(self, "Armor", petId)
            end
            if Config:GetSetting('DoPetHeirlooms') then
                ClassHelpers(self).summon_pet_toy(self, "Heirloom", petId)
            end
        end,
        handle_pet_toys = function(self)
            if mq.TLO.Me.FreeInventory() < 2 or mq.TLO.Me.Level() < 73 then
                Logger.log_debug("handle_pet_toys() ==> \arFailed your level is below 73 or you dont have inv slots open!")
                return false
            end
            if (mq.TLO.Me.Pet.Equipment("Primary")() or 0) ~= 0 then
                Logger.log_verbose("handle_pet_toys() ==> \arFailed your pet already has weapons!")
                return false
            end

            if mq.TLO.Me.CombatState():lower() ~= "combat" then
                return ClassHelpers(self).give_pet_toys(self, mq.TLO.Me.Pet.ID())
            end
            return false
        end,
        group_toys = function(self)
            -- first Things first see if i can even Make Pet toys. if i am To Low Level or have no Inventory Return
            if mq.TLO.Me.FreeInventory() < 2 or mq.TLO.Me.Level() < 73 then return false end


            -- Check if the Groups pet need toys by checking if the pet has weapons.
            -- If they Are Not a Mage - Also Give them Armor
            for i = 1, mq.TLO.Group.Members() do
                local member = mq.TLO.Group.Member(i)
                if member and member() and (member.Pet.ID() or 0) > 0 and (member.Pet.Equipment("primary")() or 0) == 0 then
                    if mq.TLO.Me.CombatState():lower() ~= "combat" then
                        ClassHelpers(self).give_pet_toys(self, member.Pet.ID())
                    end
                end
            end
        end,
        finish_pet_toy = function(self, type, targetId)
            targetId = targetId or mq.TLO.Me.Pet.ID()
            if not targetId or targetId == 0 then return false end

            mq.delay("5s", function() return (mq.TLO.Cursor.ID() or 0) > 0 end)
            if (mq.TLO.Cursor.ID() or 0) == 0 then
                Logger.log_debug("finish_pet_toy() ==> No summoned toy pack found on cursor.")
                return false
            end

            -- Make a top-level inventory slot available for the summoned toy pack.
            -- If we temporarily move a top-level item/bag, track it and try to restore it later.
            local movedFromTopSlot = nil
            local movedItemName = nil

            local function findOpenTopSlot()
                for i = 1, 10 do
                    if mq.TLO.InvSlot("pack" .. tostring(i)).Item.Container() == nil
                        and mq.TLO.InvSlot("pack" .. tostring(i)).Item.ID() == nil then
                        return i
                    end
                end
                return 0
            end

            local openSlot = findOpenTopSlot()

            if openSlot == 0 then
                local slotTargets = { 23, 24, 25, 26, 27, 28, 29, 30, 31, 32 }

                for _, slot in ipairs(slotTargets) do
                    if openSlot ~= 0 then break end

                    local itemId = mq.TLO.Me.Inventory(tostring(slot)).ID()
                    if itemId and itemId ~= 0 then
                        movedFromTopSlot = slot
                        movedItemName = mq.TLO.Me.Inventory(tostring(slot)).Name()

                        Core.DoCmd("/itemnotify %d leftmouseup", slot)
                        mq.delay("1s", function() return (mq.TLO.Cursor.ID() or 0) > 0 end)

                        if (mq.TLO.Cursor.ID() or 0) > 0 then
                            for bagSlot = 23, 32 do
                                if (mq.TLO.Cursor.ID() or 0) == 0 then break end
                                Core.DoCmd("/ctrl /itemnotify %d leftmouseup", bagSlot)
                                mq.delay(100)
                            end
                        end

                        openSlot = findOpenTopSlot()

                        if openSlot == 0 then
                            -- We did not successfully make room with this item; do not try restoring it later.
                            movedFromTopSlot = nil
                            movedItemName = nil
                        end
                    end
                end
            end

            if openSlot == 0 then
                Logger.log_error("finish_pet_toy() ==> Failed to make an open top-level inventory slot.")
                return false
            end

            local packName = string.format("pack%d", openSlot)

            while mq.TLO.Cursor.ID() do
                Core.DoCmd("/shiftkey /itemnotify %s leftmouseup", packName)
                mq.delay("1s", function() return mq.TLO.Cursor.ID() == nil end)
            end

            while mq.TLO.InvSlot(packName).Item.Name()
                and string.find(mq.TLO.InvSlot(packName).Item.Name(), "Folded Pack") ~= nil do
                Core.DoCmd("/nomodkey /itemnotify %s rightmouseup", packName)
                mq.delay("5s", function() return (mq.TLO.Cursor.ID() or 0) > 0 end)

                while mq.TLO.Cursor.ID() do
                    Core.DoCmd("/nomodkey /itemnotify %s leftmouseup", packName)
                    mq.delay("1s", function() return mq.TLO.Cursor.ID() == nil end)
                end
            end

            Core.DoCmd("/nomodkey /itemnotify %s rightmouseup", packName)
            mq.delay("1s")

            if type == "Armor" or type == "Heirloom" then
                for i = 1, mq.TLO.InvSlot(packName).Item.Container() do
                    if mq.TLO.InvSlot(packName).Item.Item(i).Name() ~= nil then
                        ItemManager.GiveTo(targetId, mq.TLO.InvSlot(packName).Item.Item(i).Name(), 1)
                    end
                end
            else
                local itemsToGive = { 2, 4 }
                if Core.IsModeActive("PetTank") then
                    itemsToGive = { 7, 8 }
                end

                for _, i in ipairs(itemsToGive) do
                    if mq.TLO.InvSlot(packName).Item.Item(i).Name() ~= nil then
                        ItemManager.GiveTo(targetId, mq.TLO.InvSlot(packName).Item.Item(i).Name(), 1)
                    end
                end
            end

            if mq.TLO.InvSlot(packName).Item.ID() ~= nil then
                Core.DoCmd("/nomodkey /itemnotify %s leftmouseup", packName)
                mq.delay("5s", function() return mq.TLO.Cursor.ID() ~= nil end)

                if mq.TLO.Cursor.ID() and mq.TLO.Cursor.NoRent() then
                    Core.DoCmd("/destroy")
                    mq.delay(30, function() return mq.TLO.Cursor.ID() == nil end)
                end
            end

            -- Restore the exact top-level item/bag we moved to make room for the temporary toy pack.
            -- Do not use FindItem here; duplicate bag names can restore the wrong item.
            if movedFromTopSlot and movedItemName and (mq.TLO.Cursor.ID() or 0) == 0 then
                local restored = false

                for bagSlot = 23, 32 do
                    if restored then break end

                    local bag = mq.TLO.Me.Inventory(tostring(bagSlot))
                    if bag and bag.Container() then
                        for itemSlot = 1, bag.Container() do
                            local item = bag.Item(itemSlot)
                            if item and item.Name() == movedItemName then
                                Core.DoCmd("/itemnotify in pack%d %d leftmouseup", bagSlot - 22, itemSlot)
                                mq.delay("1s", function() return (mq.TLO.Cursor.ID() or 0) > 0 end)

                                if (mq.TLO.Cursor.ID() or 0) > 0 then
                                    Core.DoCmd("/itemnotify %d leftmouseup", movedFromTopSlot)
                                    mq.delay("1s", function() return mq.TLO.Cursor.ID() == nil end)
                                    restored = true
                                end

                                break
                            end
                        end
                    end
                end

                if not restored then
                    Logger.log_debug("finish_pet_toy() ==> Could not restore '%s' to top slot %d.", movedItemName, movedFromTopSlot)
                end
            end

            return true
        end,

        summon_pet_toy = function(self, type, targetId)
            local petToyResolvedSpell = self.ResolvedActionMap[string.format("Pet%sSummon", type)]

            if not petToyResolvedSpell or not petToyResolvedSpell() then
                Logger.log_super_verbose("summon_pet_toy() ==> \arFailed to resolve Pet%sSummon item type!", type)
                return false
            end

            if mq.TLO.Me.Level() < petToyResolvedSpell.Level() then
                Logger.log_super_verbose("summon_pet_toy() ==> \arFailed your level is below the pet toy spell(%s) level: %d!", petToyResolvedSpell.RankName(),
                    petToyResolvedSpell.Level())
                return false
            end

            -- Do not require the toy spell to already be memorized.
            -- Casting.UseSpell() is allowed to handle memorizing/casting, like normal pet summon does.
            -- find a slot for the item
            -- ensure pack is present in bottom-right slot
if tostring(mq.TLO.Me.Inventory('32').ID() or "") ~= '177689' then
    print('\ayYou need to place the Weapon Pack in the bottom right slot of your inventory')
    print('\aySorry for the mess about to be made of your inventory')
    if mq.TLO.Lua.Script('cauldron').Status() == "RUNNING" then
        mq.cmd('/lua pause cauldron')
    end
    mq.delay(2000)
    mq.cmd('/itemnotify 32 leftmouseup')
    if mq.TLO.Window("QuantityWnd").Open() then
                    mq.TLO.Window("QuantityWnd").Child("QTYW_Accept_Button").LeftMouseUp()
    end

    local slotTargets = {23, 24, 25, 26, 27, 28, 29, 30, 31}
    local maxAttempts = 20
    local attempts = 0

    -- Try clicking the slots in cycles until cursor is clear or we hit attempts limit
    while (mq.TLO.Cursor.ID() or 0) > 0 and attempts < maxAttempts do
        for _, slot in ipairs(slotTargets) do
            if (mq.TLO.Cursor.ID() or 0) == 0 then break end
            mq.cmd(string.format('/ctrl /itemnotify %d leftmouseup', slot))
            mq.delay(50) -- small delay between clicks
        end
        attempts = attempts + 1
    end

    if mq.TLO.Lua.Script('cauldron').Status() == "PAUSED" then
        mq.cmd('/lua pause cauldron')
    end

    if (mq.TLO.Cursor.ID() or 0) > 0 then
        Logger.log_error("summon_pet_toy(): cursor did not clear after attempting to place weapon pack (attempts=%d).", attempts)
        -- optional: try to safe-dump the cursor somewhere predictable or return false
        return false
    end
end
            local openSlot = 0
            for i = 1, 10 do
                if mq.TLO.InvSlot("pack" .. tostring(i)).Item.Container() == nil and mq.TLO.InvSlot("pack" .. tostring(i)).Item.ID() == nil then
                    openSlot = i
                    break
                end
            end

            if openSlot == 0 then
                Logger.log_super_verbose("summon_pet_toy() ==> \arFailed to find open top level inv slot!", openSlot)
                return
            end

            Logger.log_super_verbose("summon_pet_toy() ==> \agUsing PackID=%d", openSlot)

            Casting.UseSpell(petToyResolvedSpell.RankName(), mq.TLO.Me.ID(), Targeting.GetXTHaterCount() == 0)

            mq.delay("5s", function() return (mq.TLO.Cursor.ID() or 0) > 0 end)

            if (mq.TLO.Cursor.ID() or 0) == 0 then return false end

            local packName = string.format("pack%d", openSlot)

            while mq.TLO.Cursor.ID() do
                Core.DoCmd("/shiftkey /itemnotify %s leftmouseup", packName)
                mq.delay("1s", function() return mq.TLO.Cursor.ID() == nil end)
            end

            -- What happens if the bag is a Folded Pack
            while string.find(mq.TLO.InvSlot(packName).Item.Name(), "Folded Pack") ~= nil do
                Core.DoCmd("/nomodkey /itemnotify %s rightmouseup", packName)
                -- Folded backs end up on our cursor.
                mq.delay("5s", function() return (mq.TLO.Cursor.ID() or 0) > 0 end)
                -- Drop the unfolded pack back in our inventory
                while mq.TLO.Cursor.ID() do
                    Core.DoCmd("/nomodkey /itemnotify %s leftmouseup", packName)
                    mq.delay("1s", function() return mq.TLO.Cursor.ID() == nil end)
                end
            end

            -- Hand Toy off to the Pet
            -- Open our pack
            Core.DoCmd("/nomodkey /itemnotify %s rightmouseup", packName)

            -- TODO: Need a condition to check if the pack window has opened
            mq.delay("1s")

            if type == "Armor" or type == "Heirloom" then
                -- Loop through each item in our bag and give it to the pet
                for i = 1, mq.TLO.InvSlot(packName).Item.Container() do
                    if mq.TLO.InvSlot(packName).Item.Item(i).Name() ~= nil then
                        ItemManager.GiveTo(targetId, mq.TLO.InvSlot(packName).Item.Item(i).Name(), 1)
                    end
                end
            else
                -- Must be a weapon
                -- Hand Weapons off to the pet
                local itemsToGive = { 2, 4, }
                if Core.IsModeActive("PetTank") then
                    -- If we're pet tanking, give the pet the hate swords in bag slots
                    -- 7 and 8. At higher levels this only ends up with one aggro swords
                    -- so perhaps there's a way of generalizing later.
                    itemsToGive = { 7, 8, }
                end

                for _, i in ipairs(itemsToGive) do
                    Logger.log_debug("Item Name %s", mq.TLO.InvSlot(packName).Item.Item(i).Name())
                    ItemManager.GiveTo(targetId, mq.TLO.InvSlot(packName).Item.Item(i).Name(), 1)
                end
            end

            -- Delete the satchel if it's still there
            if mq.TLO.InvSlot(packName).Item.ID() ~= nil then
                Core.DoCmd("/nomodkey /itemnotify %s leftmouseup", packName)
                mq.delay("5s", function() return mq.TLO.Cursor.ID() ~= nil end)

                -- Just double check and make sure it's a temporary
                if mq.TLO.Cursor.ID() and mq.TLO.Cursor.NoRent() then
                    Core.DoCmd("/destroy")
                    mq.delay(30, function() return mq.TLO.Cursor.ID() == nil end)
                end
            end
        end,
        summon_pet = function(self)
            local petSpellVar = string.format("%sPetSpell", self.ClassConfig.DefaultConfig.PetType.ComboOptions[Config:GetSetting('PetType')])
            local resolvedPetSpell = self.ResolvedActionMap[petSpellVar]

            if not resolvedPetSpell then
                Logger.log_debug("No valid pet spell found for type: %s", petSpellVar)
                return false
            end

            if mq.TLO.FindItemCount("Malachite")() > 0 then
                useMinionEmblem(resolvedPetSpell)
                return Casting.UseSpell(resolvedPetSpell.RankName(), mq.TLO.Me.ID(), self.CombatState == "Downtime")
            else
                Logger.log_error("\ayYou don't have \agMalachite\ay. And you call yourself a mage?")
                return false
            end
        end,
        pet_management = function(self)
            if not Config:GetSetting('DoPet') or (Casting.CanUseAA("Companion's Suspension") and not Casting.AAReady("Companion's Suspension")) then
                return false
            end

            -- Low Level Check - In 2 cases You're too lowlevel to Know Suspend companion and have no pet or You've Turned off Usepocket pet.
            if mq.TLO.Me.Pet.ID() == 0 and (not Casting.CanUseAA("Companion's Suspension") or not Config:GetSetting('DoPocketPet')) then
                if not ClassHelpers(self).summon_pet(self) then
                    Logger.log_debug("\arPetManagement - Case 0 -> Summon Failed")
                    return false
                end
            end

            -- Pocket Pet Stuff Begins. -  Added Check for DoPocketPet to be Positive Rather than Assuming
            if Config:GetSetting('DoPocketPet') then
                if self.TempSettings.PocketPet and mq.TLO.Me.Pet.ID() == 0 and Targeting.GetXTHaterCount() > 0 then
                    Casting.UseAA("Companion's Suspension", 0)
                    self.TempSettings.PocketPet = false
                    return true
                end

                -- Case 1 - No pocket pet and no pet up
                if not self.TempSettings.PocketPet and mq.TLO.Me.Pet.ID() == 0 and Targeting.GetXTHaterCount() == 0 then
                    Logger.log_debug("\ayPetManagement - Case 1 no Pocket Pet and no Pet")
                    if not ClassHelpers(self).summon_pet(self) then
                        Logger.log_debug("\arPetManagement - Case 1 -> Summon Failed")
                        return false
                    end

                    if Casting.AARank("Companion's Suspension") > 2 then
                        -- Need to buff
                        local resolvedPetHasteSpell = self.ResolvedActionMap["PetHaste"]
                        Casting.UseSpell(resolvedPetHasteSpell.RankName(), mq.TLO.Me.Pet.ID(), true)
                        local resolvedPetBuffSpell = self.ResolvedActionMap["PetIceFlame"]
                        Casting.UseSpell(resolvedPetBuffSpell.RankName(), mq.TLO.Me.Pet.ID(), true)
                        if mq.TLO.Me.Pet.ID() then
                            ClassHelpers(self).handle_pet_toys(self)
                        end
                        Casting.UseAA("Companion's Suspension", 0)
                        self.TempSettings.PocketPet = true
                    end

                    return true
                end
            end
            -- Case 2 - No pocket pet and pet up
            if not self.TempSettings.PocketPet and (mq.TLO.Me.Pet.ID() or 0) > 0 and Targeting.GetXTHaterCount() == 0 then
                Logger.log_debug("\ayPetManagement - Case 2 no Pocket Pet But Pet is up - pocketing")
                Casting.UseAA("Companion's Suspension", 0)
                if (mq.TLO.Me.Pet.ID() or 0) == 0 then
                    if not ClassHelpers(self).summon_pet(self) then
                        Logger.log_debug("\arPetManagement - Case 2 -> Summon Failed")
                        return false
                    end
                end
                self.TempSettings.PocketPet = true

                return true
            end

            -- Case 3 - Pocket Pet and no pet up
            if self.TempSettings.PocketPet and (mq.TLO.Me.Pet.ID() or 0) == 0 and Targeting.GetXTHaterCount() == 0 then
                Logger.log_debug("\ayPetManagement - Case 3 Pocket Pet But No Pet is up")
                if not ClassHelpers(self).summon_pet(self) then
                    Logger.log_debug("\arPetManagement - Case 3 -> Summon Failed")
                    return false
                end

                return true
            end

            return true
        end,
        HandleItemSummon = function(self, itemSource, scope) --scope: "personal" or "group" summons
            if not itemSource and itemSource() then return false end
            if not scope then return false end

            mq.delay("2s", function() return mq.TLO.Cursor() ~= nil and mq.TLO.Cursor.ID() == mq.TLO.Spell(itemSource).RankName.Base(1)() or false end)

            if not mq.TLO.Cursor() then
                Logger.log_debug("No valid item found on cursor, item handling aborted.")
                return false
            end

            Logger.log_info("Sending the %s to our bags.", mq.TLO.Cursor())

            if scope == "group" then
                local delay = Config:GetSetting('AIGroupDelay')
                Comms.PrintGroupMessage("%s summoned, issuing autoinventory command momentarily.", mq.TLO.Cursor())
                mq.delay(delay)
                Core.DoGroupOrRaidCmd("/autoinventory")
            elseif scope == "personal" then
                local delay = Config:GetSetting('AISelfDelay')
                mq.delay(delay)
                Core.DoCmd("/autoinventory")
            else
                Logger.log_debug("Invalid scope sent: (%s). Item handling aborted.", scope)
                return false
            end
        end,
    },
    ['Rotations']         = {
        ['PetSummon'] = {
            {
                name = "Pet Summon",
                type = "CustomFunc",
                active_cond = function(self)
                    return mq.TLO.Me.Pet.ID() > 0
                end,
                cond = function(self)
                    if self.TempSettings.PocketPet == nil then self.TempSettings.PocketPet = false end
                    return mq.TLO.Me.Pet.ID() == 0 and Config:GetSetting('DoPet')
                end,
                custom_func = function(self) return ClassHelpers(self).summon_pet(self) end,
                post_activate = function(self, _, success)
                    if success and mq.TLO.Me.Pet.ID() > 0 then
                        mq.delay(50) -- slight delay to prevent chat bug with command issue
                        self:SetPetHold()
                    end
                end,
            },
            {
                name = "Store Pocket Pet",
                type = "CustomFunc",
                active_cond = function(self)
                    return self.TempSettings.PocketPet == true
                end,
                cond = function(self)
                    if self.TempSettings.PocketPet == nil then self.TempSettings.PocketPet = false end
                    return not self.TempSettings.PocketPet and Config:GetSetting('DoPocketPet')
                end,
                custom_func = function(self) return ClassHelpers(self).pet_management(self) end,
            },

        },
        ['PetHealSpell'] = {
            {
                name = "PetHealSpell",
                type = "Spell",
            },
        },
        ['PetBuff'] = {
            {
                name = "HandlePetToys",
                type = "CustomFunc",
                custom_func = function(self)
                    if not Config:GetSetting("DoPetWeapons") and not Config:GetSetting("DoPetArmor") and not Config:GetSetting("DoPetHeirlooms") then return false end
                    return ClassHelpers(self).handle_pet_toys and ClassHelpers(self).handle_pet_toys(self) or false
                end,
            },
            {
                name = "PetIceFlame",
                type = "Spell",
                active_cond = function(self, spell)
                    return mq.TLO.Me.PetBuff(spell.RankName.Name())() ~= nil or mq.TLO.Me.PetBuff(spell.Name())() ~= nil
                end,
                cond = function(self, spell)
                    return Casting.PetBuffCheck(spell)
                end,
            },
            {
                name = "PetHaste",
                type = "Spell",
                active_cond = function(self, spell)
                    return mq.TLO.Me.PetBuff(spell.RankName.Name())() ~= nil or mq.TLO.Me.PetBuff(spell.Name())() ~= nil
                end,
                cond = function(self, spell)
                    return Casting.PetBuffCheck(spell, nil, true)
                end,
            },
            {
                name = "PetManaConv",
                type = "Spell",
                cond = function(self, spell)
                    return Casting.SelfBuffCheck(spell)
                end,
            },
            {
                name = "Epic",
                type = "Item",
                cond = function(self, itemName)
                    if mq.TLO.Me.Pet.ID() == 0 then return false end
                    return Casting.PetBuffItemCheck(itemName)
                end,
            },
            {
                name = "Second Wind Ward",
                type = "AA",
                cond = function(self, aaName)
                    return Casting.PetBuffAACheck(aaName)
                end,
            },
            {
                name = "Host in the Shell",
                type = "AA",
                cond = function(self, aaName)
                    return Casting.PetBuffAACheck(aaName)
                end,
            },
            {
                name = "Companion's Aegis",
                type = "AA",
                cond = function(self, aaName)
                    return Casting.PetBuffAACheck(aaName)
                end,
            },
            {
                name = "Companion's Intervening Divine Aura",
                type = "AA",
                cond = function(self, aaName)
                    return Casting.PetBuffAACheck(aaName)
                end,
            },
        },
        ['Combat Pocket Pet'] = {
            {
                name = "Engage Pocket Pet",
                type = "CustomFunc",
                active_cond = function(self)
                    return self.TempSettings.PocketPet == true and mq.TLO.Me.Pet.ID() == 0
                end,
                cond = function(self)
                    if self.TempSettings.PocketPet == nil then self.TempSettings.PocketPet = false end
                    return self.TempSettings.PocketPet and mq.TLO.Me.Pet.ID() == 0 and Targeting.GetXTHaterCount() > 0
                end,
                custom_func = function(self)
                    Logger.log_info("\atPocketPet: \arNo pet while in combat! \agPulling out pocket pet")
                    Casting.UseAA("Companion's Suspension", mq.TLO.Me.ID())
                    self.TempSettings.PocketPet = false

                    return true
                end,
            },
        },
        ['EmergencyGlyph'] = {
            { --Mythic Glyph line: expendable AA, re-purchased automatically with AA points when consumed. Which glyph fires is chosen via GlyphType.
                name = "MythicGlyph",
                type = "CustomFunc",
                cond = function(self, combat_state)
                    return Casting.MythicGlyphShouldFire(Config:GetSetting('GlyphType'), combat_state, Config:GetSetting('GlyphHPThreshold'), Config:GetSetting('GlyphManaThreshold'))
                end,
                custom_func = function(self)
                    return Casting.UseMythicGlyph(Config:GetSetting('GlyphType'), mq.TLO.Me.ID(), Config:GetSetting('GlyphHPThreshold'), Config:GetSetting('GlyphManaThreshold'))
                end,
            },
        },
        ['Burn'] = {
            {
                name = "EarthPetItemUse",
                type = "CustomFunc",
                cond = function(self)
                    local spell = self.ResolvedActionMap['EarthPetItemSummon']
                    return findSummonedItem("EarthPetItemSummon", spell and spell.RankName.Base(1)(), "Servant") ~= nil
                end,
                custom_func = function(self)
                    local spell = self.ResolvedActionMap['EarthPetItemSummon']
                    local invItem = findSummonedItem("EarthPetItemSummon", spell and spell.RankName.Base(1)(), "Servant")
                    if not invItem then return false end
                    return Casting.UseItem(invItem.Name(), Globals.AutoTargetID)
                end,
            },
            {
                name = "FirePetItemUse",
                type = "CustomFunc",
                cond = function(self)
                    local spell = self.ResolvedActionMap['FirePetItemSummon']
                    return findSummonedItem("FirePetItemSummon", spell and spell.RankName.Base(1)(), "Minion") ~= nil
                end,
                custom_func = function(self)
                    local spell = self.ResolvedActionMap['FirePetItemSummon']
                    local invItem = findSummonedItem("FirePetItemSummon", spell and spell.RankName.Base(1)(), "Minion")
                    if not invItem then return false end
                    return Casting.UseItem(invItem.Name(), Globals.AutoTargetID)
                end,
            },
            { --Chest Click, name function stops errors in rotation window when slot is empty
                name_func = function() return mq.TLO.Me.Inventory("Chest").Name() or "ChestClick(Missing)" end,
                type = "Item",
                cond = function(self, itemName, target)
                    if not Config:GetSetting('DoChestClick') or not Casting.ItemHasClicky(itemName) then return false end
                    return Casting.SelfBuffItemCheck(itemName)
                end,
            },
            {
                name = "AllianceBuff",
                type = "Spell",
                cond = function(self, spell, target)
                    return Globals.AutoTargetIsNamed and not Casting.TargetHasBuff(spell) and
                        Config:GetSetting('DoAlliance') and Casting.CanAlliance()
                end,
            },
            {
                name = "Companion's Fury",
                type = "AA",
            },
            {
                name = "Host of the Elements",
                type = "AA",
            },
            {
                name = "Spire of Elements",
                type = "AA",
            },
            {
                name = "Heart of Skyfire",
                type = "AA",
            },
            {
                name = "Focus of Arcanum",
                type = "AA",
            },
            {
                name = "Improved Twincast",
                type = "AA",
                cond = function(self)
                    return not mq.TLO.Me.Buff("Twincast")()
                end,
            },
            {
                name = "Servant of Ro",
                type = "AA",
            },
        },
        ['DPS PET'] = {
            {
                name = "OowRobeName",
                type = "CustomFunc",
                custom_func = function(self)
                    if not Core.IsModeActive("PetTank") then return end
                    local oowItems = { 'Glyphwielder\'s Tunic of the Summoner', 'Runemaster\'s Robe', }
                    for _, item in ipairs(oowItems) do
                        if mq.TLO.FindItemCount(item)() == 1 then
                            self.TempSettings.OowRobeBase = item
                            return Casting.UseItem(item, mq.TLO.Me.ID())
                        end
                    end

                    return false
                end,
            },
            {
                name = "PetStanceSpell",
                type = "Spell",
                cond = function(self, spell)
                    return Core.IsModeActive("PetTank") and self.TempSettings.OowRobeBase ~= nil and Core.IsModeActive("PetTank") and
                        Casting.PetBuffCheck(spell) and mq.TLO.Me.Pet.PctHPs() <= 95 and
                        (mq.TLO.Me.PetBuff(mq.TLO.Spell(self.TempSettings.OowRobeBase).RankName.Base(1)() or "").ID()) or 0 == 0
                end,
            },
            {
                name = "SurgeDS1",
                type = "Spell",
                cond = function(self, spell)
                    return Casting.PetBuffCheck(spell)
                end,
            },
            {
                name = "SurgeDS2",
                type = "Spell",
                cond = function(self, spell)
                    return Casting.PetBuffCheck(spell)
                end,
            },
            {
                name = "ShortDurDmgShield",
                type = "Spell",
                cond = function(self, spell)
                    return Casting.PetBuffCheck(spell)
                end,
            },
            {
                name = "FireShroud",
                type = "Spell",
                cond = function(self, spell)
                    return Casting.PetBuffCheck(spell)
                end,
            },
        },
        ['Tonics'] = { -- these share a cooldown, so healing comes first
            {
                name = "Summoned: Arame's Tonic of Healing",
                type = "Item",
                cond = function(self, itemName)
                    return tonicNeeded('HealingTonicPct', mq.TLO.Me.PctHPs()) and Casting.ItemReady(itemName)
                end,
            },
            {
                name = "Summoned: Nori's Tonic of Clarity",
                type = "Item",
                cond = function(self, itemName)
                    return tonicNeeded('ClarityTonicPct', mq.TLO.Me.PctMana()) and Casting.ItemReady(itemName)
                end,
            },
        },
        ['Weaves'] = {
            {
                name = LIGHTNING_ROD,
                type = "Item",
                cond = function(self, itemName)
                    return Config:GetSetting('DoLightningRod') and Casting.ItemReady(itemName) and okToUseLightningRod()
                end,
            },
            {
                name = "Force of Elements",
                type = "AA",
                cond = function(self, aaName)
                    return Config:GetSetting('DoForce')
                end,
            },
            {
                name = "FireOrbItem",
                type = "CustomFunc",
                custom_func = function(self)
                    local spell = self.ResolvedActionMap['FireOrbSummon']
                    local invItem = findSummonedItem("FireOrbSummon", spell and spell.RankName.Base(1)())
                    if not invItem then return false end
                    return Casting.UseItem(invItem.Name(), Globals.AutoTargetID)
                end,
            },
        },
        ['DPS'] = {
            {
                name = "SwarmPet",
                type = "Spell",
                cond = function(self, spell)
                    return Casting.OkayToNuke()
                end,
            },
            {
                name = "ChaoticNuke",
                type = "Spell",
                cond = function(self, _)
                    return Casting.OkayToNuke()
                end,
            },
            {
                name = "SpearNuke",
                type = "Spell",
                cond = function(self, spell)
                    return Casting.OkayToNuke()
                end,
            },
            {
                name = "VolleyNuke",
                type = "Spell",
                cond = function(self, spell)
                    return Casting.OkayToNuke()
                end,
            },
            {
                name = "Turn Summoned",
                type = "AA",
                cond = function(self, aaName, target)
                    return Targeting.TargetBodyIs(target, "Undead Pet") and Targeting.AggroCheckOkay()
                end,
            },
            {
                name = "TwinCast",
                type = "Spell",
                cond = function(self, spell) return not mq.TLO.Me.Buff("Twincast")() end,
            },
            --   {
            --       name = "AllianceBuff",
            --       type = "Spell",
            --      cond = function(self, spell, target)
            --           return Globals.AutoTargetIsNamed and not Casting.TargetHasBuff(spell) and
            --               Config:GetSetting('DoAlliance') and Casting.CanAlliance()
            --       end,
            --    },
        },
        ['DPS(LowLevel)'] = {
            {
                name = "BigFireDD",
                type = "Spell",
                cond = function(self, spell, target)
                    if Config:GetSetting('ElementChoice') ~= 1 then return false end
                    return Casting.OkayToNuke() and Targeting.MobNotLowHP(target)
                end,
            },
            {
                name = "FireDD",
                type = "Spell",
                cond = function(self, spell, target)
                    if Config:GetSetting('ElementChoice') ~= 1 then return false end
                    return Casting.OkayToNuke()
                end,
            },
            {
                name = "MagicDD",
                type = "Spell",
                cond = function(self, spell, target)
                    if Config:GetSetting('ElementChoice') ~= 2 then return false end
                    return Casting.OkayToNuke()
                end,
            },
            {
                name = "Turn Summoned",
                type = "AA",
                cond = function(self, aaName, target)
                    return Targeting.TargetBodyIs(target, "Undead Pet") and Targeting.AggroCheckOkay()
                end,
            },
        },
        ['Malo'] = {
            {
                name = "Malaise",
                type = "AA",
                cond = function(self, aaName, target)
                    return Casting.DetAACheck(aaName)
                end,
            },
            {
                name = "MaloDebuff",
                type = "Spell",
                cond = function(self, spell, target)
                    if Casting.CanUseAA("Malaise") then return false end
                    return Casting.DetSpellCheck(spell)
                end,
            },
            {
                name = "Wind of Malaise",
                type = "AA",
                cond = function(self, aaName, target)
                    if not Config:GetSetting('DoAEMalo') then return false end
                    return Casting.DetAACheck(aaName)
                end,
            },
        },
        ['GroupBuff'] = {
            {
                name = "LongDurDmgShield",
                type = "Spell",
                active_cond = function(self, spell)
                    return Casting.IHaveBuff(spell)
                end,
                cond = function(self, spell, target)
                    return Casting.GroupBuffCheck(spell, target)
                end,
            },
            {
                name = "HandleGroupToys",
                type = "CustomFunc",
                custom_func = function(self)
                    return ClassHelpers(self).group_toys and ClassHelpers(self).group_toys(self) or false
                end,
            },
        },
        ['Downtime'] = {
            {
                name = "Elemental Conversion",
                type = "AA",
                cond = function(self, aaName)
                    return mq.TLO.Me.PctMana() <= Config:GetSetting('GatherManaPct') and mq.TLO.Me.Pet.ID() > 0
                end,
            },
            {
                name = "Forceful Rejuvenation",
                type = "AA",
                cond = function(self, aaName)
                    return mq.TLO.Me.PctMana() <= Config:GetSetting('GatherManaPct') and not mq.TLO.Me.SpellReady(self.ResolvedActionMap['GatherMana'] or "")() and
                        mq.TLO.Me.Pet.ID() > 0
                end,
            },
            {
                name = "GatherMana",
                type = "Spell",
                cond = function(self, spell)
                    return spell and spell() and mq.TLO.Me.PctMana() <= Config:GetSetting('GatherManaPct') and Casting.CastReady(spell)
                end,
            },
            {
                name = "ManaRegenBuff",
                type = "Spell",
                cond = function(self, spell)
                    return Casting.SelfBuffCheck(spell)
                end,
            },
            {
                name = "SelfShield",
                type = "Spell",
                cond = function(self, spell)
                    return Casting.SelfBuffCheck(spell)
                end,
            },
            {
                name = "Thaumaturge's Unity",
                type = "AA",
                cond = function(self, aaName)
                    return Casting.SelfBuffAACheck(aaName)
                end,
            },
            {
                name = "PetAura",
                type = "Spell",
                active_cond = function(self, spell)
                    return Casting.AuraActiveByName(spell.BaseName()) ~= nil
                end,
                cond = function(self, spell)
                    return not Casting.AuraActiveByName(spell.BaseName())
                end,
            },
            {
                name = "FireOrbSummon",
                type = "Spell",
                cond = function(self, spell)
                    if not spell() then return false end
                    local myId = Casting.GetUseableSpellId(spell) -- Adjust for possible unsubbed accounts
                    local baseItem = mq.TLO.Spell(myId).Base(1)() or 0
                    return baseItem > 0 and findSummonedItem("FireOrbSummon", baseItem) == nil
                end,
                post_activate = function(self, spell, success)
                    if success then
                        Core.SafeCallFunc("Autoinventory", ClassHelpers(self).HandleItemSummon, self, spell, "personal")
                    end
                end,
            },
            {
                name = "EarthPetItemSummon",
                type = "Spell",
                cond = function(self, spell)
                    if not spell() then return false end
                    local myId = Casting.GetUseableSpellId(spell) -- Adjust for possible unsubbed accounts
                    local baseItem = mq.TLO.Spell(myId).Base(1)() or 0
                    return baseItem > 0 and findSummonedItem("EarthPetItemSummon", baseItem, "Servant") == nil
                end,
                post_activate = function(self, spell, success)
                    if success then
                        Core.SafeCallFunc("Autoinventory", ClassHelpers(self).HandleItemSummon, self, spell, "personal")
                    end
                end,
            },
            {
                name = "FirePetItemSummon",
                type = "Spell",
                cond = function(self, spell)
                    if not spell() then return false end
                    local myId = Casting.GetUseableSpellId(spell) -- Adjust for possible unsubbed accounts
                    local baseItem = mq.TLO.Spell(myId).Base(1)() or 0
                    return baseItem > 0 and findSummonedItem("FirePetItemSummon", baseItem, "Minion") == nil
                end,
                post_activate = function(self, spell, success)
                    if success then
                        Core.SafeCallFunc("Autoinventory", ClassHelpers(self).HandleItemSummon, self, spell, "personal")
                    end
                end,
            },
            {
                name = "Elemental Form",
                type = "AA",
                cond = function(self, aaName)
                    return Casting.SelfBuffAACheck(aaName)
                end,
            },
            {
                name = "Fire Core",
                type = "AA",
                cond = function(self, aaName)
                    return Casting.SelfBuffAACheck(aaName)
                end,
            },

        },
        ['Summon ModRods'] = {
            {
                name = "Summon Modulation Shard",
                type = "AA",
                cond = function(self, aaName, target)
                    if not Config:GetSetting('SummonModRods') or not Casting.CanUseAA(aaName) or not Targeting.TargetIsACaster(target) then return false end
                    if (mq.TLO.Cursor.ID() or 0) ~= 0 then return false end
                    local modRodItem = mq.TLO.Spell(aaName).RankName.Base(1)()
                    -- Only cast if this target does not already have a rod/shard
                    return targetNeedsModRod(target, modRodItem)
                end,
                post_activate = function(self, aaName, success)
                    if success then
                        -- "group" (not "personal"): target can be any group caster, and the
                        -- summoned item lands on THEIR cursor, not necessarily ours.
                        Core.SafeCallFunc("Autoinventory", ClassHelpers(self).HandleItemSummon, self, aaName, "group")
                    end
                end,
            },
            {
                name = "ManaRodSummon",
                type = "Spell",
                cond = function(self, spell, target)
                    if not spell() then return false end
                    if Casting.CanUseAA("Summon Modulation Shard") or not Config:GetSetting('SummonModRods') or not Targeting.TargetIsACaster(target) then return false end
                    local spellName = spell.Name() or ""
                    if spellName:find("Mass", 1, true) then return false end
                    if (mq.TLO.Cursor.ID() or 0) ~= 0 then return false end
                    local myId = Casting.GetUseableSpellId(spell)
                    local modRodItemId = mq.TLO.Spell(myId).Base(1)() or 0
                    -- Only cast if this target does not already have a rod
                    return targetNeedsModRod(target, modRodItemId)
                end,
                post_activate = function(self, spell, success)
                    if success then
                        -- "group" (not "personal"): target can be any group caster, and the
                        -- summoned item lands on THEIR cursor, not necessarily ours.
                        Core.SafeCallFunc("Autoinventory", ClassHelpers(self).HandleItemSummon, self, spell, "group")
                    end
                end,
            },
            {
                name = "SelfManaRodSummon",
                type = "Spell",
                cond = function(self, spell, target, combat_state)
                    if target.ID() ~= mq.TLO.Me.ID() or not spell() then return false end
                    local myId = Casting.GetUseableSpellId(spell) -- Adjust for possible unsubbed accounts
                    local modRodItemId = mq.TLO.Spell(myId).Base(1)() or 0
                    if modRodItemId <= 0 or (mq.TLO.Cursor.ID() or 0) ~= 0 then return false end
                    if not targetNeedsModRod(target, modRodItemId) then return false end
                    return not (combat_state == "Combat" and mq.TLO.Me.PctMana() > Config:GetSetting('GroupManaPct'))
                end,
                post_activate = function(self, spell, success)
                    if success then
                        Core.SafeCallFunc("Autoinventory", ClassHelpers(self).HandleItemSummon, self, spell, "personal")
                    end
                end,
            },
        },
    },
    ['Spells']            = {
        {
            gem = 1,
            spells = {
                { name = "SpearNuke", },
                { name = "FireDD", },
            },
        },
        {
            gem = 2,
            spells = {
                { name = "ChaoticNuke", },
                { name = "BigFireDD", },
            },
        },
        {
            gem = 3,
            spells = {

                { name = "SwarmPet", cond = function(self) return mq.TLO.Me.Level() >= 70 end, },
                { name = "MagicDD", },
            },
        },
        {
            gem = 4,
            spells = {
                { name = "VolleyNuke", },
                { name = "PetHealSpell", },
            },
        },
        {
            gem = 5,
            spells = {
                { name = "TwinCast", },
                { name = "MaloDebuff",       cond = function(self) return Config:GetSetting('DoMalo') and not Casting.CanUseAA("Malaise") end, },
                { name = "PetHealSpell", },
                { name = "LongDurDmgShield", },
            },
        },
        {
            gem = 6,
            spells = {
                { name = "GroupCotH", },
                { name = "ManaRodSummon", },
                { name = "PetHealSpell", },
                { name = "LongDurDmgShield", },
            },
        },
        {
            gem = 7,
            spells = {
                { name = "FireOrbSummon", },
                { name = "PetHealSpell", },
                { name = "LongDurDmgShield", },
            },
        },
        {
            gem = 8,
            cond = function(self, gem) return mq.TLO.Me.NumGems() >= gem end,
            spells = {
                { name = "PetManaNuke", },
                { name = "PetHealSpell", },
                { name = "SingleCotH",       cond = function() return not Casting.CanUseAA('Call of the Hero') end, },
                { name = "LongDurDmgShield", },
            },
        },
        {
            gem = 9,
            cond = function(self, gem) return mq.TLO.Me.NumGems() >= gem end,
            spells = {
                { name = "GatherMana", },
                { name = "PetHealSpell", },
                { name = "LongDurDmgShield", },
            },
        },
        {
            gem = 10,
            cond = function(self, gem) return mq.TLO.Me.NumGems() >= gem end,
            spells = {
                { name = "EarthPetItemSummon", },
                { name = "PetHealSpell", },
                { name = "LongDurDmgShield", },
            },
        },
        {
            gem = 11,
            cond = function(self, gem) return mq.TLO.Me.NumGems() >= gem end,
            spells = {
                { name = "FirePetItemSummon", },
                { name = "PetHealSpell", },
                { name = "LongDurDmgShield", },
            },
        },
        {
            gem = 12,
            cond = function(self, gem) return mq.TLO.Me.NumGems() >= gem end,
            spells = {
                { name = "SelfManaRodSummon", },
                { name = "PetHealSpell", },
                { name = "LongDurDmgShield", },
            },
        },
        {
            gem = 13,
            cond = function(self, gem) return mq.TLO.Me.NumGems() >= gem end,
            spells = {
                { name = "PetHealSpell", },
                { name = "LongDurDmgShield", },
            },
        },
        {
            gem = 14,
            cond = function(self, gem) return mq.TLO.Me.NumGems() >= gem end,
            spells = {
                { name = "PetHealSpell", },
            },
        },
    },
    ['DefaultConfig']     = {
        ['Mode']           = {
            DisplayName = "Mode",
            Category = "Combat",
            Tooltip = "Select the Combat Mode for this Toon",
            Type = "Custom",
            RequiresLoadoutChange = true,
            Default = 1,
            Min = 1,
            Max = 2,
            FAQ = "What is the difference between the modes?",
            Answer = "Fire Mode will use Fire Nukes and strive for DPS.\n" ..
                "PetTank mode will Focus on keeping the Pet alive as the main tank.",
        },
        ['GlyphType'] = {
            DisplayName = "Mythic Glyph",
            Group = "Abilities",
            Header = "Utility",
            Category = "Emergency",
            Index = 100,
            Tooltip = "Which Mythic Glyph AA (if any) to use automatically. Dragon Scales is a defensive ward (fires on low HP), " ..
                "Arcane Secrets reduces spell mana costs (fires on low mana), Inspired Provocation boosts hate generation " ..
                "(fires while in combat), Ultimate Power is a burn cooldown (fires during burns).",
            Type = "Combo",
            ComboOptions = Casting.MythicGlyphTypeOptions,
            ComboOptionTooltips = Casting.MythicGlyphTypeTooltips,
            Default = 2,
            Min = 1,
            Max = 5,
            ConfigType = "Advanced",
        },
        ['GlyphHPThreshold'] = {
            DisplayName = "Glyph HP%",
            Group = "Abilities",
            Header = "Utility",
            Category = "Emergency",
            Index = 101,
            Tooltip = "Your HP % before we activate Mythic Glyph of Dragon Scales as an emergency panic button.",
            Default = 35,
            Min = 1,
            Max = 100,
            ConfigType = "Advanced",
        },
        ['GlyphManaThreshold'] = {
            DisplayName = "Glyph Mana%",
            Group = "Abilities",
            Header = "Utility",
            Category = "Emergency",
            Index = 102,
            Tooltip = "Your Mana % before we activate Mythic Glyph of Arcane Secrets (only used when Mythic Glyph is set to Arcane Secrets).",
            Default = 40,
            Min = 1,
            Max = 100,
            ConfigType = "Advanced",
        },
        ['DoPocketPet']    = {
            DisplayName = "Do Pocket Pet",
            Group = "Abilities",
            Header = "Pet",
            Category = "Pet Summoning",
            Tooltip = "Pocket your pet during downtime",
            RequiresLoadoutChange = true,
            Default = false,
        },
        ['DoPetArmor']     = {
            DisplayName = "Do Pet Armor",
            Group = "Items",
            Header = "Item Summoning",
            Category = "Item Summoning",
            Tooltip = "Summon Armor for Pets",
            Default = false,
        },
        ['DoPetWeapons']   = {
            DisplayName = "Do Pet Weapons",
            Group = "Items",
            Header = "Item Summoning",
            Category = "Item Summoning",
            Tooltip = "Summon Weapons for Pets",
            Default = false,
        },
        ['PetType']        = {
            DisplayName = "Pet Type",
            Group = "Abilities",
            Header = "Pet",
            Category = "Pet Summoning",
            Tooltip = "1 = Fire, 2 = Water, 3 = Earth, 4 = Air",
            Type = "Combo",
            ComboOptions = { 'Fire', 'Water', 'Earth', 'Air', },
            Default = 2,
            Min = 1,
            Max = 4,
        },
        ['DoPetHeirlooms'] = {
            DisplayName = "Do Pet Heirlooms",
            Group = "Items",
            Header = "Item Summoning",
            Category = "Item Summoning",
            Tooltip = "Summon Heirlooms for Pets",
            Default = false,
        },
        ['DoPetHealSpell'] = {
            DisplayName = "Pet Heal Spell",
            Group = "Abilities",
            Header = "Recovery",
            Category = "General Healing",
            Index = 101,
            Tooltip = "Mem and cast your Pet Heal spell. AA Pet Heals are always used in emergencies.",
            Default = true,
            RequiresLoadoutChange = true,
        },
        ['PetHealPct']     = {
            DisplayName = "Pet Heal Spell HP%",

            Group = "Abilities",
            Header = "Recovery",
            Category = "Healing Thresholds",
            Tooltip = "Use your pet heal spell when your pet is at or below this HP percentage.",

            Default = 80,
            Min = 1,
            Max = 99,
        },
        ['SelfModRod']     = {
            DisplayName = "Self Mod Rod Item",
            Group = "Items",
            Header = "Item Summoning",
            Category = "Item Summoning",
            Tooltip = "Click the modrod clicky you want to use here",
            Type = "ClickyItem",
            Default = "",
        },
        ['SummonModRods']  = {
            DisplayName = "Summon Mod Rods",
            Group = "Items",
            Header = "Item Summoning",
            Category = "Item Summoning",
            Index = 101,
            Tooltip = "Summon Mod Rods",
            RequiresLoadoutChange = true,
            Default = true,
        },
        ['GatherManaPct']  = {
            DisplayName = "Gather Mana %",
            Group = "Abilities",
            Header = "Recovery",
            Category = "Other Recovery",
            Tooltip = "When to use Gather Mana",
            Default = 70,
            Min = 1,
            Max = 99,
        },
        ['DoForce']        = {
            DisplayName = "Do Force",
            Group = "Abilities",
            Header = "Damage",
            Category = "Direct",
            Tooltip = "Use Force of Elements AA",
            Default = true,
        },
        ['ElementChoice']  = {
            DisplayName = "Element Choice:",
            Group = "Abilities",
            Header = "Damage",
            Category = "Direct",
            Index = 101,
            Tooltip = "Choose an element to focus on under level 71.",
            Type = "Combo",
            ComboOptions = { 'Fire', 'Magic', },
            Default = 1,
            Min = 1,
            Max = 2,
            RequiresLoadoutChange = true,
        },
        ['DoChestClick']   = {
            DisplayName = "Do Chest Click",
            Group = "Items",
            Header = "Clickies",
            Category = "Class Config Clickies",
            Tooltip = "Click your chest item",
            Default = mq.TLO.MacroQuest.BuildName() ~= "Emu",
        },
        ['HealingTonicPct'] = {
            DisplayName = "Healing Tonic HP %",
            Group = "Items",
            Header = "Clickies",
            Category = "Class Config Clickies",
            Tooltip = "Use Summoned: Arame's Tonic of Healing from your cauldron in combat at or below this health percent. Set to 0 to never use it.\n" ..
                "Shares a cooldown with the Tonic of Clarity.",
            Default = 40,
            Min = 0,
            Max = 99,
        },
        ['ClarityTonicPct'] = {
            DisplayName = "Clarity Tonic Mana %",
            Group = "Items",
            Header = "Clickies",
            Category = "Class Config Clickies",
            Tooltip = "Use Summoned: Nori's Tonic of Clarity from your cauldron in combat at or below this mana percent. Set to 0 to never use it.\n" ..
                "Shares a cooldown with the Tonic of Healing.",
            Default = 40,
            Min = 0,
            Max = 99,
        },
        ['DoMinionEmblem'] = {
            DisplayName = "Use Minion Emblem",
            Group = "Items",
            Header = "Clickies",
            Category = "Class Config Clickies",
            Tooltip = "Use Summoned: Kaleine's Emblem from your cauldron just before summoning a pet. It gives the Enhanced Minion XXXV pet focus.\n" ..
                "Turn off if you already wear Enhanced Minion XXXV or better.",
            Default = true,
        },
        ['DoLightningRod'] = {
            DisplayName = "Use Lightning Rod",
            Group = "Items",
            Header = "Clickies",
            Category = "Class Config Clickies",
            Tooltip = "Use the Summoned: Lightning Rod from your cauldron when enough mobs are within 30 feet of you. " ..
                "Follows AE Target Count and Max AE Targets, and won't fire if a mob in reach looks mezzed unless Allow Mez Break is on.",
            Default = true,
        },
        ['AISelfDelay']    = {
            DisplayName = "Autoinv Delay (Self)",
            Group = "Items",
            Header = "Item Summoning",
            Category = "Item Summoning",
            Tooltip = "Delay in ms before /autoinventory after summoning, adjust if you notice items left on cursors regularly.",
            Default = 50,
            Min = 1,
            Max = 250,
            FAQ = "Why do I always have items stuck on the cursor?",
            Answer = "You can adjust the delay before autoinventory by adjusting the item summoning delay settings.\n" ..
                "Increase the delay if you notice items left on cursors regularly.",

        },
        ['AIGroupDelay']   = {
            DisplayName = "Autoinv Delay (Group)",
            Group = "Items",
            Header = "Item Summoning",
            Category = "Item Summoning",
            Tooltip = "Delay in ms before /autoinventory after summoning, adjust if you notice items left on cursors regularly.",
            Default = 150,
            Min = 1,
            Max = 500,
        },
        ['DoMalo']         = {
            DisplayName = "Cast Malo",
            Group = "Abilities",
            Header = "Debuffs",
            Category = "Resist",
            Tooltip = "Do Malo Spells/AAs",
            RequiresLoadoutChange = true,
            Default = true,
        },
        ['DoAEMalo']       = {
            DisplayName = "Cast AE Malo",
            Group = "Abilities",
            Header = "Debuffs",
            Category = "Resist",
            Tooltip = "Do AE Malo Spells/AAs",
            RequiresLoadoutChange = true,
            Default = false,
        },
        ['CombatModRod']   = {
            DisplayName = "Combat Mod Rods",
            Group = "Items",
            Header = "Item Summoning",
            Category = "Item Summoning",
            Index = 102,
            Tooltip = "Summon Mod Rods in combat if the criteria below are met.",
            Default = true,
            ConfigType = "Advanced",
        },
        ['GroupManaPct']   = {
            DisplayName = "Combat ModRod %",
            Group = "Items",
            Header = "Item Summoning",
            Category = "Item Summoning",
            Index = 103,
            Tooltip = "Mana% to begin summoning Mod Rods in combat.",
            Default = 50,
            Min = 1,
            Max = 100,
            ConfigType = "Advanced",
        },
        ['GroupManaCt']    = {
            DisplayName = "Combat ModRod Count",
            Group = "Items",
            Header = "Item Summoning",
            Category = "Item Summoning",
            Index = 104,
            Tooltip = "The number of party members (including yourself) that need to be under the above mana percentage.",
            Default = 3,
            Min = 1,
            Max = 6,
            ConfigType = "Advanced",
        },
    },
    ['ClassFAQ']          = {
        {
            Question = "What is the current status of this class config?",
            Answer = "This class config is a current release aimed at official servers.\n\n" ..
                "  This config should perform well from from start to endgame, but a TLP or emu player may find it to be lacking exact customization for a specific era.\n\n" ..
                "  Additionally, those wishing more fine-tune control for specific encounters or raids should customize this config to their preference. \n\n" ..
                "  Community effort and feedback are required for robust, resilient class configs, and PRs are highly encouraged!",
            Settings_Used = "",
        },
    },
}

return _ClassConfig
