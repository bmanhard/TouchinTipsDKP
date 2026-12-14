if select(2, ...).AbortLoadForMigration then return end
--[[
	CDKP-035 (AD-41 §5): join by team code (JOINREQ / JOINOK), the officers' session request queue, the 7-day pending
	store with one retry per login, and the membership watcher (removed, dissolved, new Leader). The only identity used
	is the sender the server reports. A joiner stores nothing but the pending entry until a JOINOK passes every check.
	Loads before TeamDialogs.lua: dialogs and messaging are only referenced at call time.
--]]

local _, core = ...
local CommDKP = core.CommDKP
local PRM = CommDKP.PRM
local L = core.L or {}
local W = CommDKP.Widgets

PRM.Join = PRM.Join or {}
local Join = PRM.Join

Join.listeners = Join.listeners or {}                          -- { [fn] = true }: fn(event, teamId, info)
Join._queue = Join._queue or {}                                -- [teamId] = { { name, cl, at } }, session only

local floor = math.floor

local BUCKET = "0"
local RATE_SECONDS = 60
local PENDING_SECONDS = 7 * 86400
local MEMBER_CAP, QUEUE_CAP = 10, 20
local CHAIN_CAP = 256
local FOUNDER_NAME_MAX, TEAM_NAME_MAX, NOTE_MAX = 64, 32, 80
local MAX_INT = 4503599627370496                               -- 2^52
local LOGIN_DELAY, LOGIN_TRIES = 3, 30
local RECHECK_SECONDS, RECHECK_TRIES = 20, 15

local heard = {}                                               -- [teamId .. "\0" .. requester] = GetTime()
local retried = {}                                             -- [teamId] = true: retried during this login
local seen = {}                                                -- [teamId] = { creator, state } last announced
local recheck = {}                                             -- [teamId] = tries: a removal waiting for sync
local approving = {}                                           -- [teamId .. "\0" .. requester]: Approve is answering

local function IsSecret(v)
	return issecretvalue ~= nil and issecretvalue(v) == true
end

local function IsText(v)
	return not IsSecret(v) and type(v) == "string"
end

local function IsTable(v)
	return not IsSecret(v) and type(v) == "table"
end

local function IsInt(v)
	return not IsSecret(v) and type(v) == "number" and v == floor(v) and v >= 0 and v <= MAX_INT
end

local function Me()
	return PRM.Store.CanonicalName(CommDKP:GetPlayerName())
end

-- My character key and saved entry, or nil until my full name and faction are known.
local function MyEntry()
	local key = PRM.Store:GetMyCharKey()
	if not key then return nil end
	return key, PRM.Store:GetCharEntry(key)
end

local function IsActiveMember(teamId)
	local _, entry = MyEntry()
	local membership = entry and entry.member and entry.member[teamId]
	return membership ~= nil and membership.state == "active"
end

local function Pending(teamId)
	local _, entry = MyEntry()
	local p = entry and type(entry.pending) == "table" and entry.pending[teamId]
	return type(p) == "table" and p or nil
end

local function SetPending(teamId, value)
	if PRM.Store.readOnly then return end
	local key = PRM.Store:GetMyCharKey()
	local entry = key and PRM.Store:EnsureCharEntry(key)
	if entry then entry.pending[teamId] = value end
end

local function Fresh(p)
	return type(p.ts) == "number" and GetServerTime() - p.ts <= PENDING_SECONDS
end

local function Notify(event, teamId, info)
	for fn in pairs(Join.listeners) do
		xpcall(function() fn(event, teamId, info) end, geterrorhandler())
	end
end

local function TeamName(team)
	return W.StripEscapes(team.meta.name)
end

local function ClassHint(cl)
	if not (IsText(cl) and #cl <= 12 and cl:match("^[A-Z]+$")) then return nil end
	if type(RAID_CLASS_COLORS) == "table" and not RAID_CLASS_COLORS[cl] then return nil end
	return cl
end

local function MyClass()
	local _, class = UnitClass("player")
	return ClassHint(class)
end

-- AD-70 §4.5: fc says I take framed whispers. Officers without AD-70 ignore it.
local function RequestData()
	return { cl = MyClass(), fc = PRM.Frames and PRM.Frames.VERSION or nil }
end

local function OnRoster(team, name)
	local rows = team.mat and team.mat.DKPTable and team.mat.DKPTable[BUCKET]
	for _, row in pairs(rows or {}) do
		if type(row) == "table" and row.player == name then return true end
	end
	return false
end

------------------------------------------------
-- AD-41 §5.3: joiner side
------------------------------------------------
-- Seconds until another request for teamId may be sent (0: now).
function Join:RateLeft(teamId)
	local p = Pending(teamId)
	if not (p and type(p.sentAt) == "number") then return 0 end
	local left = p.sentAt + RATE_SECONDS - GetServerTime()
	return (left > 0 and left <= RATE_SECONDS) and left or 0
end

-- ok, why: "sent"|"rate"|"cap"|"already"|"bare_ungrouped"|"not_ready"|"readonly"|"team_readonly"|"invalid_id"|"not_full_name"|
-- <Wire reason>. When sent, a third value says where: "whisper"|"group".
function Join:Request(teamId, contact)
	local Store = PRM.Store
	if Store.readOnly then return false, "readonly" end
	if not Store:GetMyCharKey() then return false, "not_ready" end
	if not Store.IsValidTeamId(teamId) then return false, "invalid_id" end
	if Store:IsTeamReadOnly(teamId) then return false, "team_readonly" end   -- AD-75 §4.2
	if contact ~= nil then
		contact = Store.CanonicalName(contact)
		if not (contact and Store.IsFullName(contact)) then return false, "not_full_name" end
	end
	if IsActiveMember(teamId) then return false, "already" end
	if PRM.Dialogs.Counts().member >= MEMBER_CAP then return false, "cap" end
	if self:RateLeft(teamId) > 0 then return false, "rate" end

	local grouped = IsInGroup() and (contact == nil or CommDKP:IsPlayerInGroup(contact) == true)
	if not (grouped or contact) then return false, "bare_ungrouped" end

	local before = Pending(teamId)
	SetPending(teamId, { contact = contact, ts = before and Fresh(before) and before.ts or GetServerTime(),
		sentAt = GetServerTime() })                            -- stored first: the answer may be immediate
	local ok, why
	if grouped then
		ok, why = PRM.Wire:Send(teamId, "JOINREQ", RequestData())
	else
		ok, why = PRM.Wire:Send(teamId, "JOINREQ", RequestData(), "WHISPER", contact)
	end
	if not ok then
		SetPending(teamId, before)
		return false, why
	end
	return true, "sent", grouped and "group" or "whisper"
end

-- AC-35.4: the offered team, or nil + why. Reads only: the chain is replayed on a record that is never stored.
local function ReadOffer(teamId, d)
	local Store = PRM.Store
	local m, chain = d.m, d.chain
	if not (IsTable(m) and IsTable(chain)) then return nil, "shape" end
	local name, founder, created, note = m.n, m.f, m.c, m.no
	if not IsText(name) or name:find("|", 1, true) or name:find("[%z\1-\31]") then return nil, "name" end
	local length = select(2, name:gsub("[^\128-\191]", ""))
	if length < 1 or length > TEAM_NAME_MAX or #name > TEAM_NAME_MAX * 4 then return nil, "name" end
	if not (IsText(founder) and #founder <= FOUNDER_NAME_MAX and Store.CanonicalName(founder) == founder
		and Store.IsFullName(founder) and not founder:find("|", 1, true)) then
		return nil, "founder"
	end
	if not IsInt(created) then return nil, "created" end
	if Store.B36(Store.H32(founder)) ~= teamId:match("%.([0-9a-z]+)$") then return nil, "founder_hash" end

	local count = 0
	for _ in pairs(chain) do
		count = count + 1
		if count > CHAIN_CAP then return nil, "chain_long" end
	end
	local byRv = {}
	for _, rop in pairs(chain) do
		local rv = IsTable(rop) and rop.rv
		if not (IsInt(rv) and rv >= 2 and rv <= count + 1) or byRv[rv] then return nil, "chain_gap" end
		byRv[rv] = rop
	end
	local temp = { meta = { id = teamId, name = name, name0 = name, founder = founder, createdAt = created, state = "active" },
		roles = { rv = 1, creator = founder, officers = {}, cutoffs = {}, chain = byRv } }
	local tip = PRM.Trust:Snapshot(temp, count + 1)           -- nil unless every supplied entry replays
	if not tip then return nil, "chain_invalid" end
	if tip.dissolvedRv then return nil, "dissolved" end

	note = IsText(note) and W.StripEscapes(note) or ""
	if #note > NOTE_MAX * 4 then note = "" end
	return { name = name, note = note, founder = founder, created = created, tip = tip }
end

local function NewRecord(teamId, offer)
	local Store = PRM.Store
	local rec = {
		meta = { id = teamId, name = offer.name, name0 = offer.name, note = offer.note, founder = offer.founder,
			createdAt = offer.created, state = "active" },
		roles = { rv = 1, creator = offer.founder, officers = {}, cutoffs = {}, chain = {} },
		log = {},
		attest = {},
		quorum = {},
		quarantine = {},
		lamport = 0,
		mat = Store:CreateMaterializedTables(),
		db = Store:SynthesizeTeamDB(offer.name, CommDKP:InitializeCommDKPDB({})),   -- never my guild's settings
	}
	Store:AttachDefaultsProxy(rec)
	return rec
end

local function Declined(teamId, p, from)
	if p.contact ~= nil then
		if from ~= p.contact then return end
	elseif not CommDKP:IsPlayerInGroup(from) then
		return
	end
	SetPending(teamId, nil)
	Notify("declined", teamId, {})
end

local function Accepted(teamId, p, from, d)
	local Store = PRM.Store
	local offer, why = ReadOffer(teamId, d)
	if not offer then
		PRM:Trace("join: offer ignored (%s)", why)
		return
	end
	if from ~= p.contact and not PRM.Roles.Allows(PRM.Roles.RoleOf(offer.tip, from), "any.officer") then
		PRM:Trace("join: offer from a sender who is neither the contact nor an officer ignored")
		return
	end
	local team = Store:GetTeam(teamId)
	if team and not (type(team.meta) == "table" and type(team.roles) == "table" and team.meta.founder == offer.founder) then
		PRM:Trace("join: offer does not match the stored team")
		return
	end
	if PRM.Dialogs.Counts().member >= MEMBER_CAP then
		CommDKP:Print(L["CTEAM_MEMBER_CAP"] or "You're a member of 10 teams, the most allowed. Leave one to join another.")
		return                                                 -- the request stays pending
	end
	if not team then
		team = NewRecord(teamId, offer)
		if not Store:InsertTeam(team) then return end
	end
	if not Store:SetMembership(Store:GetMyCharKey(), teamId, "active") then return end
	PRM.Trust:IngestRolesChain(team, d.chain, from)
	seen[teamId] = { creator = team.roles.creator, state = team.meta.state }   -- history is not news to a joiner
	SetPending(teamId, nil)
	local auto = not IsSecret(d.auto) and d.auto == true
	Notify("ok", teamId, { name = TeamName(team), auto = auto })
	if PRM.Pull and PRM.Pull.OnJoined then xpcall(function() PRM.Pull:OnJoined(teamId, from) end, geterrorhandler()) end
	if PRM.ContextBar and PRM.ContextBar.f then PRM.ContextBar:Refresh() end
	local dialogs = PRM.Dialogs
	if not (dialogs.IsJoinWatching and dialogs:IsJoinWatching(teamId)) then
		CommDKP:Print(string.format(L["CTEAM_JOIN_CHAT_OK"] or "You joined %s (Community Team).", TeamName(team)))
	end
end

-- The answer to my request, for a team I am not (yet) an active member of.
PRM.Shell.PREMEMBER.JOINOK = function(env, from, dist)
	if dist ~= "WHISPER" or PRM.Store.readOnly then return end
	local p = Pending(env.t)
	if not (p and Fresh(p)) then return end
	local ok = env.d.ok
	if IsSecret(ok) then return end
	if ok == false then
		Declined(env.t, p, from)
	elseif ok == true then
		Accepted(env.t, p, from, env.d)
	end
end

-- AD-41 §5.3.4: expire old requests, and resend those with a contact once per login. Bare codes are not retried.
function Join:OnLogin()
	if PRM.Store.readOnly then return end
	local _, entry = MyEntry()
	if not (entry and type(entry.pending) == "table") then return end
	local ids = {}
	for teamId in pairs(entry.pending) do ids[#ids + 1] = teamId end
	table.sort(ids)
	for _, teamId in ipairs(ids) do
		local p = Pending(teamId)
		if not (p and Fresh(p)) or IsActiveMember(teamId) then
			SetPending(teamId, nil)
		elseif p.contact and not retried[teamId] and self:RateLeft(teamId) == 0 then
			retried[teamId] = true
			if PRM.Wire:Send(teamId, "JOINREQ", RequestData(), "WHISPER", p.contact) then p.sentAt = GetServerTime() end
		end
	end
end

------------------------------------------------
-- AD-41 §5.4: officer side
------------------------------------------------
-- Creator or Co-Leader with an active membership in an active team, and not a former Creator.
local function MayAnswer(teamId)
	local team = PRM:ResolveTeam(teamId)
	local ctx = team and PRM:TeamContext(teamId)
	if not (ctx and CommDKP:CanManage("roster.edit", nil, ctx)) then return nil end
	if PRM.Trust:IsFormerCreator(team, Me()) then return nil end
	return team, ctx
end

local function RowOf(teamId, name)
	for i, row in ipairs(Join._queue[teamId] or {}) do
		if row.name == name then return i, row end
	end
	return nil
end

local function RemoveRow(teamId, name)
	local i = RowOf(teamId, name)
	if not i then return end
	table.remove(Join._queue[teamId], i)
	Notify("queue", teamId, {})
end

function Join:Queue(teamId)
	local out = {}
	if not MayAnswer(teamId) then return out end
	for i, row in ipairs(self._queue[teamId] or {}) do
		out[i] = { name = row.name, cl = row.cl, at = row.at }
	end
	return out
end

local function SendAccept(teamId, team, target, auto)
	local chain = {}
	for rv = 2, team.roles.rv do chain[#chain + 1] = team.roles.chain and team.roles.chain[rv] end
	local meta = team.meta
	return PRM.Wire:Send(teamId, "JOINOK", { ok = true, auto = auto, chain = chain,
		m = { n = meta.name0 or meta.name, no = meta.note or "", f = meta.founder, c = meta.createdAt } }, "WHISPER", target)
end

PRM.Shell.HANDLERS.JOINREQ = function(team, env, from)
	local teamId = env.t
	if not MayAnswer(teamId) then return false end
	local fc = env.d.fc
	if IsInt(fc) and fc >= 1 then PRM.Frames:NoteCap(from, fc) end
	local now, key = GetTime(), teamId .. "\0" .. from
	if heard[key] and now - heard[key] < RATE_SECONDS then return false end
	heard[key] = now
	if PRM.Ops:IsPending(teamId) then PRM.Ops:MaterializeNow(teamId) end
	if OnRoster(team, from) then
		RemoveRow(teamId, from)
		if PRM.Roster then PRM.Roster:FlipToAddon(teamId, from, ClassHint(env.d.cl)) end   -- AD-43 §3.3
		if not SendAccept(teamId, team, from, true) then return false end
		PRM.SyncEngine:Push(teamId, from)
		return true
	end
	if RowOf(teamId, from) then return true end
	local list = Join._queue[teamId] or {}
	Join._queue[teamId] = list
	if #list >= QUEUE_CAP then
		PRM:Trace("join: request queue full, request dropped")
		return false
	end
	list[#list + 1] = { name = from, cl = ClassHint(env.d.cl), at = now }
	Notify("queue", teamId, {})
	return true
end

-- ok, why: "approved" | "not_officer" | "no_request" | <Ops or Wire reason>
function Join:Approve(teamId, requester)
	local team, ctx = MayAnswer(teamId)
	if not team then return false, "not_officer" end
	local name = PRM.Store.CanonicalName(requester)
	local _, row = RowOf(teamId, name)
	if not row then return false, "no_request" end
	local key = teamId .. "\0" .. name
	approving[key] = true                                      -- a rebuild during this answer must not answer again
	local ok, why = PRM:WithContext(ctx, function()
		if not OnRoster(team, name) then
			local op, refused, ops = PRM.Ops:Append(teamId, "ROSTER_ADD",
				{ rows = { { player = name, class = row.cl or "NONE", src = "addon", jn = 0 } } })   -- AD-71: not proof yet
			if not op then return false, refused end
			for _, each in ipairs(ops or {}) do PRM.Wire:Send(teamId, "OP", each) end
		elseif PRM.Roster then
			PRM.Roster:FlipToAddon(teamId, name, row.cl)
		end
		local sent, reason = SendAccept(teamId, team, name, false)
		if not sent then return false, reason end
		PRM.SyncEngine:Push(teamId, name)
		return true, "approved"
	end)
	approving[key] = nil
	if not ok then return false, why end
	RemoveRow(teamId, name)
	CommDKP:Print(string.format(L["CTEAM_REQ_ADDED"] or "%s added to %s.", W.SafeText(name), TeamName(team)))
	return true, "approved"
end

-- ok, why: "declined" | "not_officer" | "no_request" | <Wire reason>
function Join:Decline(teamId, requester)
	if not MayAnswer(teamId) then return false, "not_officer" end
	local name = PRM.Store.CanonicalName(requester)
	if not RowOf(teamId, name) then return false, "no_request" end
	local sent, why = PRM.Wire:Send(teamId, "JOINOK", { ok = false, reason = "declined" }, "WHISPER", name)
	if not sent then return false, why end
	RemoveRow(teamId, name)
	return true, "declined"
end

-- The same automatic accept a JOINREQ from a player on the roster gets.
local function AnswerAdded(teamId, row)
	local team, ctx = MayAnswer(teamId)
	if not (team and OnRoster(team, row.name)) then return end
	PRM:WithContext(ctx, function()
		if PRM.Roster then PRM.Roster:FlipToAddon(teamId, row.name, row.cl) end
		if SendAccept(teamId, team, row.name, true) then PRM.SyncEngine:Push(teamId, row.name) end
	end)
end

-- A requester was added to the roster (here or by another officer): their row goes, and an officer who may answer
-- accepts them (AD-43 §3.3). The answer waits a frame: this runs from inside a rebuild, and the flip authors an op.
local function ResolveQueue(teamId, team)
	local list = Join._queue[teamId]
	if not list then return end
	local added = {}
	for i = #list, 1, -1 do
		local name = list[i].name
		if not approving[teamId .. "\0" .. name] and OnRoster(team, name) then
			table.insert(added, 1, table.remove(list, i))
		end
	end
	if #added == 0 then return end
	Notify("queue", teamId, {})
	if not MayAnswer(teamId) then return end
	for _, row in ipairs(added) do
		C_Timer.After(0, function() AnswerAdded(teamId, row) end)
	end
end

------------------------------------------------
-- AD-41 §5.5: membership watcher
------------------------------------------------
local function RefreshMainUI(teamId)
	local function Redraw()
		local dialogs = PRM.Dialogs
		if dialogs and dialogs.RefreshMainUI then dialogs:RefreshMainUI(teamId) end
	end
	if #PRM._stack == 0 then Redraw() else C_Timer.After(0, Redraw) end   -- role flags belong to the active context
end

local CheckRemoved

-- A removal seen while pages are still arriving is looked at again: no further rebuild may follow the last page.
local function CheckLater(teamId)
	if recheck[teamId] then return end
	local function Arm(tries)
		recheck[teamId] = tries
		C_Timer.After(RECHECK_SECONDS, function()
			if CheckRemoved(teamId) == "waiting" and tries < RECHECK_TRIES then return Arm(tries + 1) end
			recheck[teamId] = nil
		end)
	end
	Arm(1)
end

-- "removed" (just now), "waiting" (looks removed, not yet trustworthy) or nil.
CheckRemoved = function(teamId)
	local team = PRM:ResolveTeam(teamId)
	if PRM.Store.readOnly or PRM.Store:IsTeamReadOnly(teamId) then return nil end   -- AD-75 §4.2
	if not (team and team.meta and team.roles and IsActiveMember(teamId)) then return nil end
	local me = Me()
	local archive = team.mat and team.mat.Archive and team.mat.Archive[BUCKET]
	local gone = me and me ~= team.roles.creator and archive and type(archive[me]) == "table"
		and archive[me].deleted == true and not OnRoster(team, me)
	if not gone then return nil end
	local state = PRM.Trust:State(teamId)
	if (state ~= "CONFIRMED" and state ~= "OFFLINE") or PRM.Ops:IsPending(teamId) then return "waiting" end
	PRM.Store:SetMembership(PRM.Store:GetMyCharKey(), teamId, "removed")
	CommDKP:Print(string.format(L["CTEAM_REMOVED_CHAT"] or "You were removed from %s.", TeamName(team)))
	RefreshMainUI(teamId)
	return "removed"
end

local function Announce(teamId, team)
	local was = seen[teamId]
	local creator, state = team.roles.creator, team.meta.state
	seen[teamId] = { creator = creator, state = state }
	if not was then return end
	local changed = false
	if creator ~= was.creator then
		changed = true
		CommDKP:Print(string.format(L["CTEAM_TRANSFERRED_CHAT"] or "%s is now the Leader of %s.",
			W.SafeText(creator), TeamName(team)))
	end
	if state ~= was.state then
		changed = true
		if state == "dissolved" then
			local rop = team.roles.chain and team.roles.chain[team.meta.dissolvedRv]
			CommDKP:Print(string.format(L["CTEAM_DISSOLVED_CHAT"] or "%s was dissolved by %s.",
				TeamName(team), W.SafeText(rop and rop.a or creator)))
		end
	end
	if changed then RefreshMainUI(teamId) end
end

local function AfterRefresh(teamId)
	local team = PRM:ResolveTeam(teamId)
	if not (team and team.meta and team.roles) then return end
	ResolveQueue(teamId, team)
	if not IsActiveMember(teamId) then return end
	if CheckRemoved(teamId) == "waiting" then CheckLater(teamId) end
	Announce(teamId, team)
end

-- The values before a roles change are what it is announced against.
local rebuild = PRM.Trust.RebuildRoles
function PRM.Trust:RebuildRoles(team)
	local meta = type(team) == "table" and team.meta
	if type(meta) == "table" and meta.id and type(team.roles) == "table" and not seen[meta.id] then
		seen[meta.id] = { creator = team.roles.creator, state = meta.state }
	end
	return rebuild(self, team)
end

local refresh = PRM.RefreshTeamUI
function PRM:RefreshTeamUI(teamId)
	refresh(self, teamId)
	xpcall(function() AfterRefresh(teamId) end, geterrorhandler())
end

------------------------------------------------
-- Login
------------------------------------------------
local function LoginWhenReady(tries)
	if PRM.Store:GetMyCharKey() then
		Join:OnLogin()
	elseif tries < LOGIN_TRIES then
		C_Timer.After(LOGIN_DELAY, function() LoginWhenReady(tries + 1) end)
	end
end

if CreateFrame then
	local frame = CreateFrame("Frame")
	frame:RegisterEvent("PLAYER_ENTERING_WORLD")
	frame:SetScript("OnEvent", function(_, _, isInitialLogin)
		if isInitialLogin then C_Timer.After(LOGIN_DELAY, function() LoginWhenReady(1) end) end
	end)
end
