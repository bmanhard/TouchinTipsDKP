if select(2, ...).AbortLoadForMigration then return end
--[[
	PRM op log and materializer (AD-38 §6).
	team.log[author][seq] is the single source of truth: one hash chain per author, a Lamport clock for the total
	order, de-duplication by (author, seq). Materialize is a pure function of (team.base, team.log, team.roles) and
	rebuilds the team's tables in place. All DKP inside an op is integer hundredths.
	Loads before comm.lua: CommDKP.Sync is never referenced at load time.
--]]

local _, core = ...
local CommDKP = core.CommDKP
CommDKP.PRM = CommDKP.PRM or {}
local PRM = CommDKP.PRM
PRM.Ops = PRM.Ops or {}
local Ops = PRM.Ops

local LibDeflate = LibStub:GetLibrary("LibDeflate")

local floor, ceil, huge = math.floor, math.ceil, math.huge
local sort, concat = table.sort, table.concat

local MAX_NAME = 64
local MAX_STRING = 512
local MAX_PLAYERS = 80
local MAX_PLAYERS_STRING = MAX_PLAYERS * (MAX_NAME + 1)   -- the comma list is bounded per entry, not as one string
local MAX_DEPTH = 6                                       -- x itself is depth 1
local MAX_NODES = 4000
local MAX_INT = 4503599627370496                          -- 2^52: L + 1 and sums stay exact
local SLICE_MS = 7                                        -- yield early enough that one slice stays within 8 ms
local BUCKET = "0"
local OUTPUT_TABLES = { "DKPTable", "DKPHistory", "Loot", "Standby", "Archive", "MinBids", "MaxBids" }

------------------------------------------------
-- AD-38 §6.3: kinds, merge classes and authority. ROLES changes are not ops: they are a separate chain (§8.1).
------------------------------------------------
Ops.KINDS = {
	AWARD      = { class = "commutative", action = "any.officer" },
	ADJUST     = { class = "commutative", action = "dkp.adjust" },
	DECAY      = { class = "commutative", action = "dkp.decay" },
	LOOT       = { class = "commutative", action = "loot.award" },
	DEL_HIST   = { class = "commutative", action = "history.delete" },
	DEL_LOOT   = { class = "commutative", action = "history.delete" },
	ROSTER_ADD = { class = "state", action = "roster.edit" },
	ROSTER_DEL = { class = "state", action = "roster.edit" },
	STANDBY    = { class = "state", action = "standby.edit" },
	SETTINGS   = { class = "state", action = "settings.edit",
		groups = { modes = "settings.edit", minbid = "price.edit", maxbid = "price.edit", team = "settings.edit" } },
	PRICE      = { class = "state", action = "price.edit" },
	CHECKPOINT = { class = "marker", action = "any.officer" },
}
local KINDS = Ops.KINDS

-- The permission action an op needs; SETTINGS depends on its group.
function Ops.ActionFor(op)
	local kind = KINDS[op.ok]
	if not kind then return nil end
	if kind.groups then return kind.groups[op.x.g] or kind.action end
	return kind.action
end

------------------------------------------------
-- Small helpers
------------------------------------------------
local function IsSecret(v)
	return issecretvalue ~= nil and issecretvalue(v) == true
end

local function IsFinite(v)
	return type(v) == "number" and v == v and v ~= huge and v ~= -huge
end

local function IsInt(v)
	return not IsSecret(v) and IsFinite(v) and v == floor(v) and v <= MAX_INT and v >= -MAX_INT
end

local function IsText(v, max)
	return not IsSecret(v) and type(v) == "string" and #v <= max
end

local function IsName(v)
	return IsText(v, MAX_NAME) and v ~= ""
end

local function IsHash(v)
	return IsText(v, 16) and #v == 16 and v:match("^%x+$") ~= nil
end

local function Copy(v)
	if type(v) ~= "table" then return v end
	local out = {}
	for k, val in pairs(v) do out[k] = Copy(val) end
	return out
end

local function Wipe(t)
	for k in pairs(t) do t[k] = nil end
	return t
end

-- Numbers before strings, each ascending: a fixed order for any pairs() whose order could change a result.
local function KeyLess(a, b)
	local ta, tb = type(a), type(b)
	if ta ~= tb then return ta == "number" end
	return a < b
end

local function SortedKeys(t)
	local keys = {}
	for k in pairs(t) do
		local kt = type(k)
		if kt == "string" or kt == "number" then keys[#keys + 1] = k end
	end
	sort(keys, KeyLess)
	return keys
end

-- Array of names from either form of a player list: the legacy "A B,C D," string or an array.
local function PlayerList(players)
	if type(players) == "table" then return players end
	local out = {}
	if type(players) == "string" then
		for name in players:gmatch("[^,]+") do out[#out + 1] = name end
	end
	return out
end

local function NewestSeq(chain)
	local top = 0
	if chain then
		for s in pairs(chain) do
			if type(s) == "number" and s > top then top = s end
		end
	end
	return top
end

------------------------------------------------
-- AD-38 §6.2: DKP units (B-4)
------------------------------------------------
function Ops.ToHundredths(v)
	if IsSecret(v) or not IsFinite(v) then return nil end
	if v >= 0 then return floor(v * 100 + 0.5) end
	return -floor(-v * 100 + 0.5)
end

function Ops.FromHundredths(n)
	return n / 100
end
local FromHundredths = Ops.FromHundredths

------------------------------------------------
-- AD-38 §6.1: preimage and hash
------------------------------------------------
function Ops.CoreOf(op)
	return { a = op.a, s = op.s, p = op.p, L = op.L, ts = op.ts, rv = op.rv, ok = op.ok, x = op.x }
end

function Ops:HashOp(teamId, op)
	local H = PRM.Hash
	return H.H64(teamId .. "|" .. H.CanonicalEncode(Ops.CoreOf(op)))
end

------------------------------------------------
-- AD-38 §6.4: validation. Everything here is untrusted input.
------------------------------------------------
local function CheckTree(v, depth, budget, isRoot)
	if depth > MAX_DEPTH then return "depth" end
	for k, val in pairs(v) do
		budget.nodes = budget.nodes + 1
		if budget.nodes > MAX_NODES then return "nodes" end
		if IsSecret(k) or IsSecret(val) then return "secret" end
		if type(k) == "string" then
			if #k > MAX_STRING then return "string" end
			if k:sub(1, 1) == "_" then return "local_key" end     -- never sent, so it could not be re-verified
		elseif not IsFinite(k) then
			return "key"
		end
		local t = type(val)
		if t == "string" then
			local max = (isRoot and k == "players") and MAX_PLAYERS_STRING or MAX_STRING
			if #val > max then return "string" end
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

-- t is a table with keys exactly 1..n, n <= max (max nil: unbounded), every element accepted by check.
local function IsList(t, max, check)
	if type(t) ~= "table" then return false end
	local count = 0
	for _ in pairs(t) do count = count + 1 end
	if max and count > max then return false end
	for i = 1, count do
		if t[i] == nil or not check(t[i]) then return false end
	end
	return true
end

local function IsPlayers(players)
	if type(players) == "table" then return IsList(players, MAX_PLAYERS, IsName) end
	if type(players) ~= "string" then return false end
	local count = 0
	for name in players:gmatch("[^,]+") do
		count = count + 1
		if count > MAX_PLAYERS or #name > MAX_NAME then return false end
	end
	return true
end

local function IsTable(v) return type(v) == "table" end

local function IsPercent(v)
	return type(v) == "string" and v:match("^%-?%d*%.?%d+[eE%+%-%d]*%%$") ~= nil
end

local function CheckPerPlayer(x)
	if not IsPlayers(x.players) then return "players" end
	if x.dkp ~= nil or not IsList(x.dkpL, MAX_PLAYERS, IsInt) then return "dkp" end
	if #x.dkpL ~= #PlayerList(x.players) then return "dkp_align" end
	if x.pct ~= nil and not IsPercent(x.pct) then return "pct" end
	return nil
end

local function CheckAward(x)
	if not IsPlayers(x.players) then return "players" end
	if not IsInt(x.dkp) or x.dkpL ~= nil then return "dkp" end
	return nil
end

local function CheckLoot(x)
	if not IsName(x.player) then return "player" end
	if not IsInt(x.cost) then return "cost" end
	return nil
end

local PAYLOAD = {
	AWARD = CheckAward,
	ADJUST = CheckAward,
	DECAY = CheckPerPlayer,
	DEL_HIST = function(x)                     -- reversing a decay carries per-player amounts, anything else one
		if x.dkpL ~= nil then return CheckPerPlayer(x) end
		return CheckAward(x)
	end,
	LOOT = CheckLoot,
	DEL_LOOT = CheckLoot,
	ROSTER_ADD = function(x)
		local function IsRow(r)
			return type(r) == "table" and IsName(r.player) and (r.class == nil or type(r.class) == "string")
				and (r.src == nil or r.src == "addon" or r.src == "bid")
		end
		if not IsList(x.rows, MAX_PLAYERS, IsRow) then return "rows" end
		return nil
	end,
	ROSTER_DEL = function(x)
		if not IsList(x.pl, MAX_PLAYERS, IsName) then return "pl" end
		return nil
	end,
	STANDBY = function(x)
		if not IsList(x.list, nil, IsTable) then return "list" end
		return nil
	end,
	SETTINGS = function(x)
		if not KINDS.SETTINGS.groups[x.g or ""] then return "group" end
		if type(x.v) ~= "table" then return "value" end
		if x.g == "team" then                                 -- AD-41 §2.3 (BR-35.8)
			if type(x.v.dkpOthers) ~= "boolean" then return "value" end
			for k in pairs(x.v) do
				if k ~= "dkpOthers" then return "value" end
			end
		end
		return nil
	end,
	PRICE = function(x)
		if type(x.v) ~= "table" then return "value" end
		return nil
	end,
	CHECKPOINT = function(x)
		if type(x.vv) ~= "table" or type(x.bal) ~= "table" or not IsHash(x.sh) then return "checkpoint" end
		for _, e in pairs(x.vv) do
			if type(e) ~= "table" or not IsInt(e.s) or not IsHash(e.h) then return "version_vector" end
		end
		for _, e in pairs(x.bal) do
			if type(e) ~= "table" or not (IsInt(e.dkp) and IsInt(e.lg) and IsInt(e.ls)) then return "bal" end
		end
		return nil
	end,
}

-- Standalone size of an op, measured the same way on every client: canonical bytes, compressed, print-safe
-- (the larger of the two codecs), so an accepted op always fits a page whichever codec a sender uses.
local function FitsWire(op)
	local max = PRM.Wire.MAX_OP
	local raw = PRM.Hash.CanonicalEncode(Ops.CoreOf(op))
	if ceil(#raw * 4 / 3) + 16 <= max then return true end
	return #LibDeflate:EncodeForPrint(LibDeflate:CompressDeflate(raw, { level = 9 })) <= max
end

local function Shape(op)
	if IsSecret(op) or type(op) ~= "table" then return "op" end
	local a = op.a
	if not IsName(a) or PRM.Store.CanonicalName(a) ~= a or not PRM.Store.IsFullName(a) then return "author" end
	if not (IsInt(op.s) and op.s >= 1) then return "s" end
	if not (IsInt(op.L) and op.L >= 1) then return "L" end
	if not (IsInt(op.ts) and op.ts >= 0) then return "ts" end
	if not (IsInt(op.rv) and op.rv >= 1) then return "rv" end
	if not IsHash(op.p) then return "p" end
	if not IsHash(op.h) then return "h" end
	if not IsText(op.ok, 16) or not rawget(KINDS, op.ok) then return "kind" end
	local x = op.x
	if IsSecret(x) or type(x) ~= "table" then return "x" end
	local why = CheckTree(x, 1, { nodes = 0 }, true) or PAYLOAD[op.ok](x)
	if why then return why end
	if not FitsWire(op) then return "size" end
	return nil
end

-- ok, why. Shape, types and limits only; the hash needs the team id and is checked by Ingest.
function Ops:ValidateShape(op)
	local ran, why = pcall(Shape, op)
	if not ran then return false, "malformed" end
	if why then return false, why end
	return true
end

------------------------------------------------
-- AD-38 §6.5: append, ingest, de-duplication
------------------------------------------------
local function WritableTeam(teamId)
	if PRM.Store.readOnly then return nil, "readonly" end
	if IsSecret(teamId) or type(teamId) ~= "string" then return nil, "no_team" end
	local team = PRM:ResolveTeam(teamId)
	if not (team and type(team.log) == "table" and type(team.roles) == "table") then return nil, "no_team" end
	if PRM.Store:TeamReadOnlyReason(team) then return nil, "team_readonly" end   -- AD-75 §4.2
	return team
end

-- A hashed, validated, unstored op, or nil + why.
local function Build(teamId, a, s, p, L, ts, rv, ok, x)
	local op = { a = a, s = s, p = p, L = L, ts = ts, rv = rv, ok = ok, x = x, h = PRM.Hash.ZERO }
	local valid, why = Ops:ValidateShape(op)
	if not valid then return nil, why end
	op.h = Ops:HashOp(teamId, op)
	op._d = true
	return op
end

------------------------------------------------
-- AD-38 §6.8 R1: large payloads become several ops. A plan is { count = units, part = function(first, n, k) } where
-- part returns the payload of slice k holding units first .. first + n - 1. head: the first slice also carries
-- something that is not a unit (the by-slot defaults) and may carry nothing else.
------------------------------------------------
local function Shallow(t)
	local out = {}
	for k, v in pairs(t) do out[k] = v end
	return out
end

local function Range(list, first, n)
	local out = {}
	for i = 1, n do out[i] = list[first + i - 1] end
	return out
end

local function PlayerPlan(x, indexBase)
	if type(x.players) ~= "string" and type(x.players) ~= "table" then return nil end
	local names = PlayerList(x.players)
	if x.dkpL ~= nil and (type(x.dkpL) ~= "table" or #x.dkpL ~= #names) then return nil end
	local asString = type(x.players) == "string"
	local index = type(x.index) == "string" and x.index or indexBase
	return { count = #names, part = function(first, n, k)
		local part = Shallow(x)
		local slice = Range(names, first, n)
		part.players = asString and (concat(slice, ",") .. ",") or slice
		if x.dkpL ~= nil then part.dkpL = Range(x.dkpL, first, n) end
		part.index = index .. "#" .. k
		return part
	end }
end

local function ListPlan(field, appends)
	return function(x)
		local list = x[field]
		if type(list) ~= "table" then return nil end
		return { count = #list, part = function(first, n, k)
			local part = Shallow(x)
			part[field] = Range(list, first, n)
			if appends and k > 1 then part.more = true end
			return part
		end }
	end
end

-- Only this team's bucket is folded, so only its items are cut up; item keys are kept as they are.
local function PricePlan(x)
	local v = x.v
	if (x.g ~= "minbid" and x.g ~= "maxbid") or type(v) ~= "table" or type(v[2]) ~= "table" then return nil end
	local items
	for _, k in ipairs(SortedKeys(v[2])) do
		local info = v[2][k]
		if type(info) == "table" and tostring(info[1]) == BUCKET and type(info[2]) == "table" then
			items = info[2]
			break
		end
	end
	if not items then return nil end
	local keys = SortedKeys(items)
	local bySlot = type(v[1]) == "table" and v[1] or false
	return { count = #keys, head = bySlot ~= false, part = function(first, n, k)
		local slice = {}
		for i = first, first + n - 1 do slice[keys[i]] = items[keys[i]] end
		local part = Shallow(x)
		part.v = { k == 1 and bySlot, { { BUCKET, slice } } }
		return part
	end }
end

local PLANS = {
	AWARD = PlayerPlan,
	ADJUST = PlayerPlan,
	DECAY = PlayerPlan,
	DEL_HIST = PlayerPlan,
	ROSTER_ADD = ListPlan("rows"),
	ROSTER_DEL = ListPlan("pl"),
	STANDBY = ListPlan("list", true),
	SETTINGS = PricePlan,
}

local function TooLarge(why)
	return why == "size" or why == "nodes"
end

-- Consecutive slices of at most 80 units (fewer if a slice still does not fit). Nothing is stored here: all or none.
local function BuildSlices(teamId, a, s, p, L, ts, rv, ok, plan)
	local built, first, size = {}, 1, MAX_PLAYERS
	repeat
		local count = math.max(0, math.min(size, plan.count - first + 1))
		local n = #built
		local op, why = Build(teamId, a, s + n, n > 0 and built[n].h or p, L + n, ts, rv, ok, plan.part(first, count, n + 1))
		if op then
			built[n + 1] = op
			first = first + count
			if size == 0 then size = MAX_PLAYERS end
		elseif TooLarge(why) and count > 1 then
			size = floor(count / 2)
		elseif TooLarge(why) and count == 1 and n == 0 and plan.head then
			size = 0                                              -- the by-slot defaults go alone
		else
			return nil, why
		end
	until first > plan.count
	return built
end

-- The highest Lamport value in author a's stored chain.
local function TopL(team, a)
	local top = 0
	for _, op in pairs(a and team.log[a] or {}) do
		if type(op) == "table" and IsInt(op.L) and op.L > top then top = op.L end
	end
	return top
end

-- Appends a local op. Returns op, nil, ops (ops holds more than one only for a split payload) or nil, why.
function Ops:Append(teamId, ok, x)
	local team, whyTeam = WritableTeam(teamId)
	if not team then return nil, whyTeam end
	if not PRM.Store:GetMyCharKey() then return nil, "not_ready" end
	local a = PRM.Store.CanonicalName(CommDKP:GetPlayerName())
	if not a or not PRM.Store.IsFullName(a) then return nil, "not_ready" end
	if type(x) ~= "table" or not rawget(KINDS, ok or "") then return nil, "kind" end
	local copied, own = pcall(PRM.Wire.StripLocal, x)       -- a private copy: the caller keeps mutating its table
	if not copied then return nil, "x" end

	-- AD-38 §15 MF-1: never behind my own chain; a clock at the ceiling is recomputed once before refusing
	local L = math.max(team.lamport or 0, TopL(team, a)) + 1
	if L > MAX_INT then
		self:MaterializeNow(teamId)
		L = math.max(team.lamport or 0, TopL(team, a)) + 1
	end

	local chain = team.log[a]
	local top = NewestSeq(chain)
	local s, p = top + 1, top > 0 and chain[top].h or PRM.Hash.ZERO
	local ts, rv = GetServerTime(), team.roles.rv

	local plan = PLANS[ok] and PLANS[ok](own, a .. "-" .. ts)
	local built, why
	if plan and plan.count > MAX_PLAYERS then                -- over the cap fails as "players"/"rows", not as "size"
		built, why = BuildSlices(teamId, a, s, p, L, ts, rv, ok, plan)
	else
		local op
		op, why = Build(teamId, a, s, p, L, ts, rv, ok, own)
		if op then
			built = { op }
		elseif TooLarge(why) and plan and (plan.count > 1 or (plan.head and plan.count == 1)) then
			built, why = BuildSlices(teamId, a, s, p, L, ts, rv, ok, plan)
		end
	end
	if not built then
		if TooLarge(why) then
			CommDKP:Print("Player-Ran: this change is too large to share and was not recorded (" .. ok .. ").")
			return nil, "op_too_large"
		end
		PRM:Trace("ops: append %s refused (%s)", tostring(ok), tostring(why))
		return nil, why
	end

	if not chain then
		chain = {}
		team.log[a] = chain
	end
	for _, op in ipairs(built) do
		chain[op.s] = op
		team.lamport = op.L
	end
	self:ScheduleMaterialize(teamId)
	return built[1], nil, built
end

------------------------------------------------
-- AD-41 §2.3: pins. A roles entry (REVOKE, TRANSFER, QACCEPT, QREJECT) names the hash of one slot of an author's
-- chain; the stored ops that link down from it determine the slots below.
------------------------------------------------
local function PinsOf(team, a)
	local trust = PRM.Trust
	return trust and trust.PinsOf and trust:PinsOf(team, a) or {}
end

-- The genuine hash of slot s of author a, if the pins and stored ops determine it, else nil.
function Ops:Expected(team, a, s)
	local pin
	for _, candidate in ipairs(PinsOf(team, a)) do            -- sorted by s: the first at or above s is the nearest
		if candidate.s >= 1 and candidate.s >= s then
			pin = candidate
			break
		end
	end
	if not pin then return nil end
	local chain = team.log and team.log[a]
	local k, exp = pin.s, pin.h
	while k > s do
		local o = chain and chain[k]
		if not (o and o.h == exp) then return nil end
		k, exp = k - 1, o.p
	end
	if type(exp) ~= "string" then return nil end
	return exp
end

function Ops:PinVerified(team, op)
	local exp = self:Expected(team, op.a, op.s)
	return exp ~= nil and exp == op.h
end

-- { [s] = Expected(team, a, s) } for the slots that have one, in one pass over the stored ops; nil without pins.
local function ExpectedSlots(team, a, tick)
	local pins = PinsOf(team, a)
	if #pins == 0 then return nil end
	local chain = team.log and team.log[a] or {}
	local out, covered = {}, 0
	for _, pin in ipairs(pins) do                             -- each pin determines slots above the one before it
		if pin.s >= 1 and pin.s > covered then
			local k, exp = pin.s, pin.h
			while k > covered and type(exp) == "string" do
				out[k] = exp
				local o = chain[k]
				if not (o and o.h == exp) then break end
				k, exp = k - 1, o.p
				if tick then tick() end
			end
			covered = pin.s
		end
	end
	return out
end

-- "new"|"dup"|"equiv_kept"|"equiv_replaced"|"pinned"|"invalid", why. via = relaying officer, nil when direct from the
-- author.
function Ops:Ingest(teamId, op, via)
	local team, whyTeam = WritableTeam(teamId)
	if not team then return "invalid", whyTeam end
	local valid, why = self:ValidateShape(op)
	if not valid then return "invalid", why end
	local hashed, h = pcall(self.HashOp, self, teamId, op)
	if not hashed or h ~= op.h then return "invalid", "hash" end

	-- only the hashed fields are taken: any local bookkeeping a sender attached is ignored
	local record = Copy(Ops.CoreOf(op))
	record.h = op.h
	record._d = via == nil
	record._via = via

	-- AD-41 §2.3: a slot the pins determine takes that op only, even into an empty slot; it never moves the clock
	local exp = self:Expected(team, op.a, op.s)
	if exp ~= nil and op.h ~= exp then
		team._pinned = (team._pinned or 0) + 1
		PRM:Trace("ops: %s:%d is not the pinned op, refused", op.a, op.s)
		return "pinned"
	end

	local chain = team.log[op.a]
	if not chain then
		chain = {}
		team.log[op.a] = chain
	end
	local have = chain[op.s]
	local result = "new"
	if have then
		if have.h == op.h then
			if via == nil and not have._d then have._d, have._via = true, nil end
			return "dup"
		end
		team._equiv = (team._equiv or 0) + 1
		if exp == nil then                                    -- otherwise this is the pinned op: it replaces
			PRM:Trace("ops: two different ops %s:%d, keeping the smaller hash", op.a, op.s)
			if not (op.h < have.h) then return "equiv_kept" end
		end
		result = "equiv_replaced"
	end
	chain[op.s] = record
	-- AD-38 §15 MF-1b: only a newly stored op that applies may move the clock. A dup schedules no rebuild, and a
	-- quarantined or rejected op is not part of the fold, so neither may leave a value behind.
	if self:Classify(team, record) == "apply" then
		team.lamport = math.max(team.lamport or 0, record.L)
	end
	self:ScheduleMaterialize(teamId)
	return result
end

------------------------------------------------
-- AD-38 §6.6: Materialize
------------------------------------------------
local vvCache = setmetatable({}, { __mode = "k" })        -- [team] = vv (session only)
local rolesWait = setmetatable({}, { __mode = "k" })      -- [team] = true while an op is ahead of our roles
local suppliedOf = setmetatable({}, { __mode = "k" })     -- [team] = the last rebuild's state.supplied (AD-71)

-- Enough shape to fold safely; SavedVariables may have been edited or damaged.
local function Usable(op)
	return type(op) == "table" and type(op.h) == "string" and type(op.p) == "string" and type(op.x) == "table"
		and type(op.L) == "number" and type(op.ts) == "number" and rawget(KINDS, op.ok or "") ~= nil
		and PAYLOAD[op.ok](op.x) == nil
end

-- Contiguous, correctly linked prefix per author, authors in byte order. visit(op) is called for each.
-- A prefix ends before a stored op that the pins show to be the wrong one; the second result names those authors
-- ({ [author] = true }, or nil).
local function WalkChains(team, visit, tick)
	local base = type(team.base) == "table" and team.base or nil
	local baseVV = base and type(base.vv) == "table" and base.vv or {}
	local seen, authors = {}, {}
	for _, source in ipairs({ team.log or {}, baseVV }) do
		for a in pairs(source) do
			if type(a) == "string" and not seen[a] then
				seen[a] = true
				authors[#authors + 1] = a
			end
		end
	end
	sort(authors)
	local vv, repair = {}, nil
	for _, a in ipairs(authors) do
		local s, h = 0, PRM.Hash.ZERO
		if baseVV[a] then
			s, h = baseVV[a].s, baseVV[a].h
			vv[a] = { s = s, h = h }
		end
		local chain = team.log and team.log[a]
		local expected = ExpectedSlots(team, a, tick)
		local op = chain and chain[s + 1]
		while op do
			local exp = expected and expected[s + 1]
			if exp and op.h ~= exp then
				repair = repair or {}
				repair[a] = true
				break
			end
			if not (Usable(op) and op.a == a and op.s == s + 1 and op.p == h) then break end
			s, h = op.s, op.h
			vv[a] = { s = s, h = h }
			if visit then visit(op) end
			if tick then tick() end
			op = chain[s + 1]
		end
	end
	return vv, repair
end

-- Bottom-up merge sort that can yield between elements (table.sort cannot). less must be a strict total order.
local function SlicedSort(list, less, tick)
	local n = #list
	local src, dst = list, {}
	local width = 1
	while width < n do
		for lo = 1, n, width * 2 do
			local mid, hi = math.min(lo + width, n + 1), math.min(lo + width * 2, n + 1)
			local i, j = lo, mid
			for k = lo, hi - 1 do
				if i < mid and (j >= hi or not less(src[j], src[i])) then
					dst[k] = src[i]
					i = i + 1
				else
					dst[k] = src[j]
					j = j + 1
				end
				tick()
			end
		end
		src, dst = dst, src
		width = width * 2
	end
	return src
end

local function FoldOrder(p, q)
	if p.L ~= q.L then return p.L < q.L end
	if p.a ~= q.a then return p.a < q.a end
	return p.s < q.s
end

local function NewestFirst(p, q)
	if p.date ~= q.date then return p.date > q.date end
	if p._L ~= q._L then return p._L > q._L end
	if p._a ~= q._a then return p._a < q._a end
	return p._s < q._s
end

-- Materialized view of a history or loot op: the legacy entry in display units plus the op fields.
local function Entry(op)
	local x = op.x
	local e = Copy(x)
	if x.players ~= nil then
		local names = PlayerList(x.players)
		e.players = type(x.players) == "string" and x.players or (concat(names, ",") .. ",")
	end
	if type(x.dkpL) == "table" then
		local parts = {}
		for i = 1, #x.dkpL do parts[i] = tostring(FromHundredths(x.dkpL[i])) end
		-- the legacy decay format: one amount per player, then the percentage that marks it as a decay
		parts[#parts + 1] = x.pct or "-0%"
		e.dkp = concat(parts, ",")
		e.dkpL, e.pct = nil, nil
	elseif type(x.dkp) == "number" then              -- on loot, a "dkp" table is the legacy list of stored bids
		e.dkp = FromHundredths(x.dkp)
	end
	if type(x.cost) == "number" then e.cost = FromHundredths(x.cost) end
	e.date = IsFinite(x.date) and x.date or op.ts
	e.index = type(x.index) == "string" and x.index or (op.a .. "-" .. op.ts)
	e.deletedby = nil                                     -- derived from the delete ops below
	e._a, e._s, e._p, e._h, e._L, e._rv = op.a, op.s, op.p, op.h, op.L, op.rv
	return e
end

local function Balance(state, player)
	local b = state.balances[player]
	if not b then
		b = { dkp = 0, lg = 0, ls = 0 }
		state.balances[player] = b
	end
	return b
end

local function RosterEntry(state, player)
	local r = state.roster[player]
	if not r then
		r = { row = {} }
		state.roster[player] = r
	end
	return r
end

local function FoldEach(state, x, apply)
	local names = PlayerList(x.players)
	for i = 1, #names do
		apply(Balance(state, names[i]), x.dkpL and x.dkpL[i] or x.dkp)
	end
end

local function AddAward(b, d)
	b.dkp = b.dkp + d
	if d > 0 then b.lg = b.lg + d end
end

local function AddPlain(b, d)
	b.dkp = b.dkp + d
end

-- Reversal of a whole-amount entry, as DelSyncReceived applies it: a negative reversal also takes back lifetime.
local function AddReversal(b, d)
	b.dkp = b.dkp + d
	if d < 0 then b.lg = b.lg + d end
end

local function FoldAward(state, op)
	FoldEach(state, op.x, AddAward)
	state.history[#state.history + 1] = Entry(op)
end

local function FoldLoot(state, op)
	local b = Balance(state, op.x.player)
	b.dkp = b.dkp + op.x.cost
	b.ls = b.ls + op.x.cost
	state.loot[#state.loot + 1] = Entry(op)
	if op.ok == "DEL_LOOT" and type(op.x.deletes) == "string" then
		state.lootDeletes[#state.lootDeletes + 1] = { target = op.x.deletes, by = state.loot[#state.loot].index }
	end
end

-- MinBidReceived semantics for this team's bucket: upsert by item id, keeping fields the sender did not give.
local function FoldMinBids(state, items)
	for _, k in ipairs(SortedKeys(items)) do
		local v = items[k]
		local id = type(v) == "table" and (v.itemID or (type(k) == "string" and k or nil)) or nil
		if id ~= nil then
			id = tostring(id)
			local row = state.minBids[id]
			if type(row) == "table" then
				row.minbid = v.minbid
				if v.link ~= nil then row.link = v.link end
				if v.icon ~= nil then row.icon = v.icon end
			else
				state.minBids[id] = Copy(v)
			end
		end
	end
end

-- MaxbidReceived semantics: array upsert by item.
local function FoldMaxBids(state, items)
	for _, k in ipairs(SortedKeys(items)) do
		local v = items[k]
		if type(v) == "table" and v.item ~= nil then
			local at = state.maxByItem[v.item]
			if at then
				state.maxBids[at].maxbid = v.maxbid
			else
				state.maxBids[#state.maxBids + 1] = Copy(v)
				state.maxByItem[v.item] = #state.maxBids
			end
		end
	end
end

local FOLD = {
	AWARD = FoldAward,
	ADJUST = FoldAward,
	DECAY = function(state, op)
		FoldEach(state, op.x, AddPlain)
		state.history[#state.history + 1] = Entry(op)
	end,
	DEL_HIST = function(state, op)
		FoldEach(state, op.x, op.x.dkpL and AddPlain or AddReversal)
		local e = Entry(op)
		state.history[#state.history + 1] = e
		if type(op.x.deletes) == "string" then
			state.histDeletes[#state.histDeletes + 1] = { target = op.x.deletes, by = e.index }
		end
	end,
	LOOT = FoldLoot,
	DEL_LOOT = FoldLoot,
	ROSTER_ADD = function(state, op)
		for _, row in ipairs(op.x.rows) do
			local r = RosterEntry(state, row.player)
			r.active, r.delTs = true, nil
			-- AD-43 §13.1: an existing entry whose src is "addon" or nil (reads as "addon") is never demoted to
			-- "!bid only". Decided before the copy: pairs() may write row.player ahead of src on a new entry.
			local keep = r.row.player ~= nil and r.row.src ~= "bid"
			for k, v in pairs(row) do
				if not (k == "src" and v == "bid" and keep) then r.row[k] = Copy(v) end
			end
		end
	end,
	ROSTER_DEL = function(state, op)
		local gone = {}
		for _, player in ipairs(op.x.pl) do
			local r = RosterEntry(state, player)
			r.active, r.delTs = false, op.ts
			gone[player] = true
		end
		local kept = {}                                   -- DelUsersReceived also takes them off standby
		for _, row in ipairs(state.standby) do
			if not gone[row.player] then kept[#kept + 1] = row end
		end
		state.standby = kept
	end,
	STANDBY = function(state, op)
		if op.x.more ~= true then
			state.standby = Copy(op.x.list)
			return
		end
		local at = {}                                         -- a later slice of a split list (§6.8 R1)
		for i, row in ipairs(state.standby) do
			if row.player ~= nil then at[row.player] = i end
		end
		for _, row in ipairs(op.x.list) do
			local i = row.player ~= nil and at[row.player] or #state.standby + 1
			state.standby[i] = Copy(row)
			if row.player ~= nil then at[row.player] = i end
		end
	end,
	SETTINGS = function(state, op)
		local g, v = op.x.g, op.x.v
		if g == "team" then
			state.allowDkpOthers = v.dkpOthers
			return
		end
		if g == "modes" then
			if type(v[1]) == "table" then state.db.modes = Copy(v[1]) end
			if type(v[2]) == "table" then state.db.DKPBonus = Copy(v[2]) end
			return
		end
		local isMax = g == "maxbid"
		if type(v[1]) == "table" then state.db[isMax and "MaxBidBySlot" or "MinBidBySlot"] = Copy(v[1]) end
		if type(v[2]) ~= "table" then return end
		for _, k in ipairs(SortedKeys(v[2])) do
			local info = v[2][k]
			if type(info) == "table" and tostring(info[1]) == BUCKET and type(info[2]) == "table" then
				if isMax then FoldMaxBids(state, info[2]) else FoldMinBids(state, info[2]) end
			end
		end
	end,
	PRICE = function(state, op)
		local v = op.x.v
		if type(v.link) ~= "string" then return end
		local id = v.link:match("item:(%d+)") or (v.itemID and tostring(v.itemID))
		if id then state.minBids[id] = Copy(v) end
	end,
	CHECKPOINT = function() end,                          -- a marker: never changes balances
}

function Ops:Classify(team, op)
	local trust = PRM.Trust
	if trust and trust.Classify then return trust:Classify(team, op) end
	return "apply"
end

local OWNED = { player = true, class = true, dkp = true, lifetime_gained = true, lifetime_spent = true }

local function RowDefaults()
	local L = core.L or {}
	return { previous_dkp = 0, rank = 10, rankName = "None", spec = L["NOSPECREPORTED"], role = L["NOROLEDETECTED"],
		version = "Unknown" }
end

local SettingsToKeep                                   -- defined with the settings comparison below (AD-44 §6.2)

-- Step 5. Runs without yielding: the tables are never visible half rebuilt.
local function Commit(team, state, rows, quarantine, vv, repair, waiting)
	local mat = team.mat
	for _, name in ipairs(OUTPUT_TABLES) do
		mat[name] = mat[name] or {}
		mat[name][BUCKET] = mat[name][BUCKET] or {}
	end

	local previous = {}
	for _, row in pairs(mat.DKPTable[BUCKET]) do
		if type(row) == "table" and row.player ~= nil then previous[row.player] = row end
	end
	local defaults = RowDefaults()
	local dkpTable = Wipe(mat.DKPTable[BUCKET])
	for i, new in ipairs(rows) do
		-- The row object is reused. A field no op owns keeps its local value, unless that value is only a default or
		-- something an op once supplied: those are re-derived, so every delivery order ends in the same row.
		local row = previous[new.player] or {}
		local supplied = state.supplied[new.player] or {}
		for k, v in pairs(row) do
			if not OWNED[k] and supplied[k] and supplied[k][v] and new.fields[k] == nil then row[k] = nil end
		end
		for k, v in pairs(defaults) do
			if row[k] == nil then row[k] = v end
		end
		for k, v in pairs(new.fields) do
			if not OWNED[k] then
				local old = row[k]
				if old == nil or old == defaults[k] or (supplied[k] and supplied[k][old]) then row[k] = Copy(v) end
			end
		end
		row.player, row.class = new.player, new.class
		row.dkp, row.lifetime_gained, row.lifetime_spent = new.dkp, new.lg, new.ls
		dkpTable[i] = row
	end

	local function Fill(name, source)
		local bucket = Wipe(mat[name][BUCKET])
		for k, v in pairs(source) do bucket[k] = v end
	end
	Fill("DKPHistory", state.history)
	Fill("Loot", state.loot)
	Fill("Standby", state.standby)
	Fill("Archive", state.archive)
	Fill("MinBids", state.minBids)
	Fill("MaxBids", state.maxBids)

	if type(team.db) == "table" then
		-- the zero-sum bank is live state, not part of a modes op (§6.8): a rebuild must not drop or rewind it
		local modes, old = state.db.modes, team.db.modes
		if modes and modes.ZeroSumBank == nil and type(old) == "table" then modes.ZeroSumBank = old.ZeroSumBank end
		local keep, base = SettingsToKeep(team, state.db)
		for key, value in pairs(state.db) do
			if not keep[key] then team.db[key] = value end
		end
		team._settingsBase = base                            -- local only: what the log last produced
		-- always written, so a rejected or withdrawn op falls back to the default (AD-41 §2.3)
		team.db.prm = team.db.prm or {}
		team.db.prm.allowDkpOthers = (state.allowDkpOthers ~= false)
	end
	team.quarantine = Wipe(team.quarantine or {})
	for i, q in ipairs(quarantine) do team.quarantine[i] = q end
	vvCache[team] = vv
	team._pinRepair = repair
	rolesWait[team] = waiting or nil
	suppliedOf[team] = state.supplied
end

-- Steps 1-5, as the body of a coroutine. tick() yields when the slice budget is spent.
local function Run(teamId, tick)
	local team = PRM:ResolveTeam(teamId)
	if not (team and type(team.mat) == "table") or PRM.Store.readOnly then return end
	if PRM.Store:TeamReadOnlyReason(team) then return end                 -- AD-75 §4.2: no Commit, Hydrate or trim

	local state = { balances = {}, roster = {}, history = {}, loot = {}, histDeletes = {}, lootDeletes = {},
		standby = {}, archive = {}, minBids = {}, maxBids = {}, maxByItem = {}, db = {}, supplied = {} }

	local base = type(team.base) == "table" and team.base or nil           -- 1. base
	if base and type(base.bal) == "table" then
		for player, b in pairs(base.bal) do state.balances[player] = { dkp = b.dkp, lg = b.lg, ls = b.ls } end
	end

	local apply, quarantine, waiting = {}, {}, false
	local vv, repair = WalkChains(team, function(op)                        -- 2 and 3
		if op.ok == "ROSTER_ADD" then
			for _, row in ipairs(op.x.rows) do
				local fields = state.supplied[row.player] or {}
				state.supplied[row.player] = fields
				for k, v in pairs(row) do
					if type(v) ~= "table" then
						fields[k] = fields[k] or {}
						fields[k][v] = true
					end
				end
			end
		end
		local verdict = Ops:Classify(team, op)
		if verdict == "apply" then
			apply[#apply + 1] = op
		elseif verdict == "quarantine" then
			quarantine[#quarantine + 1] = { a = op.a, s = op.s, h = op.h, ok = op.ok, ts = op.ts }
		elseif verdict == "wait_roles" then
			waiting = true
		end
	end, tick)

	apply = SlicedSort(apply, FoldOrder, tick)                              -- 4. fold in (L, a, s) order
	for _, op in ipairs(apply) do
		FOLD[op.ok](state, op)
		tick()
	end

	state.history = SlicedSort(state.history, NewestFirst, tick)
	state.loot = SlicedSort(state.loot, NewestFirst, tick)
	local function Link(entries, deletes)
		local by = {}
		for _, d in ipairs(deletes) do
			by[d.target] = d.by
			tick()
		end
		for _, e in ipairs(entries) do
			if by[e.index] then e.deletedby = by[e.index] end
			tick()
		end
	end
	Link(state.history, state.histDeletes)
	Link(state.loot, state.lootDeletes)

	local names, listed = {}, {}
	for _, source in ipairs({ state.balances, state.roster }) do
		for player in pairs(source) do
			if not listed[player] then
				listed[player] = true
				names[#names + 1] = player
			end
		end
	end
	sort(names)
	local rows = {}
	for _, player in ipairs(names) do
		local r = state.roster[player]
		local b = state.balances[player] or { dkp = 0, lg = 0, ls = 0 }
		if r and r.active == false then
			state.archive[player] = { dkp = FromHundredths(b.dkp), lifetime_gained = FromHundredths(b.lg),
				lifetime_spent = FromHundredths(b.ls), deleted = true, edited = r.delTs }
		else
			local fields = r and r.row or {}
			rows[#rows + 1] = { player = player, class = fields.class or "NONE", fields = fields,
				dkp = FromHundredths(b.dkp), lg = FromHundredths(b.lg), ls = FromHundredths(b.ls) }
		end
		tick()
	end

	coroutine.yield()                                                       -- the swap gets a frame of its own
	-- AD-38 §15 MF-1: the clock is assigned, not raised, so a bad saved value heals. apply is in ascending L order.
	team.lamport = math.max(apply[#apply] and apply[#apply].L or 0,
		TopL(team, PRM.Store.CanonicalName(CommDKP:GetPlayerName())),
		base and IsInt(base.L) and base.L or 0)
	Commit(team, state, rows, quarantine, vv, repair, waiting)              -- 5
	if PRM.Meta and PRM.Meta.HydrateTeam then pcall(PRM.Meta.HydrateTeam, PRM.Meta, team) end   -- AD-53 D-53.5: fill-only, local display data
	if PRM.RefreshTeamUI then PRM:RefreshTeamUI(team.meta.id) end
end

------------------------------------------------
-- AD-38 §6.6: slicer. One queue, one hidden driver frame whose OnUpdate runs only while jobs exist.
------------------------------------------------
local jobs = {}
local driver
local sliceStart = 0

local function Clock()
	if debugprofilestop then return debugprofilestop() end
	return GetTime() * 1000
end

local function Tick()
	local elapsed = Clock() - sliceStart
	if elapsed > SLICE_MS or elapsed < 0 then coroutine.yield() end
end

local function NewCoroutine(job)
	return coroutine.create(function() job.body(Tick) end)
end

-- Resumes job once. true when it has finished (or failed).
local function Step(job)
	job.co = job.co or NewCoroutine(job)
	local co = job.co
	local ran, err = coroutine.resume(co)
	if not ran then
		PRM:Trace("ops: job failed (%s)", tostring(err))
		if geterrorhandler then geterrorhandler()(err) end
	end
	return job.co == co and coroutine.status(co) == "dead"
end

local function Remove(job)
	for i = 1, #jobs do
		if jobs[i] == job then
			table.remove(jobs, i)
			return
		end
	end
end

local function OnUpdate()
	sliceStart = Clock()
	while jobs[1] do
		local job = jobs[1]
		if not Step(job) then break end                   -- budget spent, or waiting for its swap frame
		Remove(job)
		if Clock() - sliceStart > SLICE_MS then break end
	end
	if not jobs[1] then driver:Hide() end
end

local function Enqueue(job)
	if not driver then
		driver = CreateFrame("Frame")
		driver:SetScript("OnUpdate", OnUpdate)
	end
	jobs[#jobs + 1] = job
	driver:Show()
end

local function PendingMaterialize(teamId)
	for _, job in ipairs(jobs) do
		if job.kind == "materialize" and job.teamId == teamId then return job end
	end
	return nil
end

local function MaterializeJob(teamId)
	return { kind = "materialize", teamId = teamId, body = function(tick) Run(teamId, tick) end }
end

-- Coalesced: a pending rebuild of the same team starts over instead of being queued twice.
function Ops:ScheduleMaterialize(teamId)
	if PRM.Store:IsTeamReadOnly(teamId) then return end                  -- AD-75 §4.2: no job, IsPending stays false
	local job = PendingMaterialize(teamId)
	if job then
		job.co = nil
		return
	end
	Enqueue(MaterializeJob(teamId))
end

function Ops:MaterializeNow(teamId)
	if PRM.Store:IsTeamReadOnly(teamId) then return end
	local pending = PendingMaterialize(teamId)
	if pending then Remove(pending) end
	local job = MaterializeJob(teamId)
	repeat
		sliceStart = Clock()
	until Step(job)
end

-- AD-75 §4.5: rebuild writable teams whose History/Loot an alpha logout strip emptied (schema-2 profiles only).
function Ops:RehydrateStripped()
	local Store = PRM.Store
	if Store.readOnly or Store.profileSchema ~= 2 then return 0 end
	local n = 0
	for _, id in ipairs(Store:ListTeamIds()) do
		local team = Store:GetTeam(id)
		if not Store.IsReservedKey(id) and type(team) == "table" and type(team.mat) == "table"
			and type(team.log) == "table" and not Store:TeamReadOnlyReason(team) then
			local dh = team.mat.DKPHistory
			if type(dh) == "table" and next(dh["0"] or {}) == nil and next(team.log) ~= nil then
				self:ScheduleMaterialize(id)
				n = n + 1
			end
		end
	end
	return n
end

-- Runs once the character key is ready (the same hook as the AD-75 §4.4.3 login line).
if type(PRM.Store.AnnounceReadOnly) == "function" then
	local announce = PRM.Store.AnnounceReadOnly
	function PRM.Store:AnnounceReadOnly(key, ...)
		announce(self, key, ...)
		if key then pcall(Ops.RehydrateStripped, Ops) end
	end
end

-- AD-41 §2.3: a copy ordered by (author, seq descending), stable, so a pinned tip is stored before its ancestors and
-- they resolve in one pass. The elements are still unvalidated.
local function TipsFirst(ops)
	local list = {}
	for i = 1, #ops do
		local op = ops[i]
		local a, s = "", 0
		if not IsSecret(op) and type(op) == "table" then
			if not IsSecret(op.a) and type(op.a) == "string" then a = op.a end
			if IsInt(op.s) then s = op.s end
		end
		list[i] = { op = op, a = a, s = s, i = i }
	end
	sort(list, function(p, q)
		if p.a ~= q.a then return p.a < q.a end
		if p.s ~= q.s then return p.s > q.s end
		return p.i < q.i
	end)
	return list
end

-- Verifies and ingests received ops a slice at a time; done(counts) runs after the last one.
function Ops:ScheduleIngest(teamId, ops, via, done)
	if type(ops) ~= "table" then return end
	Enqueue({ kind = "ingest", teamId = teamId, body = function(tick)
		local counts = {}
		for _, entry in ipairs(TipsFirst(ops)) do
			local result = self:Ingest(teamId, entry.op, via)
			counts[result] = (counts[result] or 0) + 1
			tick()
		end
		if done then done(counts) end
	end })
end

function Ops:IsPending(teamId)
	for _, job in ipairs(jobs) do
		if job.teamId == teamId then return true end
	end
	return false
end

------------------------------------------------
-- Version vector and gap queries
------------------------------------------------
-- { [author] = { s, h } }: the contiguous linked prefix as of the last rebuild. A copy.
-- An author whose chain holds an op the pins refute is reported as holding nothing, so the chain is fetched again.
function Ops:GetVV(teamId)
	local team = PRM:ResolveTeam(teamId)
	if not team then return {} end
	local vv = vvCache[team]
	if not vv then
		local repair
		vv, repair = WalkChains(team)
		vvCache[team] = vv
		team._pinRepair = repair
	end
	local out = Copy(vv)
	for a in pairs(team._pinRepair or {}) do out[a] = { s = 0, h = PRM.Hash.ZERO } end
	return out
end

-- AD-71 D-71.8: true if some op once supplied value for player's row field, false if none did, nil before the first
-- rebuild of this session.
function Ops:SuppliedValue(teamId, player, field, value)
	local team = PRM:ResolveTeam(teamId)
	local supplied = team and suppliedOf[team]
	if not supplied then return nil end
	local fields = supplied[player]
	local values = fields and fields[field]
	return values ~= nil and values[value] == true
end

-- true if the last rebuild held back an op written under a newer roles version than ours.
function Ops:WaitingForRoles(teamId)
	local team = PRM:ResolveTeam(teamId)
	return team ~= nil and rolesWait[team] == true
end

-- Every stored op beyond vv, ordered by (a, s). The records are the stored ones: do not modify them.
function Ops:Missing(teamId, vv)
	local out = {}
	local team = PRM:ResolveTeam(teamId)
	if not (team and type(team.log) == "table") then return out end
	for _, a in ipairs(SortedKeys(team.log)) do
		local have = type(vv) == "table" and type(vv[a]) == "table" and vv[a].s
		if not IsInt(have) then have = 0 end
		for _, s in ipairs(SortedKeys(team.log[a])) do
			if type(s) == "number" and s > have then out[#out + 1] = team.log[a][s] end
		end
	end
	return out
end

------------------------------------------------
-- AD-38 §7.2: send adapter. What a Player-Ran context would send as Guild Mode traffic becomes ops or live messages.
-- The map keyed by the legacy names lives in comm.lua; only its op kinds and live codes are used here.
------------------------------------------------
local function CanonName(name)
	return PRM.Store.CanonicalName(name) or name
end

-- The list with canonical names, in the form (comma string or array) it came in; and the names as an array.
local function CanonPlayers(players)
	local names = {}
	for i, name in ipairs(PlayerList(players)) do names[i] = CanonName(name) end
	if type(players) ~= "string" then return names, names end
	return #names > 0 and (concat(names, ",") .. ",") or "", names
end

local function Tokens(text)
	local out = {}
	for token in text:gmatch("[^,]+") do out[#out + 1] = token end
	return out
end

-- "-10%", also from the "--10%" a negative decay input produces. nil if token is not a percentage.
local function Percent(token)
	local n = token and tonumber((token:match("^%s*%-*(.-)%%%s*$")))
	if not n then return nil end
	return "-" .. tostring(math.abs(n)) .. "%"
end

local function Hundredths(v)
	return Ops.ToHundredths(tonumber(v))
end

-- The per-player amounts (hundredths, times sign) and percentage of a legacy decay string for count players.
local function DecayAmounts(text, count, sign)
	if type(text) ~= "string" then return nil end
	local tokens = Tokens(text)
	local pct = Percent(tokens[#tokens])
	if not pct or #tokens ~= count + 1 then return nil end
	local amounts = {}
	for i = 1, count do
		local n = Hundredths(tokens[i])
		if not n then return nil end
		amounts[i] = sign * n
	end
	return amounts, pct
end

local function AwardPayload(data)
	local x = Shallow(data)
	x.players = CanonPlayers(data.players)
	x.dkp, x.deletedby = Hundredths(data.dkp), nil
	return x
end

local function LootPayload(data)
	local x = Shallow(data)
	x.player = CanonName(data.player)
	x.cost, x.deletedby = Hundredths(data.cost), nil
	return x
end

-- Bid prices apply to this team's bucket only: its entry is sent as "0" (§6.8 R4).
local function PricesPayload(data, m)
	local items = {}
	if type(data[2]) == "table" then
		for _, info in pairs(data[2]) do
			if type(info) == "table" and tostring(info[1]) == BUCKET and type(info[2]) == "table" then items = info[2] end
		end
	end
	return { g = m.g, v = { type(data[1]) == "table" and data[1] or false, { { BUCKET, items } } } }
end

-- Each returns x; or nil when there is nothing to record; or nil, why when the data cannot be recorded.
local PAYLOAD_FROM = {
	AWARD = AwardPayload,
	DECAY = function(data)
		local players, names = CanonPlayers(data.players)
		if #names == 0 then return nil end
		local amounts, pct = DecayAmounts(data.dkp, #names, 1)
		if not amounts then return nil, "decay_format" end
		local x = Shallow(data)
		x.players, x.dkp, x.dkpL, x.pct, x.deletedby = players, nil, amounts, pct, nil
		return x
	end,
	-- The reversal's own amount string can be misaligned, so the amounts come from the entry being deleted (R2).
	DEL_HIST = function(data, _, team)
		local history = team.mat and team.mat.DKPHistory and team.mat.DKPHistory[BUCKET]
		local target
		for _, e in pairs(history or {}) do
			if type(e) == "table" and data.deletes ~= nil and e.index == data.deletes then
				target = e
				break
			end
		end
		if not target then return nil, "no_target" end
		local players, names = CanonPlayers(target.players)
		local x = { players = players, index = data.index, date = data.date, reason = data.reason, deletes = data.deletes }
		if type(target.dkp) == "string" and target.dkp:find("%", 1, true) then
			x.dkpL, x.pct = DecayAmounts(target.dkp, #names, -1)
			if not x.dkpL then return nil, "decay_format" end
		else
			local n = Hundredths(target.dkp)
			if not n then return nil, "dkp" end
			x.dkp = -n
		end
		return x
	end,
	LOOT = LootPayload,
	DEL_LOOT = LootPayload,
	ROSTER_ADD = function(data)
		local rows = {}
		for i, entity in ipairs(data) do
			local row = Shallow(entity)
			row.player = CanonName(entity.player)
			-- balances come from the ops, never from a roster row
			row.dkp, row.previous_dkp, row.lifetime_gained, row.lifetime_spent = nil, nil, nil, nil
			rows[i] = row
		end
		if #rows == 0 then return nil end
		return { rows = rows }
	end,
	ROSTER_DEL = function(data)
		local names = {}
		for _, entry in ipairs(data) do
			if entry.deleted and entry.deleted ~= "Recovered" then names[#names + 1] = CanonName(entry.player) end
		end
		if #names == 0 then return nil end
		return { pl = names }
	end,
	STANDBY = function(data)
		local list = {}
		for i, entry in ipairs(data) do
			local row = Shallow(entry)
			row.player = CanonName(entry.player)
			list[i] = row
		end
		return { list = list }
	end,
	SETTINGS = function(data, m)
		if m.g ~= "modes" then return PricesPayload(data, m) end
		if type(data[1]) ~= "table" then return nil, "value" end
		local modes = Shallow(data[1])
		modes.ZeroSumBank = nil                              -- live state, sent on its own (§6.8): see Commit
		return { g = m.g, v = { modes, data[2] } }
	end,
	PRICE = function(data)
		if type(data) ~= "table" then return nil, "value" end
		return { v = data }
	end,
}

-- The local change the caller already made is undone by the next rebuild: say so.
local function ReportNotRecorded(op, why)
	PRM:Trace("ops: %s not recorded (%s)", op, tostring(why))
	CommDKP:Print("Player-Ran: this change could not be shared and was not recorded (" .. op .. ": " .. tostring(why) .. ").")
end

local function Record(teamId, m, data)
	local team = PRM:ResolveTeam(teamId)
	local x, why, ops
	if not team then
		why = "no_team"
	elseif type(data) ~= "table" then                     -- every logged kind is sent as a table
		why = "payload"
	else
		local ran, built, whyBuild = pcall(PAYLOAD_FROM[m.op], data, m, team)
		if ran then x, why = built, whyBuild else why = "payload" end
	end
	if x then
		local _, whyAppend, appended = Ops:Append(teamId, m.op, x)
		ops, why = appended, whyAppend
	end
	if ops then
		-- no channel (solo) is fine: the op is logged and goes out with a later sync
		for _, op in ipairs(ops) do PRM.Wire:Send(teamId, "OP", op) end
	elseif why and why ~= "op_too_large" then                 -- Append has already reported "op_too_large"
		ReportNotRecorded(m.op, why)
	end
end

------------------------------------------------
-- CDKP-038 D-38.7 (AD-44 §5): team rule edits made in place (DKP Modes, Options) are recorded as SETTINGS ops.
------------------------------------------------
-- { modes, DKPBonus, MinBidBySlot, MaxBidBySlot } as a rebuild would produce them from the log (a table no op ever
-- set is nil). nil for an unknown team. Derived, so it needs no session state.
function Ops:RecordedSettings(teamId)
	local team = PRM:ResolveTeam(teamId)
	if not (team and type(team.log) == "table" and type(team.roles) == "table") then return nil end
	local apply = {}
	WalkChains(team, function(op)
		if op.ok == "SETTINGS" and op.x.g ~= "team" and Ops:Classify(team, op) == "apply" then apply[#apply + 1] = op end
	end)
	sort(apply, FoldOrder)
	local state = { db = {} }
	for _, op in ipairs(apply) do
		local x = op.x
		if x.g ~= "modes" then x = { g = x.g, v = { x.v[1] } } end    -- slot defaults only: item prices are not compared
		FOLD.SETTINGS(state, { x = x })
	end
	return state.db
end

-- Deep equality; a number and its string form are the same value.
local function SameValue(a, b)
	if a == b then return true end
	if type(a) == "table" or type(b) == "table" then
		if type(a) ~= "table" or type(b) ~= "table" then return false end
		for k, v in pairs(a) do
			if not SameValue(v, b[k]) then return false end
		end
		for k in pairs(b) do
			if a[k] == nil then return false end
		end
		return true
	end
	local n = tonumber(a)
	return n ~= nil and n == tonumber(b)
end

-- A settings table as an op would carry it. ZeroSumBank is live state, never part of a modes op (§6.8).
local function Recordable(t, isModes)
	if type(t) ~= "table" then return t end
	local out = PRM.Wire.StripLocal(t)
	if isModes then out.ZeroSumBank = nil end
	return out
end

-- What DKP Modes fills in for a key a new team does not have (AD-44 §6.2): only comparisons see these.
local MODE_DEFAULTS = { CostSelection = "Second Bidder", Inflation = 0, OnlineOnly = false, RollMode = "Default",
	SameZoneOnly = false, AnnounceLoot = false, AnnounceQuality = "EPIC" }

local function Comparable(t, isModes)
	local out = Recordable(t, isModes)
	if isModes and type(out) == "table" then
		for k, v in pairs(MODE_DEFAULTS) do
			if out[k] == nil then out[k] = v end
		end
	end
	return out
end

local function SameSetting(name, a, b)
	local isModes = name == "modes"
	return SameValue(Comparable(a, isModes), Comparable(b, isModes))
end

local SETTINGS_TABLES = { "modes", "DKPBonus", "MinBidBySlot", "MaxBidBySlot" }

-- Three-way comparison for a rebuild: an unrecorded edit by a settings.edit holder survives unless the log changed that
-- table too. Returns the names to leave alone and the new base (a copy: widgets mutate the tables team.db refers to).
function SettingsToKeep(team, rebuilt)
	local keep, base = {}, {}
	local old = type(team._settingsBase) == "table" and team._settingsBase or {}
	local ctx = team.meta and PRM:TeamContext(team.meta.id)
	local holder = ctx and CommDKP:CanManage("settings.edit", nil, ctx) and true or false
	for _, name in ipairs(SETTINGS_TABLES) do
		local was, mine = old[name], team.db[name]
		if holder and type(was) == "table" and type(mine) == "table"
			and SameSetting(name, rebuilt[name], was) and not SameSetting(name, mine, was) then
			keep[name] = true
		end
		base[name] = Copy(rebuilt[name])
	end
	return keep, base
end

local function SettingsChanges(db, base)
	local modes, bonus = Recordable(db.modes, true), Recordable(db.DKPBonus)
	local changes = {}
	if type(modes) == "table"
		and not (SameSetting("modes", modes, base.modes) and SameSetting("DKPBonus", bonus, base.DKPBonus)) then
		changes[#changes + 1] = { g = "modes", v = { modes, bonus } }
	end
	for _, group in ipairs({ { "minbid", "MinBidBySlot" }, { "maxbid", "MaxBidBySlot" } }) do
		local cur = Recordable(db[group[2]])
		if type(cur) == "table" and not SameValue(cur, base[group[2]]) then
			changes[#changes + 1] = { g = group[1], v = { cur, {} } }     -- {}: no item price is re-sent
		end
	end
	return changes
end

-- Records whatever differs between the team's settings and its log. Returns ok, number of changes recorded, why.
-- Nothing to do (not a team, no right to edit its settings, no change) is ok.
function Ops:RecordSettingsDiff(teamId)
	local ctx = teamId and PRM:TeamContext(teamId)
	local team = ctx and PRM:ResolveTeam(teamId)
	if not (team and type(team.db) == "table" and PRM:IsPRMContext(ctx)
		and CommDKP:CanManage("settings.edit", nil, ctx)) then
		return true, 0
	end
	local base = self:RecordedSettings(teamId)
	if not base then return true, 0 end
	local changes = SettingsChanges(team.db, base)
	if #changes == 0 then return true, 0 end

	local n, failed = 0, nil
	PRM:WithContext(ctx, function()
		for _, x in ipairs(changes) do
			local _, why, ops = self:Append(teamId, "SETTINGS", x)
			if ops then
				n = n + 1
				for _, op in ipairs(ops) do PRM.Wire:Send(teamId, "OP", op) end   -- solo: goes out with a later sync
			elseif not failed or failed == "op_too_large" then
				failed = why or "unknown"
			end
		end
	end)
	if failed then
		if failed ~= "op_too_large" then ReportNotRecorded("SETTINGS", failed) end   -- Append reports that one
		return false, n, failed
	end
	return true, n
end

-- AD-47 §3.9: Teams SETTINGS ops are recorded only from a confirmed Save (SettingsStaging:Commit);
-- there is no close-time or team-leave recording.

-- Runs inside the Player-Ran exec context, from the PRM branch of SendData. Never emits Guild Mode traffic.
-- targetTeam and prio are unused: a context has one team and Wire picks the priority.
function Ops:AdaptSend(prefix, data, target, targetTeam, prio)
	local map = CommDKP.Sync.PRM_SEND_MAP
	local m = map and map[prefix]
	if not m then
		PRM:Trace("ops: %s is not sent in Player-Ran Mode", tostring(prefix))
		return
	end
	if m.live == "BID" and core.BidInProgress and core.IsOfficer then     -- we are the auctioneer: our own bid
		CommDKP:BidderLocal(data)
		return
	end
	local teamId = PRM:GetExecContext().teamId
	if m.op then
		Record(teamId, m, data)
		return
	end
	local d = { lk = m.live, x = data }
	if m.live == "MSG" and target ~= nil then
		PRM.Wire:Send(teamId, "LIVE", d, "WHISPER", target)
	else
		PRM.Wire:Send(teamId, "LIVE", d)
	end
end
