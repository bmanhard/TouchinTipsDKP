if select(2, ...).AbortLoadForMigration then return end
--[[
	PRM store: schema, migration, per-character registration, identity and team records (AD-37 §5).
	All PRM data lives under CommDKP_DB.__prm, a key inside an already declared SavedVariable.
	CommDKP_DB is read at call time because the global gets reassigned.
--]]

local _, core = ...
local CommDKP = core.CommDKP
CommDKP.PRM = CommDKP.PRM or {}
local PRM = CommDKP.PRM
PRM.Store = PRM.Store or {}
local Store = PRM.Store

local SCHEMA = 1
local REGISTER_MAX_TRIES, REGISTER_RETRY_SECONDS = 15, 2      -- the BR-18.8 budget (30 s)
local ID_MAX_TRIES, ID_MAX_LENGTH, TEAM_NAME_MAX = 5, 40, 32
local MEMBER_STATES = { active = true, left = true, archived = true, removed = true }
local TEAM_SETTINGS = { "modes", "DKPBonus", "MinBidBySlot", "MaxBidBySlot" }      -- what "copy settings" clones
local TEAM_ENCOUNTERS = { "bossargs", "CustomEncounters" }

Store.readOnly = false   -- true once data written by a newer client is seen; nothing under __prm is touched then

-- Keys of CommDKP_DB starting "__" are not realm buckets; iterators over CommDKP_DB must skip them.
function Store.IsReservedKey(k)
	return type(k) == "string" and k:sub(1, 2) == "__"
end

local function TableOr(v)
	return type(v) == "table" and v or {}
end

-- AD-75 §4.1: per-team fail-closed read-only detection (v1.2.4 never writes team.schema or __prm.schema).
local CENSUS_MAX = 200000          -- total op slots the census may visit per session; beyond: fail closed
local censusBudget = CENSUS_MAX
local roCache = setmetatable({}, { __mode = "k" })
Store.profileSchema = nil

-- "upgraded" | "unknown" | nil. Iteration only: no hash, no fold, no write.
local function Census(team)
	local log = rawget(team, "log")
	if type(log) ~= "table" then return "unknown" end
	local kinds = PRM.Ops and PRM.Ops.KINDS
	if type(kinds) ~= "table" then return "unknown" end
	for _, chain in pairs(log) do
		if type(chain) ~= "table" then return "unknown" end
		for _, x in pairs(chain) do
			censusBudget = censusBudget - 1
			if censusBudget <= 0 then censusBudget = 0; return "unknown" end
			if type(x) ~= "table" then return "unknown" end
			local ok = x.ok
			if ok == "COMPACT" or (ok == "CHECKPOINT" and type(x.x) == "table" and x.x.v ~= nil) then return "upgraded" end   -- the v2 marker is op.x.v (AD-75 §3.2 IsV2Artifact)
			if not kinds[ok] then return "unknown" end
		end
	end
	return nil
end

-- nil (writable) | "global" | "upgraded" | "unknown". O(1) apart from the once-per-session cached census.
function Store:TeamReadOnlyReason(team)
	if self.readOnly then return "global" end
	if type(team) ~= "table" then return nil end
	local m = rawget(team, "schema")
	if m ~= nil and m ~= 1 then return m == 2 and "upgraded" or "unknown" end
	local b = rawget(team, "base")
	if b ~= nil then
		if type(b) ~= "table" or (b.v ~= nil and b.v ~= 1) then
			return (type(b) == "table" and b.v == 2) and "upgraded" or "unknown"
		end
	end
	if rawget(team, "_baseV1") ~= nil then return "upgraded" end
	if m == nil and Store.profileSchema == 2 then
		local c = roCache[team]
		if c == nil then c = Census(team) or false; roCache[team] = c end
		return c or nil
	end
	return nil
end

function Store:IsTeamReadOnly(teamId)
	if self.readOnly then return true end
	return self:TeamReadOnlyReason(self:GetTeam(teamId)) ~= nil
end

------------------------------------------------
-- AD-37.5.1: schema v1
------------------------------------------------
-- db is the CommDKP_DB table. Idempotent: only missing containers are created, existing values are never reshaped.
function Store:MigratePRM(db)
	if type(db) ~= "table" then return false end
	local p = rawget(db, "__prm")
	if p ~= nil and type(p) ~= "table" then
		rawset(db, "__prmInvalid", p)                         -- preserve, never discard
		p = nil
	end
	if p == nil then
		p = {}
		rawset(db, "__prm", p)
	end
	if p.schema == nil then p.schema = SCHEMA end                 -- the only schema write (v1.2.3 behaviour); never team.schema
	local s = p.schema
	if type(s) ~= "number" or s % 1 ~= 0 or s < 1 or s > 2 then   -- D-75.7: only genuinely unreadable
		self.readOnly = true                                      -- newer client's data: never touch
		return true
	end
	Store.profileSchema = s                                       -- session only; never written back
	p.prefs = TableOr(p.prefs)
	p.chars = TableOr(p.chars)
	p.teams = TableOr(p.teams)
	roCache = setmetatable({}, { __mode = "k" })                  -- reset (fixtures call MigratePRM repeatedly)
	censusBudget = CENSUS_MAX
	for id, team in pairs(p.teams) do                             -- classify BEFORE attaching proxies
		if not Store.IsReservedKey(id) and type(team) == "table" then Store:TeamReadOnlyReason(team) end
	end
	if self.AttachDefaultsProxy then                              -- metatables are not saved (§5.5, chunk 31B-2)
		for _, team in pairs(p.teams) do self:AttachDefaultsProxy(team) end
	end
	return true
end

------------------------------------------------
-- AD-37.5.3: canonical identity (E-1). Unlike NormalizeName, only an empty or home-realm suffix is stripped.
------------------------------------------------
local function Trim(s)
	return (s:match("^%s*(.-)%s*$"))
end

function Store.CanonicalName(name)
	if type(name) ~= "string" or (issecretvalue and issecretvalue(name)) then return nil end
	local n = Trim(name):gsub("%s+", " ")
	if n == "" then return nil end
	if n:sub(-1) == "-" then
		n = Trim(n:sub(1, -2))
	else
		local base, sfx = n:match("^(.+)%-([^%-]+)$")
		local home = GetRealmName() or ""
		if base and home ~= "" and sfx:gsub("%s", ""):lower() == home:gsub("%s", ""):lower() then n = Trim(base) end
	end
	return n ~= "" and n or nil                               -- server casing preserved
end

function CommDKP:CanonicalName(name)
	return Store.CanonicalName(name)
end

function Store.IsFullName(n)
	return type(n) == "string" and n:find(" ", 1, true) ~= nil
end

------------------------------------------------
-- AD-37.5.3: team identity
------------------------------------------------
-- FNV-1a 32-bit. Fixed for life: the third teamId segment and the joiner check depend on it.
function Store.H32(s)
	local h = 2166136261
	for i = 1, #s do
		local lo = h % 256
		h = h - lo + bit.bxor(lo, s:byte(i))             -- byte-limb XOR: identical on signed/unsigned bit (AD-38 §16.3)
		h = ((h % 256) * 16777216 + h * 403) % 4294967296             -- h * 16777619 mod 2^32 without >2^53 products
	end
	return h
end

local DIGITS = "0123456789abcdefghijklmnopqrstuvwxyz"

local MAX_EXACT = 9007199254740992   -- 2^53: every integer up to here is exact in a double
-- A non-negative integer that id arithmetic can use exactly. Rejects NaN, +-inf, fractions, negatives, secrets, non-numbers.
local function IsIdNumber(n)
	if type(n) ~= "number" or (issecretvalue and issecretvalue(n)) then return false end
	return n >= 0 and n <= MAX_EXACT and n % 1 == 0
end

-- Non-negative integer (<= 2^53) to lowercase base-36, or nil for anything else. At most 12 digits (36^12 > 2^53).
function Store.B36(n)
	if not IsIdNumber(n) then return nil end
	local out = ""
	for _ = 1, 12 do
		local d = n % 36
		out = DIGITS:sub(d + 1, d + 1) .. out
		n = (n - d) / 36
		if n == 0 then return out end
	end
	return nil                                                    -- unreachable for valid input
end

function Store.IsValidTeamId(id)
	return type(id) == "string" and #id <= ID_MAX_LENGTH and id:match("^[0-9a-z]+%.[0-9a-z]+%.[0-9a-z]+$") ~= nil
end

local function DefaultNow()
	return GetServerTime()
end

local function DefaultRand()                                   -- AD-38 §17: never a span >= 2^31 (C int overflow)
	return math.random(0, 32767) * 65536 + math.random(0, 65535)
end

-- The __prm container, or nil before MigratePRM has run.
local function Data()
	local p = type(CommDKP_DB) == "table" and rawget(CommDKP_DB, "__prm")
	return type(p) == "table" and p or nil
end

local function Teams()
	local p = Data()
	return p and type(p.teams) == "table" and p.teams or nil
end

local function Chars()
	local p = Data()
	return p and type(p.chars) == "table" and p.chars or nil
end

-- id, or nil + "not_ready" (founder is not yet a full name) | "id_source" (unusable clock/rand) | "collision".
-- deps = { now, rand } (tests inject them).
function Store:GenerateTeamId(founder, deps)
	local c = self.CanonicalName(founder)
	if not self.IsFullName(c) then return nil, "not_ready" end
	local now = deps and deps.now or DefaultNow
	local rand = deps and deps.rand or DefaultRand
	local teams = Teams()
	local owner = self.B36(self.H32(c))
	for _ = 1, ID_MAX_TRIES do
		local t, r = self.B36(now()), self.B36(rand())
		if not (t and r) then return nil, "id_source" end
		local id = t .. "." .. r .. "." .. owner
		if not self.IsValidTeamId(id) then return nil, "id_source" end
		if not (teams and teams[id]) then return id end
	end
	return nil, "collision"
end

------------------------------------------------
-- AD-37.5.2: per-character registration (E-2: never keyed by a bare first name)
------------------------------------------------
-- "<realm>-<faction>:First Last", or nil until both the full name and the faction are known.
function Store:GetMyCharKey()
	if not CommDKP:HasFullPlayerName() then return nil end
	local faction = UnitFactionGroup("player")
	if not faction or faction == "" then return nil end
	local name = self.CanonicalName(CommDKP:GetPlayerName())
	if not name then return nil end
	return CommDKP:GetRealmName() .. ":" .. name
end

-- Idempotent: fills only missing (or malformed) fields. e.active is left alone (nil = none).
function Store:EnsureCharEntry(key)
	if self.readOnly or type(key) ~= "string" then return nil end
	local chars = Chars()
	if not chars then return nil end
	local e = TableOr(chars[key])
	chars[key] = e
	e.pending = TableOr(e.pending)
	if e.mode ~= "PRM" and e.mode ~= "GM" then e.mode = "GM" end
	e.member = TableOr(e.member)
	e.never = TableOr(e.never)
	e.block = TableOr(e.block)
	e.block.teams = TableOr(e.block.teams)
	e.block.players = TableOr(e.block.players)
	e.prefs = TableOr(e.prefs)
	if e.prefs.answerDiscovery == nil then e.prefs.answerDiscovery = true end
	if e.prefs.useLobby == nil then e.prefs.useLobby = true end
	if e.prefs.autoAcceptGuildmates == nil then e.prefs.autoAcceptGuildmates = false end
	return e
end

-- AD-75 §4.4.3: at most one chat line per session.
local announced = false
function Store:AnnounceReadOnly(key)
	if announced then return end
	announced = true
	local L = core.L or {}
	if self.readOnly then
		CommDKP:Print(L["PRM_STORE_READONLY_LOGIN"] or "Community Teams data was saved by a newer version of CommunityDKP Forever and is read-only here. Update the addon.")
		return
	end
	local e = self:GetCharEntry(key)
	local n = 0
	if e and type(e.member) == "table" then
		for id in pairs(e.member) do
			if self:IsTeamReadOnly(id) then n = n + 1 end
		end
	end
	if n > 0 then
		local fmt = L["PRM_TEAMS_READONLY_LOGIN"] or "Community Teams: %d team(s) were upgraded by CommunityDKP Forever v2.0.0 and are read-only in this version. Update to v2 to edit them."
		CommDKP:Print(fmt:format(n))
	end
end

-- Runs in either mode, with or without a guild or team. The saved mode is not acted on here.
function Store:RegisterCharacterWhenReady(tries)
	if self.readOnly then self:AnnounceReadOnly(); return end
	tries = tries or 0
	local key = self:GetMyCharKey()
	if key then
		self:EnsureCharEntry(key)
		self:AnnounceReadOnly(key)
	elseif tries < REGISTER_MAX_TRIES then
		C_Timer.After(REGISTER_RETRY_SECONDS, function() self:RegisterCharacterWhenReady(tries + 1) end)
	else
		PRM:Trace("store: character not registered, full name not ready")
	end
end

------------------------------------------------
-- AD-37.5.4: team record primitives. B-2: every constructor builds fresh tables, so nothing is reachable twice.
------------------------------------------------
-- A new materialized table set: { [name] = { ["0"] = {} } } for each of PRM.TEAM_MAT.
function Store:CreateMaterializedTables()
	local mat = {}
	for _, name in ipairs(PRM.TEAM_MAT) do
		mat[name] = { ["0"] = {} }
	end
	return mat
end

-- A team's own settings DB, seeded from src (default: the Guild Mode DB) without sharing any reference with it.
function Store:SynthesizeTeamDB(name, src)
	src = src or core.GMDB or CommDKP:InitializeCommDKPDB({})
	local db = {
		raiders = {},
		pendingLoot = {},
		teams = { ["0"] = { name = name } },
		defaults = { CurrentTeam = "0" },
		prm = { allowDkpOthers = true, historyLimit = 1000, quorumK = 3 },
	}
	for _, keys in ipairs({ TEAM_SETTINGS, TEAM_ENCOUNTERS }) do
		for _, key in ipairs(keys) do
			db[key] = type(src[key]) == "table" and CopyTable(src[key]) or {}
		end
	end
	return db
end

-- Copies the settings srcDB has into dstTeam.db; encounters, members and preferences are left alone.
function Store:CloneSettingsFromTeam(dstTeam, srcDB)
	if self.readOnly or type(srcDB) ~= "table" then return false end
	if type(dstTeam) ~= "table" or type(dstTeam.db) ~= "table" then return false end
	for _, key in ipairs(TEAM_SETTINGS) do
		if type(srcDB[key]) == "table" then dstTeam.db[key] = CopyTable(srcDB[key]) end
	end
	return true
end

-- Trimmed team name of 1-32 characters without "|" (UI escape sequences), or nil.
local function TeamName(name)
	if type(name) ~= "string" or (issecretvalue and issecretvalue(name)) then return nil end
	local n = Trim(name)
	local _, continuation = n:gsub("[\128-\191]", "")
	local length = #n - continuation                               -- UTF-8 characters, not bytes
	if length < 1 or length > TEAM_NAME_MAX or n:find("|", 1, true) then return nil end
	return n
end

-- A new team record, NOT inserted. nil + "invalid_name" | "not_ready" | "id_source" | "collision".
function Store:CreateTeamRecord(name, founder, deps)
	local teamName = TeamName(name)
	if not teamName then return nil, "invalid_name" end
	local owner = self.CanonicalName(founder)
	local id, why = self:GenerateTeamId(owner, deps)
	if not id then return nil, why end
	local now = deps and deps.now or DefaultNow
	local createdAt = now()
	if not IsIdNumber(createdAt) then return nil, "id_source" end
	local rec = {
		meta = { id = id, name = teamName, note = "", founder = owner, createdAt = createdAt, state = "active" },
		roles = { rv = 1, creator = owner, officers = {}, cutoffs = {}, chain = {} },
		log = {},
		attest = {},
		quorum = {},
		quarantine = {},
		lamport = 0,
		mat = self:CreateMaterializedTables(),
		db = self:SynthesizeTeamDB(teamName),
	}
	self:AttachDefaultsProxy(rec)
	return rec
end

-- true, or false + "store_readonly" | "invalid_id" | "not_ready" | "exists".
function Store:InsertTeam(rec)
	if self.readOnly then return false, "store_readonly" end
	local id = type(rec) == "table" and type(rec.meta) == "table" and rec.meta.id
	if not self.IsValidTeamId(id) then return false, "invalid_id" end
	local teams = Teams()
	if not teams then return false, "not_ready" end
	if teams[id] ~= nil then return false, "exists" end
	teams[id] = rec
	return true
end

function Store:GetTeam(id)
	local teams = Teams()
	if not teams or id == nil then return nil end
	return teams[id]
end

function Store:ListTeamIds()
	local ids = {}
	for id in pairs(Teams() or {}) do ids[#ids + 1] = id end
	table.sort(ids)
	return ids
end

-- The saved entry for a character key, or nil. Never creates one.
function Store:GetCharEntry(key)
	local chars = Chars()
	if not chars or key == nil then return nil end
	return chars[key]
end

-- true, or false + "store_readonly" | "invalid_id" | "invalid_state" | "not_ready". The first join time is kept.
function Store:SetMembership(key, id, state)
	if self.readOnly then return false, "store_readonly" end
	if not self.IsValidTeamId(id) then return false, "invalid_id" end
	if not MEMBER_STATES[state] then return false, "invalid_state" end
	if self:IsTeamReadOnly(id) then return false, "team_readonly" end
	local e = self:EnsureCharEntry(key)
	if not e then return false, "not_ready" end
	local existing = e.member[id]
	e.member[id] = { joined = type(existing) == "table" and existing.joined or DefaultNow(), state = state }
	return true
end

-- AD-41 §6.3: a team this character knows that is read-only for it (left or removed, or no longer active).
function Store:IsArchivedFor(key, id)
	local e = self:GetCharEntry(key)
	local member = e and type(e.member) == "table" and e.member[id]
	local team = self:GetTeam(id)
	if not (type(member) == "table" and team and type(team.meta) == "table") then return false end
	return not (member.state == "active" and team.meta.state == "active")
end

-- AD-41 §8.2: local only. The team's record stays, as a read-only archive.
function Store:LeaveTeam(key, id)
	return self:SetMembership(key, id, "left")
end

-- AD-41 §8.5: removes this character's archive of a team; nothing is sent. The shared record goes too unless another
-- character of this computer is still an active member. true, or false + "store_readonly" | "invalid_id" |
-- "not_member" | "active".
function Store:DeleteLocalArchive(key, id)
	if self.readOnly then return false, "store_readonly" end
	if not self.IsValidTeamId(id) then return false, "invalid_id" end
	if self:IsTeamReadOnly(id) then return false, "team_readonly" end
	local e = self:GetCharEntry(key)
	local member = e and type(e.member) == "table" and e.member[id]
	if type(member) ~= "table" then return false, "not_member" end
	local team = self:GetTeam(id)
	if member.state == "active" and team and type(team.meta) == "table" and team.meta.state == "active" then
		return false, "active"
	end
	e.member[id] = nil
	if type(e.pending) == "table" then e.pending[id] = nil end
	if e.active == id then e.active = nil end

	local chars = Chars()
	for _, other in pairs(chars) do
		local m = type(other) == "table" and type(other.member) == "table" and other.member[id]
		if type(m) == "table" and m.state == "active" then return true end
	end
	local teams = Teams()
	if teams then teams[id] = nil end
	for _, other in pairs(chars) do                            -- their archive would point at nothing
		if type(other) == "table" and type(other.member) == "table" then other.member[id] = nil end
	end
	return true
end

-- Sorted keys of my other characters on this realm and faction. Local data only: never sent on the wire.
function Store:GetLocalAlts()
	local alts = {}
	local me = self:GetMyCharKey()
	if not me then return alts end
	local prefix = me:match("^[^:]*:")
	for key in pairs(Chars() or {}) do
		if type(key) == "string" and key ~= me and key:sub(1, #prefix) == prefix then alts[#alts + 1] = key end
	end
	table.sort(alts)
	return alts
end

------------------------------------------------
-- AD-37.5.5: defaults proxy
------------------------------------------------
local LOCAL_DEFAULTS = { CurrentTeam = true }

local function GMDefaults()
	return core.GMDB and core.GMDB.defaults
end

-- team.db.defaults keeps only CurrentTeam; personal preferences stay single-sourced in the Guild Mode defaults.
function Store:AttachDefaultsProxy(team)
	local d = type(team) == "table" and type(team.db) == "table" and team.db.defaults
	if type(d) ~= "table" then return end
	if rawget(d, "CurrentTeam") == nil and not self:TeamReadOnlyReason(team) then rawset(d, "CurrentTeam", "0") end
	setmetatable(d, {
		__index = function(_, k)
			local g = GMDefaults()
			return g and g[k]
		end,
		__newindex = function(t, k, v)
			if LOCAL_DEFAULTS[k] then
				rawset(t, k, v)
			else
				local g = GMDefaults()
				if g then g[k] = v end
			end
		end,
	})
end
