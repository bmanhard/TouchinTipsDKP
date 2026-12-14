if select(2, ...).AbortLoadForMigration then return end
-- LootDrop/Tracker.lua: auction, award & disenchant tracking + session lifetime (AD-48 §5, CDKP-044 chunk 48E).
-- Display-only: reads CommDKP_Loot / CommDKP_MinBids / CommDKP.BidTimer and writes ONLY LD.session. Legacy files are not edited:
-- post-wraps on CommDKP:StartBidTimer / LootHistory_Update / RefreshPriceTable call the original first and return its results unchanged.
-- Window/Filter/Chat are resolved at call time through CommDKP.LootDrop. Load order: after Modules/LootDrop/Announce.lua.
local _, core = ...
local CommDKP = core.CommDKP

local LD = CommDKP.LootDrop or {}
CommDKP.LootDrop = LD
local Model = LD.Model
LD.session = LD.session or (Model and Model.New and Model.New()) or nil

local Tracker = LD.Tracker or {}
LD.Tracker = Tracker

local pcall, type, pairs, ipairs, tonumber, tostring = pcall, type, pairs, ipairs, tonumber, tostring
local min = math.min

local function IsSecret(v) return issecretvalue ~= nil and v ~= nil and issecretvalue(v) end
local function Now() return (GetTime and GetTime()) or 0 end

-- Errors in LootDrop work never interrupt the wrapped original (§5).
local function Safe(fn, ...)
	local ok, err = pcall(fn, ...)
	if not ok and geterrorhandler then pcall(geterrorhandler(), err) end
	return ok
end

-- M-48.2: last LD.Busy() value painted, so an external auction (BidInProgress/BiddingInProgress) repaints the buttons.
local paintedBusy = nil
local function CurrentBusy()
	if type(LD.Busy) ~= "function" then return nil end
	local ok, b = pcall(LD.Busy)
	if not ok then return nil end
	return b and true or false
end

local function RefreshWindow()
	local W = LD.Window
	paintedBusy = CurrentBusy()
	if W and W.Refresh then pcall(W.Refresh, W) end
end

local function HasLocalTest(s)
	for _, sec in ipairs(s.sections) do if sec.localTest then return true end end
	return false
end

-- True while some row (fixtures included, R-48.7) can still change state, or a bid is in progress (busy poll).
local function NeedsTicker(s)
	if CurrentBusy() == true then return true end
	for _, sec in ipairs(s.sections) do
		if not sec.retired then                              -- R-48.10.5: retired sections are read-only history
			for _, row in ipairs(sec.rows) do
				if not LD.RESOLVED[row.state] then return true end
			end
		end
	end
	return false
end

------------------------------------------------
-- 5.2 Award reconciliation (per attached context, R-48.9)
------------------------------------------------
-- DB may not exist yet (login ordering) and GetTable may fail on a half-initialised context: treat both as "no table".
local function LootTable()
	if not core.DB then return nil end
	local ok, t = pcall(CommDKP.GetTable, CommDKP, CommDKP_Loot, true)
	return ok and type(t) == "table" and t or nil
end

local function SafeTable(sv)
	if not core.DB then return nil end
	local ok, t = pcall(CommDKP.GetTable, CommDKP, sv, true)
	return ok and type(t) == "table" and t or nil
end

-- R-48.9: LD.Ctx helpers are resolved at call time (Announce.lua defines them); every one degrades when PRM is absent.
local function CtxResolve(sec)
	local C = LD.Ctx
	if C then return C.Resolve(sec) end
	return nil, true, false
end

local function CtxKey(ctx)
	local C = LD.Ctx
	return C and C.Key(ctx) or "~"
end

-- Runs fn(...) in ctx (pcall-wrapped). Errors are reported, never thrown. A refused WithContext returns nothing: callers nil-check.
local function InCtx(ctx, fn, ...)
	local C = LD.Ctx
	local ok, a, b
	if C then ok, a, b = C.In(ctx, fn, ...) else ok, a, b = pcall(fn, ...) end
	if not ok then
		if geterrorhandler then pcall(geterrorhandler(), a) end
		return nil
	end
	return a, b
end

-- Pre-session history never resolves rows: every index in the top 25 is marked seen without matching.
-- Runs INSIDE the context of `key` (R-48.9 per-context ledger: s.ledger[key] = { seeded = <loot table>, seen = { [index] = true } }).
local function SeedLedger(s, key, loot)
	s.ledger = s.ledger or {}
	local L = { seeded = loot, seen = {} }
	s.ledger[key] = L
	if loot then
		for i = 1, min(#loot, 25) do
			local e = loot[i]
			if type(e) == "table" and e.index ~= nil then L.seen[e.index] = true end
		end
	end
	return L
end

local function EnsureLedger(s, key)
	local loot = LootTable()
	local L = s.ledger and s.ledger[key]
	if not L or L.seeded ~= loot then L = SeedLedger(s, key, loot) end
	return loot, L
end

-- Seed the ledger of ctx (no-op for an unusable / refused context).
local function EnsureSeeded(s, ctx)
	local key = CtxKey(ctx)
	InCtx(ctx, function() EnsureLedger(s, key) end)
end

local function ClassOf(player)
	if type(player) ~= "string" then return nil end
	local dkp = SafeTable(CommDKP_DKPTable)
	if not dkp then return nil end
	local found = CommDKP:Table_Search(dkp, player, "player")
	if type(found) == "table" and found[1] then
		local idx = found[1][1]
		local entry = type(idx) == "number" and dkp[idx] or nil
		return entry and entry.class or nil
	end
	return nil
end

-- One context group; runs inside the group's context. Returns whether any row changed.
local function ReconcileGroup(s, key, scope)
	local changed = false
	local loot, L = EnsureLedger(s, key)
	if loot then
		for i = 1, min(#loot, 25) do
			local e = loot[i]
			if type(e) == "table" and e.index ~= nil and not L.seen[e.index] and e.reassigned ~= true then
				L.seen[e.index] = true
				local link = e.loot
				if type(link) == "string" and not IsSecret(link) then
					local ik = link:match("|Hitem:(%d+)")
					if ik and Model.OnAward(s, ik, e.player, e.cost, ClassOf(e.player), scope) then changed = true end
				end
			elseif type(e) == "table" and e.index ~= nil then
				L.seen[e.index] = true
			end
		end
	end
	-- 5.3 Disenchants: the per-item counter rising above the value captured at bid start (this context's MinBids)
	local minBids = SafeTable(CommDKP_MinBids)
	if minBids then
		for _, sec in ipairs(s.sections) do
			if scope[sec] then
				for _, row in ipairs(sec.rows) do
					if (row.state == LD.STATES.ACTIVE or row.state == LD.STATES.NOBIDS or (row.state == LD.STATES.WAITING and row.opened)) and row.itemKey then
						local cur = tonumber((minBids[row.itemKey] or minBids[tonumber(row.itemKey)] or {}).disenchants) or 0
						if cur > (row.deBase or 0) and Model.OnDisenchant(s, row.itemKey, scope) then changed = true end
					end
				end
			end
		end
	end
	return changed
end

function Tracker.Reconcile()
	local s = LD.session
	if not s then return end
	-- group sections by their attached context (first-seen order); nil cid = the active context (legacy)
	local groups, order = {}, {}
	for _, sec in ipairs(s.sections) do
		if not sec.retired then
			local ctx, usable = CtxResolve(sec)
			local key = CtxKey(ctx)
			local g = groups[key]
			if not g then
				g = { ctx = ctx, usable = usable, key = key, scope = {} }
				groups[key] = g
				order[#order + 1] = g
			end
			g.scope[sec] = true
		end
	end
	local changed = false
	for _, g in ipairs(order) do
		if g.usable then                                     -- unusable team: fail closed, rows stay as they are
			if InCtx(g.ctx, ReconcileGroup, s, g.key, g.scope) == true then changed = true end
		end
	end
	if changed then RefreshWindow() end
	return changed
end

------------------------------------------------
-- 5.4 Timer (single source = CommDKP.BidTimer) and ticker
------------------------------------------------
local function TimerRunning()
	local t = CommDKP.BidTimer
	return t ~= nil and t:IsShown() == true and t:GetScript("OnUpdate") ~= nil
end

-- Seconds left on the bid timer bar (extensions included), or nil when it is not running.
function Tracker.Remaining()
	local t = CommDKP.BidTimer
	if not t or not TimerRunning() then return nil end
	local _, mx = t:GetMinMaxValues()
	local v = t:GetValue()
	if type(mx) ~= "number" or type(v) ~= "number" then return nil end
	return mx - v
end

local ticker, tickN = nil, 0

function Tracker.Tick()
	local s = LD.session
	if not s then return end
	local rev = s.rev
	local active = Model.ActiveRow(s)
	if active and active.phase == "open" and not TimerRunning() then
		Model.OnBidEnd(s, Now())
	end
	tickN = tickN + 1
	if tickN % 5 == 0 then
		Tracker.Reconcile()
		Model.Tick(s, Now())
	end
	local W = LD.Window
	local busy = CurrentBusy()
	if paintedBusy == nil then paintedBusy = busy end
	if s.rev ~= rev or (paintedBusy ~= nil and busy ~= nil and busy ~= paintedBusy) then
		RefreshWindow()
	elseif W and W.UpdateTimer then
		pcall(W.UpdateTimer, W, Tracker.Remaining())
	end
	if not NeedsTicker(s) then Tracker.StopTicker() end
end

function Tracker.StartTicker()
	if ticker or not (C_Timer and C_Timer.NewTicker) then return end
	tickN = 0
	ticker = C_Timer.NewTicker(0.2, function() Safe(Tracker.Tick) end)
end

function Tracker.StopTicker()
	if ticker then ticker:Cancel(); ticker = nil end
end

function Tracker.HasTicker() return ticker ~= nil end

------------------------------------------------
-- 5.1 Bid start
------------------------------------------------
-- R-48.11 D-1: the section-context MinBids `disenchants` count (0 for an unusable / refused context).
function Tracker.DEBase(sec, itemKey)
	if not sec or not itemKey then return 0 end
	local ctx, usable = CtxResolve(sec)
	if not usable then return 0 end
	return tonumber(InCtx(ctx, function()
		local minBids = SafeTable(CommDKP_MinBids)
		return minBids and (minBids[itemKey] or minBids[tonumber(itemKey)] or {}).disenchants or 0
	end)) or 0
end

-- AD-54 A-2: mirror CommDKP.BidAck onto the matching open ACTIVE row of the same context (itemKey + context key).
function Tracker.SyncAck()
	local s = LD.session
	if not s then return end
	local BA = CommDKP.BidAck
	local ack = BA and BA.Get and BA:Get() or nil
	local match = ack and function(sec)
		local k = CtxKey((CtxResolve(sec)))
		return k == ack.cid or (k == "~" and ack.cid == "g")
	end
	if Model.SetAck(s, ack, match) then RefreshWindow() end
end

function Tracker.OnBidStart(title)
	local s = LD.session
	if not s or type(title) ~= "string" or IsSecret(title) then return end
	local key = title:match("|Hitem:(%d+)")
	if not key then return end
	local _, sec = Model.FindPending(s, key)
	local deBase = Tracker.DEBase(sec, key)
	Model.OnBidStart(s, key, Now(), deBase)
	Tracker.SyncAck()                                        -- AD-54: an ack that arrived before the row turned active
	Tracker.StartTicker()                                    -- R-48.7: always, even for an unlisted/external auction (busy poll)
	RefreshWindow()
end

------------------------------------------------
-- 5.6 Session lifetime (G1-b, A-7)
------------------------------------------------
Tracker.grouped = nil                                    -- nil = unknown (login / tests): the first solo event runs
function Tracker.OnRosterUpdate()
	local s = LD.session
	if not s then return end
	if IsInGroup() then Tracker.grouped = true; return end
	if Tracker.grouped == false then return end              -- idempotent: one run per grouped -> solo transition
	Tracker.grouped = false
	Model.Park(s)                                            -- R-48.10.4: keep sections (retired), ledgers and dedup memory
	if not NeedsTicker(s) then Tracker.StopTicker() end
	if LD.Filter and LD.Filter.Clear then pcall(LD.Filter.Clear) end
	if LD.Chat and LD.Chat.Clear then pcall(LD.Chat.Clear, LD.Chat) end
	local W = LD.Window
	if W and W.Hide and not HasLocalTest(s) then pcall(W.Hide, W) end
	RefreshWindow()
end

------------------------------------------------
-- Install (idempotent, once from PLAYER_LOGIN)
------------------------------------------------
local function PostWrap(owner, name, after)
	local orig = owner[name]
	if type(orig) ~= "function" then return end
	owner[name] = function(...)
		local a, b, c, d = orig(...)
		Safe(after, ...)
		return a, b, c, d
	end
end

function Tracker:Install()
	if Tracker.installed then return end
	Tracker.installed = true
	-- start bid (auctioneer local; Guild receivers via CommandReceived and Team receivers via PRM CMD both end in StartBidTimer)
	PostWrap(CommDKP, "StartBidTimer", function(_, _, title) Tracker.OnBidStart(title) end)
	-- latency-only award/disenchant triggers (the ticker is the guarantee)
	PostWrap(CommDKP, "LootHistory_Update", function() Tracker.Reconcile() end)
	PostWrap(CommDKP, "RefreshPriceTable", function() Tracker.Reconcile() end)
	-- a new section: seed first (so earlier awards stay history) and wake the ticker
	local origAdd = Model.AddSection
	Model.AddSection = function(sess, src, ...)
		if sess == LD.session then
			local ctx, usable = CtxResolve({ cid = type(src) == "table" and src.cid or nil })
			if usable then Safe(EnsureSeeded, sess, ctx) end
		end
		local sec = origAdd(sess, src, ...)
		if sec and sess == LD.session then Tracker.StartTicker() end
		return sec
	end
end

if type(CreateFrame) == "function" then
	local f = CreateFrame("Frame")
	Tracker.frame = f
	f:RegisterEvent("PLAYER_LOGIN")
	f:RegisterEvent("GROUP_ROSTER_UPDATE")
	f:SetScript("OnEvent", function(_, event)
		if event == "PLAYER_LOGIN" then
			Safe(Tracker.Install, Tracker)
		elseif event == "GROUP_ROSTER_UPDATE" then
			Safe(Tracker.OnRosterUpdate)
		end
	end)
end
