if select(2, ...).AbortLoadForMigration then return end
-- [addon-developer] CDKP-049 (AD-54, chunk 54A): accepted-bid indicator core.
-- Display-only session state: no SavedVariables, no direct addon-message API calls (sends go through CommDKP.Sync:SendData / PRM.Raid:SendBidAck),
-- Secret-safe. Every cross-file call is resolved at call time, so the only load-order need is "before first use"
-- (.toc: directly after Modules/BidInterface.lua, before Modules/LootDrop/Model.lua).
local _, core = ...
local CommDKP = core.CommDKP
local L = core.L or {}
local BA = CommDKP.BidAck or {}
CommDKP.BidAck = BA

BA.WIRE_V, BA.MAX_VALUE, BA.PREFIX = 1, 10000000, "CommDKPBidAck"
BA.GREEN = { 0.424, 0.796, 0.373, 1 }   -- POSITIVE #6CCB5F
BA.auction = nil  -- bidder side: { cid, itemKey, by }   the auction my Submit Bid window shows
BA.current = nil  -- bidder side: { cid, itemKey, kind = "dkp"|"roll", amount, pct, lo, hi }
BA.own = nil      -- auctioneer side: { cid, itemKey, open = bool, outstanding = { [lower(name)] = name } }

local function secret(v) return issecretvalue and issecretvalue(v) or false end
local function IsText(v) return type(v) == "string" and not secret(v) end
local function IsNum(v) return type(v) == "number" and not secret(v) and v == v and v >= -1e300 and v <= 1e300 end

local function Trace(fmt, ...)
	if core.CommTrace and CommDKP.CommTrace then CommDKP:CommTrace(fmt, ...) end
end

local function PRM() return CommDKP.PRM end

local function IsTeamCtx(ctx)
	local p = PRM()
	return p ~= nil and type(p.IsPRMContext) == "function" and p:IsPRMContext(ctx) and true or false
end

local function ExecIsTeam()
	local p = PRM()
	if not (p and p.GetExecContext) then return false, nil end
	local ctx = p:GetExecContext()
	return IsTeamCtx(ctx), ctx
end

local function ValidTeamId(id)
	if not IsText(id) or #id > 40 then return false end
	local p = PRM()
	local store = p and p.Store
	if store and store.IsValidTeamId then return store.IsValidTeamId(id) and true or false end
	return id:match("^[0-9a-z]+%.[0-9a-z]+%.[0-9a-z]+$") ~= nil
end

------------------------------------------------------------------ pure helpers

function BA.CidOf(ctx)
	if IsTeamCtx(ctx) and IsText(ctx.teamId) then return ctx.teamId end
	return "g"
end

function BA.ItemKeyOf(link)
	if not IsText(link) then return nil end
	return link:match("|Hitem:(%d+)")
end

function BA.EntryAck(entry, modes, cost)
	if type(entry) ~= "table" then return nil end
	if entry.roll ~= nil then
		local lo, hi = tostring(entry.range or ""):match("(%d+)%-(%d+)")
		lo, hi = tonumber(lo), tonumber(hi)
		local amount = tonumber(entry.roll)
		if not (lo and hi and amount) then return nil end
		return { kind = "roll", amount = amount, lo = lo, hi = hi }
	end
	if entry.bid ~= nil then
		local amount = tonumber(entry.bid)
		if not amount then return nil end
		return { kind = "dkp", amount = amount }
	end
	if entry.dkp ~= nil then
		local amount = tonumber(cost)
		if not amount then return nil end
		return { kind = "dkp", amount = amount, pct = (type(modes) == "table" and modes.costvalue == "Percent") or nil }
	end
	return nil
end

function BA.SameAck(a, b)
	if a == nil and b == nil then return true end
	if a == nil or b == nil then return false end
	return a.kind == b.kind and a.amount == b.amount and a.pct == b.pct and a.lo == b.lo and a.hi == b.hi
end

function BA.Encode(val, cid, itemKey)
	if val == nil then return { v = BA.WIRE_V, c = cid, i = itemKey, k = "x" } end
	if val.kind == "roll" then
		return { v = BA.WIRE_V, c = cid, i = itemKey, k = "r", a = val.amount, lo = val.lo, hi = val.hi }
	end
	return { v = BA.WIRE_V, c = cid, i = itemKey, k = "d", a = val.amount, p = val.pct or nil }
end

local function IsInt(n) return n == math.floor(n) end

function BA.Validate(t)
	if type(t) ~= "table" or secret(t) then return nil, "type" end
	local v, c, i, k, a, p, lo, hi = t.v, t.c, t.i, t.k, t.a, t.p, t.lo, t.hi
	for _, f in ipairs({ v, c, i, k, a, p, lo, hi }) do
		if secret(f) then return nil, "secret" end
	end
	if v ~= BA.WIRE_V then return nil, "version" end
	if not (c == "g" or ValidTeamId(c)) then return nil, "ctx" end
	if not (IsText(i) and #i <= 10 and i:match("^%d+$")) then return nil, "item" end
	if p ~= nil and type(p) ~= "boolean" then return nil, "pct" end
	if k == "x" then
		return { cid = c, itemKey = i, clear = true }
	elseif k == "d" then
		if not (IsNum(a) and a >= 0 and a <= BA.MAX_VALUE) then return nil, "amount" end
		return { cid = c, itemKey = i, clear = false, kind = "dkp", amount = a, pct = (p == true) or nil }
	elseif k == "r" then
		if not (IsNum(a) and IsNum(lo) and IsNum(hi)) then return nil, "roll" end
		if not (IsInt(a) and IsInt(lo) and IsInt(hi)) then return nil, "roll" end
		if lo < 0 or hi > BA.MAX_VALUE or lo > hi or a < lo or a > hi then return nil, "roll" end
		return { cid = c, itemKey = i, clear = false, kind = "roll", amount = a, lo = lo, hi = hi }
	end
	return nil, "kind"
end

function BA.FormatAmount(a, pct)
	local s
	if type(a) ~= "number" then
		s = tostring(a)
	elseif a == math.floor(a) then
		s = ("%d"):format(a)
	else
		local round = _G.CommDKP_round
		local dec = core.DB and core.DB.modes and core.DB.modes.rounding
		if round and dec then s = tostring(round(a, dec)) else s = tostring(a) end
	end
	if pct then s = s .. "%" end
	return s
end

function BA.Text(val)
	if type(val) ~= "table" then return "", "" end
	if val.kind == "roll" then
		return L.BIDACK_ROLL or "Roll accepted:",
			(L.BIDACK_ROLLVAL or "%d (%d-%d)"):format(val.amount or 0, val.lo or 0, val.hi or 0)
	end
	return L.BIDACK_BID or "Bid accepted:",
		(L.BIDACK_DKP or "%s DKP"):format(BA.FormatAmount(val.amount, val.pct))
end

------------------------------------------------------------------ bidder side

function BA:Get()
	local a, c = self.auction, self.current
	if a and c and c.cid == a.cid and c.itemKey == a.itemKey then return c end
	return nil
end

function BA:Notify()
	local eh = geterrorhandler and geterrorhandler() or print
	if type(CommDKP.BidInterface_SetAck) == "function" then
		local ok, err = pcall(CommDKP.BidInterface_SetAck, CommDKP)
		if not ok then eh(err) end
	end
	local LD = CommDKP.LootDrop
	local tracker = LD and LD.Tracker
	if tracker and type(tracker.SyncAck) == "function" then
		local ok, err = pcall(tracker.SyncAck)
		if not ok then eh(err) end
	end
end

function BA:BeginAuction(cid, link, by)
	local key = BA.ItemKeyOf(link)
	self.auction = key and { cid = cid, itemKey = key, by = by } or nil
	self.current = nil
	self:Notify()
end

function BA:EndAuctionFrom(cid, by, why)
	local a = self.auction
	if not (a and cid == a.cid and CommDKP:SamePlayer(by, a.by)) then return end
	self.auction, self.current = nil, nil
	self:Notify()
end

function BA:EndAuctionFor(itemKey, why)
	local a = self.auction
	if not a then return end
	if itemKey ~= nil and itemKey ~= a.itemKey then return end
	self.auction, self.current = nil, nil
	self:Notify()
end

function BA:Clear(why)
	self.current = nil
	self:Notify()
end

function BA:Apply(t, from, source)
	local v, why = BA.Validate(t)
	if not v then
		Trace("RECV BIDACK from=%s DROPPED (%s)", tostring(from), "invalid:" .. tostring(why))
		return false
	end
	local a = self.auction
	local reason
	if not a then reason = "no_auction"
	elseif v.cid ~= a.cid then reason = "ctx"
	elseif v.itemKey ~= a.itemKey then reason = "item"
	elseif not CommDKP:SamePlayer(from, a.by) then reason = "sender" end
	if reason then
		Trace("RECV BIDACK from=%s DROPPED (%s)", tostring(from), reason)
		return false
	end
	if v.clear then
		self:Clear("withdrawn")
	else
		self.current = { cid = v.cid, itemKey = v.itemKey, kind = v.kind, amount = v.amount, pct = v.pct, lo = v.lo, hi = v.hi }
		self:Notify()
	end
	Trace("RECV BIDACK from=%s applied k=%s", tostring(from), v.clear and "x" or (v.kind == "roll" and "r" or "d"))
	return true
end

function BA:OnLegacy(obj, sender, dist)
	local reason
	local isTeam = ExecIsTeam()
	if dist ~= "WHISPER" then reason = "dist"
	elseif type(obj) ~= "table" or type(obj.Data) ~= "table" then reason = "invalid:type"
	elseif isTeam or obj.Data.c ~= "g" then reason = "transport" end
	if reason then
		Trace("RECV BIDACK from=%s DROPPED (%s)", tostring(sender), reason)
		return false
	end
	return self:Apply(obj.Data, sender, "guild")
end

function CommDKP:ApplyRemoteBidAck(x, from, dist)
	local isTeam, ctx = ExecIsTeam()
	local reason
	if dist ~= "WHISPER" then reason = "dist"
	elseif type(x) ~= "table" then reason = "invalid:type"
	elseif not (isTeam and type(ctx) == "table" and ctx.teamId == x.c) then reason = "ctx" end
	if reason then
		Trace("RECV BIDACK from=%s DROPPED (%s)", tostring(from), reason)
		return false
	end
	return BA:Apply(x, from, "team")
end

------------------------------------------------------------------ auctioneer side

function BA:StartOwn(ctx, link)
	local cid = BA.CidOf(ctx)
	self.own = { cid = cid, itemKey = BA.ItemKeyOf(link), open = true, outstanding = {} }
	self:BeginAuction(cid, link, CommDKP:GetPlayerName())
end

function BA:IsOpen()
	local o = self.own
	return o ~= nil and o.open == true and o.itemKey ~= nil
end

function BA:Sync(name, before, after)
	if not self:IsOpen() or BA.SameAck(before, after) then return end
	self:Send(name, after)
end

function BA:Send(name, val)
	local own = self.own
	if not own or type(name) ~= "string" or name == "" then return false end
	local x = BA.Encode(val, own.cid, own.itemKey)
	local key = name:lower()
	if val == nil then own.outstanding[key] = nil else own.outstanding[key] = name end
	local via
	if CommDKP:IsSelf(name) then
		via = "local"
		self:Apply(x, CommDKP:GetPlayerName(), "local")
	elseif own.cid ~= "g" then
		via = "team"
		local p = PRM()
		local raid = p and p.Raid
		if raid and raid.SendBidAck then raid:SendBidAck(own.cid, name, x) end
	else
		via = "guild"
		local function go() CommDKP.Sync:SendData(BA.PREFIX, x, name) end
		local p = PRM()
		if p and p.routing and p.RunGM then p:RunGM(go) else go() end
	end
	Trace("SEND BIDACK to=%s k=%s via=%s", name, x.k, via)
	return true
end

function BA:WithdrawOutstanding()
	if not self:IsOpen() then return end
	local list = {}
	for _, n in pairs(self.own.outstanding) do list[#list + 1] = n end
	for _, n in ipairs(list) do self:Send(n, nil) end
end

function BA:OnOwnEnd(why)
	if not self.own then return end
	local cid = self.own.cid
	self.own = nil
	self:EndAuctionFrom(cid, CommDKP:GetPlayerName(), why)
end

------------------------------------------------------------------ roster lifecycle
-- Grouped -> solo transition drops the auction (idempotent, same pattern as LootDrop Tracker.OnRosterUpdate).
if CreateFrame then
	local wasGrouped = IsInGroup and IsInGroup() or false
	local f = CreateFrame("Frame")
	f:RegisterEvent("GROUP_ROSTER_UPDATE")
	f:SetScript("OnEvent", function()
		local grouped = IsInGroup and IsInGroup() or false
		if wasGrouped and not grouped and (BA.auction or BA.current) then
			BA.auction, BA.current = nil, nil
			BA:Notify()
		end
		wasGrouped = grouped
	end)
	BA.rosterFrame = f
end
