if select(2, ...).AbortLoadForMigration then return end
--[[
	GuildSync engine (AD-46 §14.1-14.4, §15, chunk 46C): CDKPF-GSync registration, codec, envelope,
	receive entry and the lockdown-aware send path; chunk 46F adds HEAD/NEED/BATCH, responder election,
	paging, OP/BATCH ingest (Trust -> Adapter), lockdown re-announce and E:State.
	CDKPF-GSync is deliberately NOT part of PRM.Wire.PREFIXES. Never call SendAddonMessage* here:
	every send goes through CommDKP.Sync:SendCommMessage (CommGate defers it in lockdown).
--]]

local _, core = ...
local CommDKP = core.CommDKP
CommDKP.GuildSync = CommDKP.GuildSync or {}
local GS = CommDKP.GuildSync
GS.Engine = GS.Engine or {}
local E = GS.Engine

local AceSerializer = LibStub:GetLibrary("AceSerializer-3.0")
local LibDeflate = LibStub:GetLibrary("LibDeflate")

-- §15 timings and constants (single table)
E.C = {
	HEAD_LOGIN_DELAY = 8, HEAD_DEBOUNCE = 5, HEAD_INTERVAL_OFFICER = 300,
	WINDOW = 4, NEED_SPREAD = 3, NEED_RETRIES = 2, PAGE_WAIT = 10,
	NEED_COOLDOWN = 30, MAX_NEEDS = 80, MAX_HINTS = 64,
	REFILL_BYTES = 254, MAX_PAGE = 2400, MAX_OP = 2000, MAX_CTL = 254, MAX_INBOUND = 65536,
	PAGE_BUDGET = 48, PAGE_BUDGET_WINDOW = 300,
	CP_DELAY = 60, CP_INTERVAL = 600,
	HEARD_SECONDS = 600, SYNC_SECONDS = 15,
	ATTEST_KEEP = 14 * 86400, QUARANTINE_KEEP = 14 * 86400, PREV_EPOCH_KEEP = 14 * 86400,
	MAX_LOG_OPS = 5000, PRUNE_TO = 4000, MAX_QUARANTINE = 2000,
	APPLY_SLICE = 25, RECHECK_SLICE = 500, PRUNE_SLICE = 200,
	DIGEST_WINDOW = 120, BOOTSTRAP_WAIT = 30, BOOTSTRAP_JITTER = 10,
	BASE_AFTER_FULL = 30, BULK_QUIET = 30, IMPORT_JITTER_MIN = 8, IMPORT_JITTER_MAX = 14,
}
local C = E.C
local ENVELOPE_VERSION = 1

E.DROP = { HEAD = true, NEED = true, BATCH = true, CP = true }     -- OP is never dropped (CommGate defers it)
E.PRIO = { HEAD = "NORMAL", NEED = "NORMAL", OP = "NORMAL", BATCH = "BULK", CP = "BULK" }
E.peers = E.peers or {}
E.hints = E.hints or {}
E.reannounce = false

local function IsSecret(v)
	return issecretvalue ~= nil and issecretvalue(v) == true
end

local function Trace(fmt, ...)
	local PRM = CommDKP.PRM
	if PRM and PRM.Trace then PRM:Trace(fmt, ...) end
end

------------------------------------------------
-- §14.1 registration
------------------------------------------------
GS.PrefixStatus = GS.PrefixStatus or {}

local function RegisterSucceeded(okApi, code)
	if not okApi then return false end
	if code == true or code == 0 or code == 1 then return true end
	local result = Enum and Enum.RegisterAddonMessagePrefixResult
	if not result or code == nil then return false end
	return code == result.Success or code == result.DuplicatePrefix
end

local warned = false

-- Idempotent. Called as the last line of CommDKP.Sync:OnEnable().
function E:RegisterPrefix()
	if GS.PrefixStatus.ok then return end
	local okApi, code = pcall(function() return C_ChatInfo.RegisterAddonMessagePrefix(GS.PREFIX) end)
	local okComm, commErr = pcall(function()
		CommDKP.Sync:RegisterComm(GS.PREFIX, function(p, m, d, s) E:OnReceive(p, m, d, s) end)
	end)
	local success = RegisterSucceeded(okApi, code)
	local err
	if not okApi then
		err, code = tostring(code), nil
	elseif not success then
		err = "prefix refused"
	end
	if not okComm then err = err or tostring(commErr) end
	local ok = (success and okComm) and true or false
	GS.PrefixStatus = { ok = ok, code = code, err = err }
	if not ok then
		Trace("gsync: prefix %s not registered (code %s, %s)", GS.PREFIX, tostring(code), tostring(err))
		if not warned then
			warned = true
			local fmt = core.L and rawget(core.L, "GSYNC_PREFIX_FAIL")
				or "Guild Sync: could not register %s (code %s). Type /reload. If it keeps happening, report it to the addon author."
			CommDKP:Print(fmt:format(GS.PREFIX, tostring(code)))
		end
	end
end

------------------------------------------------
-- §14.2 codec (local copy of PRM.Wire's)
------------------------------------------------
local function UsePrintSafe()
	local PRM = CommDKP.PRM
	return PRM and PRM.Wire and PRM.Wire:UsePrintSafe() or false
end

function E:Encode(env)
	local printSafe = UsePrintSafe()
	local ok, text = pcall(function()
		local compressed = LibDeflate:CompressDeflate(AceSerializer:Serialize(env), { level = 9 })
		if printSafe then return LibDeflate:EncodeForPrint(compressed) end
		return LibDeflate:EncodeForWoWAddonChannel(compressed)
	end)
	if not ok or type(text) ~= "string" then
		Trace("gsync: encode failed (%s)", tostring(text))
		return nil
	end
	if text:find("\0", 1, true) then
		Trace("gsync: encoded text contains NUL")
		return nil
	end
	return text
end

local function Inflate(decoded)
	if not decoded then return nil end
	return (LibDeflate:DecompressDeflate(decoded))
end

local function DecodeUnsafe(text)
	local raw = Inflate(LibDeflate:DecodeForWoWAddonChannel(text)) or Inflate(LibDeflate:DecodeForPrint(text))
	if not raw then return nil end
	local ok, env = AceSerializer:Deserialize(raw)
	if ok and type(env) == "table" then return env end
	return nil
end

function E:Decode(text)
	if type(text) ~= "string" or IsSecret(text) then return nil end
	local ok, env = pcall(DecodeUnsafe, text)
	if ok then return env end
	return nil
end

------------------------------------------------
-- §14.3 envelope and receive
------------------------------------------------
local function GuildHash()
	local J = GS.Journal
	local PRM = CommDKP.PRM
	local gk = J and J.Key and J:Key()
	if not (gk and PRM and PRM.Hash) then return nil end
	return PRM.Hash.H32_SHA(gk)
end

function E:BuildEnvelope(k, d)
	local g = GuildHash()
	if g == nil then return nil end
	return { v = ENVELOPE_VERSION, g = g, k = k, d = d }
end

-- Handlers (HEAD/NEED/OP/BATCH/CP) are defined below (chunk 46F).
E.H = E.H or {}

function E:OnReceive(prefix, msg, dist, sender)
	if IsSecret(prefix) or IsSecret(msg) or IsSecret(dist) or IsSecret(sender) then return end
	if prefix ~= GS.PREFIX or dist ~= "GUILD" then return end
	if type(msg) ~= "string" or #msg > C.MAX_INBOUND then return end
	if type(sender) ~= "string" or CommDKP:IsSelf(sender) then return end
	local J = GS.Journal
	if not (J and J:Ready()) or not core.Initialized then return end
	local env = self:Decode(msg)
	if type(env) ~= "table" or env.v ~= ENVELOPE_VERSION then return end
	if env.g == nil or env.g ~= GuildHash() then return end
	local k = env.k
	local handler = type(k) == "string" and E.H[k]
	if not handler then return end
	local PRM = CommDKP.PRM
	local canon = PRM and PRM.Store and PRM.Store.CanonicalName(sender)
	if not canon then return end
	local d = env.d
	if k == "HEAD" and type(d) == "table" then
		E.peers[canon] = { at = GetTime(), b = d.b }
	end
	local ok, err = xpcall(function() handler(E, d, canon) end, function(e) return tostring(e) end)
	if not ok then Trace("gsync: handler %s failed: %s", tostring(k), tostring(err)) end
end
E.OnReceive = GS.GM(E.OnReceive)

------------------------------------------------
-- §14.4 send
------------------------------------------------
-- Returns true, or false + reason.
function E:Send(k, d, prio)
	if not E.PRIO[k] then return false, "bad_kind" end
	if CommDKP:IsMessagingRestricted() and E.DROP[k] then
		E.reannounce = true
		return false, "dropped_lockdown"
	end
	if not CommDKP:IsCommGateInstalled() then return false, "no_gate" end
	local env = self:BuildEnvelope(k, d)
	if not env then return false, "no_guild" end
	local text = self:Encode(env)
	if not text then return false, "encode" end
	return self:SendEncoded(k, text, prio)
end
E.Send = GS.GM(E.Send)

------------------------------------------------
-- helpers (46F)
------------------------------------------------
local SEP = "\31"
local floor, ceil, sqrt, random = math.floor, math.ceil, math.sqrt, math.random

local function J() return GS.Journal end
local function Tr() return GS.Trust end
local function GM(fn) return GS.GM(fn) end
local function After(sec, fn) C_Timer.After(sec, GM(fn)) end

local function Now() return (GetServerTime and GetServerTime()) or time() end

local function IsMeOfficer() return core.IsOfficer == true end

local function IsHex16(v)
	return type(v) == "string" and #v == 16 and v:match("^[0-9a-f]+$") ~= nil
end

local function IsInt(v)
	return type(v) == "number" and v == v and v >= 0 and v == floor(v) and v <= 4503599627370496
end

-- Untrusted version vector -> { [c] = { s, h|nil } } (<= 64 chains).
local function CleanVV(vv)
	local out, n = {}, 0
	if type(vv) ~= "table" then return out end
	for c, e in pairs(vv) do
		if n >= 64 then break end
		if type(c) == "string" and #c <= 70 and c:find("#", 1, true) and type(e) == "table" and IsInt(e.s) then
			out[c] = { s = e.s, h = IsHex16(e.h) and e.h or nil }
			n = n + 1
		end
	end
	return out
end

local function Sig(vv)
	local keys = {}
	for c, e in pairs(vv) do keys[#keys + 1] = c .. ":" .. tostring(e.s) end
	table.sort(keys)
	return CommDKP.PRM.Hash.H32_SHA(table.concat(keys, ","))
end

local function HeldVV() return J():HeldVV() end

local function Put(op, state) return J():Put(op, state) end

local function SetDiverged(why, by) return J():SetDiverged(why, by) end

E.served = E.served or {}
E.overheardNeed = E.overheardNeed or {}
E.officerHeads = E.officerHeads or {}
E.reach = E.reach or {}
E.pageLog = E.pageLog or {}
E.lastNeedAt, E.lastPageAt = E.lastNeedAt or -1000, E.lastPageAt or -1000
E.needTries = E.needTries or 0

------------------------------------------------
-- 14.4 send of already-encoded text (shared with paging)
------------------------------------------------
function E:SendEncoded(k, text, prio)
	if CommDKP:IsMessagingRestricted() and E.DROP[k] then
		E.reannounce = true
		return false, "dropped_lockdown"
	end
	if not CommDKP:IsCommGateInstalled() then return false, "no_gate" end
	CommDKP.Sync:SendCommMessage(GS.PREFIX, text, "GUILD", nil, prio or E.PRIO[k])
	return true
end

function E:BroadcastOp(op)
	if type(op) ~= "table" then return false end
	return self:Send("OP", { op = op }, "NORMAL")
end

------------------------------------------------
-- 14.5 HEAD, hints, Behind, NEED
------------------------------------------------
function E:BuildHead()
	local j = J()
	local st = j:Get()
	if not st then return nil end
	local cur = j:VV()
	local names = {}
	for c in pairs(cur) do names[#names + 1] = c end
	table.sort(names)
	local vv = {}
	for i = 1, math.min(#names, 64) do vv[names[i]] = cur[names[i]] end
	return { vv = vv, e = st.epoch, L = st.lamport, b = core.BuildNumber, q = j:QCount() }
end

function E:AnnounceHead(reason)
	if not J():Ready() then return false end
	local d = self:BuildHead()
	if not d then return false end
	Trace("gsync: HEAD (%s)", tostring(reason))
	return self:Send("HEAD", d, "NORMAL")
end

function E:ScheduleHead(reason)
	if IsMeOfficer() then self:ScheduleCP() end
	if self.headTimer then return end
	self.headTimer = true
	After(C.HEAD_DEBOUNCE, function()
		E.headTimer = nil
		E:AnnounceHead(reason or "authored")
	end)
end

-- 14.7 CP: officers only, CP_DELAY after the last authored op, at most every CP_INTERVAL.
-- A CP that cannot go out (lockdown, combat digest) re-arms itself, bounded by cpTries.
function E:ScheduleCP()
	if self.cpTimer then return end
	self.cpTimer = true
	local delay = C.CP_DELAY
	if self.lastCPAt then delay = math.max(delay, C.CP_INTERVAL - (GetTime() - self.lastCPAt)) end
	After(delay, function()
		E.cpTimer = nil
		local j = J()
		if not (IsMeOfficer() and j:Ready()) then E.cpTries = 0; return end
		local dg = not CommDKP:IsMessagingRestricted() and j:LocalDigest() or nil
		local ok = dg ~= nil and E:Send("CP", { vv = j:VV(), dg = dg, e = j:Get().epoch }, "BULK")
		if ok then
			E.lastCPAt, E.cpTries = GetTime(), 0
		else
			E.cpTries = (E.cpTries or 0) + 1
			if E.cpTries <= 20 then E:ScheduleCP() else E.cpTries = 0 end
		end
	end)
end

local function AddHint(sender, vv, e, officer)
	local n, oldest = 0, nil
	for who, h in pairs(E.hints) do
		n = n + 1
		if not oldest or h.at < E.hints[oldest].at then oldest = who end
	end
	if not E.hints[sender] and n >= C.MAX_HINTS and oldest then E.hints[oldest] = nil end
	local prev = E.hints[sender]
	E.hints[sender] = { at = GetTime(), vv = vv, e = e, tries = prev and prev.tries or 0, officer = officer }
end

-- missing, want{c=true}: sum of max(0, best - held) over attestations and hints heard within HEARD_SECONDS.
function E:Missing()
	local j = J()
	local st = j:Get()
	if not (st and j:Ready()) then return 0, {} end
	local held = HeldVV()
	local best = {}
	local now, gnow = Now(), GetTime()
	local function stale(e)
		return IsInt(e) and e < st.epoch and st.prevEpochAt and now - st.prevEpochAt > C.PREV_EPOCH_KEEP
	end
	for _, a in pairs(st.attest) do
		if type(a) == "table" and type(a.at) == "number" and now - a.at <= C.HEARD_SECONDS
			and type(a.vv) == "table" and not stale(a.e) then
			for c, e in pairs(a.vv) do
				if type(e) == "table" and IsInt(e.s) and e.s > (best[c] or 0) then best[c] = e.s end
			end
		end
	end
	for _, h in pairs(self.hints) do
		if gnow - h.at <= C.HEARD_SECONDS and not stale(h.e) then
			for c, e in pairs(h.vv) do
				if e.s > (best[c] or 0) then best[c] = e.s end
			end
		end
	end
	local missing, want = 0, {}
	for c, s in pairs(best) do
		local have = held[c] and held[c].s or 0
		if s > have then
			missing = missing + (s - have)
			want[c] = true
		end
	end
	return missing, want
end

function E:CheckBehind()
	local missing = self:Missing()
	if missing > 0 and not self.needTimer and not self.watching then self:ScheduleNeed() end
	return missing
end

function E:ScheduleNeed()
	if self.needTimer then return end
	local token = (self.needToken or 0) + 1
	self.needToken, self.needTimer = token, true
	self.needScheduledAt = GetTime()
	After(C.NEED_SPREAD * sqrt(random()), function() E:FireNeed(token) end)
end

-- Their NEED subsumes mine when, for every chain I want, they ask from at or below my held point.
local function Subsumes(theirVV, held, want)
	for c in pairs(want) do
		local t = theirVV[c] and theirVV[c].s or 0
		if t > (held[c] and held[c].s or 0) then return false end
	end
	return true
end

function E:ArmRetry()
	local token = (self.retryToken or 0) + 1
	self.retryToken, self.watching = token, true
	After(C.PAGE_WAIT + ceil(C.MAX_PAGE / C.REFILL_BYTES), function() E:OnRetry(token) end)
end

function E:FireNeed(token)
	if token ~= self.needToken then return end
	self.needTimer = nil
	local j = J()
	if not j:Ready() then return end
	local missing, want = self:Missing()
	if missing <= 0 then return end
	local held = HeldVV()
	self.needSentAt = GetTime()
	for _, n in pairs(self.overheardNeed) do
		if n.at >= (self.needScheduledAt or 0) and Subsumes(n.vv, held, want) then
			self:ArmRetry()      -- another NEED covers mine; still watch for the pages
			return
		end
	end
	if self:Send("NEED", { vv = held, e = j:Get().epoch }, "NORMAL") then
		self.lastNeedAt = GetTime()
		self:ArmRetry()
	end
end

function E:OnRetry(token)
	if token ~= self.retryToken then return end
	self.watching = false
	if not J():Ready() then return end
	if self:Missing() <= 0 then self.needTries = 0; return end
	if self.lastPageAt >= (self.needSentAt or 0) then      -- pages are flowing: ask for the rest
		self.needTries = 0
		self:ScheduleNeed()
	elseif self.needTries < C.NEED_RETRIES then
		self.needTries = self.needTries + 1
		self:ScheduleNeed()
	else
		self.needTries = 0
		local held = HeldVV()
		for who, h in pairs(self.hints) do
			if not h.officer then          -- officer attestations are never dropped this way
				local more = false
				for c, e in pairs(h.vv) do
					if e.s > (held[c] and held[c].s or 0) then more = true; break end
				end
				if more then
					h.tries = h.tries + 1
					if h.tries >= 2 then self.hints[who] = nil end
				end
			end
		end
	end
end

------------------------------------------------
-- 14.6 responder election and paging
------------------------------------------------
-- plan{c = their start s}, gap{c = floor}|nil, any
local function BuildPlan(theirVV)
	local j = J()
	local st = j:Get()
	local plan, gap, any = {}, nil, false
	for c, e in pairs(j:VV()) do
		local from = theirVV[c] and theirVV[c].s or 0
		if e.s > from then
			plan[c] = from
			any = true
			local fl = st.floor[c]
			if type(fl) == "table" and IsInt(fl.s) and from < fl.s then
				gap = gap or {}
				gap[c] = { s = fl.s, h = fl.h }
			end
		end
	end
	return plan, gap, any
end

function E:ConsiderServe(requester, theirVV)
	if not J():Ready() then return end
	local plan, gap, any = BuildPlan(theirVV)
	if not any then return end
	local sig = Sig(theirVV)
	local sv = self.served[requester]
	if sv and GetTime() - sv.at < C.NEED_COOLDOWN and sv.sig == sig then return end
	local p = self.pending
	if p and p.count >= C.MAX_NEEDS and not p.requesters[requester] then return end
	if not p then
		p = { requesters = {}, count = 0, start = {}, createdAt = GetTime() }
		self.pending = p
	end
	if not p.requesters[requester] then
		p.requesters[requester] = sig
		p.count = p.count + 1
	end
	for c, from in pairs(plan) do
		if p.start[c] == nil or from < p.start[c] then p.start[c] = from end
	end
	if gap then
		p.gap = p.gap or {}
		for c, f in pairs(gap) do p.gap[c] = f end
	end
	if not p.timer then
		p.timer = true
		local delay
		if IsMeOfficer() then
			delay = C.WINDOW + random()                 -- officers first
		else
			local me = CommDKP.PRM.Store.CanonicalName(CommDKP:GetPlayerName()) or ""
			local h = tonumber(CommDKP.PRM.Hash.H32_SHA(me .. sig), 16) or 0
			delay = C.WINDOW + 2 + 3 * h / 4294967296   -- members ordered by hash
		end
		After(delay, function() E:SendPlan(p) end)
	end
end

-- Coverage: another responder's BATCH reached my planned max on every planned chain since `since`.
local function Covered(start, since)
	local vv = J():VV()
	local any = false
	for c in pairs(start) do
		any = true
		local r = E.reach[c]
		if not (r and r.at >= since and r.s >= (vv[c] and vv[c].s or 0)) then return false end
	end
	return any
end

local function PageBudgetLeft()
	local now, keep = GetTime(), {}
	for _, t in ipairs(E.pageLog) do
		if now - t < C.PAGE_BUDGET_WINDOW then keep[#keep + 1] = t end
	end
	E.pageLog = keep
	return C.PAGE_BUDGET - #keep
end

function E:SendPlan(p)
	if self.pending ~= p then return end        -- cancelled by coverage
	self.pending = nil
	local j = J()
	if not j:Ready() then return end
	if CommDKP:IsMessagingRestricted() then self.reannounce = true; return end
	if Covered(p.start, p.createdAt) then return end
	local st = j:Get()
	local vv = j:VV()
	local ops = {}
	for c, from in pairs(p.start) do
		local ch, top = st.log[c], vv[c] and vv[c].s or 0
		if top - from > C.MAX_LOG_OPS then top = from end      -- R-46R-1 B-1: corrupt store; keep the loop bounded
		for s = from + 1, top do
			local op = ch and ch[s]
			if type(op) == "table" and st.q[c .. SEP .. s] == nil then ops[#ops + 1] = op end     -- verified only
		end
	end
	if #ops == 0 and not p.gap then return end
	table.sort(ops, function(a, b)
		if a.c ~= b.c then return a.c < b.c end
		return a.s < b.s
	end)
	local reqs = {}
	for who in pairs(p.requesters) do reqs[#reqs + 1] = who end
	table.sort(reqs)
	local now = GetTime()
	for who, sig in pairs(p.requesters) do self.served[who] = { at = now, sig = sig } end
	for who, sv in pairs(self.served) do
		if now - sv.at > 300 then self.served[who] = nil end
	end
	self:StreamPage({ ops = ops, i = 1, n = 0, size = 20, since = now, start = p.start, gap = p.gap,
		to = CommDKP.PRM.Hash.H32_SHA(table.concat(reqs, ",")) })
end

local function EncodeKind(k, d)
	local env = E:BuildEnvelope(k, d)
	return env and E:Encode(env)
end

-- Greedy fill to <= MAX_PAGE encoded bytes. Returns text, opCount | nil, "toobig" | nil.
local function FillPage(stream)
	local ops, i = stream.ops, stream.i
	local n = math.min(stream.size, #ops - i + 1)
	local text, page
	for _ = 1, 5 do
		page = {}
		for k = 0, n - 1 do page[#page + 1] = ops[i + k] end
		text = EncodeKind("BATCH", { ops = page, n = stream.n + 1, more = (i + n - 1) < #ops,
			gap = stream.n == 0 and stream.gap or nil, to = stream.to })
		if not text then return nil end
		if #text > C.MAX_PAGE then
			if n <= 1 then return nil, "toobig" end
			n = math.max(1, math.min(n - 1, floor(n * C.MAX_PAGE / #text)))
		elseif #text < C.MAX_PAGE * 0.6 and (i + n - 1) < #ops then
			local grow = math.min(floor(n * C.MAX_PAGE / #text), #ops - i + 1)
			if grow <= n then break end
			n = grow
		else
			break
		end
	end
	if #text > C.MAX_PAGE then return nil, "toobig" end
	return text, #page
end

function E:StreamPage(stream)
	if not J():Ready() then return end
	if stream.i > #stream.ops and not (stream.n == 0 and stream.gap) then return end
	if PageBudgetLeft() <= 0 then Trace("gsync: page budget exhausted"); return end
	if stream.n > 0 and Covered(stream.start, stream.since) then return end
	local text, count
	if stream.i > #stream.ops then          -- gap-only page
		text = EncodeKind("BATCH", { ops = {}, n = 1, more = false, gap = stream.gap, to = stream.to })
		count = 0
	else
		text, count = FillPage(stream)
		if not text then
			if count == "toobig" then stream.i = stream.i + 1; return self:StreamPage(stream) end
			return
		end
	end
	if not text or not self:SendEncoded("BATCH", text, "BULK") then return end   -- a dropped page aborts the stream
	self.pageLog[#self.pageLog + 1] = GetTime()
	stream.n, stream.i, stream.size = stream.n + 1, stream.i + count, math.max(1, count)
	if stream.i <= #stream.ops then
		After(ceil(#text / C.REFILL_BYTES), function() E:StreamPage(stream) end)
	end
end

------------------------------------------------
-- 14.7 ingest: validate -> hash -> Trust -> store -> Adapter
------------------------------------------------
local MAX_OPS_PER_MSG = 400

local function Ingest(list, sender)
	local j, tr = J(), Tr()
	local st = j:Get()
	if not (st and j:Ready()) or type(list) ~= "table" then return end
	local gk = j:Key()
	local verified, seen = {}, {}
	local function addVerified(op)
		local key = op.c .. SEP .. op.s
		if not seen[key] then seen[key] = true; verified[#verified + 1] = op end
	end
	for i, op in ipairs(list) do
		if i > MAX_OPS_PER_MSG then break end
		if type(op) == "table" and j.Validate(op) and op.h == j.OpHash(gk, op) then
			local verdict, why = tr:Classify(op, sender)
			if verdict == "verified" or verdict == "quarantine" then
				if verdict == "verified" and why == "L2" then      -- the anchored path vouches for quarantined predecessors
					for _, p in ipairs(tr:Anchored(op) or {}) do
						if p ~= op and st.q[p.c .. SEP .. p.s] ~= nil then
							st.q[p.c .. SEP .. p.s] = nil
							addVerified(p)
						end
					end
				end
				local held = type(st.log[op.c]) == "table" and st.log[op.c][op.s] ~= nil
				if verdict == "quarantine" and not held and j:QCount() >= C.MAX_QUARANTINE then
					if not E.quarantineFullTraced then       -- R-46R-1 B-2: keep the earliest, drop the rest
						E.quarantineFullTraced = true
						if E.Trace then E:Trace("quarantine full (" .. C.MAX_QUARANTINE .. "): dropping new quarantined ops") end
					end
				elseif Put(op, verdict) ~= false then
					if verdict == "verified" then j:Observe(op.L); addVerified(op) end
				end
			end
		end
	end
	tr:Recheck()      -- hands whatever it releases from quarantine to the Adapter itself
	local A = GS.Adapter
	if #verified > 0 and A and A.ApplyVerified then A:ApplyVerified(verified) end
end

E.H.HEAD = function(self, d, sender)
	if type(d) ~= "table" then return end
	local j, tr = J(), Tr()
	local vv = CleanVV(d.vv)
	local officer = tr:IsOfficer(sender)
	if officer then
		for c, e in pairs(vv) do j:NoteHeard(c, e.s) end      -- R-46R-1 B-1: non-officer HEADs are hints only
		tr:Attest(sender, d.vv, d.e)
		self.officerHeads[sender] = { at = GetTime(), vv = vv }
	end
	AddHint(sender, vv, d.e, officer)
	local plan, _, any = BuildPlan(vv)
	if any then
		self:ConsiderServe(sender, vv)
		if IsMeOfficer() and not self.replyTimer then          -- officer reply-HEAD, cancelled by an overheard cover
			self.replyTimer = true
			local since = GetTime()
			After(1 + random() * 2, function()
				E.replyTimer = nil
				local mine = J():VV()
				for _, h in pairs(E.officerHeads) do
					if h.at >= since then
						local covers = true
						for c in pairs(plan) do
							if (h.vv[c] and h.vv[c].s or 0) < (mine[c] and mine[c].s or 0) then covers = false; break end
						end
						if covers then return end
					end
				end
				E:AnnounceHead("reply")
			end)
		end
	end
	self:CheckBehind()
end

E.H.NEED = function(self, d, sender)
	if type(d) ~= "table" then return end
	local vv = CleanVV(d.vv)
	local now = GetTime()
	for who, nd in pairs(self.overheardNeed) do
		if now - nd.at > 60 then self.overheardNeed[who] = nil end
	end
	self.overheardNeed[sender] = { at = now, vv = vv }
	self:ConsiderServe(sender, vv)
end

E.H.OP = function(self, d, sender)
	if type(d) ~= "table" or type(d.op) ~= "table" then return end
	Ingest({ d.op }, sender)
	self:CheckBehind()
end

E.H.BATCH = function(self, d, sender)
	if type(d) ~= "table" or type(d.ops) ~= "table" then return end
	local now = GetTime()
	self.lastPageAt = now
	local reach = {}
	for i, op in ipairs(d.ops) do
		if i > MAX_OPS_PER_MSG then break end
		if type(op) == "table" and type(op.c) == "string" and IsInt(op.s) and op.s > (reach[op.c] or 0) then reach[op.c] = op.s end
	end
	for c, s in pairs(reach) do
		local r = self.reach[c]
		if not r or s >= r.s or now - r.at > 60 then self.reach[c] = { s = s, at = now } end
	end
	local p = self.pending
	if p and Covered(p.start, p.createdAt) then self.pending = nil end      -- coverage cancel
	Ingest(d.ops, sender)
	if type(d.gap) == "table" then
		local held = HeldVV()
		for c, f in pairs(d.gap) do
			if type(c) == "string" and type(f) == "table" and IsInt(f.s) and (held[c] and held[c].s or 0) < f.s then
				SetDiverged("gap", sender)
				break
			end
		end
	end
	if self.watching then self:ArmRetry() end
	self:CheckBehind()
end

E.H.CP = function(self, d, sender)
	if type(d) ~= "table" or not Tr():IsOfficer(sender) then return end
	local A = GS.Adapter
	if A and A.ScheduleDigestCheck then A:ScheduleDigestCheck(CleanVV(d.vv), d.dg, sender, d.e) end     -- §11.9 (46H)
end

------------------------------------------------
-- 14.9 state
------------------------------------------------
function E:State()
	local j = J()
	if not j:Ready() then return { state = "up_to_date" } end
	local st = j:Get()
	if st.div ~= nil then return { state = "diverged" } end
	local missing = self:Missing()
	if missing > 0 then return { state = "behind", missing = missing } end
	local now = GetTime()
	local A = GS.Adapter
	if now - self.lastNeedAt <= C.SYNC_SECONDS or now - self.lastPageAt <= C.SYNC_SECONDS
		or (A and type(A.applyPending) == "number" and A.applyPending > 0) then
		return { state = "syncing" }
	end
	if next(st.q) ~= nil then return { state = "unverified" } end
	return { state = "up_to_date" }
end

------------------------------------------------
-- 14.5 / 14.8 events: login HEAD, officer interval, lockdown re-announce
------------------------------------------------
local function Reannounce()
	After(2, function()
		if E.reannounce and not CommDKP:IsMessagingRestricted() then
			E.reannounce = false
			E:AnnounceHead("reannounce")
			E:CheckBehind()
		end
	end)
end

local function OfficerTick()
	if IsInGuild() and IsMeOfficer() then E:AnnounceHead("interval") end
	After(C.HEAD_INTERVAL_OFFICER, OfficerTick)
end

if CreateFrame and not E.frame then
	local f = CreateFrame("Frame")
	E.frame = f
	f:RegisterEvent("PLAYER_ENTERING_WORLD")
	f:RegisterEvent("ENCOUNTER_END")
	f:RegisterEvent("PLAYER_REGEN_ENABLED")
	f:SetScript("OnEvent", GM(function(_, event)
		if event == "PLAYER_ENTERING_WORLD" then
			if E.started then return end
			E.started = true
			After(C.HEAD_LOGIN_DELAY, function() E:AnnounceHead("login") end)
			After(C.HEAD_INTERVAL_OFFICER, OfficerTick)
			After(60, function() if J():Ready() then J():Prune() end end)
			After(20, function() local t = Tr(); if t and J():Ready() then t:Recheck() end end)      -- §12.5 (R-46R-1 M-4)
			local me = CommDKP.PRM.Store.CanonicalName(CommDKP:GetPlayerName()) or ""      -- hash jitter: no shared PRNG draw (7a)
			local jitter = (tonumber(CommDKP.PRM.Hash.H32_SHA(me .. "|boot|" .. tostring(GetTime())), 16) or 0) % (C.BOOTSTRAP_JITTER + 1)
			After(C.BOOTSTRAP_WAIT + jitter, function()
				local A = GS.Adapter
				if A and A.Bootstrap then A:Bootstrap() end
			end)
		else
			Reannounce()
		end
	end))
end
