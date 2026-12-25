local mq                     = require('mq')
local Config                 = require('utils.config')
local Events                 = require('utils.events')
local Logger                 = require("utils.logger")
local Core                   = require("utils.core")
local Modules                = require("utils.modules")
local Globals                = require("utils.globals")

local Movement               = { _version = '1.0', _name = "Movement", _author = 'Derple, Cannonballdex', }
Movement.__index             = Movement
Movement.LastDoStick         = 0
Movement.LastDoStickCmd      = ""
Movement.LastDoNav           = 0
Movement.LastDoNavCmd        = ""
Movement.LastMoveTo          = 0
Movement.LastMoveToCmd       = ""
Movement.LastMove            = {}
Movement.LastMove.X          = mq.TLO.Me.X()
Movement.LastMove.Y          = mq.TLO.Me.Y()
Movement.LastMove.Z          = mq.TLO.Me.Z()
Movement.LastMove.Heading    = mq.TLO.Me.Heading.Degrees()
Movement.LastMove.Sitting    = mq.TLO.Me.Sitting()
Movement.LastMove.TimeAtMove = Globals.GetTimeSeconds()
Movement.MoveToActive        = false
Movement.UnreachableTargets  = {}

--- Stops combat from navigating to a spawn for a while, after we kept getting stuck trying to reach it.
--- @param spawnId number
--- @param seconds number
function Movement:MarkUnreachable(spawnId, seconds)
    self.UnreachableTargets[spawnId] = Globals.GetTimeSeconds() + seconds
end

--- @param spawnId number
--- @return boolean
function Movement:IsUnreachable(spawnId)
    local untilTime = self.UnreachableTargets[spawnId]
    if not untilTime then return false end
    if Globals.GetTimeSeconds() >= untilTime then
        self.UnreachableTargets[spawnId] = nil
        return false
    end
    return true
end

--- The spawn ID our last nav (or a still-running moveto) was heading for, or 0 if it was a location.
--- @return number
function Movement:GetMoveTargetId()
    local navId = self.LastDoNavCmd:match("^id (%d+)")
    if navId then return tonumber(navId) or 0 end
    if mq.TLO.MoveTo.Moving() then
        return tonumber(self.LastMoveToCmd:match("^id (%d+)") or 0) or 0
    end
    return 0
end

--- Sticks the player to the specified target.
--- @param targetId number The ID of the target to stick to.
function Movement:DoStick(targetId)
    if Globals.GetTimeSeconds() - self.LastDoStick < 1 then
        Logger.log_debug(
            "\ayIgnoring DoStick because we just stuck a second ago - let's give it some time.")
        return
    end

    if Config:GetSetting('StickHow'):len() > 0 then
        self:DoStickCmd("%s", Config:GetSetting('StickHow'))
    else
        -- A tank that isn't the MA still needs to hold the front, not stick behind.
        if Core.IsTanking() then
            self:DoStickCmd("10 id %d %s uw", targetId, Config:GetSetting('MovebackWhenTank') and "moveback" or "")
        else
            local stickDist = (mq.TLO.Spawn(targetId).Height() or 5) > 15 and 20 or 10
            self:DoStickCmd("%d id %d behindonce moveback uw", stickDist, targetId)
        end
    end
end

function Movement:MoveToLoc(locX, locY)
    local cmd = string.format("loc %d %d|on", locX, locY)
    Core.DoCmd("/squelch /moveto " .. cmd)
    self.LastMoveTo = Globals.GetTimeSeconds()
    self.LastMoveToCmd = cmd
    self.MoveToActive = true
end

function Movement:MoveToSpawnId(spawnId, distance)
    local cmd = string.format("id %d uw mdist %d", spawnId, distance)
    Core.DoCmd("/squelch /moveto " .. cmd)
    self.LastMoveTo = Globals.GetTimeSeconds()
    self.LastMoveToCmd = cmd
    self.MoveToActive = true
end

--- @param force? boolean Also stop a moveto that something other than us started.
function Movement:StopMoveTo(force)
    if self.MoveToActive or (force and mq.TLO.MoveTo.Moving()) then
        Core.DoCmd("/squelch /moveto stop")
        self.LastMoveTo = Globals.GetTimeSeconds()
        self.LastMoveToCmd = "stop"
        self.MoveToActive = false
    end
end

function Movement:DoStickCmd(params, ...)
    if not Config:GetSetting('DoAutoStick') then return end
    local formatted = params
    if ... ~= nil then formatted = string.format(params, ...) end
    Core.DoCmd("/stick %s", formatted)
    self:SetLastStickTimer(Globals.GetTimeSeconds())
    self.LastDoStickCmd = formatted
end

function Movement:DoNav(squelch, params, ...)
    local formatted = params
    if ... ~= nil then formatted = string.format(params, ...) end

    if mq.TLO.Navigation.Active() and formatted == self.LastDoNavCmd then
        Logger.log_verbose("\ayIgnoring DoNav (%s) because the last nav command is the same - let's not spam it.", formatted)
        return
    end

    Core.DoCmd("%s/nav %s", squelch and "/squelch " or "", formatted)
    self.LastDoNav = Globals.GetTimeSeconds()
    self.LastDoNavCmd = formatted
    self:StoreLastMove()
end

--- Pauses or resumes nav. /nav pause is a toggle, and DoNav drops a repeat of the
--- last command, so a pause-then-resume through DoNav silently left nav paused.
---@param shouldPause boolean
function Movement:SetNavPaused(shouldPause)
    if mq.TLO.Navigation.Paused() == shouldPause then return end
    Core.DoCmd("/squelch /nav pause")
    mq.delay(200, function() return mq.TLO.Navigation.Paused() == shouldPause end)
end

function Movement:GetLastNavCmd()
    return self.LastDoNavCmd
end

-- Gets the last stick timer.
--- @return string The last stick command.
function Movement:GetLastStickCmd()
    return self.LastDoStickCmd
end

-- Clears the last stick timer.
function Movement:ClearLastStickTimer()
    self.LastDoStick = 0
end

-- Gets the last stick timer.
--- @return number The last stick timer.
function Movement:GetLastStickTimer()
    return self.LastDoStick
end

-- Sets the last stick timer.
--- @param t number The time to set the last stick timer to.
function Movement:SetLastStickTimer(t)
    self.LastDoStick = t
end

-- Gets the time since last stick a stirng.
--- @return string Formatted time since last stick.
function Movement:GetTimeSinceLastStick()
    if self.LastDoStickCmd == "" then
        return "N/A"
    end

    return string.format("%ds", Globals.GetTimeSeconds() - self.LastDoStick)
end

function Movement:GetTimeSinceLastNav()
    if self.LastDoNavCmd == "" then
        return "N/A"
    end

    return string.format("%ds", Globals.GetTimeSeconds() - self.LastDoNav)
end

function Movement:GetSecondsSinceLastNav()
    if self.LastDoNavCmd == "" then
        return 0
    end

    return Globals.GetTimeSeconds() - self.LastDoNav
end

--- Navigates to a target during combat.
--- @param targetId number The ID of the target to navigate to.
--- @param distance number The distance to maintain from the target.
--- @param bDontStick boolean Whether to avoid sticking to the target.
--- @param bCalledFromInsideEvent? boolean Whether to avoid processing events during navigation.
function Movement:NavInCombat(targetId, distance, bDontStick, bCalledFromInsideEvent)
    if bCalledFromInsideEvent == nil then bCalledFromInsideEvent = false end

    if not Config:GetSetting('DoAutoEngage') then return end
    if not Config:GetSetting('DoAutoNav') then return end
    if self:IsUnreachable(targetId) then return end

    if mq.TLO.Stick.Active() then
        self:DoStickCmd("off")
    end

    if mq.TLO.Navigation.PathExists("id " .. tostring(targetId) .. " distance " .. tostring(distance))() then
        Movement:DoNav(false, "id %d distance=%d log=off lineofsight=on", targetId, distance or 15)
        while mq.TLO.Navigation.Active() and mq.TLO.Navigation.Velocity() > 0 do
            mq.delay(100)
            if not bCalledFromInsideEvent then
                mq.doevents()
                Events.DoEvents()
            end
        end
    else
        Movement:MoveToSpawnId(targetId, distance)

        while mq.TLO.MoveTo.Moving() and not mq.TLO.MoveUtils.Stuck() do
            mq.delay(100)
            if not bCalledFromInsideEvent then
                mq.doevents()
                Events.DoEvents()
            end
        end
    end

    if not bDontStick then
        self:DoStick(targetId)
    end
end

--- Navigates around a circle centered on the target with a specified radius.
--- @param target MQTarget The central point around which to navigate.
--- @param radius number The radius of the circle to navigate around.
--- @return boolean True if we were able to successfully navigate around
function Movement:NavAroundCircle(target, radius)
    if not Config:GetSetting('DoAutoEngage') then return false end
    if not target or not target() and not target.Dead() then return false end
    if not mq.TLO.Navigation.MeshLoaded() then return false end

    local spawn_x = target.X()
    local spawn_y = target.Y()
    local spawn_z = target.Z()

    local tgt_x = 0
    local tgt_y = 0
    -- We need to get the spawn's heading to _us_ based on our heading to the spawn
    -- to nav a circle around it. This is done by inverting the coordinates. E.g.,
    -- If our heading to the mob is 90 degrees CCW, their heading to us is 270 degrees CCW.

    local tmp_degrees = target.HeadingTo.DegreesCCW() - 180
    if tmp_degrees < 0 then tmp_degrees = 360 + tmp_degrees end

    -- Loop until we find an x,y loc ${radius} away from the mob,
    -- that we can navigate to, and is in LoS

    for steps = 1, 36 do
        -- EQ's x coordinates have an opposite number line. Positive x values are to the left of 0,
        -- negative values are to the right of 0, so we need to - our radius.
        -- EQ's unit circle starts 0 degrees at the top of the unit circle instead of the right, so
        -- the below still finds coordinates rotated counter-clockwise 90 degrees.

        tgt_x = spawn_x + (-1 * radius * math.cos(tmp_degrees))
        tgt_y = spawn_y + (radius * math.sin(tmp_degrees))

        Logger.log_debug("\aw%d\ax tmp_degrees \aw%d\ax tgt_x \aw%0.2f\ax tgt_y \aw%02.f\ax", steps, tmp_degrees,
            tgt_x, tgt_y)
        -- First check that we can navigate to our new target
        if mq.TLO.Navigation.PathExists(string.format("locyxz %0.2f %0.2f %0.2f", tgt_y, tgt_x, spawn_z))() then
            -- Then check if our new spots has line of sight to our target.
            if mq.TLO.LineOfSight(string.format("%0.2f,%0.2f,%0.2f:%0.2f,%0.2f,%0.2f", tgt_y, tgt_x, spawn_z, spawn_y, spawn_x, spawn_z))() then
                -- Make sure it's a valid loc...
                if mq.TLO.EverQuest.ValidLoc(string.format("%0.2f %0.2f %0.2f", tgt_x, tgt_y, spawn_z))() then
                    Logger.log_debug(" \ag--> Found Valid Circling Loc: %0.2f %0.2f %0.2f", tgt_x, tgt_y, spawn_z)
                    Movement:DoNav(false, "locyxz %0.2f %0.2f %0.2f facing=backward", tgt_y, tgt_x, spawn_z)
                    mq.delay("2s", function() return mq.TLO.Navigation.Active() end)
                    mq.delay("10s", function() return not mq.TLO.Navigation.Active() end)
                    Core.DoCmd("/squelch /face fast")
                    return true
                else
                    Logger.log_debug(" \ar--> Invalid Loc: %0.2f %0.2f %0.2f", tgt_x, tgt_y, spawn_z)
                end
            end
        end
    end

    return false
end

function Movement.UpdateMapRadii()
    if Config:GetSetting('DoPull') or Config:GetSetting('ReturnToCamp') then
        if Modules:ExecModule("Pull", "IsPullMode", "Hunt") then
            Core.DoCmd("/squelch /mapfilter pullradius %d", Config:GetSetting('PullRadiusHunt'))
        elseif Config:GetSetting('ReturnToCamp') then
            Core.DoCmd("/squelch /mapfilter pullradius %d", Config:GetSetting('PullRadius'))
        end
        Core.DoCmd("/squelch /mapfilter campradius %d", Config:GetSetting('AutoCampRadius'))
    else
        Core.DoCmd("/squelch /mapfilter campradius off")
        Core.DoCmd("/squelch /mapfilter pullradius off")
    end
end

-- this function considers being in combat as movement so that buff checks only happen in downtime.
function Movement:GetTimeSinceLastMove()
    return Globals.GetTimeSeconds() - self.LastMove.TimeAtMove
end

-- this function only considers actual movement, not combat state.
function Movement:GetTimeSinceLastPositionChange()
    return Globals.GetTimeSeconds() - (self.LastMove.TimeAtPositionChange or 0)
end

--- Restarts the "no position change" clock from where we stand now (new nav, or after an unstick attempt).
function Movement:ResetPositionChangeTimer()
    local me = mq.TLO.Me
    self.PositionAnchor = { X = me.X(), Y = me.Y(), Z = me.Z(), }
    self.LastMove.TimeAtPositionChange = Globals.GetTimeSeconds()
end

function Movement:StoreLastMove()
    local me = mq.TLO.Me

    -- only look at actual movement. Measured from a fixed anchor, not from LastMove: LastMove is overwritten on
    -- every call while in combat, so frequent checks while running saw <1 unit per call and never counted as moving.
    local anchor = self.PositionAnchor
    if not anchor or math.abs(anchor.X - me.X()) > 1 or
        math.abs(anchor.Y - me.Y()) > 1 or
        math.abs(anchor.Z - me.Z()) > 1 then
        self.PositionAnchor = { X = me.X(), Y = me.Y(), Z = me.Z(), }
        self.LastMove.TimeAtPositionChange = Globals.GetTimeSeconds()
    end

    if math.abs(self.LastMove.X - me.X()) > 1 or
        math.abs(self.LastMove.Y - me.Y()) > 1 or
        math.abs(self.LastMove.Z - me.Z()) > 1 or
        math.abs(self.LastMove.Heading - me.Heading.Degrees()) > 1 or
        me.Combat() or
        me.CombatState():lower() == "combat" or
        me.Sitting() ~= self.LastMove.Sitting then
        self.LastMove = self.LastMove or {}
        self.LastMove.X = me.X()
        self.LastMove.Y = me.Y()
        self.LastMove.Z = me.Z()
        self.LastMove.Heading = me.Heading.Degrees()
        self.LastMove.Sitting = me.Sitting()
        self.LastMove.TimeAtMove = Globals.GetTimeSeconds()
    end
end

return Movement
