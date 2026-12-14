if select(2, ...).AbortLoadForMigration then return end
--[[
	CDKP-046 (AD-53, chunk 53A): Community Team spec / role / version meta over RAID/PARTY.
	A teammate's spec, role and addon version travel as envelope kind META on CDKPF-Raid. It is not an op: no op
	kind, no op log entry, no hash, no version vector, no SavedVariables key of its own. The only persisted effect is
	a value in the existing spec / role / version fields of a team's materialized DKPTable rows, which already
	survive a rebuild (Ops.lua Commit keeps a field no op owns).
	Trust: a META changes only the row whose player is the channel sender, and never creates a row.
	PRM isolation: no legacy prefix strings, no raw addon-message sends (Wire:Send / CommGate only), Secret-safe.
	Loads directly after Raid.lua.
	Chunk 53B adds the send side: WriteSelf / OnSelfMeta (called by Core SendTalentsAndRole), Schedule / Flush (debounce,
	15 s per-team floor, lockdown re-arm) and the GROUP_ROSTER_UPDATE trigger. A META is only ever sent while grouped
	with another member who is on that team's roster (I-53.1), so a solo / idle client sends nothing (I-53.3).
--]]

local _, core = ...
local CommDKP = core.CommDKP
local PRM = CommDKP.PRM
local Wire = PRM.Wire
local Store = PRM.Store
local Shell = PRM.Shell

PRM.Meta = PRM.Meta or {}
local Meta = PRM.Meta

------------------------------------------------
-- AD-53 §4.1: kind registration (an existing mapping is never overwritten)
------------------------------------------------
assert(rawget(Wire.KINDS, "META") == nil or Wire.KINDS.META == Wire.PREFIXES.RAID, "PRM wire kind already mapped: META")
Wire.KINDS.META = Wire.PREFIXES.RAID
Wire.DROP_IN_LOCKDOWN.META = true                              -- no stale queue: the next trigger re-sends

Meta.MAX_STR, Meta.MAX_VER, Meta.MAX_TEAMS = 48, 24, 4
Meta.DEBOUNCE, Meta.JITTER, Meta.FLOOR, Meta.LOCK_RETRY, Meta.LOCK_TRIES = 3, 2, 15, 5, 60
Meta.SEEN_CAP = 300
Meta.seen = Meta.seen or {}                                    -- [canonical name] = { s, rd, v, c, t }: session only
Meta.seenCount = Meta.seenCount or 0

local MAX_CLASS = 12

------------------------------------------------
-- Value checks
------------------------------------------------
local function IsSecret(v)
	return issecretvalue ~= nil and issecretvalue(v) == true
end

local function IsText(v)
	return not IsSecret(v) and type(v) == "string"
end

local function Placeholder(field, v)
	return CommDKP:IsPlaceholderMeta(field, v)
end

-- A spec / roleData string: bounded, no pipe, not a placeholder.
local function ValidSpec(v)
	return IsText(v) and v ~= "" and #v <= Meta.MAX_STR and not v:find("|", 1, true) and not Placeholder("spec", v)
end

local function ValidVersion(v)
	return IsText(v) and #v <= Meta.MAX_VER and v:match("^v%d+%.%d+%.%d+[%w%.%-]*$") ~= nil
end

local function ValidClass(v)
	return IsText(v) and #v <= MAX_CLASS and v:match("^%u+$") ~= nil
end

local function Trace(fmt, ...)
	PRM:Trace(fmt, ...)
end

------------------------------------------------
-- Pure helpers
------------------------------------------------
-- meta { s, rd, v, c, p } holding only valid fields, or nil + reason. Any bad field drops the whole message.
function Meta.Validate(d)
	if IsSecret(d) or type(d) ~= "table" then return nil, "payload" end
	local out = {}
	if not ValidVersion(d.v) then return nil, "version" end
	out.v = d.v
	if d.c ~= nil then
		if not ValidClass(d.c) then return nil, "class" end
		out.c = d.c
	end
	if d.s ~= nil then
		if not ValidSpec(d.s) then return nil, "spec" end
		out.s = d.s
	end
	if d.rd ~= nil then
		if not ValidSpec(d.rd) then return nil, "roledata" end
		if out.s then out.rd = d.rd end                      -- rd travels only with s
	end
	if d.p ~= nil then
		if not IsText(d.p) or d.p == "" or #d.p > 64 then return nil, "name" end
		out.p = d.p
	end
	return out
end

-- Payload `d` from { spec, roleData, version, class, name }; placeholders are omitted.
function Meta.Build(self)
	self = type(self) == "table" and self or {}
	local d = {}
	d.v = ValidVersion(self.version) and self.version or core.SemVer
	if ValidClass(self.class) then d.c = self.class end
	local spec = self.spec
	if IsText(spec) and #spec <= Meta.MAX_STR and not spec:find("|", 1, true)
		and (CommDKP:IsRealSpec(spec) or spec:find("^No Spec %(")) then
		d.s = spec
		if ValidSpec(self.roleData) then d.rd = self.roleData end
	end
	if IsText(self.name) and self.name ~= "" then d.p = self.name end
	return d
end

-- The class token to resolve a role with: the row's own, else the reported one.
local function ClassOf(row, class)
	local c = row.class
	if type(c) == "string" and c ~= "" and c ~= "NONE" then return c end
	return class
end

-- Reported values overwrite the row (player-reported). Placeholders never overwrite. OWNED fields are never written.
-- Returns true if anything changed.
function Meta.ApplyRow(row, meta, class)
	if type(row) ~= "table" or type(meta) ~= "table" then return false end
	local changed = false
	if meta.s and not Placeholder("spec", meta.s) and row.spec ~= meta.s then
		row.spec = meta.s
		changed = true
	end
	local rd = meta.rd or meta.s
	if rd then
		local role = CommDKP:ResolveRoleForClassAndSpec(ClassOf(row, class or meta.c), rd)
		if not Placeholder("role", role) and row.role ~= role then
			row.role = role
			changed = true
		end
	end
	if meta.v and not Placeholder("version", meta.v) and row.version ~= meta.v then
		row.version = meta.v
		changed = true
	end
	return changed
end

-- Fill-only variant: writes a field only where the row still holds a placeholder.
function Meta.FillRow(row, meta, class)
	if type(row) ~= "table" or type(meta) ~= "table" then return false end
	local changed = false
	if meta.s and not Placeholder("spec", meta.s) and Placeholder("spec", row.spec) then
		row.spec = meta.s
		changed = true
	end
	local rd = meta.rd or meta.s
	if rd and Placeholder("role", row.role) then
		local role = CommDKP:ResolveRoleForClassAndSpec(ClassOf(row, class or meta.c), rd)
		if not Placeholder("role", role) then
			row.role = role
			changed = true
		end
	end
	if meta.v and not Placeholder("version", meta.v) and Placeholder("version", row.version) then
		row.version = meta.v
		changed = true
	end
	return changed
end

------------------------------------------------
-- Team reads
------------------------------------------------
-- The rows of a team's materialized roster (never nil).
function Meta.RowsOf(team)
	local mat = type(team) == "table" and team.mat
	local bucket = type(mat) == "table" and type(mat.DKPTable) == "table" and mat.DKPTable["0"]
	return type(bucket) == "table" and bucket or {}
end

-- The row of `name` (canonical) in `team`, or nil. Never creates one.
function Meta.FindRow(team, name)
	if not name then return nil end
	for _, row in ipairs(Meta.RowsOf(team)) do
		if type(row) == "table" and Store.CanonicalName(row.player) == name then return row end
	end
	return nil
end

-- Teams I am an active member of, sorted by team id.
function Meta:MyActiveTeams()
	local out = {}
	local key = Store:GetMyCharKey()
	local entry = key and Store:GetCharEntry(key)
	local member = entry and type(entry.member) == "table" and entry.member
	if not member then return out end
	local ids = {}
	for id, m in pairs(member) do
		if type(m) == "table" and m.state == "active" then ids[#ids + 1] = id end
	end
	table.sort(ids)
	for _, id in ipairs(ids) do
		local team = Store:GetTeam(id)
		if team then out[#out + 1] = team end
	end
	return out
end

------------------------------------------------
-- Session cache (oldest `t` evicted at SEEN_CAP)
------------------------------------------------
local function Now()
	return type(GetTime) == "function" and GetTime() or 0
end

function Meta:Remember(name, meta)
	if not name or type(meta) ~= "table" then return end
	local e = self.seen[name]
	if not e then
		if self.seenCount >= self.SEEN_CAP then
			local oldest, ot
			for k, v in pairs(self.seen) do
				if not ot or v.t < ot then oldest, ot = k, v.t end
			end
			if oldest then self.seen[oldest] = nil; self.seenCount = self.seenCount - 1 end
		end
		e = {}
		self.seen[name] = e
		self.seenCount = self.seenCount + 1
	end
	if meta.s then e.s = meta.s; e.rd = meta.rd end
	if meta.v then e.v = meta.v end
	if meta.c then e.c = meta.c end
	e.t = Now()
end

local function InGroup()
	return (type(IsInGroup) == "function" and IsInGroup() and true)
		or (type(IsInRaid) == "function" and IsInRaid() and true) or false
end

-- AD-71 §5: backfill runs shortly after a rebuild; Joined itself limits it to once per session per team.
local BACKFILL_AFTER = 5
local backfillDue = {}

local function ScheduleBackfill(teamId)
	if not (teamId and C_Timer) or backfillDue[teamId] then return end
	backfillDue[teamId] = true
	C_Timer.After(BACKFILL_AFTER, function()
		backfillDue[teamId] = nil
		if PRM.Joined then PRM.Joined:Backfill(teamId) end
	end)
end

-- After every Commit (Ops.lua): fill placeholders of rows from the session cache and, for my own row, from the self
-- overlay. Fill-only, local display data; never sends.
function Meta:HydrateTeam(team)
	local changed, ownHydrated = false, false
	local me = Store.CanonicalName(CommDKP:GetPlayerName())
	for _, row in ipairs(self.RowsOf(team)) do
		if type(row) == "table" then
			local name = Store.CanonicalName(row.player)
			local meta = name and self.seen[name]
			if name and me and name == me then
				meta = { s = core.LastTalBuildSent, rd = core.LastTalRoleSent, v = core.SemVer }
				if not (IsText(meta.s) and (CommDKP:IsRealSpec(meta.s) or meta.s:find("^No Spec %("))) then
					meta.s, meta.rd = nil, nil
				end
				if meta.rd ~= nil and not ValidSpec(meta.rd) then meta.rd = nil end
				if meta.v ~= nil and not ValidVersion(meta.v) then meta.v = nil end
			end
			local wasPlaceholder = name and me and name == me
				and (CommDKP:IsPlaceholderMeta("spec", row.spec) or CommDKP:IsPlaceholderMeta("version", row.version))
			if meta and self.FillRow(row, meta) then
				changed = true
				if wasPlaceholder then ownHydrated = true end
			end
		end
	end
	-- D-53.7(c) / PR29-1: my own row went placeholder -> real while grouped (e.g. ROSTER_ADD mid-raid): earlier META
	-- was dropped as "not on roster", so force a (debounced, never inline) re-announce.
	if ownHydrated and InGroup() and team.meta and team.meta.id then self:Schedule(team.meta.id, true) end
	if changed and CommDKP.QueueRosterRedraw then CommDKP:QueueRosterRedraw() end
	ScheduleBackfill(team.meta and team.meta.id)
	return changed
end

------------------------------------------------
-- Receive (AD-53 §4.1 Shell.HANDLERS.META). Shell has already checked: decoded, valid envelope, sender is not me,
-- I am an active member of env.t.
------------------------------------------------
local function Drop(team, from, why)
	local id = type(team) == "table" and type(team.meta) == "table" and team.meta.id or "?"
	Trace("RECV META team=%s from=%s DROPPED (%s)", tostring(id), tostring(from), why)
	return false
end

Shell.HANDLERS.META = function(team, env, from, dist)
	if dist ~= "RAID" and dist ~= "PARTY" then return Drop(team, from, "channel") end
	local meta, why = Meta.Validate(env and env.d)
	if not meta then return Drop(team, from, why or "payload") end
	if meta.p ~= nil and Store.CanonicalName(meta.p) ~= from then return Drop(team, from, "name mismatch") end
	local row = Meta.FindRow(team, from)
	if not row then return Drop(team, from, "not on roster") end
	if PRM.Joined then PRM.Joined:Note(team.meta.id, from, "meta") end
	local changed = Meta.ApplyRow(row, meta, meta.c)
	Meta:Remember(from, meta)
	Trace("RECV META team=%s from=%s applied", tostring(team.meta and team.meta.id), tostring(from))
	if changed and CommDKP.QueueRosterRedraw then CommDKP:QueueRosterRedraw() end
	return true
end

------------------------------------------------
-- Send side (chunk 53B)
------------------------------------------------
Meta.pending = Meta.pending or {}        -- [teamId] = forced (boolean)
Meta.lastSent = Meta.lastSent or {}      -- [teamId] = comparable key of the last payload sent
Meta.sentAt = Meta.sentAt or {}          -- [teamId] = GetTime() of the last send
Meta.lockTries = 0
Meta.timerArmed = false
Meta.groupSnap = Meta.groupSnap or {}    -- [canonical name] = true: the group as of the last GROUP_ROSTER_UPDATE

-- Canonical set of the other current group members (never me).
local function OtherMembers()
	local out = {}
	local names = CommDKP.GetGroupRosterNames and CommDKP:GetGroupRosterNames() or {}
	local me = Store.CanonicalName(CommDKP:GetPlayerName())
	for n in pairs(names) do
		local c = Store.CanonicalName(n)
		if c and c ~= me then out[c] = true end
	end
	return out
end

local function PayloadKey(d)
	return table.concat({ tostring(d.s), tostring(d.rd), tostring(d.v), tostring(d.c) }, "|")
end

-- The payload to announce: the last OnSelfMeta report, else what the self overlay knows.
function Meta:CurrentPayload()
	if self.selfPayload then return self.selfPayload end
	local cls
	if type(UnitClass) == "function" then cls = select(2, UnitClass("player")) end
	return Meta.Build({ name = CommDKP:GetPlayerName(), version = core.SemVer, class = cls,
		spec = core.LastTalBuildSent, roleData = core.LastTalRoleSent })
end

-- Own row of every active team gets my spec / role / version (never inserts a row).
function Meta:WriteSelf(info)
	info = type(info) == "table" and info or {}
	local me = Store.CanonicalName(info.name or CommDKP:GetPlayerName())
	if not me then return false end
	local d = Meta.Build(info)
	local changed = false
	for _, team in ipairs(self:MyActiveTeams()) do
		local row = Meta.FindRow(team, me)
		if row and Meta.ApplyRow(row, d, info.class) then changed = true end
	end
	if changed and CommDKP.QueueRosterRedraw then CommDKP:QueueRosterRedraw() end
	return changed
end

local function Arm(delay)
	if Meta.timerArmed then return end
	if not (C_Timer and C_Timer.After) then return end
	Meta.timerArmed = true
	C_Timer.After(delay, function() Meta:Flush() end)
end

-- Marks a team for an announce and arms the one shared trailing timer.
function Meta:Schedule(teamId, force)
	if not teamId then return end
	self.pending[teamId] = self.pending[teamId] or (force and true or false)
	Arm(self.DEBOUNCE + math.random() * self.JITTER)
end

function Meta:OnSelfMeta(info)
	if type(info) ~= "table" then return end
	self:WriteSelf(info)
	self.selfPayload = Meta.Build(info)
	for _, team in ipairs(self:MyActiveTeams()) do
		self:Schedule(team.meta and team.meta.id, false)
	end
end

-- I-53.1: grouped AND another current group member is on this team's roster.
local function HasGroupPeer(team, others)
	if not InGroup() then return false end
	for _, row in ipairs(Meta.RowsOf(team)) do
		if type(row) == "table" then
			local n = Store.CanonicalName(row.player)
			if n and others[n] then return true end
		end
	end
	return false
end

function Meta:Flush()
	self.timerArmed = false
	if not next(self.pending) then return end
	if not InGroup() then self.pending = {}; return end
	if CommDKP:IsMessagingRestricted() then
		self.lockTries = self.lockTries + 1
		if self.lockTries <= self.LOCK_TRIES then Arm(self.LOCK_RETRY) else self.pending = {}; self.lockTries = 0 end
		return
	end
	self.lockTries = 0
	local ids = {}
	for id in pairs(self.pending) do ids[#ids + 1] = id end
	table.sort(ids)
	local payload = self:CurrentPayload()
	local key = PayloadKey(payload)
	local others = OtherMembers()
	local now, sends, wait = Now(), 0, nil
	for _, id in ipairs(ids) do
		local forced = self.pending[id]
		local team = Store:GetTeam(id)
		if not team or not HasGroupPeer(team, others) then
			self.pending[id] = nil
		elseif not forced and self.lastSent[id] == key then
			self.pending[id] = nil
		elseif sends >= self.MAX_TEAMS then
			wait = wait or self.DEBOUNCE                      -- the rest goes on the next flush
		else
			local since = self.sentAt[id] and (now - self.sentAt[id]) or nil
			if since and since < self.FLOOR then
				local rest = self.FLOOR - since
				wait = (wait == nil or rest < wait) and rest or wait   -- one trailing send at the floor
			else
				local ok = Wire:Send(id, "META", payload)
				sends = sends + 1
				if ok then
					self.lastSent[id] = key
					self.sentAt[id] = now
					CommDKP:CommTrace("SEND META team=%s", tostring(id))
				end
				self.pending[id] = nil
			end
		end
	end
	if wait and next(self.pending) then Arm(wait) end
end

-- GROUP_ROSTER_UPDATE: a newly arrived member who is on one of my teams' rosters gets my meta (forced).
function Meta:OnGroupUpdate()
	if not InGroup() then
		self.groupSnap = {}
		self.pending = {}
		return
	end
	local now = OtherMembers()
	local snap = self.groupSnap
	local fresh = {}
	for n in pairs(now) do if not snap[n] then fresh[#fresh + 1] = n end end
	self.groupSnap = now
	if #fresh == 0 then return end
	for _, team in ipairs(self:MyActiveTeams()) do
		for _, n in ipairs(fresh) do
			if Meta.FindRow(team, n) then self:Schedule(team.meta and team.meta.id, true); break end
		end
	end
end

if CreateFrame then
	local frame = CreateFrame("Frame")
	frame:RegisterEvent("GROUP_ROSTER_UPDATE")
	frame:SetScript("OnEvent", function() pcall(Meta.OnGroupUpdate, Meta) end)
end
