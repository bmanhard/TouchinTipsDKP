if select(2, ...).AbortLoadForMigration then return end
--[[
	PRM roster invite (CDKP-066, AD-71 §6, §7): an officer whispers INVITE to a rostered player, whose client answers
	INVACK and shows the join prompt. An ack proves delivery only (D-71.11): nothing here marks anyone as joined.
	Session state only. Loads right after Pull.lua; the onOffline wrapper here wraps Pull's. Toasts, Roster and
	Dialogs load later and are only referenced at call time.
--]]

local _, core = ...
local CommDKP = core.CommDKP
local PRM = CommDKP.PRM
local L = core.L or {}
local W = CommDKP.Widgets

PRM.Invite = PRM.Invite or {}
local Invite = PRM.Invite

local floor, ceil = math.floor, math.ceil

------------------------------------------------
-- AD-71 §7.1, §7.2: constants
------------------------------------------------
local INV_COOLDOWN = 60            -- per (team, name)
local ACK_WAIT = 8
local LATE_ACK = 120
local SPACING = 1                  -- between whispers
local BATCH_CAP = 40               -- names per click
local HELD_POLL = 1
local NAME_MAX = 48                -- bytes of the team name in INVITE

local ACK_GAP = 10                 -- per (sender, team)
local ACK_WINDOW, ACK_MAX = 60, 10
local PROMPT_GAP = 60              -- per team
local PROMPT_WINDOW, PROMPT_MAX = 300, 3

local sent = {}                    -- [teamId] = { [name] = GetTime() when queued }
local offline = {}                 -- [teamId] = { [name] = GetTime() }
local pending = {}                 -- [teamId] = { [name] = { r, at, outcome, timer, batch } }
local queue = {}                   -- entries not sent yet
local lastSend, pumping, heldSaid
local waiting = {}                 -- fallback dialogs held back by combat or lockdown

local ackedAt, ackTimes = {}, {}
local promptedAt, promptTimes = {}, {}

local function IsSecret(v)
	return issecretvalue ~= nil and issecretvalue(v) == true
end

local function FullKey(name)
	if IsSecret(name) or type(name) ~= "string" or name == "" then return nil end
	return PRM.Store.CanonicalName(name)
end

local function Bucket(map, teamId)
	local t = map[teamId]
	if not t then
		t = {}
		map[teamId] = t
	end
	return t
end

local function Safe(s)
	return W and W.SafeText(s) or s
end

local function TeamName(teamId)
	local team = PRM.Store:GetTeam(teamId)
	local name = team and team.meta and team.meta.name
	return type(name) == "string" and name or ""
end

local function Say(key, fallback, ...)
	CommDKP:Print(string.format(L[key] or fallback, ...))
end

local FALLBACK = {
	NOPERMISSION = "You do not have permission to access that feature.",
	ROSTER_INVITE_REFUSED_READONLY = "Team data is read-only, so no invite was sent.",
	ROSTER_INVITE_REFUSED_SELF = "You can't invite yourself.",
	ROSTER_INVITE_REFUSED_NOTROSTER = "%s is not on %s's roster.",
	ROSTER_INVITE_REFUSED_JOINED = "%s has already joined %s.",
	ROSTER_INVITE_COOLDOWN = "You invited %s a moment ago. Try again in %d s.",
}

local function SayRefused(teamId, name, key, wait)
	if key == "ROSTER_INVITE_COOLDOWN" then
		Say(key, FALLBACK[key], Safe(name), wait or 0)
	else
		Say(key, FALLBACK[key], Safe(name), Safe(TeamName(teamId)))   -- the strings without %s ignore both
	end
end

-- Cut at a character boundary.
local function Truncate(s, max)
	if #s <= max then return s end
	local n = max
	while n > 0 do
		local b = s:byte(n + 1)
		if b < 128 or b >= 192 then break end
		n = n - 1
	end
	return s:sub(1, n)
end

------------------------------------------------
-- Rules (§7.1 rule 1)
------------------------------------------------
local function IAmOfficer(teamId)
	local ctx = PRM:TeamContext(teamId)
	return ctx ~= nil and PRM:ResolveTeam(teamId) ~= nil and CommDKP:CanManage("roster.edit", nil, ctx) == true
end

-- Everything but the cooldown. nil, or the localization key of the reason.
local function Refusal(teamId, name)
	if PRM.Store.readOnly or PRM.Store:IsTeamReadOnly(teamId) then return "ROSTER_INVITE_REFUSED_READONLY" end   -- AD-75 §4.2
	if not IAmOfficer(teamId) then return "NOPERMISSION" end
	if name and CommDKP:IsSelf(name) then return "ROSTER_INVITE_REFUSED_SELF" end
	local team = PRM.Store:GetTeam(teamId)
	local row = name and team and PRM.Meta.FindRow(team, name)      -- active rows only
	if not row then return "ROSTER_INVITE_REFUSED_NOTROSTER" end
	if PRM.Roster:StateOf(teamId, row) == "joined" then return "ROSTER_INVITE_REFUSED_JOINED" end
	return nil
end

-- Seconds since the last invite to name this session, or nil.
function Invite:LastSent(teamId, name)
	local n = FullKey(name)
	local at = n and sent[teamId] and sent[teamId][n]
	if not at then return nil end
	return GetTime() - at
end

-- true, or false, reasonKey, waitSeconds
function Invite:CanSend(teamId, name)
	local n = FullKey(name)
	local why = Refusal(teamId, n)
	if why then return false, why end
	local e = pending[teamId] and pending[teamId][n]
	if e and not e.at then return false, "ROSTER_INVITE_COOLDOWN", INV_COOLDOWN end   -- still queued (lockdown)
	local age = self:LastSent(teamId, n)
	if age and age < INV_COOLDOWN then return false, "ROSTER_INVITE_COOLDOWN", ceil(INV_COOLDOWN - age) end
	return true
end

------------------------------------------------
-- Outcomes and the fallback dialog (§7.1 rules 5-7, §8.4)
------------------------------------------------
local function Busy()
	return (InCombatLockdown ~= nil and InCombatLockdown() == true) or CommDKP:IsMessagingRestricted()
end

local function Open(item)
	local dialogs = PRM.Dialogs
	if not (dialogs and dialogs.OpenInviteFallback) then return end
	local info
	if item.batch then
		local names = {}
		for name in pairs(item.batch.failed) do names[#names + 1] = name end
		if #names == 0 then return end                              -- all answered late
		table.sort(names, function(a, b) return a:lower() < b:lower() end)
		info = { outcome = "list", names = names }
	else
		local e = item.entry
		if e.outcome == "received" then return end
		info = { outcome = e.outcome, name = e.name, names = { e.name } }
	end
	xpcall(function() dialogs:OpenInviteFallback(item.teamId, info) end, geterrorhandler())
end

local function Fallback(item)
	if Busy() then
		waiting[#waiting + 1] = item
	else
		Open(item)
	end
end

local function BatchDone(batch)
	if batch.open > 0 or batch.done then return end
	batch.done = true
	if batch.received + batch.offline + batch.noanswer == 0 then return end
	Say("ROSTER_INVITE_BATCH_CHAT", "Invites: %d received, %d offline, %d no answer.",
		batch.received, batch.offline, batch.noanswer)
	if next(batch.failed) then Fallback({ teamId = batch.teamId, batch = batch }) end
end

local function SayReceived(e)
	Say("ROSTER_INVITE_RECEIVED_CHAT", "%s received your invite to %s.", Safe(e.name), Safe(TeamName(e.teamId)))
end

local function Resolve(e, outcome)
	if e.outcome then return end
	e.outcome = outcome
	if e.timer then
		e.timer:Cancel()
		e.timer = nil
	end
	if outcome ~= "noanswer" then Bucket(pending, e.teamId)[e.name] = nil end   -- noanswer waits for a late ack
	if outcome == "offline" then Bucket(offline, e.teamId)[e.name] = GetTime() end

	local batch = e.batch
	if batch then
		batch[outcome] = batch[outcome] + 1
		if outcome ~= "received" then batch.failed[e.name] = true end
		batch.open = batch.open - 1
		return BatchDone(batch)
	end
	if outcome == "received" then return SayReceived(e) end
	if outcome == "offline" then
		Say("ROSTER_INVITE_OFFLINE_CHAT", "Invite to %s could not be delivered: they're offline.", Safe(e.name))
	else
		Say("ROSTER_INVITE_NOANSWER_CHAT", "Invite to %s could not be delivered: no answer.", Safe(e.name))
	end
	Fallback({ teamId = e.teamId, entry = e })
end

local function LateAck(e)
	Bucket(pending, e.teamId)[e.name] = nil
	if not e.at or GetTime() - e.at > LATE_ACK then return end   -- e.at is nil if the send failed
	e.outcome = "received"
	local batch = e.batch
	if batch then
		batch.failed[e.name] = nil
		batch.noanswer, batch.received = batch.noanswer - 1, batch.received + 1
		if not batch.done then return end                        -- the summary will count it
	end
	SayReceived(e)
end

------------------------------------------------
-- The send queue (§7.1 rules 2, 3)
------------------------------------------------
local Pump

local function Schedule(delay)
	if pumping then return end
	pumping = true
	C_Timer.After(delay, function()
		pumping = nil
		Pump()
	end)
end

local function SayHeld()
	if heldSaid then return end
	heldSaid = true
	Say("ROSTER_INVITE_HELD", "The invite will be sent when the encounter ends.")
end

-- true if a whisper went out (or the attempt ended); false if the entry stays queued.
local function Dispatch(e)
	local why = Refusal(e.teamId, e.name)                          -- may have joined or been removed while queued
	if why then
		Bucket(pending, e.teamId)[e.name] = nil
		if e.batch then
			e.batch.open = e.batch.open - 1
			BatchDone(e.batch)
		else
			SayRefused(e.teamId, e.name, why)
		end
		return true
	end
	e.r = string.format("%04x", math.random(0, 65535))
	local ok, reason = PRM.Wire:Send(e.teamId, "INVITE", { r = e.r, nm = Truncate(TeamName(e.teamId), NAME_MAX) },
		"WHISPER", e.name)
	if not ok then
		if reason == "dropped_lockdown" then return false end
		PRM:Trace("invite: not sent to %s (%s)", e.name, tostring(reason))
		Resolve(e, "noanswer")
		return true
	end
	lastSend, e.at = GetTime(), GetTime()
	Bucket(sent, e.teamId)[e.name] = e.at                          -- the cooldown runs from the real send
	e.timer = C_Timer.NewTimer(ACK_WAIT, function()
		e.timer = nil
		Resolve(e, "noanswer")
	end)
	return true
end

Pump = function()
	local e = queue[1]
	if not e then
		heldSaid = nil
		return
	end
	if CommDKP:IsMessagingRestricted() then
		SayHeld()
		return Schedule(HELD_POLL)
	end
	heldSaid = nil
	local wait = lastSend and lastSend + SPACING - GetTime() or 0
	if wait > 0 then return Schedule(wait) end
	table.remove(queue, 1)
	if not Dispatch(e) then table.insert(queue, 1, e) end
	if queue[1] then Schedule(SPACING) end
end

------------------------------------------------
-- AD-71 §7.1: send. names: canonical names; opts.batch for a selection or "Invite all".
-- Returns the number of names queued, and the reason key when none was.
------------------------------------------------
function Invite:Send(teamId, names, opts)
	if not C_Timer then return 0 end
	local list, seen, refused, skipped = {}, {}, nil, 0
	for _, raw in ipairs(names or {}) do
		local n = FullKey(raw)
		if n and not seen[n] then
			seen[n] = true
			local ok, why, wait = self:CanSend(teamId, n)
			if ok then
				list[#list + 1] = n
			else
				refused = refused or { name = n, why = why, wait = wait }
				if why == "ROSTER_INVITE_COOLDOWN" then skipped = skipped + 1 end
			end
		end
	end
	if skipped > 0 and opts and opts.batch then                      -- UX §4: batches skip cooling players
		Say("ROSTER_INVITE_SKIPPED", "Players skipped (invited less than a minute ago): %d.", skipped)
		if #list == 0 then return 0, "ROSTER_INVITE_COOLDOWN" end
	end
	if #list == 0 then
		if refused then SayRefused(teamId, refused.name, refused.why, refused.wait) end
		return 0, refused and refused.why
	end

	-- R-66.4c: never invited first, then the longest ago
	local times = Bucket(sent, teamId)
	table.sort(list, function(a, b)
		local ta, tb = times[a] or -math.huge, times[b] or -math.huge
		if ta ~= tb then return ta < tb end
		return a:lower() < b:lower()
	end)
	if #list > BATCH_CAP then
		for i = #list, BATCH_CAP + 1, -1 do list[i] = nil end
		Say("ROSTER_INVITE_CAPPED", "Inviting %d players now. Invite again for the rest.", BATCH_CAP)
	end

	local batch
	if (opts and opts.batch) or #list > 1 then
		batch = { teamId = teamId, open = #list, received = 0, offline = 0, noanswer = 0, failed = {} }
	end
	local now = GetTime()
	local byName = Bucket(pending, teamId)
	for _, n in ipairs(list) do
		times[n] = now                                              -- also while held: a second click skips it
		local e = { teamId = teamId, name = n, batch = batch }
		byName[n] = e
		queue[#queue + 1] = e
	end

	if CommDKP:IsMessagingRestricted() then
		SayHeld()
	elseif batch then
		Say("ROSTER_INVITE_SENT_N_CHAT", "Invites sent to %d players.", #list)
	else
		Say("ROSTER_INVITE_SENT_CHAT", "Invite sent to %s.", Safe(list[1]))
	end
	Pump()
	return #list
end

------------------------------------------------
-- §7.1 rule 4: the offline notice for a pending invitee
------------------------------------------------
local onOffline = PRM.Wire.onOffline
PRM.Wire.onOffline = function(name)
	if onOffline then onOffline(name) end
	local lower = name:lower()
	local hit = {}
	for _, byName in pairs(pending) do
		for n, e in pairs(byName) do
			if e.at and not e.outcome and n:lower() == lower then hit[#hit + 1] = e end
		end
	end
	for _, e in ipairs(hit) do Resolve(e, "offline") end
end

------------------------------------------------
-- AD-71 §7.2: the invitee
------------------------------------------------
local function ValidNonce(r)
	return not IsSecret(r) and type(r) == "string" and r:match("^[0-9a-f][0-9a-f][0-9a-f][0-9a-f]$") ~= nil
end

-- At most max entries newer than window; true and records now if there is room.
local function Room(times, window, max, now)
	for i = #times, 1, -1 do
		if now - times[i] >= window then table.remove(times, i) end
	end
	if #times >= max then return false end
	times[#times + 1] = now
	return true
end

-- Sends INVACK unless rate limited. false: drop the invite silently.
local function Ack(teamId, from, r, status)
	local now, key = GetTime(), from .. "\0" .. teamId
	if ackedAt[key] and now - ackedAt[key] < ACK_GAP then return false end
	if not Room(ackTimes, ACK_WINDOW, ACK_MAX, now) then return false end
	ackedAt[key] = now
	PRM.Wire:Send(teamId, "INVACK", { r = r, st = status }, "WHISPER", from)
	return true
end

local function Blocked(teamId, from)
	local key = PRM.Store:GetMyCharKey()
	local entry = key and PRM.Store:GetCharEntry(key)
	if entry and type(entry.never) == "table" and entry.never[from] == true then return true end
	local toasts = PRM.Toasts
	return toasts ~= nil and toasts.IsTeamBlocked ~= nil and toasts:IsTeamBlocked(teamId) == true
end

local function MayPrompt(teamId)
	local now = GetTime()
	if promptedAt[teamId] and now - promptedAt[teamId] < PROMPT_GAP then return false end
	if not Room(promptTimes, PROMPT_WINDOW, PROMPT_MAX, now) then return false end
	promptedAt[teamId] = now
	return true
end

PRM.Shell.PREMEMBER.INVITE = function(env, from, dist)
	if dist ~= "WHISPER" or PRM.Store.readOnly then return end
	local teamId, r, nm = env.t, env.d.r, env.d.nm
	if not ValidNonce(r) or IsSecret(nm) or type(nm) ~= "string" or #nm > NAME_MAX then return end
	if not Ack(teamId, from, r, "ok") then return end
	if Blocked(teamId, from) then return end                      -- the officer still learns the client exists
	local toasts = PRM.Toasts
	if not (toasts and toasts.OfferInvite) or not MayPrompt(teamId) then return end
	toasts:OfferInvite({ teamId = teamId, by = from, nm = nm })
end

-- I am already a member: say so, and pull from the officer, who takes the verified PULL as evidence.
PRM.Shell.HANDLERS.INVITE = function(team, env, from, dist)
	if dist ~= "WHISPER" or not ValidNonce(env.d.r) then return false end
	if not Ack(env.t, from, env.d.r, "member") then return false end
	if PRM.Trust:IsOfficerNow(team, from) then PRM.Pull:OnInvited(env.t, from) end
	return true
end

PRM.Shell.HANDLERS.INVACK = function(team, env, from, dist)
	local d = env.d
	local r, status = d.r, d.st
	if dist ~= "WHISPER" or not ValidNonce(r) or IsSecret(status) or not (status == "ok" or status == "member") then
		return false
	end
	local e = pending[env.t] and pending[env.t][from]
	if not (e and e.r == r) then return false end
	if e.outcome == "noanswer" then LateAck(e) else Resolve(e, "received") end
	return true
end

------------------------------------------------
-- Events: dialogs held back by combat or lockdown
------------------------------------------------
if CreateFrame then
	local frame = CreateFrame("Frame")
	frame:RegisterEvent("PLAYER_REGEN_ENABLED")
	frame:RegisterEvent("ENCOUNTER_END")
	frame:SetScript("OnEvent", function()
		if #waiting == 0 then return end
		C_Timer.After(0, function()
			if Busy() then return end
			local list = waiting
			waiting = {}
			Open(list[#list])                                   -- one dialog; the newest
		end)
	end)
end
