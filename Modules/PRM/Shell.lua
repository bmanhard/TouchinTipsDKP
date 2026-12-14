if select(2, ...).AbortLoadForMigration then return end
--[[
	PRM receive adapter (AD-38 §9): envelope validation, the team gate, officer-direct acceptance and live replay.
	The only identity used is the sender the server reports. An op or roles change that neither its author nor a
	current officer delivered is dropped here: never stored, applied or attested.
	Loads before comm.lua: CommDKP's messaging and handler functions are only referenced at call time.
--]]

local _, core = ...
local CommDKP = core.CommDKP
CommDKP.PRM = CommDKP.PRM or {}
local PRM = CommDKP.PRM
PRM.Shell = PRM.Shell or {}
local Shell = PRM.Shell

local floor = math.floor

local ENVELOPE_VERSION = 1
local MAX_INT = 4503599627370496                          -- 2^52
local MAX_CHAT = 255

local function IsSecret(v)
	return issecretvalue ~= nil and issecretvalue(v) == true
end

local function IsText(v)
	return not IsSecret(v) and type(v) == "string"
end

local function IsTable(v)
	return not IsSecret(v) and type(v) == "table"
end

------------------------------------------------
-- AD-38 §9.2: handler registry, [kind] = function(team, env, from, dist)
------------------------------------------------
-- Every handler runs with the envelope's team as the execution context. Other modules add their kinds (or wrap
-- these) by assigning into the table at load time. A kind without a handler is dropped.
Shell.HANDLERS = Shell.HANDLERS or {}
local HANDLERS = Shell.HANDLERS

-- AD-41 §2.2: kinds that may arrive for a team I am not an active member of, [kind] = function(env, from, dist).
-- They run without a team or a context, so each one validates everything itself.
Shell.PREMEMBER = Shell.PREMEMBER or {}

------------------------------------------------
-- AD-38 §9.3: officer-direct acceptance
------------------------------------------------
-- AD-38 §15 MF-3 / MF-3b, AD-41 §2.2: a pin (cutoff, transfer or decision) names a sequence number, so its author
-- could still sign a different op for a settled slot. true if op, sent by its own author, is such an op and the author
-- is not a current officer: at or below the highest pin, or for a slot already holding another op. A first op for an
-- empty, unpinned slot passes, because quarantine needs it.
local function RewritesRevoked(team, author, op)
	if PRM.Trust:IsOfficerNow(team, author) then return false end
	local pins = PRM.Trust:PinsOf(team, author)
	local s = op.s
	if #pins == 0 or IsSecret(s) or type(s) ~= "number" then return false end

	local settled = 0
	for _, pin in ipairs(pins) do
		settled = math.max(settled, pin.s)
	end
	if s <= settled then return true end

	local have = team.log and team.log[author] and team.log[author][s]
	if not have then return false end
	local h = op.h
	return IsSecret(h) or have.h ~= h
end

-- An author delivers their own op; anyone else's only counts when a current officer relays it. A revoked author's
-- ops for settled slots are taken from a relay only. Whether the author was allowed to write it is Trust:Classify's
-- question.
HANDLERS.OP = function(team, env, from)
	local op = env.d
	local author = op.a
	if not IsText(author) then return false end
	local via
	if from ~= author then
		if not PRM.Trust:IsOfficerNow(team, from) then
			PRM:Trace("shell: op relayed by a non-officer dropped")
			return false
		end
		via = from
	elseif RewritesRevoked(team, author, op) then
		PRM:Trace("shell: op for a settled slot sent by its revoked author dropped")
		return false
	end
	local result, why = PRM.Ops:Ingest(env.t, op, via)
	if result == "invalid" then PRM:Trace("shell: op refused (%s)", tostring(why)) end
	return result ~= "invalid"
end

-- Officers only. The ops are hash-checked a slice at a time.
HANDLERS.BATCH = function(team, env, from)
	if not PRM.Trust:IsOfficerNow(team, from) then
		PRM:Trace("shell: batch from a non-officer dropped")
		return false
	end
	local d = env.d
	if not IsTable(d.ops) then return false end
	if not IsSecret(d.more) and d.more == true then PRM.Trust:NoteMorePage(env.t) end
	PRM.Ops:ScheduleIngest(env.t, d.ops, from)
	return true
end

-- Who may deliver an entry is decided against the roles held before any of this message is applied. A former Creator
-- delivers only their own entries (AD-41 §1.5).
HANDLERS.ROLES = function(team, env, from)
	local chain = env.d.chain
	if not IsTable(chain) then return false end
	local officer = PRM.Trust:MayRelayRoles(team, from)
	local accepted = {}
	for _, rop in pairs(chain) do
		if IsTable(rop) and (officer or (IsText(rop.a) and rop.a == from)) then accepted[#accepted + 1] = rop end
	end
	if #accepted == 0 then return false end
	return PRM.Trust:IngestRolesChain(team, accepted, from) > 0
end

------------------------------------------------
-- AD-38 §9.4: live replay
------------------------------------------------
local function IsChatLine(x)
	return IsText(x) and #x <= MAX_CHAT
end

-- [lk] = { payload check, replay through the existing Guild Mode handler }
local LIVE = {
	CMD = { IsText, function(obj, from) CommDKP:CommandReceived(obj, from) end },
	RAIDTIME = { IsText, function(obj, from) CommDKP:RaidTimeReceived(obj, from) end },
	BIDSHARE = { IsTable, function(obj) CommDKP:BidShareReceived(obj) end },
	BOSSLOOT = { IsTable, function(obj) CommDKP:BossLootReceived(obj) end },
	BID = { IsText, function(obj, from, dist) CommDKP:BidderReceived(obj, from, dist) end },
	ZSUMBANK = { function(x) return IsTable(x) and not IsSecret(x.balance) and type(x.balance) == "number" end,
		function(obj) CommDKP:ZSumBankReceived(obj) end },
	MSG = { IsChatLine, function(obj) CommDKP:Print(obj.Data) end },
}
Shell.LIVE = LIVE                                             -- AD-42 §2.9: later modules add their live codes

-- Anyone in the group may bid; everything else drives other clients and needs a current officer.
local function MayReplay(team, lk, from, dist)
	if lk ~= "BID" then return PRM.Trust:IsOfficerNow(team, from) end
	if dist == "WHISPER" then return CommDKP:IsPlayerInGroup(from) == true end
	return true                                                -- the server limits RAID / PARTY to the group
end

HANDLERS.LIVE = function(team, env, from, dist)
	-- live traffic belongs to the raid being run: nothing is replayed for a team that is not the active one
	if not PRM:SameContext(PRM:TeamContext(env.t), PRM:GetActiveContext()) then return false end
	local lk, x = env.d.lk, env.d.x
	local entry = IsText(lk) and rawget(LIVE, lk)
	if not entry then return false end
	if not MayReplay(team, lk, from, dist) then
		PRM:Trace("shell: live %s from an unauthorized sender dropped", lk)
		return false
	end
	if not entry[1](x) then
		PRM:Trace("shell: live %s with a bad payload dropped", lk)
		return false
	end
	local obj = { Data = x, CurrentTeam = "0", TargetTeam = "0" }
	return (xpcall(function() entry[2](obj, from, dist) end, geterrorhandler()))
end

------------------------------------------------
-- AD-38 §9.1: receive pipeline
------------------------------------------------
local function ValidEnvelope(prefix, env)
	if not IsTable(env) then return false end
	local v, teamId, kind, rv = env.v, env.t, env.k, env.rv
	if IsSecret(v) or v ~= ENVELOPE_VERSION then return false end
	if not (IsText(teamId) and PRM.Store.IsValidTeamId(teamId)) then return false end
	if not (IsText(kind) and rawget(PRM.Wire.KINDS, kind) == prefix) then return false end
	if IsSecret(rv) or type(rv) ~= "number" or rv ~= floor(rv) or rv < 1 or rv > MAX_INT then return false end
	return IsTable(env.d)                                      -- other fields, `sig` included, are ignored
end

-- The team, if I am an active member of it.
local function MyTeam(teamId)
	local team = PRM.Store:GetTeam(teamId)
	if not (team and type(team.meta) == "table" and type(team.roles) == "table" and type(team.roles.rv) == "number") then
		return nil
	end
	local key = PRM.Store:GetMyCharKey()
	local entry = key and PRM.Store:GetCharEntry(key)
	local membership = entry and entry.member and entry.member[teamId]
	if not (membership and membership.state == "active") then return nil end
	return team
end

-- Kinds that earn no presence here: a join request comes from a non-member, and the HB, PULL and PULLR handlers
-- note the sender only after checking them (AD-70 §4.4). An invite or its ack proves delivery only (AD-71 D-71.11).
local SILENT = { JOINREQ = true, HB = true, PULL = true, PULLR = true, INVITE = true, INVACK = true }

-- A decoded envelope from the channel sender. true if a handler was run.
function Shell:OnMessage(prefix, env, sender, dist)
	if IsSecret(prefix) or IsSecret(env) or IsSecret(sender) or IsSecret(dist) then return false end
	if PRM.Store.readOnly or not (dist and PRM.Wire.GROUP_DIST[dist]) then return false end
	local from = PRM.Wire.Sender(sender)
	if not from or CommDKP:IsSelf(from) then return false end
	if not ValidEnvelope(prefix, env) then
		PRM:Trace("shell: %s envelope refused", tostring(prefix))
		return false
	end
	-- AD-75 §4.2 / §6.3 Gate 3: a read-only team hears nothing. Before MyTeam, PREMEMBER and NoteHeard.
	if PRM.Store:IsTeamReadOnly(env.t) then return false end
	local team = MyTeam(env.t)
	if not team then
		local pre = rawget(self.PREMEMBER, env.k)
		if pre then xpcall(function() pre(env, from, dist) end, geterrorhandler()) end
		return false
	end

	if not SILENT[env.k] then PRM.Trust:NoteHeard(env.t, from) end
	if env.rv > team.roles.rv then PRM.Trust:NoteRolesBehind(env.t, env.rv) end

	local handler = rawget(self.HANDLERS, env.k)
	local ctx = handler and PRM:TeamContext(env.t)
	if not ctx then return false end
	PRM:WithContext(ctx, handler, team, env, from, dist)       -- UI calls for a non-active team become dirty marks
	return true
end

-- Entry from Wire:OnReceive, which has already checked for secrets, the size and the distribution.
function Shell:OnReceive(prefix, msg, dist, sender)
	if IsSecret(msg) or IsSecret(sender) then return false end
	local env = PRM.Wire:Decode(msg)
	if not env then
		PRM:Trace("shell: %s message does not decode", tostring(prefix))
		return false
	end
	return self:OnMessage(prefix, env, sender, dist)
end
