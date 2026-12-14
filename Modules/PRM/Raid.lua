if select(2, ...).AbortLoadForMigration then return end
--[[
	CDKP-036 (AD-42 §1, §2): raid presence and claim. Officers announce presence (PRES) and claim the raid (RCLAIM);
	members ask for the current state (WHO). Every client resolves the same winner, or "contested", from facts the
	whole group can see: rank in the roster, claim target, Lamport value and claimer name.
	Session memory only: nothing here is written to SavedVariables. The only identity used is the sender the server
	reports. Loads after Wire.lua, Shell.lua and Join.lua; CommDKP's messaging functions are only used at call time.
	CDKP-037 (AD-43 §3): addon sightings, the not-on-roster !bid session list and its NOROSTER relay to officers.
--]]

local _, core = ...
local CommDKP = core.CommDKP
local PRM = CommDKP.PRM
local L = core.L or {}
local W = CommDKP.Widgets
local Wire = PRM.Wire
local Shell = PRM.Shell

PRM.Raid = PRM.Raid or {}
local Raid = PRM.Raid

Raid.claims = Raid.claims or {}          -- [by] = { target = "gm" | teamId, L, nm, f, c, n, at }
Raid.seen = Raid.seen or {}              -- [teamId] = { nm, f, c, n, at }: teams I am not a member of (display only)
Raid.roster = Raid.roster or {}          -- [canonical name] = { unit, rank = 0|1|2, guild, friend }
Raid.result = Raid.result or { state = "none" }
Raid.listeners = Raid.listeners or {}    -- { [fn] = true }: fn("changed", result, previous) | fn("nor", teamId)
Raid.addon = Raid.addon or {}            -- [canonical name] = true: heard on CDKPF-* while in my group
Raid.nor = Raid.nor or {}                -- [teamId] = { order, info, ignored, toasted }: !bid, not on the roster
Raid.mlSource = "none"                   -- the loot method API that answered (Gate 2 checklist)

local floor = math.floor

local FIELD_BYTES = 64
local LABEL_CHARS = 28
local MAX_ROWS = 999
local MAX_INT = 4503599627370496                               -- 2^52
local PRES_SECONDS = 30                                        -- per team: hard floor between two PRES
local PRES_MARGIN = 0.1                                        -- a trailing PRES fires just after the floor
local PRES_DEBOUNCE = 5
local WHO_SECONDS = 30                                         -- per team: hard floor between two WHO
local WHO_JITTER = 2
local WHO_QUIET = 10                                           -- no WHO if the team's state was just heard
local BUCKET = "0"
local PRES_ROLES = { CREATOR = true, CO_LEADER = true, MASTER_LOOTER = true }
local TIMER_OPS = { start = true, pause = true, stop = true, sync = true }
local SYNC_SECONDS = 5                                         -- BR-36.11: floor between two RTIMER sync
local NOR_MAX = 20                                             -- per team and group session: names held, relays sent

local myClaim                  -- { teamId, L }: this client's standing Community Team claim
local sentPres = {}            -- [teamId] = GetTime() of the last PRES sent
local presPending = {}         -- [teamId] = true: a trailing PRES is waiting for the floor to end
local sentWho = {}             -- [teamId] = GetTime() of the last WHO sent
local heard = {}               -- [teamId] = GetTime() the team's state was last heard
local whoPending = {}          -- [teamId] = true: a jittered WHO is waiting
local session = 0              -- bumped when the group ends: older timers do nothing
local presSerial = 0
local rebuildOwed = false      -- a roster change arrived in combat
local relayed = {}             -- [teamId] = { n, [name] = true }: NOROSTER relays of this group session

------------------------------------------------
-- AD-42 §1.1: kinds and lockdown (registered at load; an existing mapping is never overwritten)
------------------------------------------------
local function RegisterKind(kind, prefix)
	local have = rawget(Wire.KINDS, kind)
	assert(have == nil or have == prefix, "PRM wire kind already mapped: " .. kind)
	Wire.KINDS[kind] = prefix
end

RegisterKind("PRES", Wire.PREFIXES.CTL)
RegisterKind("RCLAIM", Wire.PREFIXES.CTL)                      -- not dropped in lockdown: CommGate defers it
RegisterKind("WHO", Wire.PREFIXES.CTL)
Wire.DROP_IN_LOCKDOWN.WHO = true
RegisterKind("NOROSTER", Wire.PREFIXES.RAID)
Wire.DROP_IN_LOCKDOWN.NOROSTER = true                          -- the auctioneer's own prompt still works; no retry

------------------------------------------------
-- Value checks
------------------------------------------------
local function IsSecret(v)
	return issecretvalue ~= nil and issecretvalue(v) == true
end

local function IsText(v)
	return not IsSecret(v) and type(v) == "string"
end

local function IsTable(v)
	return not IsSecret(v) and type(v) == "table"
end

local function IsInt(v, max)
	return not IsSecret(v) and type(v) == "number" and v == floor(v) and v >= 0 and v <= (max or MAX_INT)
end

-- A received display string, escape-free, or nil.
local function Field(v)
	if not IsText(v) or #v > FIELD_BYTES then return nil end
	local s = W.StripEscapes(v)
	return s ~= "" and s or nil
end

-- s cut to at most max bytes without splitting a UTF-8 character.
local function ClipBytes(s, max)
	if #s <= max then return s end
	local cut = max
	while cut > 0 do
		local b = s:byte(cut + 1)
		if b < 128 or b >= 192 then break end
		cut = cut - 1
	end
	return s:sub(1, cut)
end

local function ClipChars(s, max)
	local count = 0
	for i = 1, #s do
		local b = s:byte(i)
		if b < 128 or b >= 192 then
			count = count + 1
			if count > max then return s:sub(1, i - 1) end
		end
	end
	return s
end

local function Me()
	return PRM.Store.CanonicalName(CommDKP:GetPlayerName())
end

local function IsActiveMember(teamId)
	local key = PRM.Store:GetMyCharKey()
	local entry = key and PRM.Store:GetCharEntry(key)
	local membership = entry and entry.member and entry.member[teamId]
	return membership ~= nil and membership.state == "active"
end

------------------------------------------------
-- AD-42 §2.4: resolution (pure; deterministic)
------------------------------------------------
-- { state = "none" } | { state = "won", target, by, L } | { state = "contested", targets = { sorted } }
function Raid.Resolve(claims, roster)
	local top, best = -1, {}
	for by, c in pairs(claims) do
		local r = roster[by] and roster[by].rank
		if r then
			if r > top then top, best = r, { { by = by, c = c } }
			elseif r == top then best[#best + 1] = { by = by, c = c } end
		end
	end
	if #best == 0 then return { state = "none" } end
	local targets, seen = {}, {}
	for _, e in ipairs(best) do
		if not seen[e.c.target] then seen[e.c.target] = true; targets[#targets + 1] = e.c.target end
	end
	if #targets > 1 then table.sort(targets); return { state = "contested", targets = targets } end
	table.sort(best, function(a, b)                            -- same target: attribution = earliest (L, by)
		if a.c.L ~= b.c.L then return a.c.L < b.c.L end
		return a.by < b.by
	end)
	return { state = "won", target = targets[1], by = best[1].by, L = best[1].c.L }
end

function Raid:Current()
	return self.result
end

local function Differs(a, b)
	if a.state ~= b.state or a.target ~= b.target then return true end
	local x, y = a.targets, b.targets
	if not (x and y) then return x ~= y end
	if #x ~= #y then return true end
	for i = 1, #x do
		if x[i] ~= y[i] then return true end
	end
	return false
end

function Raid:Recompute()
	local previous = self.result
	local result = Raid.Resolve(self.claims, self.roster)
	self.result = result
	if Differs(result, previous) then
		for fn in pairs(self.listeners) do
			xpcall(function() fn("changed", result, previous) end, geterrorhandler())
		end
		xpcall(function() Raid:Offer(result) end, geterrorhandler())
	end
	return result
end

------------------------------------------------
-- AD-42 §2.5..§2.7: what a result means
------------------------------------------------
function Raid:TargetContext(target)
	if target == "gm" then return PRM.GM_CTX end
	return PRM:TeamContext(target)
end

local function GuildLabel()
	local ok, name = pcall(function()
		return PRM:RunGM(function() return CommDKP:GetTeamName(CommDKP:GetCurrentTeamIndex()) end)
	end)
	if not (ok and IsText(name)) then name = L.GUILD or "Guild" end
	return (L.RAIDGUILDLABEL or "%s (Guild)"):format(ClipChars(W.StripEscapes(name), LABEL_CHARS))
end

-- The name claimers or presence gave for a team I hold no record of.
local function HeardName(self, teamId)
	for _, c in pairs(self.claims) do
		if c.target == teamId and c.nm then return c.nm end
	end
	return self.seen[teamId] and self.seen[teamId].nm
end

function Raid:Label(target)
	if target == "gm" then return GuildLabel() end
	local team = PRM.Store:GetTeam(target)
	local name = team and team.meta and team.meta.name or HeardName(self, target)
	if not name then return L.PRMTEAMFALLBACK or "Community Team" end
	return ClipChars(W.StripEscapes(name), LABEL_CHARS)
end

-- AD-42 §2.3: officer verification gates actions, never precedence.
function Raid:IsVerified(res)
	if not (res and res.state == "won") then return false end
	if res.target == "gm" then return true end                 -- ValidateSender passed at intake
	if IsActiveMember(res.target) then
		local team = PRM.Store:GetTeam(res.target)
		return team ~= nil and PRM.Trust:IsOfficerNow(team, res.by)
			and PRM.Roles.Allows(PRM.Roles.RoleOf(team, res.by), "timer.run")
	end
	local r = self.roster[res.by]
	if r and r.rank == 2 then return true end
	return PRM.Store.B36(PRM.Store.H32(res.by)) == res.target:match("^[^.]+%.[^.]+%.([^.]+)$")   -- founder (A-U1)
end

-- The Join offer for a team I am not an active member of, from its leading claim; nil unless that claim is verified
-- (non-member rule) and the team is not known to be dissolved.
function Raid:JoinOffer(teamId)
	if PRM.Store.readOnly or IsActiveMember(teamId) then return nil end
	if PRM.Store:IsTeamReadOnly(teamId) then return nil end               -- AD-75 §4.2: no claim or offer
	local team = PRM.Store:GetTeam(teamId)
	if team and team.meta and team.meta.state == "dissolved" then return nil end
	local mine = {}
	for by, c in pairs(self.claims) do
		if c.target == teamId then mine[by] = c end
	end
	local res = Raid.Resolve(mine, self.roster)
	if not self:IsVerified(res) then
		PRM:Trace("raid: unverified claim, no join prompt")
		return nil
	end
	local info = self.claims[res.by]
	local seen = self.seen[teamId] or {}
	return { kind = "join", teamId = teamId, by = res.by, nm = info.nm or seen.nm, c = info.c or seen.c, n = info.n or seen.n }
end

-- The offer a new result calls for, or nil (AD-42 §2.5).
local function OfferFor(self, res)
	if res.state == "contested" then
		local targets = {}
		for i, target in ipairs(res.targets) do targets[i] = target end
		return { kind = "contested", targets = targets }
	end
	if res.state ~= "won" then return nil end
	local claim = self.claims[res.by]
	local switch = { kind = "switch", target = res.target, by = res.by, c = claim and claim.c }
	local active = PRM:GetActiveContext()
	if res.target == "gm" then
		-- Guild Mode already followed (v1.0.0). Community Teams mode is asked, if this character has a guild.
		if not (PRM.uiMode == "PRM" or PRM:IsPRMContext(active)) or not IsInGuild() then return nil end
		return switch
	end
	if PRM:IsPRMContext(active) and active.teamId == res.target then return nil end
	if not IsActiveMember(res.target) then return self:JoinOffer(res.target) end
	local team = PRM.Store:GetTeam(res.target)
	if PRM.Store.readOnly or PRM.Store:IsTeamReadOnly(res.target) then return nil end   -- AD-75 §4.2
	if not (team and team.meta and team.meta.state == "active") then return nil end
	if not self:IsVerified(res) then
		PRM:Trace("raid: unverified claim, no switch offer")
		return nil
	end
	return switch
end

-- Hands a changed result to the toasts: what no longer applies is dropped, then the new offer (if any) is made.
function Raid:Offer(res)
	local toasts = PRM.Toasts
	if not toasts then return end
	toasts:Prune(res)
	local offer = OfferFor(self, res)
	if offer then toasts:Offer(offer) end
end

-- true | false, label. May automated credit go to ctx (nil: the execution context)?
function Raid:MayCredit(ctx)
	local res = self.result
	if res.state == "none" then return true end
	if res.state == "contested" then return false, "contested" end
	if PRM:SameContext(self:TargetContext(res.target), ctx or PRM:GetExecContext()) then return true end
	return false, self:Label(res.target)
end

-- nil | { kind = "claim", ctx, label } | { kind = "contested" }
function Raid:Mismatch(windowCtx)
	local res = self.result
	if not IsInGroup() or res.state == "none" then return nil end
	if res.state == "contested" then return { kind = "contested" } end
	local ctx = self:TargetContext(res.target)
	if PRM:SameContext(ctx, windowCtx or PRM:GetActiveContext()) then return nil end
	return { kind = "claim", ctx = ctx, label = self:Label(res.target) }
end

------------------------------------------------
-- AD-42 §1.2..§1.4: sends
------------------------------------------------
local function TeamInfo(team)
	local n = 0
	local rows = team.mat and team.mat.DKPTable and team.mat.DKPTable[BUCKET]
	for _, row in pairs(rows or {}) do
		if type(row) == "table" and row.player then n = n + 1 end
	end
	return {
		nm = ClipBytes(W.StripEscapes(team.meta.name), FIELD_BYTES),
		f = ClipBytes(team.meta.founder, FIELD_BYTES),
		c = ClipBytes(team.roles.creator, FIELD_BYTES),
		n = math.min(n, MAX_ROWS),
	}
end

-- A PRM officer whose active context is teamId, while grouped. force (explicit callers only; no trigger in this
-- file passes it) skips the 30 s floor. ok, reason.
function Raid:SendPresence(teamId, force)
	local ctx = PRM:TeamContext(teamId)
	if not (ctx and IsInGroup()) then return false, "no_group" end
	if not PRM:SameContext(ctx, PRM:GetActiveContext()) then return false, "not_active" end
	if not CommDKP:CanManage("any.officer", nil, ctx) then return false, "role" end
	local team, me = PRM.Store:GetTeam(teamId), Me()
	if not (team and me) then return false, "not_ready" end
	local now = GetTime()
	if not force and sentPres[teamId] and now - sentPres[teamId] < PRES_SECONDS then return false, "rate" end
	local d = TeamInfo(team)
	d.r = PRM.Roles.RoleOf(team, me)
	if myClaim and myClaim.teamId == teamId then d.cl = myClaim.L end
	local ok, why = Wire:Send(teamId, "PRES", d)
	if ok then sentPres[teamId] = now end
	return ok, why
end

-- AD-42 36A-R2a: a triggered PRES that the floor refused gets one trailing send per team when the floor ends.
-- Only "rate" arms it; whatever the trailing send itself returns (a lockdown drop included) is final.
local function TriggeredPresence(teamId)
	local ok, why = Raid:SendPresence(teamId)
	if why == "rate" and not presPending[teamId] then
		presPending[teamId] = true
		local mine = session
		C_Timer.After(math.max(0.1, (sentPres[teamId] + PRES_SECONDS + PRES_MARGIN) - GetTime()), function()
			if mine ~= session then return end                      -- Reset already cleared the flag
			presPending[teamId] = nil
			Raid:SendPresence(teamId)
		end)
	end
	return ok, why
end

local function SchedulePresence()
	presSerial = presSerial + 1
	local serial, mine = presSerial, session
	C_Timer.After(PRES_DEBOUNCE, function()
		if serial ~= presSerial or mine ~= session then return end
		local active = PRM:GetActiveContext()
		if PRM:IsPRMContext(active) then TriggeredPresence(active.teamId) end
	end)
end

local function WhoNeeded(teamId)
	if not (IsInGroup() and IsActiveMember(teamId)) then return false end
	local now = GetTime()
	if heard[teamId] and now - heard[teamId] < WHO_QUIET then return false end
	return not (sentWho[teamId] and now - sentWho[teamId] < WHO_SECONDS)
end

-- true if a request was scheduled; it is checked again when the jitter ends.
function Raid:SendWho(teamId)
	if not PRM:TeamContext(teamId) or whoPending[teamId] or not WhoNeeded(teamId) then return false end
	whoPending[teamId] = true
	local mine = session
	C_Timer.After(math.random() * WHO_JITTER, function()
		if mine ~= session then return end
		whoPending[teamId] = nil
		if WhoNeeded(teamId) and Wire:Send(teamId, "WHO", {}) then sentWho[teamId] = GetTime() end
	end)
	return true
end

------------------------------------------------
-- AD-42 §1.3, §2.3: this client's claim
------------------------------------------------
local function SendClaim(teamId, op, Lamport)
	local team = PRM.Store:GetTeam(teamId)
	if not team then return false, "unknown_team" end
	local d = TeamInfo(team)
	d.op, d.L = op, Lamport
	return Wire:Send(teamId, "RCLAIM", d)
end

-- Start Raid in a Community Team. ok, reason (of the send: the claim itself stands once this client may make it).
function Raid:Claim(teamId)
	local ctx = PRM:TeamContext(teamId)
	if not (ctx and IsInGroup()) then return false, "no_group" end
	if not CommDKP:CanManage("timer.run", nil, ctx) then return false, "role" end
	local team, me = PRM.Store:GetTeam(teamId), Me()
	if not (team and me) then return false, "not_ready" end
	local Lamport = team.lamport or 0
	myClaim = { teamId = teamId, L = Lamport }
	local claim = TeamInfo(team)
	claim.target, claim.L, claim.at = teamId, Lamport, GetTime()
	self.claims[me] = claim
	local ok, why = SendClaim(teamId, "set", Lamport)
	self:Recompute()
	return ok, why
end

-- End Raid, or leaving the group.
function Raid:Release()
	if not myClaim then return false, "no_claim" end
	local teamId, me = myClaim.teamId, Me()
	myClaim = nil
	if me and self.claims[me] and self.claims[me].target == teamId then self.claims[me] = nil end
	local team = PRM.Store:GetTeam(teamId)
	local ok, why = SendClaim(teamId, "release", team and team.lamport or 0)
	self:Recompute()
	return ok, why
end

-- Releases this client's claim only if it is for teamId (another officer stopped that team's timer). ok, reason.
function Raid:ReleaseIf(teamId)
	if not (myClaim and myClaim.teamId == teamId) then return false, "no_claim" end
	return self:Release()
end

-- A Guild raid timer started or stopped. The caller has already validated sender (CommDKP:ValidateSender).
function Raid:NoteGMClaim(sender, op)
	if IsSecret(sender) or IsSecret(op) then return false end
	local by = PRM.Store.CanonicalName(sender)
	if not (by and self.roster[by]) then return false end
	if op == "start" then
		if by == Me() then myClaim = nil end                    -- one claim per claimer
		self.claims[by] = { target = "gm", L = 0, at = GetTime() }
	elseif op == "stop" and self.claims[by] and self.claims[by].target == "gm" then
		self.claims[by] = nil
	else
		return false
	end
	self:Recompute()
	return true
end

------------------------------------------------
-- AD-42 §1.5, §5.1: the Community Team raid timer. Start time and duration go out once per user action; every
-- client counts down by itself. Raid.timerTeam: the team whose timer this client runs. Raid.lastTimerSync: the one
-- gate all sync sends share.
------------------------------------------------
-- op: "start" | "pause" | "stop" | "sync". x = { el, aw, st } (nil for sync: read from the running timer). ok, reason.
function Raid:SendTimer(op, x)
	if not TIMER_OPS[op] then return false, "bad_op" end
	local sync = op == "sync"
	local teamId = self.timerTeam
	if not sync then
		local exec = PRM:GetExecContext()
		teamId = PRM:IsPRMContext(exec) and exec.teamId or nil
	end
	local ctx = teamId and PRM:TeamContext(teamId)
	if not (ctx and IsInGroup()) then return false, "no_group" end
	if not CommDKP:CanManage("timer.run", nil, ctx) then return false, "role" end
	if sync then
		if not PRM:SameContext(ctx, PRM:GetActiveContext()) then return false, "not_active" end
		if self.lastTimerSync and GetTime() - self.lastTimerSync < SYNC_SECONDS then return false, "rate" end
		x = x or (CommDKP.RaidTimerState and CommDKP:RaidTimerState())
		if not x then return false, "not_running" end
	end
	self.timerTeam = op ~= "stop" and teamId or nil
	local el = floor(x and x.el or 0)
	local bonus, modes = core.DB.DKPBonus, core.DB.modes
	local ok, why = Wire:Send(teamId, "LIVE", { lk = "RTIMER", x = {
		op = op,
		st = x and x.st or (GetServerTime() - el),
		el = el,
		du = math.max(0, floor((tonumber(modes.increment) or 0) * 60)),
		ib = tonumber(bonus.IntervalBonus) or 0,
		gs = bonus.GiveRaidStart and true or false,
		ge = bonus.GiveRaidEnd and true or false,
		sb = bonus.IncStandby and true or false,
		aw = tonumber(x and x.aw) or 0,
	} })
	if ok and sync then self.lastTimerSync = GetTime() end     -- a refused sync is dropped, never queued
	return ok, why
end

local function IsTimerPayload(x)
	return IsTable(x) and IsText(x.op) and TIMER_OPS[x.op] == true and IsInt(x.st) and IsInt(x.el) and IsInt(x.du)
end

local function Number(v)
	if IsSecret(v) or type(v) ~= "number" or not (v > -MAX_INT and v < MAX_INT) then return nil end
	return v
end

local function Flag(v)
	if IsSecret(v) or type(v) ~= "boolean" then return nil end
	return v
end

-- Shell has checked the active team, that the sender is a current officer, and IsTimerPayload.
Shell.LIVE.RTIMER = { IsTimerPayload, function(obj, from)
	local x, exec = obj.Data, PRM:GetExecContext()
	if PRM:IsPRMContext(exec) then heard[exec.teamId] = GetTime() end
	if not CommDKP.ApplyRemoteRaidTimer then return end
	CommDKP:ApplyRemoteRaidTimer({ op = x.op, st = x.st, el = x.el, du = x.du,
		ib = Number(x.ib), aw = Number(x.aw), gs = Flag(x.gs), ge = Flag(x.ge), sb = Flag(x.sb) }, from)
end }

-- AD-54 §3.3: accepted-bid ack, auctioneer -> one bidder (WHISPER). Shell checks team/active/officer; BidAck validates the rest.
function Raid:SendBidAck(teamId, target, x)
	if not (IsText(teamId) and IsText(target) and IsTable(x)) then return false, "args" end
	return Wire:Send(teamId, "LIVE", { lk = "BIDACK", x = x }, "WHISPER", target)
end

local function IsBidAckPayload(x)
	return IsTable(x) and IsText(x.k) and IsText(x.c) and IsText(x.i)
end

assert(rawget(Shell.LIVE, "BIDACK") == nil, "PRM live code already mapped: BIDACK")
Shell.LIVE.BIDACK = { IsBidAckPayload, function(obj, from, dist)
	if CommDKP.ApplyRemoteBidAck then CommDKP:ApplyRemoteBidAck(obj.Data, from, dist) end
end }

------------------------------------------------
-- AD-42 §1.2..§1.4: receive
------------------------------------------------
local function FromGroup(dist)
	return dist == "RAID" or dist == "PARTY"
end

local function ReadInfo(d)
	local nm, f, c = Field(d.nm), Field(d.f), Field(d.c)
	if not (nm and f and c and IsInt(d.n, MAX_ROWS)) then return nil end
	return { nm = nm, f = f, c = c, n = d.n }
end

local function SetClaim(from, teamId, Lamport, info)
	if not Raid.roster[from] then return end
	Raid.claims[from] = { target = teamId, L = Lamport, nm = info.nm, f = info.f, c = info.c, n = info.n, at = GetTime() }
end

local function DropClaim(from, teamId)
	if Raid.claims[from] and Raid.claims[from].target == teamId then Raid.claims[from] = nil end
end

-- true if the PRES was well formed and applied. A PRES is full state: no cl means the sender claims nothing for t.
local function ReadPresence(env, from, dist, member)
	local d = env.d
	if not FromGroup(dist) then return false end
	local info = ReadInfo(d)
	local cl = d.cl
	if not (info and IsText(d.r) and PRES_ROLES[d.r]) or IsSecret(cl) or (cl ~= nil and not IsInt(cl)) then
		PRM:Trace("raid: presence with a bad payload dropped")
		return false
	end
	heard[env.t] = GetTime()
	if not member and Raid.roster[from] then
		Raid.seen[env.t] = { nm = info.nm, f = info.f, c = info.c, n = info.n, at = GetTime() }
	end
	if cl then SetClaim(from, env.t, cl, info) else DropClaim(from, env.t) end
	Raid:Recompute()
	return true
end

local function ReadClaim(env, from, dist)
	local d = env.d
	if not FromGroup(dist) then return false end
	local op = d.op
	if IsText(op) and op == "release" then
		DropClaim(from, env.t)
	else
		local info = IsText(op) and op == "set" and IsInt(d.L) and ReadInfo(d)
		if not info then
			PRM:Trace("raid: claim with a bad payload dropped")
			return false
		end
		SetClaim(from, env.t, d.L, info)
	end
	Raid:Recompute()
	return true
end

Shell.HANDLERS.PRES = function(_, env, from, dist) return ReadPresence(env, from, dist, true) end
Shell.PREMEMBER.PRES = function(env, from, dist) ReadPresence(env, from, dist, false) end
Shell.HANDLERS.RCLAIM = function(_, env, from, dist) return ReadClaim(env, from, dist) end
Shell.PREMEMBER.RCLAIM = function(env, from, dist) ReadClaim(env, from, dist) end

-- An officer viewing the team answers; SendPresence holds every other condition.
Shell.HANDLERS.WHO = function(_, env, _, dist)
	if not FromGroup(dist) then return false end
	if Raid.timerTeam == env.t then Raid:SendTimer("sync") end
	return (TriggeredPresence(env.t))
end

------------------------------------------------
-- AD-43 §14.4: unknown roster classes are filled from the group, a couple of seconds after it was read
------------------------------------------------
local SWEEP_SECONDS = 2
local sweepPending = false
local rosterRead = false       -- the first roster read of this Lua session has happened
local UnitToken                -- defined below

local function Sweep()
	sweepPending = false
	if InCombatLockdown() or not PRM.Roster then return end    -- a later roster read schedules again
	local sightings = {}
	for name, member in pairs(Raid.roster) do
		local token = member.unit and UnitToken(member.unit)
		if token then sightings[name] = token end
	end
	for _, teamId in ipairs(PRM.Roster:SightedTeams()) do
		PRM.Roster:BackfillClasses(teamId, sightings)
	end
end

local function ScheduleClassSweep()
	if sweepPending then return end
	sweepPending = true
	if C_Timer and C_Timer.After then
		C_Timer.After(SWEEP_SECONDS, Sweep)
	else
		Sweep()
	end
end

------------------------------------------------
-- AD-43 §3.1 (D-1): "addon" = this client received a CDKPF-* envelope from the character while grouped with it
------------------------------------------------
-- Never errors: it runs ahead of every check Shell makes.
local function NoteSighting(prefix, env, sender, dist)
	if IsSecret(prefix) or IsSecret(env) or IsSecret(sender) or IsSecret(dist) then return end
	if not (dist and Wire.GROUP_DIST[dist]) or type(prefix) ~= "string" or type(env) ~= "table" then return end
	local from = Wire.Sender(sender)
	if not from or CommDKP:IsSelf(from) or not Raid.roster[from] then return end
	local kind = env.k
	if not IsText(kind) or rawget(Wire.KINDS, kind) ~= prefix then return end
	if Raid.addon[from] then return end
	Raid.addon[from] = true
	ScheduleClassSweep()                                       -- first report by the addon this group session
end

local onMessage = Shell.OnMessage
function Shell:OnMessage(prefix, env, sender, dist)
	NoteSighting(prefix, env, sender, dist)
	return onMessage(self, prefix, env, sender, dist)
end

-- The canonical full name, or nil.
local function FullName(name)
	if not IsText(name) then return nil end
	local n = PRM.Store.CanonicalName(name)
	if n and PRM.Store.IsFullName(n) then return n end
	return nil
end

function Raid:HasAddon(name)
	local n = FullName(name)
	return n ~= nil and self.addon[n] == true
end

------------------------------------------------
-- AD-43 §3.2: group members who bid by !bid and are not on the roster. "Session" = the current group.
------------------------------------------------
local function NotifyNor(teamId)
	for fn in pairs(Raid.listeners) do
		xpcall(function() fn("nor", teamId) end, geterrorhandler())
	end
end

local function NorState(teamId)
	local state = Raid.nor[teamId]
	if not state then
		state = { order = {}, info = {}, ignored = {}, toasted = {} }
		Raid.nor[teamId] = state
	end
	return state
end

local function OnTeamRoster(teamId, name)
	return PRM.Roster ~= nil and PRM.Roster:Row(teamId, name) ~= nil
end

local function ClassToken(cl)
	if not IsText(cl) or #cl > 12 or not cl:match("^[A-Z]+$") then return nil end
	if type(RAID_CLASS_COLORS) == "table" and not RAID_CLASS_COLORS[cl] then return nil end
	return cl
end

function UnitToken(unit)       -- the local declared above the class sweep
	local ok, token = pcall(function()
		local _, class = UnitClass(unit)
		return ClassToken(class)
	end)
	return ok and token or nil
end

local function DropEntry(teamId, name)
	local state = Raid.nor[teamId]
	if not (state and state.info[name]) then return false end
	state.info[name], state.toasted[name] = nil, nil
	for i = #state.order, 1, -1 do
		if state.order[i] == name then table.remove(state.order, i) end
	end
	return true
end

-- AD-43 §13.3: names added to the roster since they were noted give up their slots. No listener call.
local function PruneAdded(teamId)
	local state = Raid.nor[teamId]
	for i = state and #state.order or 0, 1, -1 do
		local name = state.order[i]
		if OnTeamRoster(teamId, name) then DropEntry(teamId, name) end
	end
end

-- "new" | "known" | "ignored" | "refused", and for "new" the canonical name and class. Sends nothing.
local function Record(teamId, name, clHint)
	local n = FullName(name)
	if not (n and IsText(teamId) and PRM:ResolveTeam(teamId)) then return "refused" end
	local member = Raid.roster[n]
	if not member then return "refused" end                    -- only group members are offered
	local state = Raid.nor[teamId]
	if state and state.ignored[n] then return "ignored" end
	if OnTeamRoster(teamId, n) then return "refused" end
	if state and state.info[n] then return "known" end
	PruneAdded(teamId)
	if state and #state.order >= NOR_MAX then return "refused" end
	state = NorState(teamId)
	local cl = UnitToken(member.unit) or clHint
	state.order[#state.order + 1] = n
	state.info[n] = { cl = cl, at = GetTime() }
	NotifyNor(teamId)
	return "new", n, cl
end

-- AD-43 §3.4 (D-3): the auctioneer tells the officers who may edit the roster. Once per name, never retried.
local function Relay(teamId, name, cl)
	local ctx = PRM:TeamContext(teamId)
	if not (ctx and IsInGroup() and CommDKP:CanManage("bid.run", nil, ctx)) then return end
	local sent = relayed[teamId] or { n = 0 }
	relayed[teamId] = sent
	if sent[name] or sent.n >= NOR_MAX or #name > FIELD_BYTES then return end
	sent[name], sent.n = true, sent.n + 1
	Wire:Send(teamId, "NOROSTER", { n = name, cl = cl })
end

-- For the client that received the !bid whisper.
function Raid:NoteNotOnRoster(teamId, name)
	local status, n, cl = Record(teamId, name)
	if status == "new" then Relay(teamId, n, cl) end
	return status
end

-- Pending names, oldest first; a name another officer has since added is left out.
function Raid:NotOnRoster(teamId)
	local out, state = {}, self.nor[teamId]
	for _, name in ipairs(state and state.order or {}) do
		if not OnTeamRoster(teamId, name) then out[#out + 1] = { name = name, cl = state.info[name].cl } end
	end
	return out
end

function Raid:IgnoreNotOnRoster(teamId, name)
	local n = FullName(name)
	if not (n and IsText(teamId)) then return end
	NorState(teamId).ignored[n] = true
	DropEntry(teamId, n)
	NotifyNor(teamId)
end

function Raid:ResolveNotOnRoster(teamId, name)
	local n = FullName(name)
	if n and DropEntry(teamId, n) then NotifyNor(teamId) end
end

-- Bookkeeping for the toasts: nothing to redraw, so no listener call.
function Raid:MarkToasted(teamId, name)
	local n = FullName(name)
	local state = self.nor[teamId]
	if n and state and state.info[n] then state.toasted[n] = true end
end

function Raid:WasToasted(teamId, name)
	local n = FullName(name)
	local state = self.nor[teamId]
	return n ~= nil and state ~= nil and state.toasted[n] == true
end

-- Members only; Shell runs this in the team's context. Only an officer who may edit the roster keeps the name.
Shell.HANDLERS.NOROSTER = function(team, env, from, dist)
	if not (FromGroup(dist) and Raid.roster[from]) then return false end
	if not PRM.Roles.Allows(PRM.Roles.RoleOf(team, from), "bid.run") then
		PRM:Trace("raid: not-on-roster notice from a sender who cannot run bids dropped")
		return false
	end
	local n = env.d.n
	if not (IsText(n) and #n <= FIELD_BYTES and FullName(n) == n) then
		PRM:Trace("raid: not-on-roster notice with a bad payload dropped")
		return false
	end
	local ctx = PRM:TeamContext(env.t)
	if not (ctx and CommDKP:CanManage("roster.edit", nil, ctx)) then return false end
	return Record(env.t, n, ClassToken(env.d.cl)) == "new"
end

local refresh = PRM.RefreshTeamUI
function PRM:RefreshTeamUI(teamId)
	refresh(self, teamId)
	if teamId and Raid.nor[teamId] then NotifyNor(teamId) end     -- a rebuilt roster may settle a pending name
end

------------------------------------------------
-- AD-42 §2.2: roster snapshot
------------------------------------------------
local function UnitFlag(fn, ...)
	if type(fn) ~= "function" then return false end
	local ok, v = pcall(fn, ...)
	return ok and not IsSecret(v) and v == true
end

local function IsFriendUnit(unit)
	local ok, v = pcall(function() return C_FriendList.IsFriend(UnitGUID(unit)) end)
	return ok and not IsSecret(v) and v == true
end

-- The master looter's unit token, or nil.
local function MasterLooter(inRaid)
	local unit, source = CommDKP:GetMasterLooterUnit(inRaid)
	Raid.mlSource = source
	return unit
end

local function ReadRoster()
	local units = {}
	local inRaid = IsInRaid()
	if inRaid then
		for i = 1, (GetNumGroupMembers() or 0) do units[#units + 1] = "raid" .. i end
	else
		units = { "player", "party1", "party2", "party3", "party4" }
	end
	local looter = MasterLooter(inRaid)
	local roster = {}
	for _, unit in ipairs(units) do
		local ok, name = pcall(function()
			local full = CommDKP:GetUnitFullName(unit)
			if IsSecret(full) then return nil end
			return PRM.Store.CanonicalName(full)
		end)
		if ok and name and PRM.Store.IsFullName(name) then      -- E-2
			local rank = 0
			if UnitFlag(UnitIsGroupLeader, unit) then rank = 2
			elseif unit == looter or UnitFlag(UnitIsGroupAssistant, unit) then rank = 1 end
			roster[name] = { unit = unit, rank = rank, guild = UnitFlag(UnitIsInMyGuild, unit), friend = IsFriendUnit(unit) }
		end
	end
	return roster
end

-- AD-42 §2.1: the group ended. Send floors are kept, so leaving and rejoining cannot beat them.
local function Reset()
	session = session + 1
	myClaim, rebuildOwed = nil, false
	Raid.claims, Raid.seen, Raid.roster = {}, {}, {}
	heard, whoPending, presPending = {}, {}, {}
	local pending = Raid.nor
	Raid.addon, Raid.nor, relayed = {}, {}, {}                  -- sightings, Ignore and relays end with the group
	for teamId in pairs(pending) do NotifyNor(teamId) end
	Raid:Recompute()
	if PRM.Toasts then PRM.Toasts:Reset() end
end

-- AD-42 §2.5: a Join that succeeds for the winning team is the player's consent to switch to it.
if PRM.Join and PRM.Join.listeners then
	PRM.Join.listeners[function(event, teamId)
		local res = Raid.result
		if event ~= "ok" or not (IsInGroup() and res.state == "won" and res.target == teamId) then return end
		heard[teamId] = nil                                          -- what was heard before I joined does not count
		if not PRM:IsContextLocked() then
			CommDKP:SetUIMode("PRM", { teamId = teamId, persist = true })
		elseif PRM.Toasts then
			PRM.Toasts:Offer({ kind = "switch", target = teamId, by = res.by })   -- held until the lock ends
		end
		Raid:SendWho(teamId)
	end] = true
end

local function OnRoster()
	if not IsInGroup() then return Reset() end
	if InCombatLockdown() then                                 -- B-13: keep the last snapshot
		rebuildOwed = true
		return
	end
	rebuildOwed = false
	local previous, roster = Raid.roster, ReadRoster()
	Raid.roster = roster
	for by in pairs(Raid.claims) do
		if not roster[by] then Raid.claims[by] = nil end
	end
	local grew = false
	for name in pairs(roster) do
		if not previous[name] then grew = true end
	end
	local me = Me()
	local promoted = me and previous[me] and roster[me] and roster[me].rank > previous[me].rank
	Raid:Recompute()
	if grew or promoted then SchedulePresence() end
	if grew and Raid.timerTeam then Raid:SendTimer("sync") end
	if grew or not rosterRead then ScheduleClassSweep() end
	rosterRead = true
end

if CreateFrame then
	local frame = CreateFrame("Frame")
	frame:RegisterEvent("GROUP_ROSTER_UPDATE")
	frame:RegisterEvent("PARTY_LEADER_CHANGED")
	frame:RegisterEvent("PLAYER_ENTERING_WORLD")                -- a reload while grouped
	frame:RegisterEvent("PLAYER_REGEN_ENABLED")
	frame:SetScript("OnEvent", function(_, event)
		if event == "PLAYER_REGEN_ENABLED" and not rebuildOwed then return end
		OnRoster()
	end)
end

-- Best effort release while still grouped; receivers also drop the claims of anyone who leaves the roster.
if hooksecurefunc and C_PartyInfo and C_PartyInfo.LeaveParty then
	pcall(hooksecurefunc, C_PartyInfo, "LeaveParty", function() Raid:Release() end)
end

-- AD-42 §1.4 (a): switching into a team while grouped asks for its state.
local SwitchContext = PRM.SwitchContext
function PRM:SwitchContext(newCtx, opts)
	local ok, why = SwitchContext(self, newCtx, opts)
	if ok and why ~= "same" and newCtx.mode == "PRM" then Raid:SendWho(newCtx.teamId) end
	return ok, why
end
