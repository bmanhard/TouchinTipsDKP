if select(2, ...).AbortLoadForMigration then return end
--[[
	PRM trust (AD-38 §8, AD-41 §1): the roles chain, op authorization with revocation cutoffs, the Creator's
	quarantine decisions, the officer-direct trust states and the award gate.
	team.roles.chain is the source of truth for roles: rv, creator, officers, cutoffs, decisions, pins, formers and the
	team name are replayed from it. Ops are classified on every rebuild, so the outcome does not depend on the order ops and roles arrive in.
	Loads before comm.lua: CommDKP.Sync is never referenced at load time.
--]]

local _, core = ...
local CommDKP = core.CommDKP
CommDKP.PRM = CommDKP.PRM or {}
local PRM = CommDKP.PRM
PRM.Trust = PRM.Trust or {}
local Trust = PRM.Trust

local floor = math.floor

local MAX_NAME = 64
local MAX_INT = 4503599627370496                          -- 2^52
local HEARD_SECONDS = 600                                 -- §8.5: an officer HEAD, or any member message, stays fresh
local SYNC_SECONDS = 15                                   -- §8.5: a NEED or a "more" page means a transfer is running

local MAX_PER_RV = 8                                      -- AD-41 §1.5: candidate entries considered per version
local MAX_WAIT_AHEAD = 64                                 -- AD-41 §12A: how far past the tip an entry may wait
local MIN_NAME_CHARS, MAX_NAME_CHARS = 3, 24              -- team name, UTF-8 characters
local MAX_NAME_BYTES = MAX_NAME_CHARS * 4

local OFFICER_ROLES = { CO_LEADER = true, MASTER_LOOTER = true }
local RANK = { MASTER_LOOTER = 1, CO_LEADER = 2 }

-- The fields of each rop kind beyond the common ones. CLAIM is v1.2 and therefore unknown here.
local ROP_FIELDS = {
	GRANT = { "who", "role" },
	REVOKE = { "who", "cutoff", "th" },
	TRANSFER = { "to", "oldCreatorBecomes", "cutoff", "th" },
	DISSOLVE = {},
	QACCEPT = { "who", "upTo", "th" },
	QREJECT = { "who", "upTo", "th" },
	SEAL = {},
	RENAME = { "name" },
}
local COMMON_FIELDS = { "rv", "a", "p", "ts", "op", "h" }
local AUTHORABLE = { GRANT = "roles.edit", REVOKE = "roles.edit", TRANSFER = "team.transfer", DISSOLVE = "team.dissolve",
	RENAME = "team.rename", SEAL = "team.transfer" }

------------------------------------------------
-- Small helpers
------------------------------------------------
local function IsSecret(v)
	return issecretvalue ~= nil and issecretvalue(v) == true
end

local function IsInt(v, min)
	return not IsSecret(v) and type(v) == "number" and v == floor(v) and v >= min and v <= MAX_INT
end

local function IsHash(v)
	return not IsSecret(v) and type(v) == "string" and #v == 16 and v:match("^%x+$") ~= nil
end

local function Trim(v)
	return (v:match("^%s*(.-)%s*$"))
end

local function IsTeamName(v)
	if IsSecret(v) or type(v) ~= "string" or #v > MAX_NAME_BYTES then return false end
	if v:find("|", 1, true) or v:find("[%z\1-\31]") or Trim(v) ~= v then return false end
	local chars = select(2, v:gsub("[^\128-\191]", ""))
	return chars >= MIN_NAME_CHARS and chars <= MAX_NAME_CHARS
end

local function IsPlayer(v)
	return not IsSecret(v) and type(v) == "string" and #v <= MAX_NAME and PRM.Store.CanonicalName(v) == v
		and PRM.Store.IsFullName(v)
end

local FIELD_OK = {
	who = IsPlayer,
	to = IsPlayer,
	role = function(v) return OFFICER_ROLES[v] == true end,
	oldCreatorBecomes = function(v) return OFFICER_ROLES[v] == true or v == "RAIDER" end,
	cutoff = function(v) return IsInt(v, 0) end,
	upTo = function(v) return IsInt(v, 1) end,
	th = function(v) return IsHash(v) and v:match("^[0-9a-f]+$") ~= nil end,
	name = IsTeamName,
}

local function CopyMap(t)
	local out = {}
	for k, v in pairs(t) do out[k] = v end
	return out
end

------------------------------------------------
-- AD-38 §8.1: roles chain operations
------------------------------------------------
function Trust:HashRop(teamId, rop)
	local body = PRM.Wire.StripLocal(rop)
	body.h, body.sig = nil, nil
	local H = PRM.Hash
	return H.H64(teamId .. "|R|" .. H.CanonicalEncode(body))
end

-- A private copy of rop holding exactly its hashed fields and h, or nil + why. Position in the chain is not checked.
local function ReadRop(teamId, rop)
	if IsSecret(rop) or type(rop) ~= "table" then return nil, "rop" end
	local kind = rop.op
	if IsSecret(kind) or type(kind) ~= "string" or not rawget(ROP_FIELDS, kind) then return nil, "kind" end
	if not IsInt(rop.rv, 2) then return nil, "rv" end
	if not IsPlayer(rop.a) then return nil, "author" end
	if not IsInt(rop.ts, 0) then return nil, "ts" end
	if not IsHash(rop.p) or not IsHash(rop.h) then return nil, "hash" end
	local out, allowed = {}, {}
	for _, name in ipairs(COMMON_FIELDS) do
		out[name], allowed[name] = rop[name], true
	end
	for _, name in ipairs(ROP_FIELDS[kind]) do
		if not FIELD_OK[name](rop[name]) then return nil, name end
		out[name], allowed[name] = rop[name], true
	end
	for k in pairs(rop) do
		-- AD-41 W-1: a top-level sig (a later signed format) is ignored: not copied, not hashed
		if not allowed[k] and k ~= "sig" and not (type(k) == "string" and k:sub(1, 1) == "_") then return nil, "extra_field" end
	end
	local hashed, h = pcall(Trust.HashRop, Trust, teamId, out)
	if not hashed or h ~= out.h then return nil, "hash" end
	return out
end

-- Does rop follow the chain state at rv - 1?
local function Follows(state, rop)
	if state.dissolvedRv or rop.a ~= state.creator or rop.p ~= state.h then return false end
	if (rop.op == "GRANT" or rop.op == "REVOKE") and rop.who == state.creator then return false end
	if rop.op == "GRANT" then
		-- AD-41 §1.2: authority is only ever taken away by an entry that carries a cutoff
		local held = state.officers[rop.who]
		if held and RANK[rop.role] < RANK[held] then return false end
	end
	if rop.op == "TRANSFER" and rop.to == state.creator then return false end
	if rop.op == "SEAL" and state.lastOp ~= "TRANSFER" then return false end
	return true
end

-- A role given back ends every revocation still open: ops written from this version on are no longer held. An
-- earlier regrant is kept, so a later role change never holds back what was already accepted.
local function Reinstate(cutoffs, who, rv)
	local c = cutoffs[who]
	if not c then return end
	for _, window in ipairs(c.prior or {}) do
		window.regrantRv = window.regrantRv or rv
	end
	c.regrantRv = c.regrantRv or rv
end

-- AD-41 §1.3 / §1.4: author's slot s is known to hold the op hashed h (ZERO with s = 0: no ops)
local function Pin(state, author, rv, s, h, kind)
	local list = state.pins[author] or {}
	state.pins[author] = list
	list[#list + 1] = { rv = rv, s = s, h = h, kind = kind }
end

local APPLY = {
	GRANT = function(state, rop)
		state.officers[rop.who] = rop.role
		Reinstate(state.cutoffs, rop.who, rop.rv)
	end,
	REVOKE = function(state, rop)
		state.officers[rop.who] = nil
		-- earlier revocations stay in force: a later, higher cutoff must not release what they hold back
		local old, prior = state.cutoffs[rop.who], nil
		if old then
			prior = old.prior or {}
			prior[#prior + 1] = { rv = old.rv, s = old.s, regrantRv = old.regrantRv }
		end
		state.cutoffs[rop.who] = { rv = rop.rv, s = rop.cutoff, prior = prior }
		Pin(state, rop.who, rop.rv, rop.cutoff, rop.th, "REVOKE")
	end,
	TRANSFER = function(state, rop)
		local old = state.creator
		state.officers[old] = rop.oldCreatorBecomes ~= "RAIDER" and rop.oldCreatorBecomes or nil
		state.creator = rop.to
		state.officers[rop.to] = nil
		Reinstate(state.cutoffs, rop.to, rop.rv)
		if rop.oldCreatorBecomes ~= "RAIDER" then Reinstate(state.cutoffs, old, rop.rv) end
		Pin(state, old, rop.rv, rop.cutoff, rop.th, "TRANSFER")
		state.formers[old], state.formers[rop.to] = true, nil
	end,
	DISSOLVE = function(state, rop)
		state.dissolvedRv = rop.rv
	end,
	SEAL = function() end,                                    -- the recipient's endorsement: counts in the fork choice
	RENAME = function(state, rop)
		state.name = rop.name
	end,
}

-- One decision per QACCEPT / QREJECT, oldest first: a later one never overturns what an earlier one settled.
local function Decide(state, rop)
	local list = state.decisions[rop.who] or {}
	state.decisions[rop.who] = list
	list[#list + 1] = { rv = rop.rv, upTo = rop.upTo, accept = rop.op == "QACCEPT" }
	Pin(state, rop.who, rop.rv, rop.upTo, rop.th, rop.op)
end
APPLY.QACCEPT = Decide
APPLY.QREJECT = Decide

local function Snap(state)
	return { roles = { creator = state.creator, officers = CopyMap(state.officers) }, h = state.h,
		dissolvedRv = state.dissolvedRv, lastOp = state.lastOp, formers = CopyMap(state.formers) }
end

local function Genesis(team)
	return { rv = 1, creator = team.meta.founder, officers = {}, cutoffs = {}, decisions = {}, pins = {}, formers = {},
		h = PRM.Hash.ZERO }
end

local function Advance(state, rop)
	state.rv, state.h = rop.rv, rop.h
	APPLY[rop.op](state, rop)
	state.lastOp = rop.op
end

-- What Follows needs, taken from a snapshot.
local function StateOf(snap)
	return { creator = snap.roles.creator, officers = snap.roles.officers, h = snap.h, dissolvedRv = snap.dissolvedRv,
		lastOp = snap.lastOp }
end

-- Genesis plus the contiguous valid chain. Reads the team only. snaps[rv] is the state after version rv.
local function Replay(team)
	local state = Genesis(team)
	local snaps = { Snap(state) }
	local chain = team.roles.chain or {}
	while true do
		local stored = chain[state.rv + 1]
		local rop = stored and ReadRop(team.meta.id, stored)
		if not (rop and rop.rv == state.rv + 1 and Follows(state, rop)) then break end
		Advance(state, rop)
		snaps[state.rv] = Snap(state)
	end
	for _, list in pairs(state.pins) do
		table.sort(list, function(a, b)
			if a.s ~= b.s then return a.s < b.s end
			return a.rv < b.rv
		end)
	end
	return state, snaps
end

local cache = setmetatable({}, { __mode = "k" })          -- [team] = { chain, rv, snaps } (session only)

local function Remember(team, snaps)
	local entry = { chain = team.roles.chain, rv = team.roles.rv, snaps = snaps }
	cache[team] = entry
	return entry
end

-- A team-shaped view { roles = { creator, officers } } of version rv, or nil if the chain does not reach it.
function Trust:Snapshot(team, rv)
	if type(team) ~= "table" or type(team.meta) ~= "table" or type(team.roles) ~= "table" then return nil end
	local entry = cache[team]
	if not entry or entry.chain ~= team.roles.chain or entry.rv ~= team.roles.rv then
		local _, snaps = Replay(team)                          -- after a reload nothing has been replayed yet
		entry = Remember(team, snaps)
	end
	return entry.snaps[rv]
end

-- The context of teamId if it is the team being worked in, else nil.
local function WorkingContext(teamId)
	local ctx = PRM:TeamContext(teamId)
	if not (ctx and PRM.routing and PRM:SameContext(ctx, PRM:GetExecContext())) then return nil end
	return ctx
end

-- AD-44 §3.4: the rights the main window and Options are drawn from. nil unless teamId is being worked in.
local function RoleSignature(teamId)
	if not WorkingContext(teamId) then return nil end
	local function May(action) return CommDKP.CanManage ~= nil and CommDKP:CanManage(action) == true end
	return (May("settings.edit") and "S" or "") .. (May("roster.edit") and "R" or "") .. (core.IsOfficer and "O" or "")
end

-- My officer flag follows the new roles when the team whose roles changed is the one being worked in. before is the
-- signature taken ahead of the change: a transfer, or Co-Leader to Master Looter, keeps IsOfficer but moves rights.
local function RefreshMyRole(teamId, before)
	local ctx = WorkingContext(teamId)
	if not ctx then return end
	core.IsOfficer = PRM:DeriveIsOfficer(ctx)
	if before ~= RoleSignature(teamId) and #PRM._stack == 0 and CommDKP.RefreshRoleGatedUI then
		xpcall(function() CommDKP:RefreshRoleGatedUI() end, geterrorhandler())
	end
end

local sealing = {}                                        -- [teamId .. ":" .. rv] = true: SEAL scheduled this session

-- AD-41 §1.5: the recipient of a TRANSFER endorses it while it is the tip.
local function ScheduleSeal(team, state)
	if state.lastOp ~= "TRANSFER" or PRM.Store.readOnly or PRM.Store:TeamReadOnlyReason(team) then return end
	local me = PRM.Store.CanonicalName(CommDKP:GetPlayerName())
	if not (me and PRM.Store.IsFullName(me)) or state.creator ~= me then return end
	local teamId = team.meta.id
	local key = PRM.Store:GetMyCharKey()
	local entry = key and PRM.Store:GetCharEntry(key)
	local membership = entry and entry.member and entry.member[teamId]
	if not (membership and membership.state == "active") then return end
	local once = teamId .. ":" .. state.rv
	if sealing[once] then return end
	sealing[once] = true
	C_Timer.After(0, function()
		local ok, why = Trust:AuthorRoles(teamId, "SEAL", {})
		if not ok then PRM:Trace("roles: transfer not sealed (%s)", tostring(why)) end
	end)
end

-- Replays the chain into team.roles (and meta.state and name), then rebuilds the tables: classification depends on
-- roles.
function Trust:RebuildRoles(team)
	if PRM.Store.readOnly then return false, "readonly" end
	if type(team) ~= "table" or type(team.meta) ~= "table" or type(team.roles) ~= "table" then return false, "no_team" end
	if PRM.Store:TeamReadOnlyReason(team) then return false, "team_readonly" end
	local state, snaps = Replay(team)
	local before = RoleSignature(team.meta.id)                 -- ahead of the writes below
	local roles = team.roles
	roles.chain = roles.chain or {}
	roles.rv, roles.creator, roles.officers = state.rv, state.creator, state.officers
	roles.cutoffs, roles.decisions = state.cutoffs, state.decisions
	roles.pins, roles.formers, roles.lastOp = state.pins, state.formers, state.lastOp
	team.meta.name0 = team.meta.name0 or team.meta.name       -- the genesis name, kept once
	team.meta.name = state.name or team.meta.name0
	local teams = type(team.db) == "table" and team.db.teams
	if type(teams) == "table" and type(teams["0"]) == "table" then teams["0"].name = team.meta.name end
	if state.dissolvedRv then
		team.meta.state, team.meta.dissolvedRv = "dissolved", state.dissolvedRv
	elseif team.meta.dissolvedRv then                        -- the dissolve lost a fork
		team.meta.state, team.meta.dissolvedRv = "active", nil
	end
	Remember(team, snaps)
	RefreshMyRole(team.meta.id, before)
	PRM.Ops:ScheduleMaterialize(team.meta.id)
	ScheduleSeal(team, state)
	return true
end

------------------------------------------------
-- AD-41 §1.5: branch fork choice
------------------------------------------------
-- A branch is a list { rop, tail } with the fork-choice key of the branch that starts at rop: k1 it holds a
-- TRANSFER, k2 the first TRANSFER has an entry after it (sealed), k3 the hash of that entry if so, else of rop.
local function Branch(rop, tail)
	local node = { rop = rop, tail = tail }
	if rop.op == "TRANSFER" then
		node.k1, node.k2 = 1, tail and 1 or 0
		node.k3 = tail and tail.rop.h or rop.h
	elseif tail and tail.k1 == 1 then
		node.k1, node.k2 = 1, tail.k2
		node.k3 = tail.k2 == 1 and tail.k3 or rop.h
	else
		node.k1, node.k2, node.k3 = 0, 0, rop.h
	end
	return node
end

local function Before(a, b)                               -- true if a wins
	if a.k1 ~= b.k1 then return a.k1 > b.k1 end
	if a.k2 ~= b.k2 then return a.k2 > b.k2 end
	return a.k3 < b.k3
end

-- A copy of state to try one entry on: fresh tables for what APPLY writes to (Follows reads none of the history).
local function Try(state)
	return { rv = state.rv, creator = state.creator, officers = CopyMap(state.officers), cutoffs = {}, decisions = {},
		pins = {}, formers = {}, h = state.h, dissolvedRv = state.dissolvedRv, lastOp = state.lastOp }
end

-- The best branch that continues state, or nil. reached[rop] marks every candidate that links to the genesis; memo
-- is keyed by rop.h, whose p chain fixes the state after it.
local function Best(state, candidates, memo, reached)
	local best
	for _, rop in ipairs(candidates[state.rv + 1] or {}) do
		if rop.p == state.h and Follows(state, rop) then
			reached[rop] = true
			local node = memo[rop.h]
			if not node then
				local after = Try(state)
				Advance(after, rop)
				node = Branch(rop, Best(after, candidates, memo, reached))
				memo[rop.h] = node
			end
			if not best or Before(node, best) then best = node end
		end
	end
	return best
end

-- [rv] = the adopted entry plus the smallest incoming ones, MAX_PER_RV distinct entries at most.
local function Candidates(team, incoming)
	local candidates, seen = {}, {}
	local function Add(rop)
		local list = candidates[rop.rv] or {}
		candidates[rop.rv] = list
		if not seen[rop.h] and #list < MAX_PER_RV then
			seen[rop.h] = true
			list[#list + 1] = rop
		end
	end
	for rv, stored in pairs(team.roles.chain) do
		local rop = ReadRop(team.meta.id, stored)
		if rop and rop.rv == rv then Add(rop) end
	end
	table.sort(incoming, function(a, b)
		if a.rv ~= b.rv then return a.rv < b.rv end
		return a.h < b.h
	end)
	for _, rop in ipairs(incoming) do Add(rop) end
	return candidates
end

-- The chain the candidates settle on: the winning branch, plus entries still waiting for the one before them (at most
-- MAX_WAIT_AHEAD past the tip: the chain is saved, and anyone can send self-authored entries with any rv).
local function Choose(team, candidates)
	local reached, chain, tip = {}, {}, 1
	local node = Best(Genesis(team), candidates, {}, reached)
	while node do
		tip = node.rop.rv
		chain[tip] = node.rop
		node = node.tail
	end
	for rv, list in pairs(candidates) do
		if tip + 1 < rv and rv <= tip + MAX_WAIT_AHEAD then
			for _, rop in ipairs(list) do
				if not reached[rop] and not (chain[rv] and chain[rv].h < rop.h) then chain[rv] = rop end
			end
		end
	end
	return chain
end

local function Changed(old, new)
	local n = 0
	for rv, rop in pairs(new) do
		if not (old[rv] and old[rv].h == rop.h) then n = n + 1 end
	end
	for rv in pairs(old) do
		if not new[rv] then n = n + 1 end
	end
	return n
end

-- AD-41 §1.5 relay rules for entries the sender did not write: none from a former Creator, and none that sit above a
-- TRANSFER the sender put into the same message.
local function Relayable(team, rops, from)
	if from == nil then return rops end
	local relay = PRM.Store.CanonicalName(from)               -- who delivered the entries
	local former = Trust:IsFormerCreator(team, relay)
	local transferRv
	for _, rop in ipairs(rops) do
		if rop.op == "TRANSFER" and rop.a == relay and not (transferRv and transferRv < rop.rv) then
			transferRv = rop.rv
		end
	end
	local out = {}
	for _, rop in ipairs(rops) do
		if rop.a == relay or not (former or (transferRv and rop.rv > transferRv)) then
			out[#out + 1] = rop
		else
			PRM:Trace("roles: relayed entry for version %d dropped", rop.rv)
		end
	end
	return out
end

-- Merges roles chain entries into the team (own or received; who may deliver them is the caller's check, apart from
-- the relay rules above). from: the sender, nil for local entries. Whole branches are compared, so arrival order does
-- not decide a fork. Returns the number of entries that changed.
function Trust:IngestRolesChain(team, rops, from)
	if PRM.Store.readOnly or type(rops) ~= "table" then return 0 end
	if type(team) ~= "table" or type(team.meta) ~= "table" or type(team.roles) ~= "table" then return 0 end
	if PRM.Store:TeamReadOnlyReason(team) then return 0 end
	local list = {}
	for _, raw in pairs(rops) do
		local rop, why = ReadRop(team.meta.id, raw)
		if rop then list[#list + 1] = rop else PRM:Trace("roles: entry refused (%s)", tostring(why)) end
	end
	list = Relayable(team, list, from)
	if #list == 0 then return 0 end
	team.roles.chain = team.roles.chain or {}
	local chain = Choose(team, Candidates(team, list))
	local changed = Changed(team.roles.chain, chain)
	if changed > 0 then
		team.roles.chain = chain
		self:RebuildRoles(team)
	end
	return changed
end

function Trust:IsFormerCreator(team, name)
	local formers = type(team) == "table" and type(team.roles) == "table" and team.roles.formers
	local c = PRM.Store.CanonicalName(name)
	return c ~= nil and type(formers) == "table" and formers[c] == true
end

-- The pins on author's ops, sorted by s then rv. Do not modify.
function Trust:PinsOf(team, author)
	local pins = type(team) == "table" and type(team.roles) == "table" and team.roles.pins
	return type(pins) == "table" and pins[author] or {}
end

------------------------------------------------
-- AD-38 §8.3: op classification
------------------------------------------------
-- The oldest revocation that holds this op back, or nil.
local function HeldBy(c, op)
	local function Holds(w)
		return op.s > w.s and not (w.regrantRv and op.rv >= w.regrantRv)
	end
	for _, w in ipairs(c.prior or {}) do
		if Holds(w) then return w end
	end
	if Holds(c) then return c end
	return nil
end

-- "apply" | "quarantine" | "reject" | "wait_roles"
function Trust:Classify(team, op)
	local roles = team.roles
	if op.rv > roles.rv then return "wait_roles" end
	-- AD-41 R-4: a former Creator wrote the cutoff himself, so a later op under an older roles version is forged
	for _, pin in ipairs(roles.pins and roles.pins[op.a] or {}) do
		if pin.kind == "TRANSFER" and op.s > pin.s and op.rv < pin.rv then return "reject" end
	end
	local action = PRM.Ops.ActionFor(op)
	if not action or not PRM.Roles.Allows(PRM.Roles.RoleAt(team, op.a, op.rv), action) then return "reject" end
	local c = roles.cutoffs and roles.cutoffs[op.a]
	local window = c and HeldBy(c, op)
	if not window then return "apply" end
	for _, d in ipairs(roles.decisions and roles.decisions[op.a] or {}) do
		if d.rv > window.rv and op.s <= d.upTo then
			if not d.accept then return "reject" end
			-- AD-41 §1.4: an approval covers only an op verified against the pinned hash
			local pv = PRM.Ops.PinVerified
			if pv == nil or pv(PRM.Ops, team, op) then return "apply" end
			return "quarantine"
		end
	end
	return "quarantine"
end

------------------------------------------------
-- AD-38 §8.4: authoring primitives
------------------------------------------------
local function Author(teamId, kind, action, fields)
	if PRM.Store.readOnly then return false, "readonly" end
	local team = PRM:ResolveTeam(teamId)
	local ctx = team and PRM:TeamContext(teamId)
	if not (ctx and type(team.roles) == "table") then return false, "no_team" end
	if PRM.Store:TeamReadOnlyReason(team) then return false, "team_readonly" end
	if not CommDKP:CanManage(action, nil, ctx) then return false, "role" end

	local rv = team.roles.rv
	local _, snaps = Replay(team)
	if not snaps[rv] or snaps[rv + 1] then return false, "chain" end          -- team.roles is not what the chain says
	local rop = { rv = rv + 1, a = PRM.Store.CanonicalName(CommDKP:GetPlayerName()), p = snaps[rv].h,
		ts = GetServerTime(), op = kind }
	for _, name in ipairs(ROP_FIELDS[kind]) do
		local v = fields[name]
		if name == "who" or name == "to" then v = PRM.Store.CanonicalName(v) end
		if not FIELD_OK[name](v) then return false, name end
		rop[name] = v
	end
	rop.h = Trust:HashRop(teamId, rop)
	if not Follows(StateOf(snaps[rv]), rop) then return false, "invalid" end

	team.roles.chain = team.roles.chain or {}
	team.roles.chain[rop.rv] = rop
	Trust:RebuildRoles(team)
	PRM.Wire:Send(teamId, "ROLES", { chain = { rop } })        -- no channel is fine: the chain is synced later
	return true
end

-- The hash of the op in slot s of author's log; ZERO for s = 0 ("no ops").
local function TipHash(team, author, s)
	if s == 0 then return PRM.Hash.ZERO end
	local op = team.log and team.log[author] and team.log[author][s]
	return op and op.h
end

-- Checks and fills the fields AuthorRoles derives itself. true, or false + why.
local PREPARE = {
	GRANT = function(team, teamId, fields)
		local who = PRM.Store.CanonicalName(fields.who)
		local held = who and team.roles.officers[who]
		if held and RANK[fields.role] and RANK[fields.role] < RANK[held] then return false, "demote_revoke_first" end
		return true
	end,
	REVOKE = function(team, teamId, fields)
		local who = PRM.Store.CanonicalName(fields.who)
		if not (who and team.roles.officers[who]) then return false, "not_officer" end
		-- the cutoff is the highest op of theirs we have seen, including any still waiting for a rebuild
		if PRM.Ops:IsPending(teamId) then PRM.Ops:MaterializeNow(teamId) end
		local seen = PRM.Ops:GetVV(teamId)[who]
		if team._pinRepair and team._pinRepair[who] then
			-- AD-41 35H2-R1: never sign the zeroed VV of a chain in repair; sign its highest pin again
			local pins = Trust:PinsOf(team, who)
			fields.cutoff = pins[#pins].s
			fields.th = PRM.Ops:Expected(team, who, fields.cutoff)
		else
			fields.cutoff = seen and seen.s or 0
			fields.th = fields.cutoff > 0 and seen.h or PRM.Hash.ZERO
		end
		return true
	end,
	TRANSFER = function(team, teamId, fields)
		local to = PRM.Store.CanonicalName(fields.to)
		if not (to and team.roles.officers[to] == "CO_LEADER") then return false, "not_co_leader" end
		fields.oldCreatorBecomes = fields.oldCreatorBecomes or "CO_LEADER"
		if PRM.Ops:IsPending(teamId) then PRM.Ops:MaterializeNow(teamId) end
		local me = PRM.Store.CanonicalName(CommDKP:GetPlayerName())
		local top = 0
		for s in pairs(me and team.log and team.log[me] or {}) do
			if type(s) == "number" and s == floor(s) and s > top then top = s end
		end
		local seen = me and PRM.Ops:GetVV(teamId)[me]
		-- never sign a cutoff that leaves out an op I hold
		if top > (seen and seen.s or 0) then return false, "own_chain_gap" end
		fields.cutoff = top
		fields.th = TipHash(team, me, top)
		return true
	end,
	RENAME = function(team, teamId, fields)
		if not IsSecret(fields.name) and type(fields.name) == "string" then fields.name = Trim(fields.name) end
		return true
	end,
}

-- ok, why. kind: GRANT {who, role} | REVOKE {who} | TRANSFER {to, oldCreatorBecomes?} | DISSOLVE | RENAME {name} |
-- SEAL
function Trust:AuthorRoles(teamId, kind, fields)
	local action = AUTHORABLE[kind or ""]
	if not action then return false, "kind" end
	fields = CopyMap(fields or {})
	local prepare = PREPARE[kind]
	if prepare then
		if PRM.Store.readOnly then return false, "readonly" end
		local team = PRM:ResolveTeam(teamId)
		if not (team and type(team.roles) == "table") then return false, "no_team" end
		if PRM.Store:TeamReadOnlyReason(team) then return false, "team_readonly" end
		local ok, why = prepare(team, teamId, fields)
		if not ok then return false, why end
	end
	return Author(teamId, kind, action, fields)
end

local function Settle(teamId, kind, who, upTo)
	local team = PRM:ResolveTeam(teamId)
	if not (team and type(team.roles) == "table") then return false, "no_team" end
	local c = PRM.Store.CanonicalName(who)
	if not (c and team.roles.cutoffs and team.roles.cutoffs[c]) then return false, "no_cutoff" end
	if not IsInt(upTo, 1) then return false, "upTo" end
	-- AD-41 §1.4: the decision pins the op at upTo, so I have to hold it
	if PRM.Ops:IsPending(teamId) then PRM.Ops:MaterializeNow(teamId) end
	local seen = PRM.Ops:GetVV(teamId)[c]
	local th = seen and seen.s >= upTo and TipHash(team, c, upTo)
	if not th then return false, "not_held" end
	return Author(teamId, kind, "roles.edit", { who = c, upTo = upTo, th = th })
end

function Trust:ApproveQuarantined(teamId, who, upTo)
	return Settle(teamId, "QACCEPT", who, upTo)
end

function Trust:DiscardQuarantined(teamId, who, upTo)
	return Settle(teamId, "QREJECT", who, upTo)
end

------------------------------------------------
-- AD-38 §8.5: trust states
------------------------------------------------
-- [teamId] = { heard, heardBy, lastNeed, lastMore, lastHead, lastFrame } server times, awaitFull; session only
Trust._rt = Trust._rt or {}

function Trust:Runtime(teamId)
	local rt = self._rt[teamId]
	if not rt then
		rt = {}
		self._rt[teamId] = rt
	end
	return rt
end

local function Within(at, now, seconds)
	return type(at) == "number" and now - at <= seconds
end

-- How far the freshest officer HEADs are ahead of us: missing ops plus missing roles versions.
local function Shortfall(teamId, team, now)
	local me = PRM.Store.CanonicalName(CommDKP:GetPlayerName())
	local ours, ahead, rolesAhead = nil, {}, 0
	for officer, head in pairs(team.attest or {}) do
		if officer ~= me and type(head) == "table" and Within(head.at, now, HEARD_SECONDS)
			and PRM.Roles.Allows(PRM.Roles.RoleOf(team, officer), "any.officer") then
			ours = ours or PRM.Ops:GetVV(teamId)
			for a, e in pairs(type(head.vv) == "table" and head.vv or {}) do
				local theirs = type(e) == "table" and type(e.s) == "number" and e.s or 0
				local diff = theirs - (ours[a] and ours[a].s or 0)
				if diff > (ahead[a] or 0) then ahead[a] = diff end
			end
			if type(head.rv) == "number" and head.rv - team.roles.rv > rolesAhead then
				rolesAhead = head.rv - team.roles.rv
			end
		end
	end
	local missing = rolesAhead
	for _, diff in pairs(ahead) do missing = missing + diff end
	return missing
end

-- "BEHIND" | "SYNCING" | "OFFLINE" | "CONFIRMED" (strictest first), { missing = N|nil, heardAt = ts|nil }
function Trust:State(teamId)
	local team = PRM:ResolveTeam(teamId)
	local rt = self._rt[teamId] or {}
	local info = { heardAt = rt.heard }
	if not (team and type(team.roles) == "table") then return "OFFLINE", info end
	local now = GetServerTime()
	local missing = Shortfall(teamId, team, now)
	if missing > 0 then
		info.missing = missing
		return "BEHIND", info
	end
	if Within(rt.lastNeed, now, SYNC_SECONDS) or Within(rt.lastMore, now, SYNC_SECONDS) or PRM.Ops:IsPending(teamId) then
		return "SYNCING", info
	end
	if not Within(rt.heard, now, HEARD_SECONDS) then return "OFFLINE", info end
	return "CONFIRMED", info
end

------------------------------------------------
-- AD-38 §9.5: receive side
------------------------------------------------
local MAX_HEAD_AUTHORS = 200
local ATTEST_KEEP_SECONDS = 14 * 24 * 3600

-- Is name a current officer (Creator included) of an active team?
function Trust:IsOfficerNow(team, name)
	if type(team) ~= "table" or type(team.meta) ~= "table" or team.meta.state ~= "active" then return false end
	return PRM.Roles.Allows(PRM.Roles.RoleOf(team, name), "any.officer")
end

-- May name deliver roles entries written by others? Read from the stored creator / officer map, which a DISSOLVE
-- leaves in place.
function Trust:MayRelayRoles(team, name)
	local state = type(team) == "table" and type(team.meta) == "table" and team.meta.state
	if state ~= "active" and state ~= "dissolved" then return false end
	return PRM.Roles.Allows(PRM.Roles.RoleOf(team, name), "any.officer") and not self:IsFormerCreator(team, name)
end

local function RosterBucket(team)
	local tables = type(team.mat) == "table" and team.mat.DKPTable
	local bucket = type(tables) == "table" and tables["0"]
	return type(bucket) == "table" and bucket or nil
end

-- AD-70 §7.3: a current officer, or a player on the roster. Not cached: a rebuild refills the bucket in place.
function Trust:IsVerifiedMember(team, name)
	if self:IsOfficerNow(team, name) then return true end
	local c = PRM.Store.CanonicalName(name)
	local bucket = c and type(team) == "table" and RosterBucket(team)
	if not bucket then return false end
	for _, row in pairs(bucket) do
		if type(row) == "table" and row.player == c then return true end
	end
	return false
end

-- AD-70 §7.3: the Creator and officers other than me.
function Trust:OtherOfficers(team, me)
	local out = {}
	local creator = team.roles.creator
	if creator ~= me then out[#out + 1] = creator end
	for name in pairs(team.roles.officers) do
		if name ~= me and name ~= creator then out[#out + 1] = name end
	end
	return out
end

-- A valid message for this team arrived from another member.
function Trust:NoteHeard(teamId, name)
	local c = PRM.Store.CanonicalName(name)
	if not c or c == PRM.Store.CanonicalName(CommDKP:GetPlayerName()) then return end
	self:Runtime(teamId).heard = GetServerTime()
	local rt = self:Runtime(teamId); rt.peers = rt.peers or {}; rt.peers[c] = true   -- AD-47 §2.8: session-only
	rt.heardBy = rt.heardBy or {}; rt.heardBy[c] = rt.heard                           -- AD-70 §7.1
end

-- AD-47 (O-3): distinct OTHER members this client knows for the team: officers with a stored HEAD attestation
-- (team.attest, kept 14 days) plus members heard this session (rt.peers, NoteHeard). Pure read.
function Trust:KnownPeerCount(teamId)
	local team = PRM:ResolveTeam(teamId)
	local me = PRM.Store.CanonicalName(CommDKP:GetPlayerName())
	local seen, n = {}, 0
	for officer, head in pairs(team and type(team.attest) == "table" and team.attest or {}) do
		if officer ~= me and type(head) == "table" and not seen[officer] then seen[officer] = true; n = n + 1 end
	end
	local rt = self._rt[teamId]
	for name in pairs(rt and rt.peers or {}) do
		if name ~= me and not seen[name] then seen[name] = true; n = n + 1 end
	end
	return n
end

-- Someone's envelope named a newer roles version. Only a hint of what to ask for: any sender can claim it, so the
-- trust state moves on officer HEADs alone (§8.5).
function Trust:NoteRolesBehind(teamId, rv)
	if not IsInt(rv, 1) then return end
	local rt = self:Runtime(teamId)
	if rv > (rt.rolesSeen or 0) then rt.rolesSeen = rv end
end

-- A page of a longer transfer arrived.
function Trust:NoteMorePage(teamId)
	self:Runtime(teamId).lastMore = GetServerTime()
end

-- A private copy of the well-formed entries of a received version vector.
local function ReadVV(vv)
	local out, count = {}, 0
	if IsSecret(vv) or type(vv) ~= "table" then return out end
	for a, e in pairs(vv) do
		if count >= MAX_HEAD_AUTHORS then break end
		if IsPlayer(a) and not IsSecret(e) and type(e) == "table" and IsInt(e.s, 0) then
			out[a] = { s = e.s, h = IsHash(e.h) and e.h or nil }
			count = count + 1
		end
	end
	return out
end

-- The version vector an officer reported themselves. true if kept as their attestation.
function Trust:OnDirectHead(team, from, vv, rv)
	if PRM.Store.readOnly or PRM.Store:TeamReadOnlyReason(team) or not self:IsOfficerNow(team, from) or not IsInt(rv, 1) then return false end
	local who = PRM.Store.CanonicalName(from)
	local now = GetServerTime()
	team.attest = team.attest or {}
	for officer, head in pairs(team.attest) do
		if type(head) ~= "table" or type(head.at) ~= "number" or now - head.at > ATTEST_KEEP_SECONDS then
			team.attest[officer] = nil
		end
	end
	team.attest[who] = { at = now, rv = rv, vv = ReadVV(vv) }
	self:Runtime(team.meta.id).lastHead = now
	return true
end

------------------------------------------------
-- AD-70 §7: display states (paint path only; the award gate reads Trust:State, which knows none of these)
------------------------------------------------
local function ActiveMember(teamId)
	local key = PRM.Store:GetMyCharKey()
	local entry = key and PRM.Store:GetCharEntry(key)
	local membership = entry and entry.member and entry.member[teamId]
	return membership ~= nil and membership.state == "active"
end

local function HasPlayerRow(bucket)
	for _, row in pairs(bucket or {}) do
		if type(row) == "table" and type(row.player) == "string" then return true end
	end
	return false
end

-- Ends the wait for a first full copy: only with a roster, a fresh officer attestation and nothing missing, so one
-- live op is not enough (D-70.8). false while the team still waits.
function Trust:ClearAwaitFull(teamId)
	local rt = self:Runtime(teamId)
	if not rt.awaitFull then return true end
	local team = PRM:ResolveTeam(teamId)
	if not (team and type(team.roles) == "table") then return false end
	local now = GetServerTime()
	if not (HasPlayerRow(RosterBucket(team)) and Within(rt.lastHead, now, HEARD_SECONDS)
		and Shortfall(teamId, team, now) == 0) then
		return false
	end
	rt.awaitFull = nil
	return true
end

-- Am I a member still without the team's data?
function Trust:IsWaiting(teamId)
	local team = PRM:ResolveTeam(teamId)
	if not (team and type(team.roles) == "table" and type(team.meta) == "table") then return false end
	if team.meta.state ~= "active" or not ActiveMember(teamId)
		or team.roles.creator == PRM.Store.CanonicalName(CommDKP:GetPlayerName()) then
		return false
	end
	if not HasPlayerRow(RosterBucket(team)) then
		self:Runtime(teamId).awaitFull = true
		return true
	end
	return not self:ClearAwaitFull(teamId)
end

local function Transferring(teamId, rt, now)
	if Within(rt.lastNeed, now, SYNC_SECONDS) or Within(rt.lastMore, now, SYNC_SECONDS)
		or Within(rt.lastFrame, now, SYNC_SECONDS) or PRM.Ops:IsPending(teamId) then
		return true
	end
	return PRM.Pull ~= nil and PRM.Pull.IsActive ~= nil and PRM.Pull:IsActive(teamId) == true
end

-- "SYNCING" > "WAITING" > "BEHIND" > "CONFIRMED" > "OFFLINE", { missing = N|nil, officer = bool, waiting = bool }
function Trust:DisplayState(teamId)
	local team = PRM:ResolveTeam(teamId)
	local info = { officer = false, waiting = false }
	if not (team and type(team.roles) == "table") then return "OFFLINE", info end
	local rt = self:Runtime(teamId)
	local now = GetServerTime()
	local me = PRM.Store.CanonicalName(CommDKP:GetPlayerName())
	local missing = Shortfall(teamId, team, now)
	if missing > 0 then info.missing = missing end
	info.officer = self:IsOfficerNow(team, me)
	info.waiting = self:IsWaiting(teamId)

	if Transferring(teamId, rt, now) then return "SYNCING", info end
	if info.waiting then return "WAITING", info end
	if missing > 0 then return "BEHIND", info end
	if info.officer then
		for name, at in pairs(rt.heardBy or {}) do
			if name ~= me and Within(at, now, HEARD_SECONDS) and self:IsVerifiedMember(team, name) then
				return "CONFIRMED", info
			end
		end
	elseif Within(rt.lastHead, now, HEARD_SECONDS) then
		return "CONFIRMED", info
	end
	return "OFFLINE", info
end

------------------------------------------------
-- AD-38 §8.6: award gate
------------------------------------------------
local acked = {}                     -- [teamId] = true: "offline" confirmed for this raid session

function PRM:AckAwardGate(teamId)
	if teamId ~= nil then acked[teamId] = true end
end

local function Gate(decision, reason, once, missing)
	return { decision = decision, reason = reason, oncePerSession = once == true, missing = missing }
end

local function HasOtherOfficer(team, me)
	return #Trust:OtherOfficers(team, me) > 0
end

-- May this action go ahead in ctx (nil: the execution context)? { decision = "ALLOW"|"CONFIRM"|"BLOCK", reason,
-- oncePerSession, missing }. Guild Mode is never gated; only those whose role allows the action are state-gated.
function PRM:AwardGate(ctx, action)
	ctx = ctx or self:GetExecContext()
	action = action or "dkp.adjust"
	if not self:IsPRMContext(ctx) then return Gate("ALLOW", "guild_mode") end

	local team = self:ResolveTeam(ctx.teamId)
	local key = self.Store:GetMyCharKey()
	local entry = key and self.Store:GetCharEntry(key)
	local membership = entry and entry.member and entry.member[ctx.teamId]
	if self.Store:IsTeamReadOnly(ctx.teamId) then
		return Gate("BLOCK", self.Store.readOnly and "read_only" or "upgraded")   -- AD-75 §4.2
	end
	if self.Store.readOnly or not (team and type(team.meta) == "table" and team.meta.state == "active")
		or not (membership and membership.state == "active") then
		return Gate("BLOCK", "read_only")
	end
	if not CommDKP:CanManage(action, nil, ctx) then return Gate("BLOCK", "role") end

	local state, info = Trust:State(ctx.teamId)
	if state == "BEHIND" then return Gate("CONFIRM", "behind", false, info and info.missing) end
	if state == "SYNCING" then return Gate("CONFIRM", "syncing") end
	if state == "OFFLINE" then
		if not HasOtherOfficer(team, self.Store.CanonicalName(CommDKP:GetPlayerName())) then return Gate("ALLOW", "solo") end
		if not acked[ctx.teamId] then return Gate("CONFIRM", "offline", true) end
		return Gate("ALLOW", "offline_acked")
	end
	return Gate("ALLOW", "confirmed")
end

-- Leaving the group ends the raid session, and with it the acknowledgement.
if CreateFrame then
	local sessionFrame = CreateFrame("Frame")
	sessionFrame:RegisterEvent("GROUP_ROSTER_UPDATE")
	sessionFrame:SetScript("OnEvent", function()
		if not IsInGroup() then
			for teamId in pairs(acked) do acked[teamId] = nil end
		end
	end)
end
