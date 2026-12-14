if select(2, ...).AbortLoadForMigration then return end
--[[
	GuildSync journal (AD-46 §11.1-11.3, chunk 46A): store schema, API skeleton, read-only accessors.
	Store: CommDKP_DB.__gsync["<realm>|<guild>"], created ONLY for guilded clients.
	Nothing here reads CommDKP_DB at load time; CommDKP_DB is read at call time because the global gets reassigned.
	Op canonicalization, hashing, validation, authoring and digests arrive in later chunks (46B+).
--]]

local _, core = ...
local CommDKP = core.CommDKP
CommDKP.GuildSync = CommDKP.GuildSync or {}
local GS = CommDKP.GuildSync
GS.SCHEMA, GS.PREFIX, GS.MIN_BUILD = 1, "CDKPF-GSync", 1020091
GS.Journal = GS.Journal or {}
local J = GS.Journal

J.readOnly = false      -- true once a store written by a newer schema is seen; no writes, sends or applies

local SEP = "\31"       -- unit separator joining composite keys

-- Wrap fn so it re-enters under GM when the PRM routing context is active (AD-46 §9.3).
function GS.GM(fn)
	return function(...)
		local PRM = CommDKP.PRM
		if PRM and PRM.routing and PRM.RunGM then
			return PRM:RunGM(fn, ...)
		end
		return fn(...)
	end
end

local function NonEmpty(v)
	return type(v) == "string" and v ~= ""
end

-- Guild key "<realm>|<guild>"; nil when unguilded or either part is missing.
function J:Key()
	if not (IsInGuild and IsInGuild()) then return nil end
	local realm = CommDKP:GetRealmName()
	local guild = CommDKP:GetGuildName()
	if not (NonEmpty(realm) and NonEmpty(guild)) then return nil end
	return realm .. "|" .. guild
end

local function NewStore()
	return {
		schema = GS.SCHEMA,
		epoch = 0,
		lamport = 0,
		me = {},
		log = {},
		vv = {},
		q = {},
		attest = {},
		applied = { o = {}, i = {} },
		lww = {},
		floor = {},
	}
end

-- Idempotent: only missing containers are created; unknown future keys are preserved untouched.
-- base, div, prevEpochAt stay nil until used.
local function FillStore(s)
	if type(s.schema) ~= "number" then s.schema = GS.SCHEMA end
	if type(s.epoch) ~= "number" then s.epoch = 0 end
	if type(s.lamport) ~= "number" then s.lamport = 0 end
	if type(s.me) ~= "table" then s.me = {} end
	if type(s.log) ~= "table" then s.log = {} end
	if type(s.vv) ~= "table" then s.vv = {} end
	if type(s.q) ~= "table" then s.q = {} end
	if type(s.attest) ~= "table" then s.attest = {} end
	if type(s.lww) ~= "table" then s.lww = {} end
	if type(s.floor) ~= "table" then s.floor = {} end
	if type(s.applied) ~= "table" then s.applied = {} end
	if type(s.applied.o) ~= "table" then s.applied.o = {} end
	if type(s.applied.i) ~= "table" then s.applied.i = {} end
end

-- The store for the current guild. Created lazily only for guilded clients once initialized.
function J:Get()
	if type(CommDKP_DB) ~= "table" then return nil end
	local gk = self:Key()
	if not gk then return nil end
	local root = rawget(CommDKP_DB, "__gsync")
	local s = type(root) == "table" and root[gk] or nil
	if type(s) == "table" then
		if type(s.schema) == "number" and s.schema > GS.SCHEMA then
			if not J.readOnly then
				J.readOnly = true
				local L = core.L
				print(L and L.GSYNC_READONLY or "GuildSync: data written by a newer version; sync is read-only.")
			end
			return s
		end
		FillStore(s)
		return s
	end
	if not core.Initialized or J.readOnly then return nil end
	if type(root) ~= "table" then
		if root ~= nil then rawset(CommDKP_DB, "__gsyncInvalid", root) end   -- preserve, never discard
		root = {}
		rawset(CommDKP_DB, "__gsync", root)
	end
	s = NewStore()
	root[gk] = s
	return s
end

function J:Ready()
	return self:Get() ~= nil and not J.readOnly
end

-- Read-only lookup: never creates anything.
local function Peek(self)
	if type(CommDKP_DB) ~= "table" then return nil end
	local gk = self:Key()
	local root = rawget(CommDKP_DB, "__gsync")
	if not gk or type(root) ~= "table" then return nil end
	local s = root[gk]
	return type(s) == "table" and s or nil
end

function J:Has(c, s)
	local st = Peek(self)
	local ch = st and type(st.log) == "table" and st.log[c]
	return type(ch) == "table" and ch[s] ~= nil
end

function J:Op(c, s)
	local st = Peek(self)
	local ch = st and type(st.log) == "table" and st.log[c]
	return type(ch) == "table" and ch[s] or nil
end

function J:IsApplied(op)
	local st = Peek(self)
	if not (st and type(op) == "table" and type(st.applied) == "table" and type(st.applied.o) == "table") then return false end
	return st.applied.o[tostring(op.c) .. SEP .. tostring(op.s)] == true
end

function J:HasIndex(team, index)
	local st = Peek(self)
	if not (st and type(st.applied) == "table" and type(st.applied.i) == "table") then return false end
	return st.applied.i[tostring(team) .. SEP .. tostring(index)] ~= nil
end

-- Contiguous verified vv per chain: { [c] = { s = n, h = hex } } (read copy).
function J:VV()
	local st = Peek(self)
	local out = {}
	if st and type(st.vv) == "table" then
		for c, e in pairs(st.vv) do
			if type(e) == "table" then out[c] = { s = e.s, h = e.h } end
		end
	end
	return out
end

function J:Observe(L)
	local st = self:Get()
	if st and not J.readOnly and type(L) == "number" and L > st.lamport then st.lamport = L end
end

------------------------------------------------
-- Chunk 46B (AD-46 §11.4-11.7): kinds, canonical hash, validation, authoring, LWW, digests.
-- Amounts are NEVER rounded before OpHash (§9.2): hundredths only validate amounts and build digests.
------------------------------------------------
local floor, abs, huge = math.floor, math.abs, math.huge

local MAX_NAME, MAX_STRING, MAX_PLAYERS = 64, 512, 80
local MAX_PLAYERS_STRING = MAX_PLAYERS * (MAX_NAME + 1)
local MAX_DEPTH, MAX_NODES = 6, 4000
local MAX_INT = 4503599627370496            -- 2^52
local MAX_EPOCH = 2147483647                -- 2^31 - 1
local MAX_OP = 2000
GS.MAX_OP = MAX_OP

-- k -> true. Importable kinds are the legacy-mapped kinds an IMPORT op may wrap (never BASE / IMPORT).
GS.KINDS = {
	AWARD = true, DECAY = true, LOOT = true, DEL_HIST = true, DEL_LOOT = true,
	ROSTER_ADD = true, ROSTER_DEL = true, SET_MODES = true, SET_MIN = true, SET_MAX = true,
	PRICES = true, PRICE = true, TEAMS = true, BASE = true, IMPORT = true,
}
GS.IMPORTABLE = {
	AWARD = true, DECAY = true, LOOT = true, DEL_HIST = true, DEL_LOOT = true,
	ROSTER_ADD = true, ROSTER_DEL = true, SET_MODES = true, SET_MIN = true, SET_MAX = true,
	PRICE = true, TEAMS = true,
}
local STAR_KINDS = { TEAMS = true, BASE = true, SET_MODES = true, SET_MIN = true, SET_MAX = true }
local OP_FIELDS = { a = true, c = true, s = true, p = true, h = true, L = true, ts = true, e = true, k = true, t = true, x = true }
local AMOUNT_KEYS = { dkp = true, cost = true, minbid = true, maxbid = true }

local function IsSecret(v)
	return issecretvalue ~= nil and issecretvalue(v) == true
end

local function IsFinite(v)
	return type(v) == "number" and v == v and v ~= huge and v ~= -huge
end

local function IsIntIn(v, lo)
	return not IsSecret(v) and IsFinite(v) and v == floor(v) and v >= lo and v <= MAX_INT
end

local function IsText(v, max)
	return not IsSecret(v) and type(v) == "string" and #v <= max
end

local function IsHex16(v)
	return IsText(v, 16) and #v == 16 and v:match("^[0-9a-f]+$") ~= nil
end

local function Copy(v)
	if type(v) ~= "table" then return v end
	local out = {}
	for k, val in pairs(v) do out[k] = Copy(val) end
	return out
end
J.Copy = Copy

-- Pure. The hashed core: exactly a c e k L p s t ts x (never h); x is deep-copied.
function J.Canon(op)
	return { a = op.a, c = op.c, s = op.s, p = op.p, L = op.L, ts = op.ts, e = op.e, k = op.k, t = op.t, x = Copy(op.x) }
end

-- Pure. DKP amounts inside x are hashed exactly as received.
function J.OpHash(gk, op)
	local H = CommDKP.PRM.Hash
	return H.H64(gk .. "|G|" .. H.CanonicalEncode(J.Canon(op)))
end

local function CheckTree(v, depth, budget, isRoot)
	if depth > MAX_DEPTH then return "depth" end
	for k, val in pairs(v) do
		budget.nodes = budget.nodes + 1
		if budget.nodes > MAX_NODES then return "nodes" end
		if IsSecret(k) or IsSecret(val) then return "secret" end
		if type(k) == "string" then
			if #k > MAX_STRING then return "string" end
		elseif not IsFinite(k) then
			return "key"
		end
		local t = type(val)
		if t == "string" then
			if #val > MAX_STRING and not (k == "players" and #val <= MAX_PLAYERS_STRING) then return "string" end
		elseif t == "number" then
			if not IsFinite(val) then return "number" end
		elseif t == "table" then
			local why = CheckTree(val, depth + 1, budget, false)
			if why then return why end
		elseif t ~= "boolean" then
			return "type"
		end
	end
	return nil
end

local function HundredthsOK(n)
	if not IsFinite(n) or abs(n) > MAX_INT / 100 then return false end
	return abs(n * 100 - floor(n * 100 + 0.5)) < 1e-6
end

-- One amount: number, numeric string, comma list of those, or a percentage string element.
local function AmountOK(v)
	local t = type(v)
	if t == "number" then return HundredthsOK(v) end
	if t ~= "string" then return false end
	local n = tonumber(v)
	if n then return HundredthsOK(n) end
	if v:find(",", 1, true) then
		for el in v:gmatch("[^,]+") do
			local en = tonumber(el)
			if en then
				if not HundredthsOK(en) then return false end
			elseif not el:match("^%-?%d*%.?%d+%%$") then
				return false
			end
		end
		return true
	end
	return v:match("^%-?%d*%.?%d+%%$") ~= nil
end

local function CheckAmounts(d)
	for k, v in pairs(d) do
		if type(k) == "string" and AMOUNT_KEYS[k] and not AmountOK(v) then return "amount" end
	end
	return nil
end

local function CheckName(v)
	return IsText(v, MAX_NAME) and v ~= "" and not v:find("\31", 1, true)
end

local function CheckPlayers(p)
	if p == nil then return true end
	if type(p) == "table" then
		local n = 0
		for _, name in pairs(p) do
			n = n + 1
			if n > MAX_PLAYERS or not IsText(name, MAX_NAME) then return false end
		end
		return true
	end
	if type(p) ~= "string" or #p > MAX_PLAYERS_STRING then return false end
	local n = 0
	for name in p:gmatch("[^,]+") do
		n = n + 1
		if n > MAX_PLAYERS or #name > MAX_NAME then return false end
	end
	return true
end

-- Pure. ok, why per §11.4 (shape + caps; checks the format of h, never its value).
function J.Validate(op)
	if type(op) ~= "table" then return false, "op" end
	for k in pairs(op) do
		if not OP_FIELDS[k] then return false, "field" end
	end
	local a = op.a
	if not CheckName(a) or a:find("#", 1, true) then return false, "a" end
	local c = op.c
	if not (IsText(c, MAX_NAME + 5) and #c == #a + 5 and c:sub(1, #a + 1) == a .. "#"
		and c:sub(#a + 2):match("^[0-9a-f][0-9a-f][0-9a-f][0-9a-f]$")) then return false, "c" end
	if not IsIntIn(op.s, 1) then return false, "s" end
	if not IsIntIn(op.L, 1) then return false, "L" end
	if not IsIntIn(op.ts, 0) then return false, "ts" end
	if not (IsIntIn(op.e, 0) and op.e <= MAX_EPOCH) then return false, "e" end
	if not IsHex16(op.h) then return false, "h" end
	if not IsHex16(op.p) then return false, "p" end
	if op.p == CommDKP.PRM.Hash.ZERO and op.s ~= 1 then return false, "p" end
	local k = op.k
	if type(k) ~= "string" or not GS.KINDS[k] then return false, "k" end
	local t = op.t
	if STAR_KINDS[k] then
		if t ~= "*" then return false, "t" end
	elseif not (IsText(t, 8) and t ~= "") then
		return false, "t"
	end
	local x = op.x
	if type(x) ~= "table" then return false, "x" end
	local why = CheckTree(x, 1, { nodes = 0 }, true)
	if why then return false, why end
	if x.ct ~= nil and not IsText(x.ct, MAX_STRING) then return false, "ct" end
	if x.tt ~= nil and not IsText(x.tt, MAX_STRING) then return false, "tt" end
	if x.g ~= nil and x.g ~= "min" and x.g ~= "max" then return false, "g" end
	if k == "PRICES" and x.g == nil then return false, "g" end
	if x.from ~= nil and not CheckName(x.from) then return false, "from" end
	if k == "IMPORT" and not (type(x.ik) == "string" and GS.IMPORTABLE[x.ik]) then return false, "ik" end
	local d = x.d
	if d ~= nil then
		if type(d) ~= "table" then return false, "d" end
		if not CheckPlayers(d.players) then return false, "players" end
		why = CheckAmounts(d)
		if why then return false, why end
	end
	return true
end

-- Chain id "<me>#<4hex>"; created on first author and persisted per canonical character in store.me[<me>] (R-46R-1 B-3).
-- No shared PRNG draw here (7a determinism): the suffix is the first 4 hex chars of a SHA-256 of clock entropy.
local chainSeed = 0
function J:Chain()
	local st = self:Get()
	if not st then return nil end
	local me = CommDKP.PRM.Store.CanonicalName(CommDKP:GetPlayerName())
	if not NonEmpty(me) then return nil end
	if type(st.me) ~= "table" then st.me = {} end
	local m = st.me
	if type(m.a) == "string" and type(m.c) == "string" then      -- dev shape { a, c } -> per-character map
		m[m.a] = m[m.a] or m.c
		m.a, m.c = nil, nil
	end
	local c = m[me]
	if type(c) ~= "string" or c:sub(1, #me + 1) ~= me .. "#" then
		chainSeed = chainSeed + 1
		local h = CommDKP.PRM.Hash.H32_SHA(me .. "|" .. tostring(GetTime()) .. "|" .. tostring(time()) .. "|" .. chainSeed)
		c = me .. "#" .. h:sub(1, 4)
		m[me] = c
	end
	return c
end

J.heard = J.heard or {}     -- [c] = highest contiguous seq heard in any HEAD this session
function J:NoteHeard(c, s)
	if type(c) == "string" and type(s) == "number" and s > (J.heard[c] or 0) then J.heard[c] = s end
end

function J:QCount()
	local st = self:Get()
	local n = 0
	if st and type(st.q) == "table" then
		for _ in pairs(st.q) do n = n + 1 end
	end
	return n
end

function J:NextSeq(c)
	local st = self:Get()
	local hi = J.heard[c] or 0
	if st then
		local e = type(st.vv) == "table" and st.vv[c]
		if type(e) == "table" and type(e.s) == "number" and e.s > hi then hi = e.s end
		local ch = type(st.log) == "table" and st.log[c]
		if type(ch) == "table" then
			for s in pairs(ch) do
				if type(s) == "number" and s > hi and st.q[c .. SEP .. s] == nil then hi = s end      -- verified only (R-46R-1 B-1)
			end
		end
	end
	return hi + 1
end

-- Builds, validates and stores a new op; marks it applied (the author already changed its tables).
function J:Author(k, t, x, opts)
	if J.readOnly then return nil, "readonly" end
	local st = self:Get()
	local gk = self:Key()
	if not (st and gk) then return nil, "nostore" end
	local c = self:Chain()
	if not c then return nil, "chain" end
	local ve = type(st.vv) == "table" and st.vv[c]
	local L = st.lamport + 1
	if type(opts) == "table" and opts.hlc then                       -- AD-68 D-68.1 HLC floor (deliberate settings only)
		local now = GetServerTime and GetServerTime()
		if type(now) == "number" and now == now and now > 0 and now < 2147483647 then
			now = math.floor(now)
			if now > L then L = now end
		end
	end
	local op = {
		a = CommDKP.PRM.Store.CanonicalName(CommDKP:GetPlayerName()), c = c, s = self:NextSeq(c),
		p = (type(ve) == "table" and ve.h) or CommDKP.PRM.Hash.ZERO,
		L = L, ts = GetServerTime and GetServerTime() or time(), e = st.epoch,
		k = k, t = t, x = Copy(x),
	}
	op.h = J.OpHash(gk, op)
	local ok, why = J.Validate(op)
	if not ok then return nil, why end
	local Engine = GS.Engine
	if Engine and Engine.Encode then
		local env = Engine.BuildEnvelope and Engine:BuildEnvelope("OP", { op = op }) or { v = 1, g = gk, k = "OP", d = { op = op } }
		local enc = env and Engine:Encode(env)
		if type(enc) == "string" and #enc > MAX_OP then return nil, "size" end
	end
	if type(st.log[c]) ~= "table" then st.log[c] = {} end
	st.log[c][op.s] = op
	st.applied.o[c .. SEP .. op.s] = true
	st.vv[c] = { s = op.s, h = op.h }
	st.lamport = op.L
	return op
end

-- applied.o + contiguous vv advance while log[c][vv.s+1] is held and not quarantined.
function J:MarkApplied(op)
	local st = self:Get()
	if not (st and not J.readOnly and type(op) == "table") then return end
	st.applied.o[tostring(op.c) .. SEP .. tostring(op.s)] = true
	local ch = st.log[op.c]
	if type(ch) ~= "table" then return end
	local ve = st.vv[op.c]
	if type(ve) ~= "table" then ve = { s = 0, h = CommDKP.PRM.Hash.ZERO }; st.vv[op.c] = ve end
	while true do
		local nx = ch[ve.s + 1]
		if type(nx) ~= "table" or st.q[op.c .. SEP .. (ve.s + 1)] ~= nil then break end
		ve.s, ve.h = nx.s, nx.h
	end
end

function J:MarkIndex(team, index)
	local st = self:Get()
	if not (st and not J.readOnly) then return end
	st.applied.i[tostring(team) .. SEP .. tostring(index)] = st.lamport
end

-- Lexicographic (L, c, s) compare against the stored winner of group.
function J:LWWBeats(group, op)
	local st = Peek(self)
	local e = st and type(st.lww) == "table" and st.lww[group]
	if type(e) ~= "table" then return true end
	if op.L ~= e.L then return op.L > e.L end
	if op.c ~= e.c then return op.c > e.c end
	return op.s > e.s
end

local LWW_VALUE = { modes = true, min = true, max = true, teams = true }
function J:SetLWW(group, op, v)
	local st = self:Get()
	if not (st and not J.readOnly) then return end
	local e = { L = op.L, c = op.c, s = op.s }
	if v ~= nil and (LWW_VALUE[group] or group:sub(1, 5) == "pmin:" or group:sub(1, 5) == "pmax:") then
		e.v = Copy(v)
	end
	st.lww[group] = e
end

-- rowsByTeam[team] = array of { player, H(dkp), H(gained), H(spent) } sorted by player (byte order).
function J.Digest(gk, rowsByTeam)
	local H = CommDKP.PRM.Hash
	local dg = {}
	for team, rows in pairs(rowsByTeam) do
		dg[team] = H.H64(gk .. "|D|" .. team .. "|" .. H.CanonicalEncode(rows))
	end
	return dg
end

local function Hundredths(v)
	return floor((tonumber(v) or 0) * 100 + 0.5)
end

function J:LocalDigest()
	if InCombatLockdown and InCombatLockdown() then return nil end
	local gk = self:Key()
	if not gk then return nil end
	return GS.GM(function()
		local rowsByTeam = {}
		for _, team in ipairs(CommDKP:GetGuildTeamList()) do
			local idx = tostring(team[1])
			local rows = {}
			local tbl = CommDKP:GetTable(CommDKP_DKPTable, true, idx)
			if type(tbl) == "table" then
				for _, r in ipairs(tbl) do
					if type(r) == "table" and type(r.player) == "string" then
						rows[#rows + 1] = { r.player, Hundredths(r.dkp), Hundredths(r.lifetime_gained), Hundredths(r.lifetime_spent) }
					end
				end
			end
			table.sort(rows, function(a, b) return a[1] < b[1] end)
			rowsByTeam[idx] = rows
		end
		return J.Digest(gk, rowsByTeam)
	end)()
end


------------------------------------------------
-- Chunk 46H (AD-46 §11.8-11.9): Put, HeldVV, Diverged, AdoptBase, Prune
------------------------------------------------
local function Now() return (GetServerTime and GetServerTime()) or time() end

-- Stores a received op (deep copy). state = "verified" | "quarantine". Returns false when the op is not stored
-- (already pruned below the floor, or it conflicts with a *verified* op held at (c, s); a verified op replaces a quarantined one).
function J:Put(op, state)
	local st = self:Get()
	if not (st and not J.readOnly and type(op) == "table" and type(op.c) == "string" and type(op.s) == "number") then return false end
	local fl = st.floor[op.c]
	if type(fl) == "table" and type(fl.s) == "number" and op.s <= fl.s then return false end
	if type(st.log[op.c]) ~= "table" then st.log[op.c] = {} end
	local key = op.c .. SEP .. op.s
	local have = st.log[op.c][op.s]
	if type(have) == "table" then
		if have.h ~= op.h then
			-- §12.3: a verified op replaces a quarantined op at the same (c, s); a quarantined op never replaces anything.
			if state == "quarantine" or st.q[key] == nil then return false end
			st.log[op.c][op.s] = Copy(op)
			st.q[key] = nil
			return true
		end
		if state ~= "quarantine" then st.q[key] = nil end
		return true
	end
	st.log[op.c][op.s] = Copy(op)
	if state == "quarantine" then st.q[key] = Now() else st.q[key] = nil end
	return true
end

-- Contiguous held (verified plus quarantined) per chain: { [c] = { s, h } }.
function J:HeldVV()
	local st = Peek(self)
	local out = {}
	if not (st and type(st.log) == "table") then return out end
	for c, ch in pairs(st.log) do
		if type(ch) == "table" then
			local ve = type(st.vv) == "table" and st.vv[c]
			local top = type(ve) == "table" and type(ve.s) == "number" and ve.s or 0
			while type(ch[top + 1]) == "table" do top = top + 1 end
			if top > 0 and type(ch[top]) == "table" then out[c] = { s = top, h = ch[top].h } end
		end
	end
	return out
end

function J:SetDiverged(why, by)
	local st = self:Get()
	if not (st and not J.readOnly) or st.div ~= nil then return end
	st.div = { at = Now(), why = why, by = by }
end

function J:ClearDiverged()
	local st = Peek(self)
	if st and not J.readOnly and st.div ~= nil then st.div = nil end
end

local function Newer(e1, L1, c1, e2, L2, c2)
	if e1 ~= e2 then return e1 > e2 end
	if L1 ~= L2 then return L1 > L2 end
	return c1 > c2
end

-- Adopts a verified BASE op when (e, L, c) beats the adopted one. Returns true when adopted.
function J:AdoptBase(op)
	local st = self:Get()
	if not (st and not J.readOnly and type(op) == "table" and op.k == "BASE" and type(op.x) == "table") then return false end
	local d = op.x.d
	if type(d) ~= "table" or type(d.e) ~= "number" or d.e < 0 or d.e ~= floor(d.e) or d.e > MAX_EPOCH then return false end
	local b = st.base
	if type(b) == "table" and not Newer(d.e, op.L, op.c, b.e, b.L, b.c) then return false end
	st.base = { e = d.e, c = op.c, s = op.s, h = op.h, L = op.L, at = Now(), vv = Copy(d.vv), dg = Copy(d.dg) }
	if d.e > st.epoch then
		st.prevEpochAt = Now()
		st.epoch = d.e
	end
	self:Prune()
	return true
end

-- Retention and compaction (§11.8). Targets are chosen up front; removal runs PRUNE_SLICE ops per frame.
function J:Prune()
	local st = self:Get()
	if not (st and not J.readOnly) or J.pruning then return end
	local C = GS.Engine and GS.Engine.C or {}
	local keepQ, keepPrev = C.QUARANTINE_KEEP or 1209600, C.PREV_EPOCH_KEEP or 1209600
	local maxOps, pruneTo, slice = C.MAX_LOG_OPS or 5000, C.PRUNE_TO or 4000, C.PRUNE_SLICE or 200
	local now = Now()
	local targets, del = {}, {}
	local function add(c, s, verified)
		local key = c .. SEP .. s
		if del[key] then return end
		del[key] = true
		targets[#targets + 1] = { c = c, s = s, verified = verified }
	end
	for key, at in pairs(st.q) do                      -- quarantined ops older than 14 days
		if type(at) == "number" and now - at > keepQ then
			local c, s = tostring(key):match("^(.-)" .. SEP .. "(%d+)$")
			if c then add(c, tonumber(s), false) end
		end
	end
	local ver = {}                                     -- verified (contiguous, not quarantined) ops still held
	for c, ch in pairs(st.log) do
		local ve = st.vv[c]
		local top = type(ve) == "table" and type(ve.s) == "number" and ve.s or 0
		if type(ch) == "table" then
			for s, op in pairs(ch) do
				if type(s) == "number" and s <= top and type(op) == "table" and st.q[c .. SEP .. s] == nil then ver[#ver + 1] = op end
			end
		end
	end
	table.sort(ver, function(a, b)
		if a.L ~= b.L then return a.L < b.L end
		if a.c ~= b.c then return a.c < b.c end
		return a.s < b.s
	end)
	if st.prevEpochAt and now - st.prevEpochAt > keepPrev then
		local stop = {}
		for _, op in ipairs(ver) do                    -- chain prefix only: stop at the first current-epoch op
			if not stop[op.c] then
				if type(op.e) == "number" and op.e < st.epoch then add(op.c, op.s, true) else stop[op.c] = true end
			end
		end
	end
	local remain = {}
	for _, op in ipairs(ver) do
		if not del[op.c .. SEP .. op.s] then remain[#remain + 1] = op end
	end
	if #remain > maxOps then
		for i = 1, #remain - pruneTo do add(remain[i].c, remain[i].s, true) end
	end
	local function Finish()
		J.pruning = false
		for key in pairs(st.applied.o) do              -- at or below the floor is implied applied
			local c, s = tostring(key):match("^(.-)" .. SEP .. "(%d+)$")
			local fl = c and st.floor[c]
			if fl and tonumber(s) <= fl.s then st.applied.o[key] = nil end
		end
		local n, list = 0, {}
		for key, v in pairs(st.applied.i) do n = n + 1; list[#list + 1] = { key = key, L = type(v) == "number" and v or 0 } end
		if n > 6000 then
			table.sort(list, function(a, b) return a.L < b.L end)
			for i = 1, n - 6000 do st.applied.i[list[i].key] = nil end
		end
	end
	if #targets == 0 then Finish(); return end
	J.pruning = true
	local i = 1
	local function Step()
		local last = math.min(i + slice - 1, #targets)
		for n = i, last do
			local t = targets[n]
			local ch = st.log[t.c]
			local op = type(ch) == "table" and ch[t.s]
			if type(op) == "table" then
				if t.verified then
					local fl = st.floor[t.c]
					if type(fl) ~= "table" or t.s > fl.s then st.floor[t.c] = { s = t.s, h = op.h } end
				end
				ch[t.s] = nil
			end
			st.q[t.c .. SEP .. t.s] = nil
		end
		i = last + 1
		if i <= #targets then C_Timer.After(0, Step) else Finish() end
	end
	Step()
end
