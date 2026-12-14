if select(2, ...).AbortLoadForMigration then return end
--[[
	PRM member pull (CDKP-065, AD-70 §5): a member asks one officer at a time, by whisper, for what it is missing.
	Triggers: join watch, login, team switch, officer coming online, retry, and the manual Sync Now.
	Session state only; saved data is written by the Shell handlers on delivered pages. Loads right after Meta.lua;
	the SwitchContext wrapper here wraps Raid.lua's.
--]]

local _, core = ...
local CommDKP = core.CommDKP
local PRM = CommDKP.PRM
local L = core.L or {}
local W = CommDKP.Widgets

PRM.Pull = PRM.Pull or {}
local Pull = PRM.Pull

local max, floor = math.max, math.floor

------------------------------------------------
-- AD-70 §5.1: constants
------------------------------------------------
local ASK_WAIT = 4
local MANUAL_DEADLINE = 14
local MAX_ASK_MANUAL, MAX_ASK_AUTO = 3, 2
local STALL = 15
local FIRST_FRAME = { go = 15, queued = 60 }
local SETTLE_MAX = 30
local JOIN_FIRST, JOIN_RETRY = 20, 60
local BLIND_GAP = 600
local GUILD_SCAN_MIN = 10
local COOLDOWN = 30
local LOGIN_MIN, LOGIN_MAX = 20, 60
local SWITCH_DELAY, SWITCH_GAP = 2, 600
local ONLINE_MIN, ONLINE_MAX, ONLINE_GAP = 5, 15, 600
local AUTO_OFFICER_GAP = 300
local AUTO_RETRY = { 120, 300 }
local HEARD_ONLINE = 600
local GUILD_ROSTER_REQ = 120

local EXPECT_ASK, EXPECT_STREAM = 20, 120
local NEED_TICK = 15
local KEY_WAIT, KEY_TRIES = 3, 30  -- login: the character key may not be readable yet
local RH_LENGTH = 8

local CHAT = {
	UPDATING = { "CTSYNC_CHAT_UPDATING", "Updating team data from %s..." },
	UP_TO_DATE = { "CTSYNC_CHAT_UPTODATE", "Team data is up to date." },
	NO_OFFICER = { "CTSYNC_CHAT_NOOFFICER", "No officer reachable. Group with an officer, or try again when one is online. Your saved data is unchanged." },
	CUT_OFF = { "CTSYNC_CHAT_CUTOFF", "The update was interrupted. Press Sync Now to try again. Your saved data is unchanged." },
	QUEUED = { "CTSYNC_CHAT_QUEUED", "Sync will run when the encounter ends." },
	ONLY_YOU = { "CTSYNC_CHAT_ONLYYOU", "There are no other officers to sync with. Members update automatically when grouped with you, or when you show online in their guild or friends list." },
}

-- [teamId] = { attempt, cooldownUntil, outcome, outcomeAt, lastResult, lastFail, upToDateAt, asked, joinOk, join,
--              onlineAt, loginDone, retries, retry }
Pull._t = Pull._t or {}
Pull._blind = Pull._blind or {}          -- [officer] = GetTime() of the last blind whisper
local guild, friends = {}, {}            -- [canonical] = online, as last scanned
local guildAt, guildTimer, friendsRead
local loginQueue = {}
local rosterAskedAt

local function State(teamId)
	local st = Pull._t[teamId]
	if not st then
		st = { asked = {}, joinOk = {}, onlineAt = {}, retries = 0 }
		Pull._t[teamId] = st
	end
	return st
end

local function IsSecret(v)
	return issecretvalue ~= nil and issecretvalue(v) == true
end

local function IsTable(v)
	return not IsSecret(v) and type(v) == "table"
end

local function IsInt(v)
	return not IsSecret(v) and type(v) == "number" and v == floor(v) and v >= 0
end

local function Guard(fn, ...)
	local args, n = { ... }, select("#", ...)
	xpcall(function() fn(unpack(args, 1, n)) end, geterrorhandler())
end

local function Stop(timer)
	if timer then timer:Cancel() end
end

local function Me()
	return PRM.Store.CanonicalName(CommDKP:GetPlayerName())
end

local function Canonical(name)
	if IsSecret(name) or type(name) ~= "string" or name == "" then return nil end
	return PRM.Store.CanonicalName(name)
end

local function InMyGroup(name)
	local ok, grouped = pcall(CommDKP.IsPlayerInGroup, CommDKP, name)
	return ok and not IsSecret(grouped) and grouped == true
end

local function Repaint()
	local bar = PRM.ContextBar
	if bar and bar.f and bar.PaintPips then Guard(bar.PaintPips, bar) end
end

local function Say(att, code, name)
	if not att.manual or att.printed == code then return end
	att.printed = code
	local line = L[CHAT[code][1]] or CHAT[code][2]
	if name then line = string.format(line, W.SafeText(name)) end
	CommDKP:Print(line)
end

------------------------------------------------
-- Teams
------------------------------------------------
local function Membership(teamId)
	local key = PRM.Store:GetMyCharKey()
	local entry = key and PRM.Store:GetCharEntry(key)
	local membership = entry and entry.member and entry.member[teamId]
	return membership ~= nil and membership.state == "active"
end

-- The team, or nil + "readonly"|"team_readonly"|"not_member"|"archived".
local function Eligible(teamId)
	if PRM.Store.readOnly then return nil, "readonly" end
	local team = teamId and PRM:ResolveTeam(teamId)
	if not (team and type(team.meta) == "table" and type(team.roles) == "table" and Membership(teamId)) then
		return nil, "not_member"
	end
	if PRM.Store:IsTeamReadOnly(teamId) then return nil, "team_readonly" end   -- AD-75 §4.2
	if team.meta.state ~= "active" then return nil, "archived" end
	return team
end

local function MyTeams()
	local ids = {}
	local key = PRM.Store:GetMyCharKey()
	local entry = key and PRM.Store:GetCharEntry(key)
	for teamId in pairs(entry and entry.member or {}) do
		if Eligible(teamId) then ids[#ids + 1] = teamId end
	end
	table.sort(ids)
	return ids
end

local function OnlyMe(team)
	local me = Me()
	return PRM.Trust:IsOfficerNow(team, me) and #PRM.Trust:OtherOfficers(team, me) == 0
end

local function NeedsCatchUp(teamId)
	return PRM.Trust:IsWaiting(teamId) or PRM.Trust:State(teamId) == "BEHIND"
end

local function RolesHash(team, rv)
	local rop = rv >= 2 and rv <= team.roles.rv and team.roles.chain and team.roles.chain[rv]
	return rop and type(rop.h) == "string" and rop.h:sub(1, RH_LENGTH) or nil
end

local function Forked(team, rv, rh)
	local mine = rh and RolesHash(team, rv)
	return mine ~= nil and mine ~= rh
end

-- As Sync.lua: ahead of me on any author, or a newer roles version, or another branch of it.
local function Lacking(teamId, team, att)
	local ours = PRM.Ops:GetVV(teamId)
	for a, e in pairs(att.vv or {}) do
		if e.s > (ours[a] and ours[a].s or 0) then return true end
	end
	local rv = att.rv or 1
	return rv > team.roles.rv or Forked(team, rv, att.rh)
end

------------------------------------------------
-- AD-70 §5.2: known-online officers
------------------------------------------------
local function OfficersOf(team)
	local me, creator = Me(), team.roles.creator
	local out = {}
	local function Add(name)
		if name and name ~= me and PRM.Trust:IsOfficerNow(team, name) then out[#out + 1] = name end
	end
	Add(creator)
	for name in pairs(team.roles.officers or {}) do
		if name ~= creator then Add(name) end
	end
	table.sort(out)
	return out
end

local OfficerCameOnline

-- Replaces map with found; names seen offline before and online now are returned.
local function Transitions(map, found)
	local up = {}
	for name, online in pairs(found) do
		if online and map[name] == false then up[#up + 1] = name end
	end
	for name in pairs(map) do map[name] = nil end
	for name, online in pairs(found) do map[name] = online end
	table.sort(up)
	return up
end

local function Announce(up)
	for _, name in ipairs(up) do Guard(OfficerCameOnline, name) end
end

local function ScanGuild()
	guildAt = GetTime()
	local found, any = {}, false
	local ok, count = pcall(function() return GetNumGuildMembers() end)
	if not ok or IsSecret(count) or type(count) ~= "number" then return end
	for i = 1, count do
		local read, name, online = pcall(function()
			local n, _, _, _, _, _, _, _, isOnline = GetGuildRosterInfo(i)
			return n, isOnline
		end)
		name = read and Canonical(name)
		if name then
			found[name] = not IsSecret(online) and online and true or false
			any = true
		end
	end
	if any then Announce(Transitions(guild, found)) end    -- an unloaded roster says nothing
end

local function ScanFriends()
	local found = {}
	local ok, count = pcall(function() return C_FriendList.GetNumFriends() end)
	if not ok or IsSecret(count) or type(count) ~= "number" then return end
	friendsRead = true
	for i = 1, count do
		local read, info = pcall(function() return C_FriendList.GetFriendInfoByIndex(i) end)
		if read and IsTable(info) then
			local name = Canonical(info.name)
			if name then found[name] = not IsSecret(info.connected) and info.connected and true or false end
		end
	end
	Announce(Transitions(friends, found))
end

-- At most one guild scan per GUILD_SCAN_MIN, trailing.
local function GuildChanged()
	if guildTimer then return end
	local wait = guildAt and guildAt + GUILD_SCAN_MIN - GetTime() or 0
	if wait <= 0 then return ScanGuild() end
	guildTimer = C_Timer.NewTimer(wait, function()
		guildTimer = nil
		ScanGuild()
	end)
end

-- { { name, src } }, preference order: group, joinok, heard (newest first), guild, friend.
function Pull:OnlineOfficers(teamId)
	local out = {}
	local team = PRM:ResolveTeam(teamId)
	if not (team and type(team.roles) == "table") then return out end
	if not guildAt then ScanGuild() end
	if not friendsRead then ScanFriends() end
	local st = State(teamId)
	local now, server = GetTime(), GetServerTime()
	local heardBy = PRM.Trust:Runtime(teamId).heardBy or {}
	local ranked = {}
	for _, name in ipairs(OfficersOf(team)) do
		local attest = team.attest and team.attest[name]
		local at = max(heardBy[name] or 0, type(attest) == "table" and type(attest.at) == "number" and attest.at or 0)
		local rank, src, age = nil, nil, 0
		if InMyGroup(name) then rank, src = 1, "group"
		elseif st.joinOk[name] and now - st.joinOk[name] <= HEARD_ONLINE then rank, src = 2, "joinok"
		elseif at > 0 and server - at <= HEARD_ONLINE then rank, src, age = 3, "heard", server - at
		elseif guild[name] then rank, src = 4, "guild"
		elseif friends[name] then rank, src = 5, "friend" end
		if rank then ranked[#ranked + 1] = { name = name, src = src, rank = rank, age = age } end
	end
	table.sort(ranked, function(a, b)
		if a.rank ~= b.rank then return a.rank < b.rank end
		if a.age ~= b.age then return a.age < b.age end
		return a.name < b.name
	end)
	for i, c in ipairs(ranked) do out[i] = { name = c.name, src = c.src } end
	return out
end

-- Known online, then (manual only) the others not whispered blind lately: Creator first, then by name.
local function ManualQueue(teamId, team)
	local queue, known = {}, {}
	for _, c in ipairs(Pull:OnlineOfficers(teamId)) do
		known[c.name] = true
		queue[#queue + 1] = { name = c.name }
	end
	local others = OfficersOf(team)
	local creator = team.roles.creator
	table.sort(others, function(a, b)
		if (a == creator) ~= (b == creator) then return a == creator end
		return a < b
	end)
	local now = GetTime()
	for _, name in ipairs(others) do
		local stamp = Pull._blind[name]
		if not known[name] and not (stamp and now - stamp < BLIND_GAP) then
			queue[#queue + 1] = { name = name, blind = true }
		end
	end
	for i = #queue, MAX_ASK_MANUAL + 1, -1 do queue[i] = nil end
	return queue
end

-- Each officer at most once per AUTO_OFFICER_GAP, except the target of a join watch and a retry.
local function AutoQueue(teamId, opts)
	local st = State(teamId)
	local now = GetTime()
	local queue = {}
	for _, c in ipairs(Pull:OnlineOfficers(teamId)) do
		local target = c.name == opts.target
		local last = st.asked[c.name]
		if opts.ignoreGap or (target and opts.targetIgnoresGap) or not last or now - last >= AUTO_OFFICER_GAP then
			table.insert(queue, target and 1 or #queue + 1, { name = c.name })
		end
	end
	for i = #queue, MAX_ASK_AUTO + 1, -1 do queue[i] = nil end
	return queue
end

------------------------------------------------
-- AD-70 §5.6: attempt state machine
------------------------------------------------
local AskNext, NextLogin, StartAuto, Settle

local function Live(teamId, att)
	local st = Pull._t[teamId]
	return st ~= nil and st.attempt == att
end

local function After(teamId, att, delay, fn)
	Stop(att.timer)
	att.timer = C_Timer.NewTimer(delay, function()
		att.timer = nil
		if Live(teamId, att) then fn() end
	end)
end

-- Ends the attempt without an outcome.
local function Drop(teamId, att)
	Stop(att.timer)
	Stop(att.deadline)
	att.timer, att.deadline = nil, nil
	State(teamId).attempt = nil
	if att.w == "login" then C_Timer.After(0, function() NextLogin() end) end
end

local function ScheduleRetry(teamId)
	local st = State(teamId)
	local delay = AUTO_RETRY[st.retries + 1]
	if not delay then return end
	st.retries = st.retries + 1
	Stop(st.retry)
	st.retry = C_Timer.NewTimer(delay, function()
		st.retry = nil
		StartAuto(teamId, "retry", { ignoreGap = true })      -- sends nothing if no officer is known online
	end)
end

local function Finish(teamId, att, code)
	if not Live(teamId, att) then return end
	local st = State(teamId)
	Drop(teamId, att)
	if code == "UP_TO_DATE" then
		Guard(PRM.Trust.ClearAwaitFull, PRM.Trust, teamId)    -- D-70.20: before the repaint
		st.upToDateAt, st.lastFail, st.retries = GetTime(), nil, 0
		Stop(st.retry)
		st.retry = nil
	elseif code == "NO_OFFICER" or code == "CUT_OFF" then
		st.lastFail = code
	end
	if att.manual then                                        -- D-70.32: only a manual press has a result
		st.lastResult, st.outcome, st.outcomeAt = code, code, GetTime()
		Say(att, code)
	elseif code == "CUT_OFF" or (code == "NO_OFFICER" and att.replies == 0 and att.busy > 0 and att.busy == att.sends) then
		ScheduleRetry(teamId)
	end
	Repaint()
end

local function Wait(teamId, att, delay)
	After(teamId, att, delay, function() Finish(teamId, att, "CUT_OFF") end)
end

-- Frames from officer: the join watch and every attempt on them listen through one pair of callbacks.
local Watch

local function OnProgress(officer)
	for teamId, st in pairs(Pull._t) do
		local att, join = st.attempt, st.join
		local mine = att ~= nil and att.officer == officer
		local joined = join ~= nil and join.from == officer
		if mine or joined then
			PRM.Trust:Runtime(teamId).lastFrame = GetServerTime()   -- D-70.22
			Watch(officer, EXPECT_STREAM)
			if joined then join.lastFrame, join.done = GetTime(), nil end
			if mine then
				att.progressed = true
				if att.phase == "updating" and not att.settling then
					Wait(teamId, att, STALL)
				elseif att.phase == "asking" then
					After(teamId, att, ASK_WAIT, function() AskNext(teamId, att) end)
				end
			end
		end
	end
end

local function OnDone(officer, ok)
	for teamId, st in pairs(Pull._t) do
		local att, join = st.attempt, st.join
		if join and join.from == officer then join.done = ok == true end
		if att and att.officer == officer then
			if att.phase == "updating" then
				if ok then Settle(teamId, att) else Finish(teamId, att, "CUT_OFF") end
			elseif att.phase == "asking" and ok then
				att.streamDone = true                            -- the pages overtook the PULLR
			end
		end
	end
end

Watch = function(officer, ttl)
	PRM.Frames:Expect(officer, PRM.Wire.PREFIXES.SYNC, { ttl = ttl,
		onProgress = function() Guard(OnProgress, officer) end,
		onDone = function(_, ok) Guard(OnDone, officer, ok) end })
end

-- The stream is complete: wait for the rebuild, then compare with what the officer said it held.
Settle = function(teamId, att)
	if att.settling then return end
	att.settling = true
	local since = GetTime()
	local function Look()
		if PRM.Ops:IsPending(teamId) and GetTime() - since < SETTLE_MAX then
			return After(teamId, att, 1, Look)
		end
		local team = Eligible(teamId)
		if not team then return Drop(teamId, att) end
		if not Lacking(teamId, team, att) then return Finish(teamId, att, "UP_TO_DATE") end
		if att.reasked then return Finish(teamId, att, "CUT_OFF") end
		att.reasked = true                                     -- a stream is capped: ask the same officer once more
		att.queue = { { name = att.officer } }
		AskNext(teamId, att)
	end
	After(teamId, att, 0, Look)
end

local function Queue(teamId, att)
	local st = State(teamId)
	Stop(att.deadline)
	att.deadline = nil
	att.phase, att.officer, att.r = "queued", nil, nil
	st.outcome, st.outcomeAt, st.lastResult = "QUEUED", GetTime(), "QUEUED"
	Say(att, "QUEUED")
	local function Poll()
		if CommDKP:IsMessagingRestricted() then return After(teamId, att, 1, Poll) end
		att.resume()
	end
	att.resume = function()
		if not Live(teamId, att) or att.phase ~= "queued" or CommDKP:IsMessagingRestricted() then return end
		local team = Eligible(teamId)
		if not team then
			Drop(teamId, att)
			st.outcome = nil
			return Repaint()
		end
		Stop(att.timer)
		att.timer = nil
		att.phase, att.reasked, st.outcome = "asking", nil, nil
		att.queue = ManualQueue(teamId, team)
		AskNext(teamId, att)
		Repaint()
	end
	After(teamId, att, 1, Poll)
	Repaint()
end

-- true: asked, or the attempt moved on by itself. false: nothing was sent, try the next one.
local function Ask(teamId, att, c)
	if CommDKP:IsMessagingRestricted() then
		if att.manual then Queue(teamId, att) else Drop(teamId, att) end
		return true
	end
	local team = Eligible(teamId)
	if not team then
		Drop(teamId, att)
		return true
	end
	local vv = {}
	for a, e in pairs(PRM.Ops:GetVV(teamId)) do vv[a] = { s = e.s } end
	att.officer, att.phase, att.r = c.name, "asking", string.format("%04x", math.random(0, 65535))
	att.progressed, att.streamDone, att.settling = nil, nil, nil
	Watch(c.name, EXPECT_ASK)
	local sent = PRM.Wire:Send(teamId, "PULL",{ r = att.r, fc = PRM.Frames.VERSION, w = att.w, vv = vv,
		rh = RolesHash(team, team.roles.rv), rf = att.forked[c.name] }, "WHISPER", c.name)
	if not sent then
		att.officer, att.r = nil, nil
		return false
	end
	att.sends = att.sends + 1
	local st = State(teamId)
	if c.blind then Pull._blind[c.name] = GetTime() end
	if not att.manual then
		st.asked[c.name] = GetTime()
	elseif not att.deadline and not att.reasked then
		att.deadline = C_Timer.NewTimer(MANUAL_DEADLINE, function()
			att.deadline = nil
			if Live(teamId, att) and att.phase == "asking" then Finish(teamId, att, "NO_OFFICER") end
		end)
	end
	After(teamId, att, ASK_WAIT, function() AskNext(teamId, att) end)
	return true
end

AskNext = function(teamId, att)
	if not Live(teamId, att) then return end
	Stop(att.timer)
	att.timer = nil
	local c = table.remove(att.queue, 1)
	while c do
		if Ask(teamId, att, c) then return Repaint() end
		c = table.remove(att.queue, 1)
	end
	Finish(teamId, att, att.reasked and "CUT_OFF" or "NO_OFFICER")
end

local function NewAttempt(teamId, w, manual, queue)
	local att = { w = w, manual = manual, phase = "asking", queue = queue, sends = 0, replies = 0, busy = 0,
		forked = {} }
	State(teamId).attempt = att
	return att
end

-- opts = { target, targetIgnoresGap, ignoreGap }. true if a PULL attempt started.
StartAuto = function(teamId, w, opts)
	local team = Eligible(teamId)
	if not team or State(teamId).attempt or OnlyMe(team) or CommDKP:IsMessagingRestricted() then return false end
	local queue = AutoQueue(teamId, opts or {})
	if #queue == 0 then return false end
	AskNext(teamId, NewAttempt(teamId, w, false, queue))
	return true
end

------------------------------------------------
-- AD-70 §5.6 step 6: the officer's answer
------------------------------------------------
local function ReadVV(vv)
	local out = {}
	for a, e in pairs(IsTable(vv) and vv or {}) do
		if not IsSecret(a) and type(a) == "string" and IsTable(e) and IsInt(e.s) then out[a] = { s = e.s } end
	end
	return out
end

PRM.Shell.HANDLERS.PULLR = function(team, env, from, dist)
	local teamId = env.t
	if dist ~= "WHISPER" or not PRM.Trust:IsOfficerNow(team, from) then return false end
	local st = Pull._t[teamId]
	local att = st and st.attempt
	local d = env.d
	local r, status = d.r, d.st
	if not (att and att.phase == "asking" and att.officer == from and not IsSecret(r) and r == att.r)
		or IsSecret(status) then
		return false
	end
	if not (status == "up" or status == "go" or status == "queued" or status == "busy") then return false end

	PRM.Trust:NoteHeard(teamId, from)
	if IsTable(d.vv) then PRM.Trust:OnDirectHead(team, from, d.vv, env.rv) end
	PRM.Frames:NoteCap(from, d.fc)
	att.vv, att.rv = ReadVV(d.vv), env.rv
	att.rh = not IsSecret(d.rh) and type(d.rh) == "string" and #d.rh == RH_LENGTH and d.rh or nil

	local behind = status == "up" and Lacking(teamId, team, att)
	if behind and Forked(team, att.rv, att.rh) then att.forked[from] = true end
	if status == "busy" or behind then
		att.busy = att.busy + 1
		AskNext(teamId, att)
	elseif status == "up" then
		att.replies = att.replies + 1
		Finish(teamId, att, "UP_TO_DATE")
	else
		att.replies = att.replies + 1
		Stop(att.deadline)
		att.deadline = nil
		att.phase = "updating"
		Watch(from, EXPECT_STREAM)
		Say(att, "UPDATING", from)
		if att.streamDone then
			Settle(teamId, att)
		else
			Wait(teamId, att, att.progressed and STALL or FIRST_FRAME[status])
		end
		Repaint()
	end
	return true
end

------------------------------------------------
-- AD-70 §5.3: public API
------------------------------------------------
function Pull:SyncNow(teamId)
	local team, why = Eligible(teamId)
	if not team then return false, why end
	local st = State(teamId)
	local att = st.attempt
	if att and att.manual then return false, "busy" end
	if st.cooldownUntil and GetTime() < st.cooldownUntil then return false, "cooldown" end
	if att then Drop(teamId, att) end                         -- the press takes over from an automatic attempt
	st.cooldownUntil = GetTime() + COOLDOWN
	st.outcome, st.outcomeAt = nil, nil
	att = NewAttempt(teamId, "manual", true, {})
	if OnlyMe(team) then
		Finish(teamId, att, "ONLY_YOU")
		return true, "only_you"
	end
	if CommDKP:IsMessagingRestricted() then
		Queue(teamId, att)
		return true, "queued"
	end
	att.queue = ManualQueue(teamId, team)
	AskNext(teamId, att)
	if st.attempt == att then
		return true, att.phase == "queued" and "queued" or "started"
	end
	return true, "no_officer"
end

function Pull:IsActive(teamId)
	local st = self._t[teamId]
	local att = st and st.attempt
	return att ~= nil and (att.phase == "asking" or att.phase == "updating")
end

function Pull:UIState(teamId)
	local st = self._t[teamId] or {}
	local att = st.attempt
	local officer                                             -- D-70.33: with no attempt, the join push sender
	if att then
		officer = att.officer
	elseif st.join and st.join.lastFrame then
		officer = st.join.from
	end
	return { manual = att and att.manual and att.phase or nil, auto = att ~= nil and not att.manual,
		outcome = st.outcome, outcomeAt = st.outcomeAt, officer = officer,
		cooldownLeft = max(0, (st.cooldownUntil or 0) - GetTime()), lastResult = st.lastResult,
		lastFail = st.lastFail }
end

------------------------------------------------
-- AD-70 §5.4: join watch
------------------------------------------------
function Pull:OnJoined(teamId, from)
	local name = Canonical(from)
	if not name or PRM.Store.readOnly or PRM.Store:IsTeamReadOnly(teamId) then return end   -- AD-75 §4.2
	local st = State(teamId)
	local join = { from = name, at = GetTime() }
	st.join = join
	st.joinOk[name] = join.at
	Watch(name, EXPECT_STREAM)
	local function Check(last)
		if st.join ~= join then return end
		local arriving = join.lastFrame and join.done == nil and GetTime() - join.lastFrame < STALL
		local complete = join.done == true and not NeedsCatchUp(teamId)
		if not (arriving or complete or (st.upToDateAt and st.upToDateAt >= join.at)) then
			StartAuto(teamId, "join", { target = name, targetIgnoresGap = true })
		end
		if last then st.join = nil end
	end
	C_Timer.After(JOIN_FIRST, function() Check(false) end)
	C_Timer.After(JOIN_RETRY, function() Check(true) end)
end

-- AD-71 §7.2: an officer invited me to a team I am already in. My verified PULL is what shows them I joined.
-- true if an attempt started.
function Pull:OnInvited(teamId, from)
	local name = Canonical(from)
	if not name or PRM.Store.readOnly or PRM.Store:IsTeamReadOnly(teamId) then return false end   -- AD-75 §4.2
	State(teamId).joinOk[name] = GetTime()
	return StartAuto(teamId, "invite", { target = name, targetIgnoresGap = true })
end

------------------------------------------------
-- AD-70 §5.5: automatic triggers
------------------------------------------------
function Pull:OnTeamActivated(teamId)
	if not Eligible(teamId) then return end                    -- nothing is sent for a team I have left
	if IsInGroup() then return PRM.SyncEngine:GroupCatchUp(teamId) end
	if Pull._loginPending then return end                      -- the login pass covers it, after its jitter (D-70.26)
	C_Timer.After(SWITCH_DELAY, function()
		if IsInGroup() or not Eligible(teamId) then return end
		local at = State(teamId).upToDateAt
		if at and GetTime() - at < SWITCH_GAP and not NeedsCatchUp(teamId) then return end
		StartAuto(teamId, "switch")
	end)
end

OfficerCameOnline = function(name)
	if PRM.Store.readOnly or name == Me() then return end
	for _, teamId in ipairs(MyTeams()) do
		local team = Eligible(teamId)
		local st = State(teamId)
		local last = st.onlineAt[name]
		if PRM.Trust:IsOfficerNow(team, name) and (not st.upToDateAt or NeedsCatchUp(teamId))
			and not (last and GetTime() - last < ONLINE_GAP) then
			st.onlineAt[name] = GetTime()
			C_Timer.After(math.random(ONLINE_MIN, ONLINE_MAX), function()
				if not State(teamId).upToDateAt or NeedsCatchUp(teamId) then
					StartAuto(teamId, "online", { target = name })
				end
			end)
		end
	end
end

local function OfficerInGroup(team)
	for _, name in ipairs(OfficersOf(team)) do
		if InMyGroup(name) then return true end
	end
	return false
end

-- The login teams, one at a time: the next starts when this one's attempt ends.
NextLogin = function()
	while loginQueue[1] do
		local teamId = table.remove(loginQueue, 1)
		local team = Eligible(teamId)
		if team and not State(teamId).loginDone then
			State(teamId).loginDone = true
			if not OfficerInGroup(team) and StartAuto(teamId, "login") then return end
		end
	end
end

local function Login(tries)
	if PRM.Store.readOnly then return end
	if not PRM.Store:GetMyCharKey() then
		if tries < KEY_TRIES then
			C_Timer.After(KEY_WAIT, function() Login(tries + 1) end)
		else
			Pull._loginPending = nil
		end
		return
	end
	Pull._loginPending = nil
	loginQueue = {}
	local ctx = PRM:GetActiveContext()
	local active = ctx and PRM:IsPRMContext(ctx) and ctx.teamId or nil
	if active then loginQueue[1] = active end
	for _, teamId in ipairs(MyTeams()) do
		if teamId ~= active and PRM.Trust:IsWaiting(teamId) then loginQueue[#loginQueue + 1] = teamId end
	end
	NextLogin()
end

-- Online arrivals are only seen while the guild roster is refreshed: ask for it while it matters.
local function RequestRoster()
	if PRM.Store.readOnly or not (C_GuildInfo and C_GuildInfo.GuildRoster) then return end
	if rosterAskedAt and GetTime() - rosterAskedAt < GUILD_ROSTER_REQ then return end
	for _, teamId in ipairs(MyTeams()) do
		if NeedsCatchUp(teamId) and #Pull:OnlineOfficers(teamId) == 0 then
			rosterAskedAt = GetTime()
			pcall(C_GuildInfo.GuildRoster)
			return
		end
	end
end

-- The offline notice for a name just asked ends that wait at once.
local onOffline = PRM.Wire.onOffline
PRM.Wire.onOffline = function(name)
	if onOffline then onOffline(name) end
	local lower = name:lower()
	for teamId, st in pairs(Pull._t) do
		local att = st.attempt
		if att and att.phase == "asking" and att.officer and att.officer:lower() == lower then
			local r = att.r                                      -- the line may be filtered once per chat frame
			C_Timer.After(0, function()
				if Live(teamId, att) and att.phase == "asking" and att.r == r then AskNext(teamId, att) end
			end)
		end
	end
end

local SwitchContext = PRM.SwitchContext
function PRM:SwitchContext(newCtx, opts)
	local ok, why = SwitchContext(self, newCtx, opts)
	if ok and why ~= "same" and newCtx.mode == "PRM" then
		C_Timer.After(0, function() Pull:OnTeamActivated(newCtx.teamId) end)
	end
	return ok, why
end

------------------------------------------------
-- Events
------------------------------------------------
local function LockdownMayHaveEnded()
	C_Timer.After(0, function()
		for _, st in pairs(Pull._t) do
			local att = st.attempt
			if att and att.phase == "queued" then att.resume() end
		end
	end)
end

if CreateFrame then
	local frame = CreateFrame("Frame")
	frame:RegisterEvent("PLAYER_LOGIN")
	frame:RegisterEvent("PLAYER_ENTERING_WORLD")
	frame:RegisterEvent("GUILD_ROSTER_UPDATE")
	frame:RegisterEvent("FRIENDLIST_UPDATE")
	frame:RegisterEvent("ENCOUNTER_END")
	frame:RegisterEvent("PLAYER_REGEN_ENABLED")
	frame:SetScript("OnEvent", function(_, event, isInitialLogin, isReloadingUi)
		if PRM.Store.readOnly then return end
		if event == "GUILD_ROSTER_UPDATE" then
			GuildChanged()
		elseif event == "FRIENDLIST_UPDATE" then
			ScanFriends()
		elseif event == "PLAYER_LOGIN" then
			Pull._ticker = Pull._ticker or C_Timer.NewTicker(NEED_TICK, RequestRoster)
		elseif event == "PLAYER_ENTERING_WORLD" then
			if isInitialLogin or isReloadingUi then
				Pull._loginPending = true
				C_Timer.After(math.random(LOGIN_MIN, LOGIN_MAX), function() Login(1) end)
			end
		else
			LockdownMayHaveEnded()
		end
	end)
end
