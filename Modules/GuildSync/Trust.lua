if select(2, ...).AbortLoadForMigration then return end
--[[
	GuildSync trust layer (AD-46 §12, chunk 46E): L1 officer-direct, L2 attested backward chain walk, L4 quarantine.
	Classify and Anchored never store anything; Recheck marks quarantined ops verified (clears their q entry)
	and hands them to Adapter:ApplyVerified.
	Never trusts names inside payloads; `sender` is the server-stamped, canonicalised CHAT_MSG_ADDON sender.
--]]

local _, core = ...
local CommDKP = core.CommDKP
CommDKP.GuildSync = CommDKP.GuildSync or {}
local GS = CommDKP.GuildSync
GS.Trust = GS.Trust or {}
local Tr = GS.Trust

local SEP = "\31"
local ATTEST_KEEP = 14 * 24 * 3600
local MAX_ATTEST_CHAINS, MAX_ATTEST_OFFICERS = 64, 32
local RECHECK_MAX = 500

local function Now() return (GetServerTime and GetServerTime()) or 0 end

local function IsHex16(v)
	return type(v) == "string" and #v == 16 and v:match("^[0-9a-f]+$") ~= nil
end

local function IsInt(v)
	return type(v) == "number" and v == v and v >= 0 and v == math.floor(v) and v <= 4503599627370496
end

-- Verified = stored and not in the quarantine set.
local function IsVerified(st, c, s)
	local ch = st.log[c]
	return type(ch) == "table" and ch[s] ~= nil and st.q[c .. SEP .. s] == nil
end

------------------------------------------------
-- 12.1 Officer test (fail-closed)
------------------------------------------------
function Tr:IsOfficer(name)
	if type(name) ~= "string" or name == "" then return false end
	local ok, v = pcall(CommDKP.ValidateSender, CommDKP, name)
	return ok and v == true
end

------------------------------------------------
-- 12.2 Attestations (persisted in store.attest, 14-day keep, max 32 officers)
------------------------------------------------
local function ReadVV(vv)
	local out, n = {}, 0
	if type(vv) ~= "table" then return out end
	for c, e in pairs(vv) do
		if n >= MAX_ATTEST_CHAINS then break end
		if type(c) == "string" and #c <= 70 and c:find("#", 1, true) and type(e) == "table"
			and IsInt(e.s) and IsHex16(e.h) then
			out[c] = { s = e.s, h = e.h }
			n = n + 1
		end
	end
	return out
end

local function PruneAttest(st)
	local now, n = Now(), 0
	for o, a in pairs(st.attest) do
		if type(a) ~= "table" or type(a.at) ~= "number" or now - a.at > ATTEST_KEEP then
			st.attest[o] = nil
		else
			n = n + 1
		end
	end
	while n > MAX_ATTEST_OFFICERS do
		local oldest
		for o, a in pairs(st.attest) do
			if not oldest or a.at < st.attest[oldest].at then oldest = o end
		end
		if not oldest then break end
		st.attest[oldest] = nil
		n = n - 1
	end
end

function Tr:Attest(sender, vv, e)
	if type(sender) ~= "string" or not self:IsOfficer(sender) then return false end
	local J = GS.Journal
	local st = J:Get()
	if not st or J.readOnly then return false end
	st.attest[sender] = { at = Now(), e = IsInt(e) and e or 0, vv = ReadVV(vv) }
	PruneAttest(st)
	self:Recheck()
	return true
end

------------------------------------------------
-- 12.4 Backward chain walk
------------------------------------------------
-- Walk (sTop, hTop) down to op.s. Returns the not-yet-verified ops on the path (ascending s, op included), or nil.
local function Walk(st, op, sTop, hTop)
	local c = op.c
	local expected = hTop
	local path = {}
	for s = sTop, op.s, -1 do
		local cur
		if s == op.s then cur = op else cur = st.log[c] and st.log[c][s] end
		if type(cur) ~= "table" or cur.h ~= expected then return nil end
		if s == op.s or not IsVerified(st, c, s) then table.insert(path, 1, cur) end
		expected = cur.p
	end
	return path
end

function Tr:Anchored(op)
	local st = GS.Journal:Get()
	if not st or type(op) ~= "table" or type(op.c) ~= "string" or not IsInt(op.s) or op.s < 1 then return nil end
	local c = op.c
	-- 3. pruning floor (verified by construction)
	local fl = st.floor[c]
	if type(fl) == "table" and fl.s == op.s and fl.h == op.h then return { op } end
	-- 2. nearest verified successor: its p links vouch for its predecessors (S-7)
	local ch = st.log[c]
	if type(ch) == "table" then
		local s = op.s + 1
		while type(ch[s]) == "table" do
			if IsVerified(st, c, s) then
				local path = Walk(st, op, s, ch[s].h)
				if path then return path end
				break
			end
			s = s + 1
		end
	end
	-- 1. officer attestations at or above op.s (never forward)
	local now = Now()
	for o, a in pairs(st.attest) do
		local e = type(a) == "table" and type(a.vv) == "table" and a.vv[c]
		if type(e) == "table" and IsInt(e.s) and e.s >= op.s and type(a.at) == "number"
			and now - a.at <= ATTEST_KEEP and self:IsOfficer(o) then
			local path = Walk(st, op, e.s, e.h)
			if path then return path end
		end
	end
	return nil
end

------------------------------------------------
-- 12.3 Classify -> "verified" | "quarantine" | "reject" | "dup", why
------------------------------------------------
function Tr:Classify(op, sender)
	if type(op) ~= "table" or type(op.a) ~= "string" or type(op.c) ~= "string" then return "reject", "chain" end
	if op.c:sub(1, #op.a + 1) ~= op.a .. "#" then return "reject", "chain" end
	local J = GS.Journal
	local st = J:Get()
	if st and IsVerified(st, op.c, op.s) then
		if st.log[op.c][op.s].h == op.h then return "dup" end
		if CommDKP:SamePlayer(sender, op.a) and self:IsOfficer(sender) and J.SetDiverged then
			J:SetDiverged("fork", sender)
		end
		return "reject", "fork"
	end
	local officer = self:IsOfficer(sender)
	if officer and CommDKP:SamePlayer(sender, op.a) then return "verified", "L1" end
	if officer then return "verified", "L1b" end
	if self:Anchored(op) then return "verified", "L2" end
	if self:IsOfficer(op.a) then return "quarantine", "L4" end
	return "reject", "author"
end

------------------------------------------------
-- 12.5 Recheck (L4 -> verified)
------------------------------------------------
function Tr:Recheck()
	local J = GS.Journal
	local st = J:Get()
	if not st or J.readOnly then return nil end
	local byChain = {}
	for key in pairs(st.q) do
		local c, s = key:match("^(.-)" .. SEP .. "(%d+)$")
		s = tonumber(s)
		if c and s and st.log[c] and st.log[c][s] then
			byChain[c] = byChain[c] or {}
			table.insert(byChain[c], s)
		end
	end
	local out, budget = {}, RECHECK_MAX
	for c, list in pairs(byChain) do
		table.sort(list, function(a, b) return a > b end)
		for _, s in ipairs(list) do
			if budget <= 0 then break end
			if st.q[c .. SEP .. s] ~= nil then
				local path = self:Anchored(st.log[c][s])
				if path then
					for _, p in ipairs(path) do
						st.q[p.c .. SEP .. p.s] = nil
						table.insert(out, p)
						budget = budget - 1
					end
				end
			end
		end
	end
	if #out > 0 then
		local A = GS.Adapter
		if A and A.ApplyVerified then A:ApplyVerified(out) end
	end
	if budget <= 0 then      -- R-46R-1 M-4 (§12.5): budget exhausted, continue next frame (each pass releases >= 1 op)
		C_Timer.After(0, GS.GM(function() Tr:Recheck() end))
	end
	return out
end
