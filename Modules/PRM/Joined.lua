if select(2, ...).AbortLoadForMigration then return end
------------------------------------------------
-- CDKP-066 (AD-71 §4, §5): who has joined a Community Team, as officers observe it.
-- Note(teamId, name, src) takes evidence that a player's own client accepted membership; Backfill(teamId) takes it from
-- stored data for rows written before the jn marker. Both queue names for the one writer, Roster:MarkJoined.
-- Session memory only: never saved, never sent. One event frame (login backfill), no UI.
------------------------------------------------
local _, core = ...
local CommDKP = core.CommDKP
local PRM = CommDKP.PRM
local L = core.L or {}

PRM.Joined = PRM.Joined or {}
local Joined = PRM.Joined

local WITNESS_DELAY = 2            -- the elected author, or the only officer who saw it
local BACKUP_DELAY = 20            -- every other officer, plus up to BACKUP_JITTER
local BACKUP_JITTER = 10
local BATCH_MAX = 40               -- names per marker op
local DUE_SLACK = 0.1              -- names due this close together share an op
local DEFER_SECONDS = 30           -- AD-71 §5: wait once for the first rebuild
local LOGIN_DELAY = 60             -- after the AD-70 login pulls, plus up to LOGIN_JITTER
local LOGIN_JITTER = 30
local LOGIN_STEP = 10              -- one team at a time

local GROUP_SOURCES = { head = true, meta = true, hb = true }   -- every officer in the group sees these
local WHISPER_SOURCES = { push = true, pull = true }            -- only this officer saw it

local pending = {}                 -- [teamId] = { [name] = { src, due, flying, deliver } }
local backfilled, deferred = {}, {}
local announced = {}               -- [teamId] = { [name] = true }

local function IsSecret(v)
	return issecretvalue ~= nil and issecretvalue(v) == true
end

local function FullName(name)
	if IsSecret(name) then return nil end
	local n = PRM.Store.CanonicalName(name)
	if n and PRM.Store.IsFullName(n) then return n end
	return nil
end

local function SortKey(name)
	return (CommDKP:StripRealm(name) or name):lower()
end

local function IAmOfficer(teamId)
	local ctx = PRM:TeamContext(teamId)
	return ctx ~= nil and PRM:ResolveTeam(teamId) ~= nil and CommDKP:CanManage("roster.edit", nil, ctx) == true
end

-- The active materialized row, or nil (removed and unknown names have none).
local function RowOf(teamId, name)
	local team = PRM.Store:GetTeam(teamId)
	return team and PRM.Meta.FindRow(team, name) or nil
end

-- false only when the client says so: an unreadable or missing answer counts as online.
local function IsOnline(unit)
	if not (unit and UnitIsConnected) then return true end
	local ok, offline = pcall(function() return UnitIsConnected(unit) == false end)
	return not (ok and offline)
end

-- Am I the lowest-named online officer in the group? The subject is left out: nobody marks themself on evidence.
local function Elected(teamId, subject)
	local me = FullName(CommDKP:GetPlayerName())
	local team = PRM.Store:GetTeam(teamId)
	if not (me and team) then return false end
	local mine = SortKey(me)
	for name, member in pairs(PRM.Raid and PRM.Raid.roster or {}) do
		if name ~= me and name ~= subject and SortKey(name) < mine and IsOnline(member.unit)
			and PRM.Trust:IsOfficerNow(team, name) then
			return false
		end
	end
	return true
end

------------------------------------------------
-- The queue
------------------------------------------------
local function Flush(teamId)
	local list = pending[teamId]
	if not list then return end
	local now, due = GetTime() + DUE_SLACK, {}
	for name, e in pairs(list) do
		if not e.flying and e.due <= now then
			local row = RowOf(teamId, name)
			if row and row.jn ~= 1 then
				due[#due + 1] = name
			else
				list[name] = nil                                     -- marked by someone else, or removed meanwhile
			end
		end
	end
	if #due == 0 then return end
	table.sort(due, function(a, b) return a:lower() < b:lower() end)

	-- held as pending until the attempts end, so a second sighting cannot start a second retry chain
	local function Mark(names, deliverTo)
		for _, name in ipairs(names) do list[name].flying = true end
		PRM.Roster:MarkJoined(teamId, names, function()
			for _, name in ipairs(names) do list[name] = nil end
		end, deliverTo)
	end

	-- AD-71 D-71.12: a name to be whispered gets its own op (single-chunk); the rest share one
	local alone, batch, more = {}, {}, false
	for _, name in ipairs(due) do
		if list[name].deliver then alone[#alone + 1] = name
		elseif #batch < BATCH_MAX then batch[#batch + 1] = name
		else more = true end
	end
	if more then C_Timer.After(0, function() Flush(teamId) end) end
	for _, name in ipairs(alone) do Mark({ name }, name) end
	if #batch > 0 then Mark(batch) end
end

local function Queue(teamId, name, src, delay, deliver)
	local list = pending[teamId] or {}
	pending[teamId] = list
	local e = list[name]
	if e then
		if deliver and not e.flying then e.deliver = true end
		return false
	end
	list[name] = { src = src, due = GetTime() + delay, deliver = deliver or nil }
	C_Timer.After(delay, function() Flush(teamId) end)
	return true
end

------------------------------------------------
-- AD-71 §4.2: live evidence. src: "push" | "pull" | "hb" | "head" | "meta"
------------------------------------------------
function Joined:Note(teamId, name, src)
	if not C_Timer then return end
	local n = FullName(name)
	if not n or CommDKP:IsSelf(n) or not IAmOfficer(teamId) then return end
	local row = RowOf(teamId, n)
	if not row or row.jn == 1 then return end                        -- dropped, not queued
	local delay = WITNESS_DELAY
	if GROUP_SOURCES[src] and not Elected(teamId, n) then delay = BACKUP_DELAY + math.random(0, BACKUP_JITTER) end
	Queue(teamId, n, src, delay, WHISPER_SOURCES[src] == true and not CommDKP:IsPlayerInGroup(n))
end

------------------------------------------------
-- AD-71 §5: rows written before the marker (jn == nil). jn == 0 rows are never backfilled.
------------------------------------------------
-- R-66.2: a version is copied by name across teams, so it proves nothing for a name held on another team's roster.
local function OnOtherTeam(teamId, name)
	for _, id in ipairs(PRM.Store:ListTeamIds()) do
		if id ~= teamId and PRM.Meta.FindRow(PRM.Store:GetTeam(id), name) then return true end
	end
	return false
end

-- B3: a version this client got from the player's own META, not from any op.
local function VersionProves(teamId, row, name)
	local v = row.version
	if IsSecret(v) or type(v) ~= "string" or not v:match("^v%d+%.%d+%.%d+") then return false end
	return PRM.Ops:SuppliedValue(teamId, row.player, "version", v) == false and not OnOtherTeam(teamId, name)
end

-- Once per session per team, officers only. Returns the number of names queued, or nil when it did not run.
function Joined:Backfill(teamId, retried)
	if not C_Timer or backfilled[teamId] or not IAmOfficer(teamId) then return nil end
	if PRM.Ops:SuppliedValue(teamId, "", "version", "") == nil then       -- no rebuild yet: B3 cannot be judged
		if not retried then
			if not deferred[teamId] then
				deferred[teamId] = true
				PRM.Ops:ScheduleMaterialize(teamId)                    -- local; its Commit schedules the real pass
				C_Timer.After(DEFER_SECONDS, function() Joined:Backfill(teamId, true) end)
			end
			return nil
		end
	else
		backfilled[teamId] = true
	end

	local vv, queued = PRM.Ops:GetVV(teamId), 0
	for _, row in ipairs(PRM.Meta.RowsOf(PRM.Store:GetTeam(teamId))) do
		local name = type(row) == "table" and row.jn == nil and FullName(row.player) or nil
		if name and (CommDKP:IsSelf(name)                              -- B1
				or (vv[name] and (vv[name].s or 0) >= 1)              -- B2: authored ops in this team
				or VersionProves(teamId, row, name))                  -- B3
			and Queue(teamId, name, "backfill", WITNESS_DELAY) then
			queued = queued + 1
		end
	end
	return queued
end

-- Roster:MarkJoined calls this after authoring: tell the officer once about the players they invited.
function Joined:OnMarked(teamId, names)
	local invite = PRM.Invite
	if not (invite and invite.LastSent) then return end
	local said = announced[teamId] or {}
	announced[teamId] = said
	local team = PRM.Store:GetTeam(teamId)
	local teamName = team and team.meta and team.meta.name or ""
	for _, name in ipairs(names) do
		if not said[name] and invite:LastSent(teamId, name) then
			said[name] = true
			CommDKP:Print((L["ROSTER_INVITE_JOINED_CHAT"] or "%s joined %s."):format(name, teamName))
		end
	end
end

------------------------------------------------
-- AD-71 §5, R-C3.3: login and /reload rebuild nothing by themselves, so walk the teams I officer once.
------------------------------------------------
local function LoginPass()
	if PRM.Store.readOnly then return end
	local count = 0
	for _, teamId in ipairs(PRM.Store:ListTeamIds()) do
		if IAmOfficer(teamId) then                                  -- needs my membership to be active
			C_Timer.After(count * LOGIN_STEP, function() Joined:Backfill(teamId) end)
			count = count + 1
		end
	end
end

if CreateFrame then
	local frame = CreateFrame("Frame")
	frame:RegisterEvent("PLAYER_ENTERING_WORLD")
	frame:SetScript("OnEvent", function(_, _, isInitialLogin, isReloadingUi)
		if PRM.Store.readOnly or not C_Timer then return end
		if isInitialLogin or isReloadingUi then
			C_Timer.After(LOGIN_DELAY + math.random(0, LOGIN_JITTER), LoginPass)
		end
	end)
end
