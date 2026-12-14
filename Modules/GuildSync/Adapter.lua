if select(2, ...).AbortLoadForMigration then return end
--[[
	GuildSync adapter (AD-46 §13.1-13.3, §13.5, chunk 46D): hooks the legacy send/receive path,
	dual-writes officer mutations into the journal, dedupes both arrival orders, and applies verified
	journal ops through the existing *Received handlers.
	Later chunks add: RecordSettingsDiff + commit listener (46G), ScheduleBase/AdoptBase (46H), MaybeImport (46I);
	every call into those is guarded so this file works on its own.
	Never call SendAddonMessage* here; the journal broadcast goes through GS.Engine (CommGate).
--]]

local _, core = ...
local CommDKP = core.CommDKP
CommDKP.GuildSync = CommDKP.GuildSync or {}
local GS = CommDKP.GuildSync
GS.Adapter = GS.Adapter or {}
local A = GS.Adapter

local SEP = "\31"

A.MAP = {
	CommDKPDKPDist = "AWARD", CommDKPDecay = "DECAY", CommDKPLootDist = "LOOT", CommDKPDelSync = "DEL_HIST",
	CommDKPDelLoot = "DEL_LOOT", CommDKPAddUsers = "ROSTER_ADD", CommDKPDelUsers = "ROSTER_DEL",
	CommDKPSetPrice = "PRICE", CommDKPTeams = "TEAMS",
}
A.SETTINGS_PREFIX = { CommDKPDKPModes = "modes", CommDKPMinBid = "min", CommDKPMaxBid = "max" }

-- kind -> legacy handler name (comm.lua)
A.HANDLER = {
	AWARD = "DKPDistReceived", DECAY = "DKPDecayReceived", LOOT = "LootDistReceived",
	DEL_HIST = "DelSyncReceived", DEL_LOOT = "DelLootReceived",
	ROSTER_ADD = "AddUsersReceived", ROSTER_DEL = "DelUsersReceived",
	SET_MODES = "DKPModesReceived", SET_MIN = "MinBidReceived", SET_MAX = "MaxbidReceived",
	PRICE = "SetPriceReceived", PRICES = "MinBidReceived", TEAMS = "TeamsReceived",
}

-- Index-keyed kinds and the legacy table that holds their rows (full-table dedupe fallback).
local INDEX_TABLE = { AWARD = "DKPHistory", DECAY = "DKPHistory", DEL_HIST = "DKPHistory", LOOT = "Loot", DEL_LOOT = "Loot" }
local BULK_PREFIX = { CommDKPAllTabs = true, CommDKPMerge = true, CommDKPPreBroad = true }

A.digests = A.digests or {}
A.inbound = A.inbound or {}
A.importQ = A.importQ or {}
A.importCancel = A.importCancel or {}
A.lastOwn = A.lastOwn or {}
A.lastNotice = A.lastNotice or {}
A.lastBulkAt = A.lastBulkAt or 0
A.applying = false

local function Trace(fmt, ...)
	local PRM = CommDKP.PRM
	if PRM and PRM.Trace then PRM:Trace(fmt, ...) end
end

local function C()
	return GS.Engine and GS.Engine.C or {}
end

local function Copy(v)
	return GS.Journal.Copy(v)
end

------------------------------------------------
-- §13.3 dedupe
------------------------------------------------
-- Returns key, info. info = { kind, ct, index } for index keys (full-table fallback), nil otherwise.
function A:DedupeKey(k, x)
	if type(x) ~= "table" then return nil end
	local H = CommDKP.PRM and CommDKP.PRM.Hash
	if INDEX_TABLE[k] then
		local d = x.d
		if type(d) ~= "table" or d.index == nil or x.ct == nil then return nil end
		return "i:" .. tostring(x.ct) .. SEP .. tostring(d.index), { kind = k, ct = tostring(x.ct), index = d.index }
	end
	if not H then return nil end
	local payload = x.d
	if payload == nil then payload = x.tl end
	if payload == nil then return nil end
	local t
	if k == "TEAMS" then t = "*"
	elseif k == "ROSTER_ADD" then t = tostring(x.tt or x.ct)
	else t = tostring(x.ct) end
	return "d:" .. H.H64(k .. SEP .. t .. SEP .. H.CanonicalEncode(payload))
end

-- Builds the same key from a legacy envelope (CurrentTeam/TargetTeam/Data/Teams).
function A:KeyFromLegacy(k, obj)
	if type(obj) ~= "table" then return nil end
	local ct = obj.CurrentTeam ~= nil and tostring(obj.CurrentTeam) or nil
	local tt = obj.TargetTeam ~= nil and tostring(obj.TargetTeam) or ct
	local x = { ct = ct, tt = tt }
	if k == "TEAMS" then x.tl = obj.Teams else x.d = obj.Data end
	return self:DedupeKey(k, x)
end

local function IndexSeenInTable(info)
	local name = INDEX_TABLE[info.kind]
	local src = name == "Loot" and CommDKP_Loot or CommDKP_DKPHistory
	if type(src) ~= "table" then return false end
	local ok, tbl = pcall(CommDKP.GetTable, CommDKP, src, true, info.ct)
	if not ok or type(tbl) ~= "table" then return false end
	return type(CommDKP:Table_Search(tbl, info.index, "index")) == "table"    -- whole table, not the newest 100 rows (Table_Search returns a non-empty table on a hit, false on a miss, never nil)
end

function A:Seen(key, info)
	if type(key) ~= "string" then return false end
	if key:sub(1, 2) == "i:" then
		if info and GS.Journal:HasIndex(info.ct, info.index) then return true end
		return info ~= nil and IndexSeenInTable(info)
	end
	local at = self.digests[key]
	if not at then return false end
	if GetTime() - at <= (C().DIGEST_WINDOW or 120) then return true end
	self.digests[key] = nil
	return false
end

function A:Mark(key, info)
	if type(key) ~= "string" then return end
	if key:sub(1, 2) == "i:" then
		if info then GS.Journal:MarkIndex(info.ct, info.index) end
		return
	end
	self.digests[key] = GetTime()
end

-- Marks the dedupe key of a journal op (author side and apply side).
function A:MarkKey(op)
	local k = op.k == "IMPORT" and op.x.ik or op.k
	local key, info = self:DedupeKey(k, op.x)
	if key then self:Mark(key, info) end
	return key
end

------------------------------------------------
-- AD-74 §2 (CDKP-070): Static / Zero Sum Static StoreBids rows carry x.d.dkp = { {bidder, dkp}, ... }, which the
-- shipped validator rejects ("amount": dkp is an AMOUNT_KEY). On the wire the list travels as x.d.dkplist, sorted,
-- capped and size-fitted; the apply seam maps it back so CommDKP_Loot keeps its dkp = {...} shape.
------------------------------------------------
A.LOOT_LIST_KEY = "dkplist"
A.LOOT_LIST_MAX = 80
A.LOOT_FIT_MAX = GS.MAX_OP or 2000

-- AD-74 §4.3: deep copy + total order (value desc, bidder asc, spec asc), capped at LOOT_LIST_MAX.
local function SortedCopy(list)
	local out = {}
	for _, e in ipairs(list) do
		if type(e) == "table" then out[#out + 1] = Copy(e) end
	end
	table.sort(out, function(a, b)
		local va, vb = tonumber(a.dkp) or 0, tonumber(b.dkp) or 0
		if va ~= vb then return va > vb end
		local ba, bb = tostring(a.bidder), tostring(b.bidder)
		if ba ~= bb then return ba < bb end
		return tostring(a.spec) < tostring(b.spec)
	end)
	for i = #out, A.LOOT_LIST_MAX + 1, -1 do out[i] = nil end
	return out
end

-- AD-74 §4.4: largest prefix of list whose print-safe OP envelope fits A.LOOT_FIT_MAX; nil when 0 entries fit.
local function FitList(k, x, list)
	if #list == 0 then return nil end
	local LS = LibStub
	local Ser = LS and LS("AceSerializer-3.0", true)
	local LD = LS and LS("LibDeflate", true)
	if not (Ser and LD) then return list end
	local budget = A.LOOT_FIT_MAX - 48     -- slack: the real hash / ts bytes deflate slightly differently from the placeholders
	local PRM = CommDKP.PRM
	local me = PRM and PRM.Store and PRM.Store.CanonicalName(CommDKP:GetPlayerName()) or ""
	local d = x.d
	local function probe(n)
		local saved = d[A.LOOT_LIST_KEY]
		local part
		if n > 0 then
			part = {}
			for i = 1, n do part[i] = list[i] end
		end
		d[A.LOOT_LIST_KEY] = part
		-- Header placeholders are worst-case LENGTH and high-entropy (real hashes are incompressible; "ffff..." deflates to almost nothing
		-- and under-counted the real op by up to ~40 print-safe bytes).
		local env = { v = 1, g = "9e3779b9", k = "OP", d = { op = {
			a = me, c = me .. "#c2b2", s = 2147483647, p = "7f4a7c15d1b54a32", h = "c2b2ae3d27d4eb4f",
			L = 2147483647, ts = 2147483647, e = 2147483647, k = k, t = x.ct or "*", x = x } } }
		local ok, size = pcall(function()
			return #LD:EncodeForPrint(LD:CompressDeflate(Ser:Serialize(env), { level = 9 }))
		end)
		d[A.LOOT_LIST_KEY] = saved
		return ok and size <= budget
	end
	if probe(#list) then return list end
	if not probe(0) then return nil end
	local lo, hi = 0, #list - 1           -- lo is known-good
	while lo < hi do
		local mid = math.floor((lo + hi + 1) / 2)
		if probe(mid) then lo = mid else hi = mid - 1 end
	end
	if lo == 0 then return nil end
	for i = #list, lo + 1, -1 do list[i] = nil end
	return list
end

-- AD-74 §2.2: x must be the caller's own copy (never the local row, never op.x). Identity unless k is LOOT/DEL_LOOT
-- and x.d.dkp is a table (such an op cannot pass today's validator, so every other op stays byte-identical).
function A.LootToWire(k, x)
	if k ~= "LOOT" and k ~= "DEL_LOOT" then return x end
	local d = type(x) == "table" and x.d or nil
	if type(d) ~= "table" or type(d.dkp) ~= "table" then return x end
	local list = SortedCopy(d.dkp)
	d.dkp = nil
	d[A.LOOT_LIST_KEY] = nil
	d[A.LOOT_LIST_KEY] = FitList(k, x, list)
	return x
end

-- AD-74 §2.3: apply seam, on the already-copied payload only. Idempotent.
function A.LootFromWire(d)
	if type(d) == "table" and d.dkp == nil and type(d[A.LOOT_LIST_KEY]) == "table" then
		d.dkp, d[A.LOOT_LIST_KEY] = d[A.LOOT_LIST_KEY], nil
	end
	return d
end

-- AD-74 §2.2.1: J:Author with a deterministic final fallback (journal the bare row without the list).
local FIT_WHY = { size = true, nodes = true, depth = true, string = true }
local function AuthorLoot(k, t, x)
	local J = GS.Journal
	local op, why, text = J:Author(k, t, x)
	if not op and FIT_WHY[why] and type(x.d) == "table" and x.d[A.LOOT_LIST_KEY] ~= nil then
		x.d[A.LOOT_LIST_KEY] = nil
		Trace("gsync: %s bid list dropped (%s)", tostring(k), tostring(why))
		op, why, text = J:Author(k, t, x)
	end
	return op, why, text
end

------------------------------------------------
-- §13.2 author side (dual-write)
------------------------------------------------
function A:OnLegacySend(prefix, data, target, targetTeam)
	local PRM = CommDKP.PRM
	if PRM and PRM.routing then return end
	local J = GS.Journal
	if not (IsInGuild and IsInGuild() and core.IsOfficer == true and J:Ready() and target == nil) then return end
	local ct = tostring(CommDKP:GetCurrentTeamIndex())
	local tt = tostring(targetTeam or ct)
	if prefix == "CommDKPAllTabs" then
		if self.ScheduleBase then self:ScheduleBase("fullbroadcast", 30) end
		return
	end
	if self.SETTINGS_PREFIX[prefix] then
		if self.RecordSettingsDiff then
			self:RecordSettingsDiff{ scope = "guild", source = "broadcast", force = true,
				tables = { [self.SETTINGS_PREFIX[prefix]] = true },
				items = (prefix ~= "CommDKPDKPModes") and type(data) == "table" and data[2] or nil }
		end
		return
	end
	local k = self.MAP[prefix]
	if not k then return end
	local x = { d = Copy(data), ct = ct, tt = tt }
	if k == "TEAMS" then
		x.tl = Copy(CommDKP:GetTable(CommDKP_DB, false).teams)
		x.d = nil
	end
	local t = (k == "TEAMS") and "*" or ((k == "ROSTER_ADD") and tt or ct)
	local op, why
	if k == "LOOT" or k == "DEL_LOOT" then
		op, why = AuthorLoot(k, t, A.LootToWire(k, x))     -- AD-74
	else
		op, why = J:Author(k, t, x)
	end
	if not op then
		local L = core.L
		local fmt = L and rawget(L, "GSYNC_NOTRECORDED") or "Guild Sync: %s was not recorded (%s)."
		CommDKP:Print(fmt:format(k, tostring(why)))     -- the legacy push already went out
		return
	end
	self:MarkKey(op)
	local E = GS.Engine
	if E and E.BroadcastOp then E:BroadcastOp(op) end
	if E and E.ScheduleHead then E:ScheduleHead("authored") end
end

local function CanonName(name)
	local PRM = CommDKP.PRM
	return PRM and PRM.Store and PRM.Store.CanonicalName(name) or nil
end

-- A sender is a GuildSync peer iff it has sent us a valid CDKPF-GSync HEAD for this guild (a v1.2.0 client cannot).
-- Deliberately NOT gated on peer.b >= GS.MIN_BUILD: dev builds report 10200 until the release bump (R-46T3-1).
function A:IsGSyncPeer(name)
	local E = GS.Engine
	local canon = CanonName(name)
	return canon ~= nil and E ~= nil and E.peers ~= nil and E.peers[canon] ~= nil
end

local SETTINGS_KINDS = { SET_MODES = true, SET_MIN = true, SET_MAX = true }

------------------------------------------------
-- §13.1 wrappers (installed once)
------------------------------------------------
local function InstallWrappers()
	if A.installed then return end
	A.installed = true
	local Sync = CommDKP.Sync

	if type(Sync.SendData) == "function" then
		local orig = Sync.SendData
		Sync.SendData = function(self, prefix, data, target, targetTeam, prio)
			local r = orig(self, prefix, data, target, targetTeam, prio)
			local ok, err = pcall(A.OnLegacySend, A, prefix, data, target, targetTeam)
			if not ok then geterrorhandler()(err) end
			return r
		end
	end

	if type(Sync.OnCommReceived) == "function" then
		local orig = Sync.OnCommReceived
		Sync.OnCommReceived = function(self, prefix, message, distribution, sender)
			local inbound = A.inbound
			inbound[#inbound + 1] = { prefix = prefix, sender = sender }
			if BULK_PREFIX[prefix] then A.lastBulkAt = GetTime() end
			local ok, err = xpcall(function() return orig(self, prefix, message, distribution, sender) end, function(e) return e end)
			inbound[#inbound] = nil
			if not ok then error(err, 0) end
		end
	end

	for kind, name in pairs(A.HANDLER) do
		if kind ~= "PRICES" then
			local orig = CommDKP[name]
			if type(orig) == "function" then
				CommDKP[name] = function(self, obj, ...)
					if not A.applying and SETTINGS_KINDS[kind] then
						local ib = A.inbound[#A.inbound]
						if ib and A.SETTINGS_PREFIX[ib.prefix] and GS.Journal:Ready() and A:IsGSyncPeer(ib.sender) then
							Trace("gsync: ignored legacy %s push from GuildSync peer", kind)
							return
						end
						-- AD-68 D-68.5: drop a stale legacy settings push, then re-assert the current winner
						if ib and A.SETTINGS_PREFIX[ib.prefix] and GS.Journal:Ready() then
							local g = A.SETTINGS_PREFIX[ib.prefix]
							local cur = A.NormalizeLegacy(g, type(obj) == "table" and obj.Data or nil)
							if cur and A:KnownStale(g, cur) then
								Trace("gsync: dropped stale legacy %s push from %s", kind, tostring(ib.sender))
								A:ScheduleHeal(g)
								return
							end
						end
					end
					local key, info
					if not A.applying then
						key, info = A:KeyFromLegacy(kind, obj)
						if key and A:Seen(key, info) then
							Trace("gsync: dup %s", kind)
							return
						end
					end
					local r = orig(self, obj, ...)
					if key then A:Mark(key, info) end
					if not A.applying and A.MaybeImport then
						A:MaybeImport(kind, obj, A.inbound[#A.inbound])
					end
					return r
				end
			end
		end
	end
end
InstallWrappers()

------------------------------------------------
-- §13.5 receiver side
------------------------------------------------
local reported = {}

local function GroupName(g)
	local L = core.L
	return L and rawget(L, "GSYNC_GRP_" .. g:upper()) or g
end

-- Tells an officer whose very recent edit of group g just lost; at most once per group per 60 s.
function A:LoserNotice(g, op)
	if core.IsOfficer ~= true then return end
	local own = self.lastOwn[g]
	if not own or own.L < op.L - 50 or GetTime() - own.at > 60 then return end
	local last = self.lastNotice[g]
	if last and GetTime() - last < 60 then return end
	self.lastNotice[g] = GetTime()
	local L = core.L
	local fmt = L and rawget(L, "GSYNC_LWW_LOST") or "Guild Sync: your %s change was superseded by %s."
	CommDKP:Print(fmt:format(GroupName(g), tostring(op.a)))
end

local function ItemId(group, team, v, k)
	if type(v) ~= "table" then return nil end
	local id
	if group == "min" then id = v.itemID or (type(k) == "string" and k or nil) else id = v.item end
	if id == nil then return nil end
	return "p" .. group .. ":" .. tostring(team) .. SEP .. tostring(id)
end

-- PRICES: x.d = { { team, items }, ... } (legacy data[2] shape). Drops items losing per-item LWW; returns kept count.
local function FilterPrices(op)
	local J = GS.Journal
	local group = op.x.g
	local kept, groups = 0, {}
	local list = type(op.x.d) == "table" and op.x.d or {}
	for _, info in ipairs(list) do
		local team = type(info) == "table" and info[1] or nil
		local items = type(info) == "table" and info[2] or nil
		if team ~= nil and type(items) == "table" then
			local out = {}
			for k, v in pairs(items) do
				local gid = ItemId(group, team, v, k)
				if gid and J:LWWBeats(gid, op) then
					out[k] = v
					groups[#groups + 1] = { gid, v }
					kept = kept + 1
				end
			end
			info[2] = out
		end
	end
	return kept, groups
end

local function FilterRoster(op)
	local J = GS.Journal
	local team = op.k == "ROSTER_ADD" and (op.x.tt or op.x.ct) or op.x.ct
	local out, groups = {}, {}
	for _, row in ipairs(type(op.x.d) == "table" and op.x.d or {}) do
		local player = type(row) == "table" and row.player or nil
		if type(player) == "string" then
			local gid = "r:" .. tostring(team) .. SEP .. player
			if J:LWWBeats(gid, op) then
				out[#out + 1] = row
				groups[#groups + 1] = gid
			end
		end
	end
	return out, groups
end

local function ApplyOne(op)
	local J = GS.Journal
	if J:IsApplied(op) then return end
	J:Observe(op.L)
	local k = op.k == "IMPORT" and op.x.ik or op.k
	if op.k == "BASE" then
		local adopted = J.AdoptBase and J:AdoptBase(op)
		J:MarkApplied(op)
		if adopted then A:CheckBase(op) end
		return
	end
	local key, info = A:DedupeKey(k, op.x)
	local isSetting = (k == "SET_MODES" or k == "SET_MIN" or k == "SET_MAX")
	if key then A.importCancel[key] = true end          -- a verified op cancels a pending D-7 IMPORT with this key
	if key and not isSetting and A:Seen(key, info) then   -- settings: LWW is the only dedupe (R-46T3-1)
		J:MarkApplied(op)                                -- the legacy push already applied it
		return
	end
	local handlerName = A.HANDLER[k]
	local handler = handlerName and CommDKP[handlerName]
	if type(handler) ~= "function" then
		J:MarkApplied(op)
		return
	end
	local x = op.x
	local obj = { CurrentTeam = x.ct, TargetTeam = x.tt, Teams = Copy(x.tl), Data = Copy(x.d) }
	if k == "LOOT" or k == "DEL_LOOT" then A.LootFromWire(obj.Data) end     -- AD-74 §2.3: on the copy only
	local extra
	local lwwSet = {}                                    -- { group, value } applied after the handler ran
	if op.k == "IMPORT" and isSetting then               -- AD-68 D-68.5: suppress a stale IMPORT's effect (op stays in the log)
		local g = k == "SET_MODES" and "modes" or (k == "SET_MIN" and "min" or "max")
		if A:KnownStale(g, x.d, op) then
			Trace("gsync: dropped stale IMPORT %s", k)
			J:MarkApplied(op)
			A:ScheduleHeal(g)
			return
		end
	end
	if k == "SET_MODES" then
		if not J:LWWBeats("modes", op) then J:MarkApplied(op); return end
		if type(obj.Data) == "table" and type(obj.Data[1]) == "table" then
			obj.Data[1].ZeroSumBank = Copy(core.DB and core.DB.modes and core.DB.modes.ZeroSumBank)   -- live state is never replaced
		end
		A:LoserNotice("modes", op)
		lwwSet[1] = { "modes", x.d }
	elseif k == "SET_MIN" or k == "SET_MAX" then
		local g = k == "SET_MIN" and "min" or "max"
		if not J:LWWBeats(g, op) then J:MarkApplied(op); return end
		A:LoserNotice(g, op)
		extra = true
		lwwSet[1] = { g, x.d }
	elseif k == "PRICES" then
		local g = x.g
		handler = CommDKP[g == "max" and "MaxbidReceived" or "MinBidReceived"]
		local kept, groups = FilterPrices({ x = { g = g, d = obj.Data }, L = op.L, c = op.c, s = op.s })
		if kept == 0 or type(handler) ~= "function" then J:MarkApplied(op); return end
		local slots = core.DB and core.DB[g == "max" and "MaxBidBySlot" or "MinBidBySlot"]
		obj.Data = { Copy(slots) or {}, obj.Data }
		for _, g2 in ipairs(groups) do lwwSet[#lwwSet + 1] = { g2[1], g2[2] } end     -- per-item value: PriceChanges sees it unchanged
		extra = true
	elseif k == "PRICE" then
		local link = type(obj.Data) == "table" and obj.Data.link
		local id = link and select(5, CommDKP:ParseItemLink(link)) or (type(obj.Data) == "table" and obj.Data.itemID)
		if id ~= nil then
			local gid = "pmin:" .. tostring(x.ct) .. SEP .. tostring(id)
			if not J:LWWBeats(gid, op) then J:MarkApplied(op); return end
			lwwSet[1] = { gid, nil }
		end
	elseif k == "TEAMS" then
		if not J:LWWBeats("teams", op) then J:MarkApplied(op); return end
		lwwSet[1] = { "teams", x.tl }
	elseif k == "ROSTER_ADD" or k == "ROSTER_DEL" then
		local rows, groups = FilterRoster({ k = k, x = { d = obj.Data, ct = x.ct, tt = x.tt }, L = op.L, c = op.c, s = op.s })
		if #rows == 0 then J:MarkApplied(op); return end
		obj.Data = rows
		for _, gid in ipairs(groups) do lwwSet[#lwwSet + 1] = { gid, nil } end
	end

	A.applying = true
	local ok, err = xpcall(function()
		if k == "ROSTER_ADD" or k == "ROSTER_DEL" then
			return handler(CommDKP, obj, op.a)
		elseif extra then
			return handler(CommDKP, obj, true)
		end
		return handler(CommDKP, obj)
	end, geterrorhandler())
	A.applying = false
	if k == "SET_MODES" or k == "SET_MIN" or k == "SET_MAX" or k == "PRICE" or k == "PRICES" then
		if CommDKP.EnforceLockedBaselines then pcall(CommDKP.EnforceLockedBaselines, CommDKP) end
	end
	if not ok and not reported[k] then
		reported[k] = true
		Trace("gsync: apply %s failed: %s", tostring(k), tostring(err))
	end
	for _, e in ipairs(lwwSet) do J:SetLWW(e[1], op, e[2]) end
	if key then A:Mark(key, info) end
	J:MarkApplied(op)
end

-- list: verified ops. Applied in (L, c, s) order, APPLY_SLICE per frame.
function A:ApplyVerified(list)
	if type(list) ~= "table" or #list == 0 then return end
	local ops = {}
	for i, op in ipairs(list) do ops[i] = op end
	table.sort(ops, function(a, b)
		if a.L ~= b.L then return a.L < b.L end
		if a.c ~= b.c then return a.c < b.c end
		return a.s < b.s
	end)
	local slice = C().APPLY_SLICE or 25
	local i = 1
	A.applyPending = (A.applyPending or 0) + #ops      -- R-46R-1 M-3: read by Engine:State priority 3
	local step
	step = GS.GM(function()
		local last = math.min(i + slice - 1, #ops)
		for n = i, last do
			local ok, err = pcall(ApplyOne, ops[n])
			if not ok then
				A.applying = false
				pcall(GS.Journal.MarkApplied, GS.Journal, ops[n])
				Trace("gsync: ApplyOne failed: %s", tostring(err))
			end
		end
		A.applyPending = math.max(0, (A.applyPending or 0) - (last - i + 1))
		i = last + 1
		if i <= #ops then C_Timer.After(0, step) end
	end)
	C_Timer.After(0, step)
end

------------------------------------------------
-- §13.4 settings diff (chunk 46G) and the AD-47 commit seam
------------------------------------------------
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

local function StripModes(m)
	local out = {}
	if type(m) ~= "table" then return out end
	for k, v in pairs(m) do
		if k ~= "ZeroSumBank" and not (type(k) == "string" and k:sub(1, 1) == "_") then out[k] = Copy(v) end
	end
	return out
end

------------------------------------------------
-- AD-68 (CDKP-063): known-stale guard (D-68.5), heal (D-68.6), publish gate (D-68.4)
------------------------------------------------
-- Leaf-wise compare over the keys both sides carry (an older client's table may lack newer keys).
local function SubsetSame(p, o)
	if type(p) ~= "table" or type(o) ~= "table" then
		if p == o then return true end
		local n = tonumber(p)
		return n ~= nil and n == tonumber(o)
	end
	for k, v in pairs(p) do
		if o[k] ~= nil and not SubsetSame(v, o[k]) then return false end
	end
	return true
end

function A.NormalizeLegacy(g, d)
	if type(d) ~= "table" or type(d[1]) ~= "table" then return nil end
	if g == "modes" then return { StripModes(d[1]), Copy(d[2]), Copy(d[3]) } end
	return { Copy(d[1]), {} }
end

local SET_KIND_OF = { modes = "SET_MODES", min = "SET_MIN", max = "SET_MAX" }
local function Before(a, e)
	if a.L ~= e.L then return a.L < e.L end
	if a.c ~= e.c then return a.c < e.c end
	return a.s < e.s
end

-- true iff cur differs from the current winner of g and equals (on shared leaves) a superseded journaled value of g.
function A:KnownStale(g, cur, self_op)
	local st = GS.Journal:Get()
	local e = st and type(st.lww) == "table" and st.lww[g]
	if type(e) ~= "table" or e.v == nil or type(cur) ~= "table" or type(st.log) ~= "table" then return false end
	if SubsetSame(cur, e.v) and SubsetSame(e.v, cur) then return false end
	local K = SET_KIND_OF[g]
	local q = st.q or {}
	for c, ch in pairs(st.log) do
		if type(ch) == "table" then
			for s, op in pairs(ch) do
				if type(op) == "table" and type(op.x) == "table" and op ~= self_op
					and (op.k == K or (op.k == "IMPORT" and op.x.ik == K))
					and q[c .. "\31" .. s] == nil and Before(op, e)
					and SubsetSame(cur, op.x.d) and SubsetSame(op.x.d, cur) then
					return true
				end
			end
		end
	end
	return false
end

-- Heal: re-assert the current winner of g once, after the D-7 jitter, unless g moved meanwhile.
A.healTok = A.healTok or {}
function A:ScheduleHeal(g)
	local PRM = CommDKP.PRM
	if core.IsOfficer ~= true or (PRM and PRM.routing) or not GS.Journal:Ready() then return end
	local st = GS.Journal:Get()
	local e = st and st.lww and st.lww[g]
	if type(e) ~= "table" then return end
	local tok = (self.healTok[g] or 0) + 1
	self.healTok[g] = tok
	local L0, c0, s0 = e.L, e.c, e.s
	local lo, hi = C().IMPORT_JITTER_MIN or 8, C().IMPORT_JITTER_MAX or 14
	C_Timer.After(lo + math.random() * (hi - lo), GS.GM(function()
		if A.healTok[g] ~= tok then return end
		local st2 = GS.Journal:Get()
		local e2 = st2 and st2.lww and st2.lww[g]
		if not (type(e2) == "table" and e2.L == L0 and e2.c == c0 and e2.s == s0) then return end   -- someone moved g
		local db = core.DB or {}
		if g == "modes" then
			CommDKP.Sync:SendData("CommDKPDKPModes", { db.modes, db.DKPBonus, db.raiders })
		else
			CommDKP.Sync:SendData(g == "min" and "CommDKPMinBid" or "CommDKPMaxBid", CommDKP:BuildBidBroadcastData(g))
		end
		Trace("gsync: healed %s", g)
	end))
end

-- Publish gate. kind = "save" | "broadcast". Returns true, or false, reasonKey, arg.
local PUB_PEER_WINDOW = 120
function A:CanPublishSettings(kind)
	local PRM = CommDKP.PRM
	if PRM and PRM.routing then return true end
	local inGuild = IsInGuild and IsInGuild()
	if kind == "broadcast" and not inGuild then return false, "GSYNC_PUB_NOGUILD" end
	if not CommDKP:CanManage("settings.edit") then return false, "GSYNC_PUB_NOTOFFICER" end
	if inGuild and not GS.Journal:Ready() then return false, "GSYNC_PUB_NOTREADY" end
	if inGuild then
		local E = GS.Engine
		local missing = E and E.Missing and E:Missing() or 0
		if type(missing) == "number" and missing > 0 and E.peers then
			local now = GetTime()
			for _, p in pairs(E.peers) do
				if type(p) == "table" and type(p.at) == "number" and now - p.at <= PUB_PEER_WINDOW then
					return false, "GSYNC_PUB_CATCHUP", missing
				end
			end
		end
	end
	if type(A.applyPending) == "number" and A.applyPending > 0 then
		return false, "GSYNC_PUB_CATCHUP", A.applyPending
	end
	return true
end

local PUB_FALLBACK = {
	GSYNC_PUB_NOGUILD = "Guild settings were not sent: you are not in a guild.",
	GSYNC_PUB_NOTOFFICER = "Guild settings were not sent: only officers can publish guild settings.",
	GSYNC_PUB_NOTREADY = "Guild settings were not sent: Guild Sync is not ready yet. Try again in a moment.",
	GSYNC_PUB_CATCHUP = "Guild settings were not sent: Guild Sync is still catching up (%d changes behind). Try again shortly.",
}
function CommDKP:CanPublishGuildSettings(kind)
	if not (GS and A.CanPublishSettings) then return true end
	local ok, key, arg = A:CanPublishSettings(kind)
	if ok then return true end
	local L = core.L
	local msg = (L and rawget(L, key)) or PUB_FALLBACK[key] or key
	if arg ~= nil and msg:find("%%d") then msg = msg:format(arg) end
	self:Print(msg)
	return false
end

local function RecordedFail(k, why)
	local L = core.L
	local fmt = L and rawget(L, "GSYNC_NOTRECORDED") or "Guild Sync: %s was not recorded (%s)."
	CommDKP:Print(fmt:format(k, tostring(why)))
end

local function ValueSize(v)
	local H = CommDKP.PRM and CommDKP.PRM.Hash
	local ok, s = pcall(H.CanonicalEncode, v)
	return ok and type(s) == "string" and #s or 256
end

-- Changed price items of group g ("min"|"max") per team vs the per-item LWW value.
-- Returns { { team = "1", items = { { gid, key, v }, ... } }, ... }, items sorted by gid.
local function PriceChanges(g, list, force)
	local st = GS.Journal:Get()
	local lww = st and st.lww or {}
	local teams = {}
	if type(list) ~= "table" then return teams end
	for _, info in ipairs(list) do
		local team = type(info) == "table" and info[1] or nil
		local items = type(info) == "table" and info[2] or nil
		if (type(team) == "string" or type(team) == "number") and type(items) == "table" then
			local ts = tostring(team)
			local rows = {}
			for k, v in pairs(items) do
				local gid = ItemId(g, ts, v, k)
				if gid then
					local key = g == "min" and tostring(v.itemID ~= nil and v.itemID or k) or nil
					local e = lww[gid]
					if force or not (type(e) == "table" and e.v ~= nil and SameValue(v, e.v)) then
						rows[#rows + 1] = { gid = gid, key = key, v = v }
					end
				end
			end
			if #rows > 0 then
				table.sort(rows, function(a, b) return a.gid < b.gid end)
				teams[#teams + 1] = { team = ts, items = rows }
			end
		end
	end
	return teams
end

-- Packs changed items into PRICES ops under the MAX_OP budget. Every items table is built fresh from the
-- sorted rows (contiguous array for max, string-keyed map for min): never a filtered copy of a sparse table.
function A:RecordPrices(g, list, ct, opts)
	local J, E = GS.Journal, GS.Engine
	local teams = PriceChanges(g, list, opts and opts.force)
	if #teams == 0 then return 0 end
	local budget = (C().MAX_OP or 2000) - 700
	local n = 0
	local d, meta, size, count, items, curTeam

	local function Flush()
		if d and count > 0 then
			local op, why = J:Author("PRICES", ct, { g = g, d = d, ct = ct, tt = ct }, { hlc = opts and opts.hlc })
			if not op then
				RecordedFail("PRICES", why)
			else
				for _, r in ipairs(meta) do J:SetLWW(r.gid, op, r.v) end
				if E and E.BroadcastOp then E:BroadcastOp(op) end
				n = n + 1
			end
		end
		d, meta, size, count, items, curTeam = nil, nil, 0, 0, nil, nil
	end
	Flush()

	for _, tm in ipairs(teams) do
		for _, r in ipairs(tm.items) do
			local sz = ValueSize(r.v) + #(r.key or "") + 12
			if count > 0 and size + sz > budget then Flush() end
			if not d then d, meta = {}, {} end
			if curTeam ~= tm.team then
				items = {}
				d[#d + 1] = { tm.team, items }
				curTeam = tm.team
				size = size + 24
			end
			if g == "max" then items[#items + 1] = Copy(r.v) else items[r.key] = Copy(r.v) end
			meta[#meta + 1] = r
			count = count + 1
			size = size + sz
		end
		curTeam = nil          -- the next team opens its own { team, items } entry
	end
	Flush()
	return n
end

-- ev = { scope, source, tables, items }. Idempotent: one op per changed group (nothing changed -> 0 ops).
function A:RecordSettingsDiff(ev)
	ev = type(ev) == "table" and ev or {}
	local J, E = GS.Journal, GS.Engine
	local PRM = CommDKP.PRM
	if not (IsInGuild and IsInGuild() and core.IsOfficer == true and J:Ready() and not (PRM and PRM.routing)) then
		return true, 0
	end
	local t = ev.tables
	local want = {
		modes = t == nil or t.modes or t.DKPBonus or false,
		min = t == nil or t.MinBidBySlot or t.min or false,
		max = t == nil or t.MaxBidBySlot or t.max or false,
	}
	local ct = tostring(CommDKP:GetCurrentTeamIndex())
	local st = J:Get()
	local n = 0
	for _, g in ipairs({ "modes", "min", "max" }) do
		if want[g] then
			local cur
			if g == "modes" then
				local db = core.DB or {}
				cur = { StripModes(db.modes), Copy(db.DKPBonus), Copy(db.raiders) }
			else
				cur = { Copy(core.DB and core.DB[g == "min" and "MinBidBySlot" or "MaxBidBySlot"]) or {}, {} }
			end
			local e = st and st.lww and st.lww[g]
			if ev.force or not (type(e) == "table" and e.v ~= nil and SameValue(cur, e.v)) then
				local k = g == "modes" and "SET_MODES" or (g == "min" and "SET_MIN" or "SET_MAX")
				local op, why = J:Author(k, "*", { d = cur, ct = ct, tt = ct }, { hlc = ev.source ~= "bootstrap" })
				if not op then
					RecordedFail(k, why)
				else
					J:SetLWW(g, op, cur)           -- same value shape the receiver stores (x.d)
					self.lastOwn[g] = { L = op.L, at = GetTime() }
					if E and E.BroadcastOp then E:BroadcastOp(op) end
					Trace("gsync: settings %s authored L=%d force=%s src=%s", g, op.L, tostring(ev.force), tostring(ev.source))
					n = n + 1
				end
			end
		end
	end
	if ev.items ~= nil then
		for _, g in ipairs({ "min", "max" }) do
			if want[g] then n = n + self:RecordPrices(g, ev.items, ct, { force = ev.force, hlc = ev.source ~= "bootstrap" }) end
		end
	end
	if n > 0 and E and E.ScheduleHead then E:ScheduleHead("authored") end
	return true, n
end

------------------------------------------------
-- 46I: D-7 IMPORT (§13.6). A validated legacy officer push is re-authored as an IMPORT op by a v1.2.1 officer.
------------------------------------------------
local SETTINGS_KIND = { SET_MODES = "modes", SET_MIN = "min", SET_MAX = "max" }

-- Authors the IMPORT op (or settings ops) for one legacy push. Runs after the jitter, only if not cancelled.
local function AuthorImport(kind, d, ct, tt, tl, from)
	local J, E = GS.Journal, GS.Engine
	local PRM = CommDKP.PRM
	if not (IsInGuild and IsInGuild() and core.IsOfficer == true and J:Ready()) or (PRM and PRM.routing) then return end
	local g = SETTINGS_KIND[kind]
	if g then
		-- Settings imports go through LWW like SET_*; item lists travel as PRICES chunks.
		local st = J:Get()
		local items
		local cur
		if g == "modes" then
			if type(d) ~= "table" or type(d[1]) ~= "table" then return end
			cur = { StripModes(d[1]), Copy(d[2]), Copy(d[3]) }
		else
			if type(d) ~= "table" or type(d[1]) ~= "table" then return end
			cur = { Copy(d[1]), {} }
			items = d[2]
		end
		local e = st and st.lww and st.lww[g]
		local n = 0
		if A:KnownStale(g, cur) then                  -- AD-68 D-68.5: a stale value must not be re-authored
			Trace("gsync: dropped stale import %s", kind)
			A:ScheduleHeal(g)
			return
		end
		if not (type(e) == "table" and e.v ~= nil and SameValue(cur, e.v)) then
			local op, why = J:Author("IMPORT", "*", { ik = kind, d = cur, ct = ct, tt = tt, from = from })
			if not op then
				RecordedFail("IMPORT", why)
			else
				J:SetLWW(g, op, cur)
				A.lastOwn[g] = { L = op.L, at = GetTime() }
				if E and E.BroadcastOp then E:BroadcastOp(op) end
				n = n + 1
			end
		end
		if items ~= nil then n = n + A:RecordPrices(g, items, ct) end
		if n > 0 and E and E.ScheduleHead then E:ScheduleHead("authored") end
		return
	end
	local x = { ik = kind, d = Copy(d), ct = ct, tt = tt, from = from }
	if kind == "TEAMS" then x.tl = Copy(tl); x.d = nil end
	local t = (kind == "TEAMS") and "*" or ((kind == "ROSTER_ADD") and (tt or ct) or ct)
	local op, why
	if kind == "LOOT" or kind == "DEL_LOOT" then
		op, why = AuthorLoot("IMPORT", t, A.LootToWire(kind, x))     -- AD-74
	else
		op, why = J:Author("IMPORT", t, x)
	end
	if not op then RecordedFail("IMPORT", why); return end
	A:MarkKey(op)
	if E and E.BroadcastOp then E:BroadcastOp(op) end
	if E and E.ScheduleHead then E:ScheduleHead("authored") end
end

-- Called by the handler wrappers after the legacy handler ran (legacy path only). inbound = { prefix, sender }.
function A:MaybeImport(kind, obj, inbound)
	if type(inbound) ~= "table" or type(obj) ~= "table" then return end
	if not (self.MAP[inbound.prefix] or self.SETTINGS_PREFIX[inbound.prefix]) then return end
	local J, E, Tr = GS.Journal, GS.Engine, GS.Trust
	local sender = inbound.sender
	if not (core.IsOfficer == true and J:Ready() and type(sender) == "string") then return end
	if CommDKP:IsSelf(sender) then return end
	if not (Tr and Tr:IsOfficer(sender)) then return end           -- the legacy push was validated
	local from = CanonName(sender)
	if not from then return end
	if self:IsGSyncPeer(sender) then return end                    -- a GuildSync peer dual-writes itself (R-46T3-1)
	local key = self:KeyFromLegacy(kind, obj)
	if not key then return end
	if self.importQ[key] then return end                           -- one pending election per push
	self.importCancel[key] = nil
	self.importQ[key] = true
	local lo, hi = C().IMPORT_JITTER_MIN or 8, C().IMPORT_JITTER_MAX or 14
	local ct = obj.CurrentTeam ~= nil and tostring(obj.CurrentTeam) or nil
	local tt = obj.TargetTeam ~= nil and tostring(obj.TargetTeam) or ct
	if not ct then self.importQ[key] = nil; return end
	local d, tl = Copy(obj.Data), Copy(obj.Teams)
	C_Timer.After(lo + math.random() * (hi - lo), GS.GM(function()
		local cancelled = A.importCancel[key]
		A.importQ[key] = nil
		A.importCancel[key] = nil
		if cancelled then return end                               -- a journal op / IMPORT with this key arrived
		AuthorImport(kind, d, ct, tt, tl, from)
	end))
end

------------------------------------------------
-- 46H: BASE epochs (§11.8, §13.7), bootstrap, digest checks (§11.9)
------------------------------------------------
local function IsHex16(v)
	return type(v) == "string" and #v == 16 and v:match("^[0-9a-f]+$") ~= nil
end

local function AfterGM(sec, fn) C_Timer.After(sec, GS.GM(fn)) end

-- Authors BASE{ e }; on "size" retries with the lower half of the chains dropped from the reference.
local function AuthorBase(e, vv, dg)
	local J = GS.Journal
	local op, why
	for _ = 1, 6 do
		op, why = J:Author("BASE", "*", { d = { e = e, vv = vv, dg = dg } })
		if op or why ~= "size" then break end
		local names = {}
		for c in pairs(vv) do names[#names + 1] = c end
		if #names <= 1 then break end
		table.sort(names, function(a, b) return vv[a].s < vv[b].s end)
		for i = 1, math.ceil(#names / 2) do vv[names[i]] = nil end
	end
	return op, why
end

-- One pending timer; a newer call replaces it.
function A:ScheduleBase(reason, delay)
	local token = (self.baseToken or 0) + 1
	self.baseToken = token
	AfterGM(delay or 0, function() A:FireBase(token, reason, 0) end)
end

function A:FireBase(token, reason, tries)
	if token ~= self.baseToken then return end
	local J, E = GS.Journal, GS.Engine
	local PRM = CommDKP.PRM
	if not (IsInGuild and IsInGuild() and core.IsOfficer == true and J:Ready()) or (PRM and PRM.routing) then return end
	local st = J:Get()
	local dg = J:LocalDigest()
	if dg == nil then                                  -- combat: the digest is deferred
		if tries < 20 then AfterGM(15, function() A:FireBase(token, reason, tries + 1) end) end
		return
	end
	local op, why = AuthorBase(st.epoch + 1, J:VV(), dg)
	if not op then RecordedFail("BASE", why); return end
	if E and E.BroadcastOp then E:BroadcastOp(op) end
	if J:AdoptBase(op) then self:CheckBase(op) end
	if E and E.ScheduleHead then E:ScheduleHead("authored") end
end

-- §11.8 rule 1: an officer at epoch 0 that heard no HEAD with e >= 1 publishes the settings, then BASE{ e = 1 }.
function A:Bootstrap()
	local J, E = GS.Journal, GS.Engine
	local PRM = CommDKP.PRM
	if not (IsInGuild and IsInGuild() and core.IsOfficer == true and J:Ready()) or (PRM and PRM.routing) then return end
	local st = J:Get()
	if st.epoch ~= 0 or st.base ~= nil or self.bootstrapped then return end
	for _, a in pairs(st.attest) do
		if type(a) == "table" and type(a.e) == "number" and a.e >= 1 then return end
	end
	for _, h in pairs(E and E.hints or {}) do
		if type(h.e) == "number" and h.e >= 1 then return end
	end
	-- R-46T2A-1: relayed guild state (any chain not mine, verified or quarantined) is existing guild state.
	-- Return without setting self.bootstrapped so a later call can still run.
	if type(st.q) == "table" and next(st.q) ~= nil then return end
	local me = PRM and PRM.Store and PRM.Store.CanonicalName(CommDKP:GetPlayerName())
	local mine = type(me) == "string" and me ~= "" and (me .. "#") or nil
	for c, ch in pairs(type(st.log) == "table" and st.log or {}) do
		if type(ch) == "table" and next(ch) ~= nil and not (mine and type(c) == "string" and c:sub(1, #mine) == mine) then return end
	end
	self.bootstrapped = true
	local ct = tostring(CommDKP:GetCurrentTeamIndex())
	self:RecordSettingsDiff{ scope = "guild", source = "bootstrap", tables = { modes = true, min = true, max = true } }
	local teams = CommDKP:GetTable(CommDKP_DB, false).teams
	if type(teams) == "table" then
		local op, why = J:Author("TEAMS", "*", { tl = Copy(teams), ct = ct, tt = ct })
		if op then
			J:SetLWW("teams", op, op.x.tl)
			self:MarkKey(op)
			if E and E.BroadcastOp then E:BroadcastOp(op) end
		else
			RecordedFail("TEAMS", why)
		end
	end
	for _, g in ipairs({ "min", "max" }) do
		-- same { team, items } shape as BuildBidBroadcastData, without its GetGuildTeamList(true) write of team.index
		local list = {}
		for _, tm in ipairs(CommDKP:GetGuildTeamList()) do
			local idx = tostring(tm[1])
			list[#list + 1] = { idx, CommDKP:GetTable(g == "max" and CommDKP_MaxBids or CommDKP_MinBids, true, idx) }
		end
		self:RecordPrices(g, list, ct)
	end
	self:ScheduleBase("bootstrap", 1)
end

-- Reference check for an adopted BASE: its own (c, s) is not part of x.d.vv.
function A:CheckBase(op)
	local d = type(op.x) == "table" and op.x.d
	if type(d) ~= "table" then return end
	self:ScheduleDigestCheck(d.vv, d.dg, op.a, d.e, op)
end

-- ref = { [c] = { s, h|nil } }, dg = { [team] = hex }. Runs when the local vv equals ref and no bulk legacy
-- stream is active; retried every 15 s (max 20); dropped once the local vv moves past ref.
function A:ScheduleDigestCheck(ref, dg, by, e, base)
	if type(ref) ~= "table" or type(dg) ~= "table" then return end
	local clean, cleanVV = {}, {}
	for team, hex in pairs(dg) do
		if type(team) == "string" and #team <= 8 and IsHex16(hex) then clean[team] = hex end
	end
	for c, v in pairs(ref) do
		if type(c) == "string" and type(v) == "table" and type(v.s) == "number" then
			cleanVV[c] = { s = v.s, h = IsHex16(v.h) and v.h or nil }
		end
	end
	if next(clean) == nil then return end
	local token = (self.checkToken or 0) + 1
	self.checkToken = token                            -- the newest reference replaces older ones
	local tries = 0
	local Run
	local function Retry()
		tries = tries + 1
		if tries <= 20 then AfterGM(15, Run) end
	end
	Run = function()
		if token ~= A.checkToken then return end
		local J = GS.Journal
		local st = J:Get()
		if not (st and J:Ready()) then return end
		if e ~= nil and e ~= st.epoch then return end  -- a different epoch's reference
		local cur = J:VV()
		local behind = false
		for c, r in pairs(cleanVV) do
			local have = cur[c] and cur[c].s or 0
			local adj = base ~= nil and c == base.c and cur[c] ~= nil and cur[c].s == base.s
			if adj then have = base.s - 1 end
			if have > r.s then return end              -- moved past: the next CP covers it
			if have < r.s then
				behind = true
			elseif not adj and r.h and cur[c] and cur[c].h ~= r.h then
				J:SetDiverged("fork", by)
				return
			end
		end
		if behind or (A.lastBulkAt > 0 and GetTime() - A.lastBulkAt < (C().BULK_QUIET or 30)) then return Retry() end
		local mine = J:LocalDigest()
		if mine == nil then return Retry() end         -- combat
		for team, hex in pairs(clean) do
			if mine[team] ~= hex then
				J:SetDiverged(base and "base" or "cp", by)
				return
			end
		end
		J:ClearDiverged()
	end
	AfterGM(2, Run)
end

if CommDKP.RegisterSettingsCommitListener and not A.listener then
	A.listener = GS.GM(function(ev)
		if type(ev) == "table" and ev.scope == "guild" then A:RecordSettingsDiff(ev) end
	end)
	CommDKP.RegisterSettingsCommitListener(A.listener)
end
