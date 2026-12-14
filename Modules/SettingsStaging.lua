if select(2, ...).AbortLoadForMigration then return end
--[[
	CDKP-042 (AD-47 §3, chunk 47F): memory-only settings staging engine for the Looting Modes window and the DKP
	Options tab. GM-side module, deliberately outside Modules/PRM/ (PRM never references it).

	- The session lives in S.session only: never under core.DB or any SavedVariable.
	- No SendAddonMessage* here. Legacy sends (later chunks) go through CommDKP.Sync:SendData (CommGate-wrapped).
	- Pure helpers sit on S.Pure so the headless suite can load this file with a stub core: nothing touches a frame
	  at load time.
	- Load order: immediately after Modules/PRM/TeamTab.lua (AD-47 §8.1).
--]]

local _, core = ...
local CommDKP = core.CommDKP
local L = core.L or {}

local S = {}
CommDKP.SettingsStaging = S
S.Pure = {}
local P = S.Pure

local type, pairs, ipairs, tostring, tonumber = type, pairs, ipairs, tostring, tonumber
local sort, concat = table.sort, table.concat

------------------------------------------------
-- §3.2 surfaces and owned leaves
------------------------------------------------
S.TABLES = { "modes", "DKPBonus", "MinBidBySlot", "MaxBidBySlot" }
S.SLOTS = { "Head", "Neck", "Shoulders", "Cloak", "Chest", "Bracers", "Hands", "Belt", "Legs", "Boots",
	"Ring", "Trinket", "OneHanded", "TwoHanded", "OffHand", "Range", "Other" }
S.DKP_BONUS = { "OnTimeBonus", "BossKillBonus", "CompletionBonus", "NewBossKillBonus", "UnexcusedAbsence",
	"DecayPercentage", "BidTimer", "StandbyPercentage" }
S.SURFACES = { "looting", "dkp" }

local SLOT_SET, BONUS_SET = {}, {}
for _, s in ipairs(S.SLOTS) do SLOT_SET[s] = true end
for _, k in ipairs(S.DKP_BONUS) do BONUS_SET[k] = true end

-- path = "tbl.k1.k2"; returns "looting" | "dkp" | nil (nil = not staged, never diffed or committed)
function P.Owner(path)
	if type(path) ~= "string" then return nil end
	local tbl, rest = path:match("^([^%.]+)%.(.+)$")
	if not tbl then return nil end
	if tbl == "modes" then
		local first = rest:match("^([^%.]+)")
		if first == "ZeroSumBank" then return nil end
		return "looting"
	elseif tbl == "DKPBonus" then
		if rest == "AutoIncStandby" then return "looting" end
		if BONUS_SET[rest] then return "dkp" end
		return nil
	elseif tbl == "MinBidBySlot" or tbl == "MaxBidBySlot" then
		if SLOT_SET[rest] then return "dkp" end
		return nil
	end
	return nil
end

------------------------------------------------
-- §3.4 pure helpers
------------------------------------------------
local function DeepCopy(t, skipZSB)
	local out = {}
	for k, v in pairs(t) do
		if not (skipZSB and k == "ZeroSumBank") then
			if type(v) == "table" then out[k] = DeepCopy(v) else out[k] = v end
		end
	end
	return out
end

function P.Copy(t, isModes)
	if type(t) ~= "table" then return {} end
	return DeepCopy(t, isModes)
end

local function CopyTbl(name, t) return P.Copy(t, name == "modes") end

local function FlattenInto(prefix, t, out)
	for k, v in pairs(t) do
		local p = prefix .. "." .. tostring(k)
		if type(v) == "table" then FlattenInto(p, v, out) else out[p] = v end
	end
end

-- Flatten(tbl, t) -> { ["tbl.a"]=v, ["tbl.b.c"]=v }; non-table leaves only
function P.Flatten(tbl, t)
	local out = {}
	if type(t) == "table" then FlattenInto(tbl, t, out) end
	return out
end

-- Same semantics as Ops.lua SameValue: a number and its string form are equal; nil equals only nil.
function P.Same(a, b)
	if a == b then return true end
	if type(a) == "table" or type(b) == "table" then
		if type(a) ~= "table" or type(b) ~= "table" then return false end
		for k, v in pairs(a) do if not P.Same(v, b[k]) then return false end end
		for k in pairs(b) do if a[k] == nil then return false end end
		return true
	end
	if a == nil or b == nil then return false end
	local n = tonumber(a)
	return n ~= nil and n == tonumber(b)
end

-- Row order
local ORDER_LIST = {
	"modes.mode",
	"modes.costvalue", "modes.rounding", "modes.CostSelection", "modes.Inflation", "modes.MaxBehavior",
	"modes.ZeroSumBidType", "modes.ZeroSumRoll", "modes.channels.whisper", "modes.channels.raid",
	"modes.channels.guild", "modes.AntiSnipe", "modes.SubZeroBidding", "modes.AllowNegativeBidders",
	"modes.RollMode", "modes.rolls.min", "modes.rolls.max", "modes.rolls.UsePerc", "modes.rolls.AddToMax",
	"modes.rolls.maxKarma",
	"modes.AutoAward", "DKPBonus.AutoIncStandby", "modes.AnnounceBid", "modes.AnnounceBidName",
	"modes.AnnounceRaidWarning", "modes.DeclineLowerBids", "modes.StandbyOptIn", "modes.AnnounceAward",
	"modes.BroadcastBids", "modes.StoreBids", "modes.OnlineOnly", "modes.SameZoneOnly",
	"modes.AnnounceLoot", "modes.AnnounceQuality",   -- CDKP-044 (AD-48 §6.2): after SameZoneOnly, T42 order unchanged
}
for _, k in ipairs(S.DKP_BONUS) do ORDER_LIST[#ORDER_LIST + 1] = "DKPBonus." .. k end
for _, s in ipairs(S.SLOTS) do ORDER_LIST[#ORDER_LIST + 1] = "MinBidBySlot." .. s end
for _, s in ipairs(S.SLOTS) do ORDER_LIST[#ORDER_LIST + 1] = "MaxBidBySlot." .. s end
S.ORDER = {}
for i, p in ipairs(ORDER_LIST) do S.ORDER[p] = i end

local function OrderLess(a, b)
	local ia, ib = S.ORDER[a], S.ORDER[b]
	if ia and ib then return ia < ib end
	if ia then return true end
	if ib then return false end
	return a < b
end

-- Labels
local LABEL_KEY = {
	["modes.costvalue"] = "ITEMCOSTTYPES", ["modes.rounding"] = "DKPROUNDING",
	["modes.CostSelection"] = "COSTAUTOUPDATEVALUE", ["modes.Inflation"] = "INFLATION",
	["modes.MaxBehavior"] = "MAXBIDBEHAVIOR", ["modes.ZeroSumBidType"] = "BIDMETHOD",
	["modes.AntiSnipe"] = "ANTISNIPE", ["modes.SubZeroBidding"] = "SUBZEROBIDDING",
	["modes.AllowNegativeBidders"] = "ALLOWNEGATIVEBIDDERS", ["modes.RollMode"] = "ROLLSUBMODE",
	["modes.rolls.min"] = "MINIMUMROLL", ["modes.rolls.max"] = "MAXIMUMROLL",
	["modes.rolls.AddToMax"] = "ADDTOMAXROLL", ["modes.rolls.UsePerc"] = "USEPERCENTAGE",
	["modes.rolls.maxKarma"] = "STAGE_LBL_MAXKARMA", ["modes.mode"] = "STAGE_LBL_MODE",
	["modes.AutoAward"] = "AUTOAWARD", ["DKPBonus.AutoIncStandby"] = "INCLUDESTANDBY",
	["modes.AnnounceBid"] = "ANNOUNCEBID", ["modes.AnnounceBidName"] = "INCLUDENAME",
	["modes.AnnounceRaidWarning"] = "ANNOUNCEINRAIDWARNING", ["modes.DeclineLowerBids"] = "DECLINELOWBIDS",
	["modes.StandbyOptIn"] = "STANDBYOPTIN", ["modes.AnnounceAward"] = "ANNOUNCEAWARD",
	["modes.BroadcastBids"] = "BROADCASTBIDS", ["modes.StoreBids"] = "LOGBIDS",
	["modes.OnlineOnly"] = "ONLINEONLY", ["modes.SameZoneOnly"] = "INZONEONLY",
	["modes.AnnounceLoot"] = "MODES_ANNOUNCE_CHECK", ["modes.AnnounceQuality"] = "MODES_QUALITY_LABEL",
	["DKPBonus.OnTimeBonus"] = "ONTIMEBONUS", ["DKPBonus.BossKillBonus"] = "BOSSKILLBONUS",
	["DKPBonus.CompletionBonus"] = "RAIDCOMPLETIONBONUS", ["DKPBonus.NewBossKillBonus"] = "NEWBOSSKILLBONUS",
	["DKPBonus.UnexcusedAbsence"] = "UNEXCUSEDABSENCE", ["DKPBonus.DecayPercentage"] = "DECAYPERCENTAGE",
	["DKPBonus.BidTimer"] = "BIDTIMER", ["DKPBonus.StandbyPercentage"] = "STANDBYPERCENTAGE",
}
local CHANNEL_KEY = { whisper = "WHISPER", raid = "RAID", guild = "GUILD" }

local function Lx(key, fallback) return L[key] or fallback or key end

function P.Label(path)
	if path == "modes.ZeroSumRoll" then return Lx("BIDMETHOD") .. " · " .. Lx("ROLL") end
	local ch = path:match("^modes%.channels%.([^%.]+)$")
	if ch and CHANNEL_KEY[ch] then
		return Lx("COMMANDCHANNELS") .. " · " .. Lx(CHANNEL_KEY[ch])
	end
	local minSlot = path:match("^MinBidBySlot%.(.+)$")
	if minSlot then return (L.STAGE_LBL_MINSLOT or "Min bid: %s"):format(minSlot) end
	local maxSlot = path:match("^MaxBidBySlot%.(.+)$")
	if maxSlot then return (L.STAGE_LBL_MAXSLOT or "Max bid: %s"):format(maxSlot) end
	local key = LABEL_KEY[path]
	if key then return Lx(key, path:match("([^%.]+)$")) end
	return path:match("([^%.]+)$") or path
end

local MODE_KEY = { "MINBIDVALUESHEAD", "STATICITEMVALUESHEAD", "ROLLBIDDINGHEAD", "ZEROSUMHEAD" }
local MODE_NAME = { ["Minimum Bid Values"] = 1, ["Static Item Values"] = 2, ["Roll Based Bidding"] = 3, ["Zero Sum"] = 4 }
local COSTSEL_KEY = { ["First Bidder"] = "FIRSTBIDDER", ["Second Bidder"] = "SECONDBIDDER",
	["Second Bidder or Min"] = "SECONDBIDDERORMIN" }
local MAXBEH_KEY = { ["Max DKP"] = "MAXBIDBEHAVIORMAXDKP", ["Max Item Value"] = "MAXBIDBEHAVIORMAXITEMVALUE",
	["Min(Max DKP, Max Item Value)"] = "MAXBIDBEHAVIORMIN" }
local ZSTYPE_KEY = { ["Static"] = "STATIC", ["Minimum Bid"] = "MINIMUMBID" }

function P.Format(path, v)
	if v == nil then return "—" end
	if type(v) == "boolean" then return v and Lx("LOOTSTRIP_ON", "On") or Lx("LOOTSTRIP_OFF", "Off") end
	local key
	if path == "modes.mode" then
		key = MODE_KEY[MODE_NAME[v] or 0]
	elseif path == "modes.CostSelection" then
		key = COSTSEL_KEY[v]
	elseif path == "modes.MaxBehavior" then
		key = MAXBEH_KEY[v]
	elseif path == "modes.costvalue" then
		if type(v) == "string" then key = string.upper(v) end
	elseif path == "modes.ZeroSumBidType" then
		key = ZSTYPE_KEY[v]
	elseif path == "modes.AnnounceQuality" then
		key = "MODES_QUALITY_" .. tostring(v)
	end
	if key and L[key] then return tostring(L[key]) end
	return tostring(v)
end

local function OwnedLeaves(base, work, surface)
	local leaves, seen = {}, {}
	for _, tbl in ipairs(S.TABLES) do
		for _, src in ipairs({ base, work }) do
			local flat = P.Flatten(tbl, src and src[tbl])
			for path in pairs(flat) do
				if not seen[path] and P.Owner(path) == surface then
					seen[path] = true
					leaves[#leaves + 1] = path
				end
			end
		end
	end
	sort(leaves, OrderLess)
	return leaves
end

local function GetPath(t, path)
	local cur = t
	local first = true
	for seg in path:gmatch("[^%.]+") do
		if type(cur) ~= "table" then return nil end
		-- numeric string keys (e.g. a slot name never numeric) are looked up as written, then as number
		local nxt = cur[seg]
		if nxt == nil and tonumber(seg) then nxt = cur[tonumber(seg)] end
		cur = nxt
		first = false
	end
	return cur
end

function P.Diff(base, work, surface)
	local rows = {}
	base, work = base or {}, work or {}
	for _, path in ipairs(OwnedLeaves(base, work, surface)) do
		local old, new = GetPath(base, path), GetPath(work, path)
		if not P.Same(old, new) then
			rows[#rows + 1] = {
				path = path, label = P.Label(path),
				oldStr = P.Format(path, old), newStr = P.Format(path, new),
				old = old, new = new,
			}
		end
	end
	return rows
end

function P.Count(base, work, surface) return #P.Diff(base, work, surface) end

-- t[tbl-prefixed path] is relative to the container t: "modes.rolls.min" writes t.modes.rolls.min.
-- v == nil clears the key (AD-45 §3.2 "true or absent").
function P.WritePath(t, path, v)
	local segs = {}
	for seg in path:gmatch("[^%.]+") do segs[#segs + 1] = seg end
	local cur = t
	for i = 1, #segs - 1 do
		local nxt = cur[segs[i]]
		if type(nxt) ~= "table" then
			if v == nil then return end
			nxt = {}
			cur[segs[i]] = nxt
		end
		cur = nxt
	end
	cur[segs[#segs]] = v
end

-- Three-way rebase, per owned leaf. base/work/saved are { modes=, DKPBonus=, MinBidBySlot=, MaxBidBySlot= }.
-- Mutates work (unedited leaves follow saved) and base (= Copy(saved)). Returns the number of leaves changed in work.
function P.Rebase(base, work, saved)
	local changed = 0
	local savedC = {}
	for _, tbl in ipairs(S.TABLES) do savedC[tbl] = CopyTbl(tbl, saved and saved[tbl]) end
	for _, surface in ipairs(S.SURFACES) do
		local paths = {}
		local seen = {}
		for _, src in ipairs({ base, work, savedC }) do
			for _, tbl in ipairs(S.TABLES) do
				for path in pairs(P.Flatten(tbl, src[tbl])) do
					if not seen[path] and P.Owner(path) == surface then seen[path] = true; paths[#paths + 1] = path end
				end
			end
		end
		for _, path in ipairs(paths) do
			local w, b, s = GetPath(work, path), GetPath(base, path), GetPath(savedC, path)
			if P.Same(w, b) and not P.Same(w, s) then
				local tbl = path:match("^([^%.]+)")
				work[tbl] = work[tbl] or {}
				P.WritePath(work, path, s)
				changed = changed + 1
			end
		end
	end
	for _, tbl in ipairs(S.TABLES) do base[tbl] = CopyTbl(tbl, savedC[tbl]) end
	return changed
end

------------------------------------------------
-- §3.3 session model
------------------------------------------------
S.session = nil
local flushers = { looting = {}, dkp = {} }
local listeners = {}

local function PRM() return CommDKP.PRM end

local function ActiveCtx()
	local prm = PRM()
	return prm and prm.GetActiveContext and prm:GetActiveContext() or nil
end

local function ExecCtx()
	local prm = PRM()
	return prm and prm.GetExecContext and prm:GetExecContext() or nil
end

local function SameCtx(a, b)
	local prm = PRM()
	if prm and prm.SameContext then return prm:SameContext(a, b) end
	return a == b
end

-- Runs fn with ctx as the execution context (when PRM exists); returns fn's results.
local function InCtx(ctx, fn)
	local prm = PRM()
	if prm and prm.WithContext and ctx then return prm:WithContext(ctx, fn) end
	return fn()
end

local function SavedTables(ctx)
	return InCtx(ctx, function()
		local db = core.DB
		return db, {
			modes = db and db.modes, DKPBonus = db and db.DKPBonus,
			MinBidBySlot = db and db.MinBidBySlot, MaxBidBySlot = db and db.MaxBidBySlot,
		}
	end)
end

local function CopyAll(src)
	local out = {}
	for _, tbl in ipairs(S.TABLES) do out[tbl] = CopyTbl(tbl, src and src[tbl]) end
	return out
end

function S:Begin()
	local ctx = ActiveCtx()
	local db, saved = SavedTables(ctx)
	self.session = { ctx = ctx, dbRef = db, base = CopyAll(saved), work = CopyAll(saved) }
	return self.session
end

function S:HasSession() return self.session ~= nil end

function S:Working(tbl)
	local sess = self.session
	if sess and not SameCtx(sess.ctx, ActiveCtx()) then
		self:End()
		sess = nil
	end
	if not sess then sess = self:Begin() end
	return sess.work[tbl]
end

function S:View(tbl)
	local sess = self.session
	if sess and SameCtx(ExecCtx(), sess.ctx) then return sess.work[tbl] end
	return core.DB and core.DB[tbl]
end

function S:End()
	self.session = nil
	self:Changed()
end

function S:Scope()
	local ctx = self.session and self.session.ctx or ActiveCtx()
	local prm = PRM()
	if prm and prm.IsPRMContext and ctx and prm:IsPRMContext(ctx) then
		local name = CommDKP.ContextTeamName and CommDKP:ContextTeamName(ctx) or (L.PRMTEAMFALLBACK or "Community Team")
		return { kind = "team", name = name, ctx = ctx }
	end
	local guild = GetGuildInfo and GetGuildInfo("player")
	return { kind = "guild", name = guild or L.GUILD or "Guild", ctx = ctx }
end

------------------------------------------------
-- §3.5 session API
------------------------------------------------
function S:RegisterFlusher(surface, fn)
	if flushers[surface] and type(fn) == "function" then
		local list = flushers[surface]
		list[#list + 1] = fn
	end
end

-- AD-69 §3.1: never re-entrant, and never while Discard is repainting the boxes.
local function Flush(surface)
	if S.flushing or S.discarding then return end
	S.flushing = true
	local geh = geterrorhandler and geterrorhandler() or function(e) return e end
	for _, fn in ipairs(flushers[surface] or {}) do xpcall(fn, geh) end
	S.flushing = nil
end
function S:Flush(surface) Flush(surface) end   -- AD-69: public for the SetUIMode wrapper and tests

-- AD-69 §3.2: stage one owned leaf. Without a session (or across a context change) it starts one only when v differs
-- from the saved value (BR-4). With a session it always writes, so typing the saved value back clears the diff.
function S:StageLeaf(path, v)
	if not P.Owner(path) then return false end
	local sess = self.session
	if not (sess and SameCtx(sess.ctx, ActiveCtx())) then
		local _, saved = SavedTables(ActiveCtx())
		if P.Same(GetPath(saved, path), v) then return false end
	end
	self:Working(path:match("^([^%.]+)"))           -- begins, or re-begins on a context change
	if not self.session then return false end
	P.WritePath(self.session.work, path, v)
	return true
end

-- UI listeners only repaint: they must never call S:End() (or anything that ends the session) from inside Changed().
function S:OnUIChange(fn)
	if type(fn) == "function" then listeners[#listeners + 1] = fn end
end

function S:Diff(surface, opts)
	if opts and opts.flush then Flush(surface) end   -- AD-69 §3.1: typed-only text may start the session
	local sess = self.session
	if not sess then return {} end
	return P.Diff(sess.base, sess.work, surface)
end

function S:Count(surface, opts)
	return #self:Diff(surface, opts)
end

function S:Summary(surface)
	local rows = self:Diff(surface)
	local out, n = {}, #rows
	for i = 1, math.min(5, n) do out[i] = rows[i] end
	return { rows = out, more = n - #out, count = n }
end

-- Recompute counts and notify every UI listener (pills, Save/Discard/Broadcast states).
function S:Changed(surface)
	local counts = { looting = self:Count("looting"), dkp = self:Count("dkp") }
	local geh = geterrorhandler and geterrorhandler() or function(e) return e end
	for _, fn in ipairs(listeners) do xpcall(fn, geh, counts, surface) end
	return counts
end

local function ResetSurface(sess, surface)
	for _, path in ipairs(OwnedLeaves(sess.base, sess.work, surface)) do
		local tbl = path:match("^([^%.]+)")
		sess.work[tbl] = sess.work[tbl] or {}
		P.WritePath(sess.work, path, GetPath(sess.base, path))
	end
end

function S:Discard(surface)
	local sess = self.session
	if not sess then return end
	ResetSurface(sess, surface)
	self:Changed(surface)
	-- The repaint below runs S:Rebase(), which flushes pending box text into the working copy. During a Discard that
	-- would re-stage the very edit being thrown away (typed or Entered text still differs from cdkpPainted), so the
	-- flush is skipped until the boxes have been repainted from the reset working copy (AD-47 §5.1: Discard repaints).
	self.discarding = true
	local ok, err = pcall(function()
		if surface == "looting" then
			if CommDKP.RefreshModesWindow then CommDKP:RefreshModesWindow() end
		elseif CommDKP.RefreshOptionsUI then
			CommDKP:RefreshOptionsUI()
		end
	end)
	self.discarding = nil
	if not ok then geterrorhandler()(err) end
	if self.session and self:Count("looting") == 0 and self:Count("dkp") == 0 then self:End() end
end

function S:DiscardAll()
	local sess = self.session
	if not sess then return end
	for _, surface in ipairs(S.SURFACES) do ResetSurface(sess, surface) end
	self:End()
	if CommDKP.RefreshModesWindow then CommDKP:RefreshModesWindow() end
	if CommDKP.RefreshOptionsUI then CommDKP:RefreshOptionsUI() end
end

function S:CheckAuthority()
	local sess = self.session
	if not sess then return true end
	local can = CommDKP.CanManage and CommDKP:CanManage("settings.edit", nil, sess.ctx)
	local db = SavedTables(sess.ctx)
	if not can or db ~= sess.dbRef then
		self:DiscardAll()
		local win = core.ModesWindow
		if not can and win and win.IsShown and win:IsShown() then win:Hide() end
		return false
	end
	return true
end

function S:Rebase()
	local sess = self.session
	if not sess then return 0 end
	if not self:CheckAuthority() then return 0 end
	sess = self.session
	if not sess or not SameCtx(ExecCtx(), sess.ctx) then return 0 end
	if not self.discarding then Flush("looting"); Flush("dkp") end
	local _, saved = SavedTables(sess.ctx)
	local n = P.Rebase(sess.base, sess.work, saved)
	self:Changed()
	return n
end

------------------------------------------------
-- §3.6 commit listener seam (CDKP-041 / AD-46 GuildSync / LootStrip)
------------------------------------------------
S.listeners = {}
function CommDKP.RegisterSettingsCommitListener(fn)
	if type(fn) == "function" then S.listeners[fn] = true end
end
function CommDKP.UnregisterSettingsCommitListener(fn) S.listeners[fn] = nil end

-- Fired once per confirmed Save with >= 1 real change, after the values are written. Each listener is isolated.
local function FireCommit(ev)
	local geh = geterrorhandler and geterrorhandler() or function(e) return e end
	for fn in pairs(S.listeners) do
		local ok, err = pcall(fn, ev)
		if not ok then geh(err) end
	end
end

local function StyleKey(modes)
	local RR = CommDKP.RollRules
	return { mode = modes and modes.mode, max = modes and modes.MaxBehavior,
		style = (RR and RR.BidStyle and modes) and RR.BidStyle(modes) or nil }
end

------------------------------------------------
-- §3.6 Commit: the only writer of shared settings
------------------------------------------------
-- opts.broadcast = { prefixes = { [prefix] = true }, send = fn } (AD-69 §4.3, optional): Save and Broadcast. The
-- covered prefixes are skipped here and sent once by send(), before FireCommit, so each group authors one op.
function S:Commit(surface, opts)
	Flush(surface)
	local sess = self.session
	if not sess then return true, 0 end
	if not (self:CheckAuthority() and SameCtx(ActiveCtx(), sess.ctx)) then
		if self.session then self:DiscardAll() end
		return false
	end
	local rows = self:Diff(surface, { flush = true })

	local ctx = sess.ctx
	local prm = PRM()
	local isTeam = prm and prm.IsPRMContext and ctx and prm:IsPRMContext(ctx) or false
	if #rows == 0 then return true, 0 end
	-- AD-68 §4.5: Guild publish gate. On refusal the edits stay staged and nothing is written.
	if not isTeam and IsInGuild and IsInGuild() and not CommDKP:CanPublishGuildSettings("save") then return false end
	local changed = {}
	for _, row in ipairs(rows) do changed[row.path:match("^([^%.]+)")] = true end
	local bc = opts and opts.broadcast
	local covered = bc and bc.prefixes or {}

	local before, after
	InCtx(ctx, function()
		before = StyleKey(core.DB and core.DB.modes)
		for _, row in ipairs(rows) do P.WritePath(core.DB, row.path, row.new) end
		after = StyleKey(core.DB and core.DB.modes)
	end)

	if not isTeam then
		local sync = CommDKP.Sync
		if IsInGuild and IsInGuild() and sync and sync.SendData then
			local okSend, errSend = pcall(function()
				if (changed.modes or changed.DKPBonus) and not covered.CommDKPDKPModes then
					sync:SendData("CommDKPDKPModes", { core.DB.modes, core.DB.DKPBonus, core.DB.raiders })
				end
				if changed.MinBidBySlot and not covered.CommDKPMinBid then
					sync:SendData("CommDKPMinBid", CommDKP:BuildBidBroadcastData("min"))
				end
				if changed.MaxBidBySlot and not covered.CommDKPMaxBid then
					sync:SendData("CommDKPMaxBid", CommDKP:BuildBidBroadcastData("max"))
				end
				if bc then bc.send() end
			end)
			if not okSend then geterrorhandler()(errSend) end   -- core.DB is the Guild source of truth: carry on
		end
	else
		local Ops = prm.Ops
		local ok, n = true, 0
		local okCall = true
		if Ops and Ops.RecordSettingsDiff then
			local r1, r2, r3 = pcall(Ops.RecordSettingsDiff, Ops, ctx.teamId)
			okCall, ok, n = r1, r2, r3
			if not okCall then geterrorhandler()(ok); ok, n = false, 0 end
		end
		if not ok and (n or 0) == 0 then
			InCtx(ctx, function()
				for _, row in ipairs(rows) do P.WritePath(core.DB, row.path, row.old) end
			end)
			return false   -- edits stay pending; ReportNotRecorded already printed
		end
		if bc then
			local okB, errB = pcall(bc.send)
			if not okB then geterrorhandler()(errB) end
		end
	end

	for _, row in ipairs(rows) do
		local tbl = row.path:match("^([^%.]+)")
		sess.base[tbl] = sess.base[tbl] or {}
		P.WritePath(sess.base, row.path, row.new)
	end
	local scope = self:Scope()
	self:Changed(surface)
	if self:Count("looting") == 0 and self:Count("dkp") == 0 then self:End() end

	if before.mode ~= after.mode or before.max ~= after.max or before.style ~= after.style then
		CommDKP:Print(L.RECOMMENDRELOAD or "RECOMMENDRELOAD")
	end
	local fmt = surface == "looting" and (L.STAGE_SAVED_LOOT or "%s") or (L.STAGE_SAVED_DKP or "%s")
	CommDKP:Print(fmt:format(scope.name))
	if CommDKP.RefreshOptionsUI then CommDKP:RefreshOptionsUI() end
	if CommDKP.RefreshModesWindow then CommDKP:RefreshModesWindow() end
	local strip = CommDKP.LootStrip
	if strip and strip.Paint then strip:Paint() end

	FireCommit{ scope = isTeam and "team" or "guild", teamId = isTeam and ctx.teamId or nil, ctx = ctx,
		surface = surface, tables = changed, rows = rows }
	return true, #rows
end

------------------------------------------------
-- §3.7 Validate: runs after flushing, before the confirmation popup
------------------------------------------------
local function NumericPopup(textKey, box)
	StaticPopupDialogs["OPTIONS_VALIDATION"] = {
		text = (L[textKey] or textKey) .. " " .. tostring(box and box.tooltipText or "") .. ". " .. (L.PLEASEUSENUMS or ""),
		button1 = L.OK or "OK", timeout = 0, whileDead = true, hideOnEscape = true, preferredIndex = 3,
	}
	StaticPopup_Show("OPTIONS_VALIDATION")
end

local function BadBox(boxes, n)
	for i = 1, n do
		local b = boxes and boxes[i]
		if b and b.GetText and not tonumber(b:GetText()) then return b end
	end
end

-- Returns true when the surface may proceed to the modal; on failure shows the existing message and returns false.
function S:Validate(surface)
	Flush(surface)
	if not self.session then return true end
	if surface == "looting" then
		local rolls = self.session.work.modes and self.session.work.modes.rolls
		if rolls and CommDKP.RollsInvalid and CommDKP.RollsInvalid(rolls) then
			StaticPopupDialogs["NOTIFY_ROLLS"] = {
				text = "|CFFFF0000" .. (L.WARNING or "Warning") .. "|r: " .. (L.INVALIDROLLRANGE or ""),
				button1 = L.OK or "OK", timeout = 0, whileDead = true, hideOnEscape = true, preferredIndex = 3,
			}
			CommDKP:ShowPopupOverFloaters("NOTIFY_ROLLS", core.ModesWindow)
			return false
		end
		return true
	end
	local tab = CommDKP.ConfigTab4
	if not tab then return true end
	local b = BadBox(tab.default, 6)
	if b then NumericPopup("INVALIDOPTIONENTRY", b); return false end
	b = BadBox(tab.DefaultMinBids and tab.DefaultMinBids.SlotBox, 17)
	if b then NumericPopup("INVALIDMINBIDENTRY", b); return false end
	local maxCard = tab.DefaultMaxBids
	if maxCard and maxCard.IsShown and maxCard:IsShown() then
		b = BadBox(maxCard.SlotBox, 17)
		if b then NumericPopup("INVALIDMINBIDENTRY", b); return false end
	end
	return true
end

------------------------------------------------
-- §3.8 Leave guard (BR-42.9, AC-42.11, O-5): one unified hook for window close, team switch and Guild/Teams
------------------------------------------------
-- surfaces: ordered list, e.g. {"looting"}, {"dkp"}, {"looting","dkp"}.
-- proceed(): completes the leave. abort(): optional, restores the caller UI. Returns true when the caller may
-- proceed synchronously (nothing pending, or no authority and the edits were already discarded).
function S:GuardLeave(surfaces, proceed, abort)
	for _, s in ipairs(surfaces or {}) do Flush(s) end
	if not self.session then return true end
	if not self:CheckAuthority() then return true end
	local dirty = {}
	for _, s in ipairs(surfaces or {}) do
		if self:Count(s, { flush = true }) > 0 then dirty[#dirty + 1] = s end
	end
	if #dirty == 0 then
		if self:Count("looting") == 0 and self:Count("dkp") == 0 then self:End() end
		return true
	end
	if self.leaving then return false end   -- a prompt is already up: no second prompt, caller re-shows its window
	local SD = CommDKP.SettingsDialogs
	if not (SD and SD.Leave and SD.Confirm) then return true end   -- dialogs not loaded: nothing can prompt
	self.leaving = { queue = dirty, proceed = proceed, abort = abort }

	local Step
	local function Keep()
		local lv = S.leaving
		S.leaving = nil
		if lv and lv.abort then lv.abort() end
	end
	local function Finish()
		local lv = S.leaving
		S.leaving = nil
		if lv and lv.proceed then lv.proceed() end
	end
	Step = function()
		local lv = S.leaving
		if not lv then return end
		local s = table.remove(lv.queue, 1)
		while s and S:Count(s) == 0 do s = table.remove(lv.queue, 1) end
		if not s then return Finish() end
		local count = S:Count(s, { flush = true })
		SD:Leave(s, count, S:Scope().name,
			function()   -- Save
				if not S:Validate(s) then return Keep() end
				SD:Confirm(s, function()
					if S:Commit(s) then return Step() end
					-- Commit failed. session ~= nil: rolled back (e.g. team op not recorded); edits stay pending, so keep
					-- the window open for a retry (Commit already printed the reason). session == nil: authority/context
					-- mismatch, already discarded, so the leave may complete.
					if S.session ~= nil then return Keep() end
					return Step()
				end, Keep)
			end,
			function() S:Discard(s); Step() end,   -- Discard
			Keep)                                  -- Keep Editing / Escape / Enter
	end
	Step()
	return false
end

-- Installed at load (after TeamTab.lua), so these wrappers are outermost.
local PRMo = CommDKP.PRM
if PRMo and CommDKP.SetUIMode then
	local setUIMode = CommDKP.SetUIMode
	function CommDKP:SetUIMode(mode, opts)
		opts = opts or {}
		local interactive = not opts.force and opts.persist ~= false
		local target = (mode == "GM") and PRMo.GM_CTX or (opts.teamId and PRMo:TeamContext(opts.teamId)) or nil
		-- AD-69 §3.1: typed-only text must own a session before the leave check.
		if interactive and core.Initialized and not PRMo:IsContextLocked() then Flush("looting"); Flush("dkp") end
		local leaving = S.session and not (target and PRMo:SameContext(target, S.session.ctx))
		if leaving and interactive then
			if not PRMo:IsContextLocked() and core.Initialized then   -- a locked switch is refused downstream, no prompt
				if not S:GuardLeave({ "looting", "dkp" }, function() CommDKP:SetUIMode(mode, opts) end,
						function() if PRMo.ContextBar then PRMo.ContextBar:Refresh() end end) then
					return false, "pending_edits"
				end
			end
		elseif leaving then
			S:DiscardAll()   -- guild loss (force) / login restore (persist=false): silent, non-interactive
		end
		return setUIMode(self, mode, opts)
	end
end

if PRMo and PRMo.SwitchContext then
	local switch = PRMo.SwitchContext   -- already wrapped by Raid.lua
	function PRMo:SwitchContext(newCtx, opts)
		if S.session and not self:SameContext(newCtx, S.session.ctx) then S:DiscardAll() end   -- never records (AC-42.13)
		return switch(self, newCtx, opts)
	end
end

-- Demotion / role loss: the 1 s ContextBar ticker re-checks authority and silently discards.
local CBo = PRMo and PRMo.ContextBar
if CBo and CBo.Refresh then
	local refresh = CBo.Refresh
	function CBo.Refresh(...)
		local a, b, c = refresh(...)
		if S.session then xpcall(function() S:CheckAuthority() end, geterrorhandler and geterrorhandler() or print) end
		return a, b, c
	end
end
