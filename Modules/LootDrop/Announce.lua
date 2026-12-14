if select(2, ...).AbortLoadForMigration then return end
-- LootDrop/Announce.lua: producer (LOOT_OPENED on the announcer), display-only prefix CDKPF-Loot (list + SKIP),
-- deferred Raid/Party chat list and the fail-safe chat filter (AD-48 §4.1-§4.4, §8, CDKP-044 chunk 48D).
-- Display-only: writes ONLY LD.session / LD.Announce / LD.Chat / LD.Filter state. Never touches CommDKP_* SVs or core.DB.
-- Own event frame (init.lua untouched). Cross-file calls (Window/Tracker) are resolved at call time through CommDKP.LootDrop.
-- Load order: after Modules/LootDrop/Model.lua.
local _, core = ...
local CommDKP = core.CommDKP
local L = core.L or {}

local LD = CommDKP.LootDrop or {}
CommDKP.LootDrop = LD
local Model = LD.Model
LD.session = LD.session or (Model and Model.New and Model.New()) or nil

local Announce = LD.Announce or {}
LD.Announce = Announce
local Chat = LD.Chat or {}
LD.Chat = Chat
local Filter = LD.Filter or {}
LD.Filter = Filter

local PREFIX = "CDKPF-Loot"
local pcall, type, pairs, ipairs, next, tostring, tonumber = pcall, type, pairs, ipairs, next, tostring, tonumber

local function IsSecret(v) return issecretvalue ~= nil and v ~= nil and issecretvalue(v) end
local function Now() return (GetTime and GetTime()) or 0 end
local function After(sec, fn)
	if C_Timer and C_Timer.After then C_Timer.After(sec, fn) else fn() end
end
local function Trace(...) if CommDKP.PRM and CommDKP.PRM.Trace and false then CommDKP.PRM:Trace(...) end end

local function Restricted()
	return CommDKP.IsMessagingRestricted ~= nil and CommDKP:IsMessagingRestricted() == true
end

local function StripEsc(s)
	local W = CommDKP.Widgets
	if W and W.StripEscapes then return W.StripEscapes(s) end
	if type(s) ~= "string" then return "" end
	return (s:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):gsub("|H.-|h", ""):gsub("|h", ""):gsub("|", ""))
end

------------------------------------------------
-- R-48.9: raid-attached context helpers (shared with Tracker / Window / LootTest; resolved at call time).
-- Every function degrades to nil / true when CommDKP.PRM is missing.
------------------------------------------------
local Ctx = LD.Ctx or {}
LD.Ctx = Ctx

function Ctx.Active() local P = CommDKP.PRM; return P and P:GetActiveContext() or nil end

function Ctx.IdOf(ctx)                                    -- "g" | teamId | nil
	local P = CommDKP.PRM
	if not (P and ctx) then return nil end
	if ctx == P.GM_CTX or ctx.mode == "GM" then return "g" end
	return (P:IsPRMContext(ctx) and type(ctx.teamId) == "string") and ctx.teamId or nil
end

function Ctx.FromId(cid)                                  -- GM_CTX | interned team ctx | nil (invalid)
	local P = CommDKP.PRM
	if not (P and type(cid) == "string") then return nil end
	if cid == "g" then return P.GM_CTX end
	return P:TeamContext(cid)
end

-- ctx, usable, attached. No cid / invalid cid -> the ACTIVE context, usable, attached == false (legacy fallback).
function Ctx.Resolve(sec)
	local P = CommDKP.PRM
	local c = sec and Ctx.FromId(sec.cid)
	if c then return c, (P:ValidateContext(c) == true), true end
	return Ctx.Active(), true, false
end

function Ctx.Key(ctx) return Ctx.IdOf(ctx) or "~" end     -- ledger / group key

-- The window's context = the NEWEST section's; no section -> active.
function Ctx.WindowCtx()
	local s = LD.session
	local sec = s and s.sections[#s.sections]
	return (Ctx.Resolve(sec))
end

-- pcall-wrapped scoped execution: ok, results...  WithContext returns NOTHING when it refuses the ctx: callers nil-check.
function Ctx.In(ctx, fn, ...)
	local P = CommDKP.PRM
	if not (P and ctx) or P:SameContext(ctx, P:GetExecContext()) then return pcall(fn, ...) end
	return pcall(P.WithContext, P, ctx, fn, ...)
end

-- The raid claim every client resolves from the same facts. nil unless a claim has WON.
function Ctx.RaidAttached()
	local P = CommDKP.PRM
	local R = P and P.Raid and P.Raid.Current and P.Raid:Current()
	if type(R) == "table" and R.state == "won" then return P.Raid:TargetContext(R.target) end
	return nil
end

-- P-4: the Announce settings of ctx (the raid's), not the viewer's tab. Refused / no ctx -> the exec ctx's (legacy).
function Ctx.SettingsFor(ctx)
	if ctx then
		local ok, s = Ctx.In(ctx, CommDKP.GetLootAnnounceSettings, CommDKP)
		if ok and type(s) == "table" then return s end
	end
	return CommDKP:GetLootAnnounceSettings()
end

-- Open Bidding: attach the viewed context to the section's. true | false, reason.
function Ctx.SwitchTo(ctx)
	local P = CommDKP.PRM
	if not (P and ctx) then return false, "no_ctx" end
	if P:SameContext(ctx, P:GetActiveContext()) then return true end
	if type(CommDKP.SetUIMode) ~= "function" then return false, "no_ui" end
	if P:IsPRMContext(ctx) then return CommDKP:SetUIMode("PRM", { teamId = ctx.teamId, persist = false }) end
	return CommDKP:SetUIMode("GM", { persist = false })
end

------------------------------------------------
-- Window access (deferred, restricted-safe)
------------------------------------------------
local pendingShow = false
local function ShowWindowNow()
	local W = LD.Window
	if not W then return end
	if W.ShowPassive then pcall(W.ShowPassive, W) end
	if W.Refresh then pcall(W.Refresh, W) end
end

-- Show() is held while the encounter lockdown is active (AC-44.16); the Chat ticker releases it.
local StartTicker
local function RequestShow()
	After(0, function()
		if Restricted() then pendingShow = true; StartTicker(); return end
		ShowWindowNow()
	end)
end

local function RefreshWindow()
	After(0, function()
		local W = LD.Window
		if W and W.Refresh then pcall(W.Refresh, W) end
	end)
end

------------------------------------------------
-- 4.4 Fail-safe chat suppression
------------------------------------------------
local expected, expectedN = {}, 0
Filter.expected = expected

local function Purge(now)
	for fp, e in pairs(expected) do
		if now > e.untilT then expected[fp] = nil; expectedN = expectedN - 1 end
	end
end

function Filter.Expect(sender, lines)
	if type(sender) ~= "string" or type(lines) ~= "table" then return end
	local now = Now()
	for _, line in ipairs(lines) do
		local fp = Model.Fingerprint(line)
		if fp ~= "" then
			if not expected[fp] then expectedN = expectedN + 1 end
			expected[fp] = { sender = sender, untilT = now + 600 }
		end
	end
	if expectedN > 200 then
		Purge(now)
		while expectedN > 200 do                           -- still too many: drop the oldest
			local oldKey, oldT
			for fp, e in pairs(expected) do
				if not oldT or e.untilT < oldT then oldKey, oldT = fp, e.untilT end
			end
			if not oldKey then break end
			expected[oldKey] = nil; expectedN = expectedN - 1
		end
	end
end

function Filter.Clear()
	for k in pairs(expected) do expected[k] = nil end
	expectedN = 0
end

function Filter.Count() return expectedN end

local function LootChatFilter(_, _, msg, author, ...)
	if next(expected) == nil then return false end                       -- fast path
	local ok, hide = pcall(function()
		if issecretvalue and (issecretvalue(msg) or issecretvalue(author)) then return false end   -- Secret -> show
		if type(msg) ~= "string" or type(author) ~= "string" then return false end
		local e = expected[Model.Fingerprint(msg)]
		if not e or Now() > e.untilT then return false end
		if not CommDKP:SamePlayer(author, e.sender) then return false end
		e.untilT = math.min(e.untilT, Now() + 120)                       -- every chat frame gets the same line
		return true
	end)
	return ok and hide == true                                           -- any error -> show (fail safe)
end
Filter.Handler = LootChatFilter

local FILTER_EVENTS = { "CHAT_MSG_RAID", "CHAT_MSG_RAID_LEADER", "CHAT_MSG_PARTY", "CHAT_MSG_PARTY_LEADER" }
function Filter.Install()
	if Filter.installed then return end
	if type(ChatFrame_AddMessageEventFilter) ~= "function" then return end
	for _, ev in ipairs(FILTER_EVENTS) do ChatFrame_AddMessageEventFilter(ev, LootChatFilter) end
	Filter.installed = true
end

------------------------------------------------
-- 4.3 Chat list (deferred FIFO)
------------------------------------------------
local fifo = {}
Chat.fifo = fifo
local ticker

function Chat:Queue(key, lines)
	fifo[#fifo + 1] = { key = key, lines = lines, released = false, readyAt = Now() + 5 }
	StartTicker()
end

function Chat:Release(key)
	for _, e in ipairs(fifo) do
		if e.key == key then e.released = true end
	end
end

function Chat:Clear()
	for i = #fifo, 1, -1 do fifo[i] = nil end
	pendingShow = false
end

function Chat:Flush()
	if pendingShow and not Restricted() then
		pendingShow = false
		ShowWindowNow()
	end
	local head = fifo[1]
	while head do
		if Restricted() then break end                          -- defer, never drop (BR-44.13)
		if not IsInGroup() then Chat:Clear(); break end         -- never fall to GUILD
		if head.released or Now() >= head.readyAt then
			local chan = IsInRaid() and "RAID" or "PARTY"
			for _, line in ipairs(head.lines) do pcall(CommDKP.SendChat, CommDKP, line, chan) end
			table.remove(fifo, 1)
			head = fifo[1]
		else
			break
		end
	end
	if #fifo == 0 and not pendingShow and ticker then
		ticker:Cancel(); ticker = nil
	end
end

StartTicker = function()
	if ticker or not (C_Timer and C_Timer.NewTicker) then return end
	ticker = C_Timer.NewTicker(1, function() Chat:Flush() end)
end

------------------------------------------------
-- 4.1 Producer
------------------------------------------------
local function ParseLinkInfo(link)
	local _, parsedLink, icon, id, key = CommDKP:ParseItemLink(link)
	return parsedLink, icon, id, key
end

-- Synchronous: loot slots are only readable while the loot frame is open.
function Announce.ReadSlots(quality)
	local items, anyGuid = {}, false
	local n = (GetNumLootItems and GetNumLootItems()) or 0
	for i = 1, n do
		if LootSlotHasItem and LootSlotHasItem(i) then
			local link = GetLootSlotLink and GetLootSlotLink(i)
			local icon, _, _, _, q = nil, nil, nil, nil, nil
			if GetLootSlotInfo then icon, _, _, _, q = GetLootSlotInfo(i) end
			if type(link) == "string" and not IsSecret(link) and type(q) == "number" and not IsSecret(q)
				and Model.QualityPasses(q, quality) then
				local guid
				if type(GetLootSourceInfo) == "function" then
					local ok, g = pcall(GetLootSourceInfo, i)
					if ok and type(g) == "string" and not IsSecret(g) and g ~= "" then guid = g; anyGuid = true end
				end
				local _, pIcon, _, key = ParseLinkInfo(link)
				if type(icon) ~= "string" and type(icon) ~= "number" or IsSecret(icon) then icon = nil end
				items[#items + 1] = {
					link = link, itemKey = key or link:match("|Hitem:(%d+)"), icon = icon or pIcon or LD.FALLBACK_ICON,
					quality = q, guid = guid,
				}
			end
		end
	end
	local LS = CommDKP.LootSource                              -- AD-51: shared resolver (same result as the legacy BossLoot path)
	local res = LS and LS.ForOpenLoot and LS:ForOpenLoot() or nil
	local unknown = L.LOOT_SOURCE_UNKNOWN or "Unknown source"
	return { items = items, name = res and res.name or unknown, src = res and res.primary or unknown,
		more = res and res.more or 0, mode = anyGuid and "guid" or "fallback" }
end

function Announce.OnSent(key, sent, total)
	if type(sent) == "number" and type(total) == "number" and sent >= total then Chat:Release(key) end
end

local function SerializePayload(payload)
	local ok, text = pcall(CommDKP.Sync.SerializeTableToString, CommDKP.Sync, payload)
	if ok and type(text) == "string" then return text end
end

function Announce.SendWire(payload, cbKey)
	if not (CommDKP.Sync and CommDKP.Sync.SendCommMessage) then return false end
	local dist = CommDKP:GetGroupCommChannel(false)           -- RAID / PARTY / nil, never GUILD
	if not dist then return false end
	local text = SerializePayload(payload)
	if not text then return false end
	local ok = pcall(CommDKP.Sync.SendCommMessage, CommDKP.Sync, PREFIX, text, dist, nil, "NORMAL",
		cbKey and Announce.OnSent or nil, cbKey)
	return ok
end

function Announce.Produce(snap, kind, me)
	local session = LD.session
	if not session then return nil end
	local src = { name = snap.name, src = snap.src, announcer = me, kind = kind, items = snap.items, cid = snap.cid }
	local section = Model.AddSection(session, src, Now())
	if not section then return nil end                       -- dedup
	RequestShow()
	if not snap.localTest and core.IsOfficer == true and section.rows and section.rows[1] then
		After(0, function()
			if Restricted() then return end
			if LD.Busy and LD.Busy() then return end
			if core.BiddingWindow and core.BiddingWindow:IsShown() then return end
			local W = LD.Window
			if W and W.OnOpenBidding and section.rows[1] then
				pcall(W.OnOpenBidding, section.rows[1], section)
			end
		end)
	end
	local links = {}
	for i, row in ipairs(section.rows) do links[i] = row.link end
	local header = (L.LOOTWIN_CHAT_HEADER or "Loot from %s (%d):"):format(section.name or "?", #links)
	if #header > LD.MAX_HEADER then header = header:sub(1, LD.MAX_HEADER) end
	local lines = Model.BuildChatLines(header, links)
	Filter.Expect(me, lines)                                  -- the ML sees no echo (AC-44.11)
	local payload = { v = LD.WIRE_VERSION, k = section.key, n = section.name, h = header, i = links, a = kind }
	if snap.cid ~= nil then payload.x = snap.cid end          -- additive optional field: absent when no raid claim
	if (snap.more or 0) > 0 and type(snap.src) == "string" then payload.s = snap.src end   -- AD-51 W-1: multi-corpse only
	Announce.SendWire(payload, section.key)
	Chat:Queue(section.key, lines)
	return section
end

function Announce.OnLootOpened()
	local ctx = Ctx.RaidAttached()                           -- nil = no claim: legacy path
	local s = Ctx.SettingsFor(ctx)                           -- P-4: settings of the RAID's context
	if not s.on then return end
	if CommDKP.GetActiveLootSystem and CommDKP:GetActiveLootSystem() ~= "DKP" then return end
	if not IsInGroup() then return end
	local isAnn, kind, me = CommDKP:IsLootAnnouncer(nil)
	if not isAnn then return end
	local snap = Announce.ReadSlots(s.quality)
	snap.cid = Ctx.IdOf(ctx)                                 -- captured NOW, stable across the After(0) hop
	LD.lastKeyMode = snap.mode
	if #snap.items == 0 then return end
	if CommDKP.SetLootSource then CommDKP:SetLootSource(snap.src) end   -- AD-51: session loot source, never the boss cursor
	After(0, function() Announce.Produce(snap, kind, me or CommDKP:GetPlayerName()) end)   -- binding #3
end

------------------------------------------------
-- 4.2 Skip (sender side)
------------------------------------------------
function Announce.SendSkip(section, rowIdx, row)
	if section and section.localTest then return false end   -- BR-44.21: fixtures never reach the wire
	if type(section) ~= "table" or type(row) ~= "table" or type(section.key) ~= "string" then return false end
	return Announce.SendWire({ v = LD.WIRE_VERSION, op = "SKIP", k = section.key, r = rowIdx, i = tostring(row.itemKey) }, nil)
end

------------------------------------------------
-- 4.2 Receive
------------------------------------------------
local VALID_DIST = { RAID = true, PARTY = true, INSTANCE_CHAT = true }

local function Decode(msg)
	local LibDeflate = LibStub and LibStub:GetLibrary("LibDeflate", true)
	local Ser = LibStub and LibStub:GetLibrary("AceSerializer-3.0", true)
	if not (LibDeflate and Ser) then return nil end
	local decoded = LibDeflate:DecodeForWoWAddonChannel(msg)
	local raw = decoded and LibDeflate:DecompressDeflate(decoded)
	if type(raw) ~= "string" then return nil end
	local ok, t = Ser:Deserialize(raw)
	if ok and type(t) == "table" then return t end
end

local QUALITY_BY_HEX = { ["9d9d9d"] = 0, ["ffffff"] = 1, ["1eff00"] = 2, ["0070dd"] = 3, ["a335ee"] = 4, ["ff8000"] = 5, ["e6cc80"] = 6 }
-- P-1 (R-48.8): wire items carry no quality field; derive it from the link (cache-independent), then from the item cache.
local function QualityFromLink(link)
	local n = link:match("^|cnIQ(%d+):")
	if n then return tonumber(n) end
	local hex = link:match("^|cff(%x%x%x%x%x%x)")
	local q = hex and QUALITY_BY_HEX[hex:lower()]
	if q then return q end
	if C_Item and C_Item.GetItemInfo then
		local ok, _, _, iq = pcall(C_Item.GetItemInfo, link)
		if ok and type(iq) == "number" then return iq end
	end
	return nil                                   -- MakeRow keeps its default (1)
end

local function Handle(prefix, msg, dist, sender)
	if prefix ~= PREFIX then return end
	if not VALID_DIST[dist] then return end
	if type(msg) ~= "string" or IsSecret(msg) or #msg > LD.MAX_WIRE then return end
	if type(sender) ~= "string" or IsSecret(sender) then return end
	if CommDKP:IsSelf(sender) then return end
	local session = LD.session
	if not session then return end
	local raw = Decode(msg)
	if not raw then return end
	local t = Model.ValidateWire(raw)
	if not t then return end

	if t.op == "SKIP" then
		local sec = Model.FindSection(session, t.k)
		if not sec then return end                                                   -- unknown section: nothing to skip
		local ctx, usable = Ctx.Resolve(sec)
		if not usable then return end                                                -- fail closed: cannot read that team's roles
		if CommDKP:CanManage("any.officer", sender, ctx) ~= true then return end     -- officer-authenticated, not announcer
		local row = Model.OnSkip(session, t.k, t.r, t.i)
		if row then RefreshWindow() end
		return
	end

	if CommDKP:IsLootAnnouncer(sender) ~= true then return end                       -- current Master Looter only (BR-44.16, AD-67 BR-62.4)
	local items = {}
	for i, link in ipairs(t.i) do
		local _, pIcon, _, key = ParseLinkInfo(link)
		items[i] = { link = link, itemKey = key or link:match("|Hitem:(%d+)"), icon = pIcon or LD.FALLBACK_ICON, quality = QualityFromLink(link) }
	end
	local section = Model.AddSection(session, { key = t.k, name = t.n, announcer = sender, kind = "ML", items = items, cid = t.x, src = t.s }, Now())   -- AD-67: trust proved the sender is the current ML; legacy RL/PL labels are not shown
	if not section then return end
	Filter.Expect(sender, Model.BuildChatLines(t.h, t.i))
	RequestShow()
end

function Announce.OnComm(prefix, msg, dist, sender)
	local ok, err = pcall(Handle, prefix, msg, dist, sender)
	if not ok then Trace("LootDrop OnComm: %s", tostring(err)) end
end

if CommDKP.Sync and CommDKP.Sync.RegisterComm then
	CommDKP.Sync:RegisterComm(PREFIX, Announce.OnComm)
end

------------------------------------------------
-- Own event frame
------------------------------------------------
if type(CreateFrame) == "function" then
	local f = CreateFrame("Frame")
	Announce.frame = f
	f:RegisterEvent("LOOT_OPENED")
	f:RegisterEvent("PLAYER_LOGIN")
	f:SetScript("OnEvent", function(_, event)
		if event == "LOOT_OPENED" then
			pcall(Announce.OnLootOpened)
		elseif event == "PLAYER_LOGIN" then
			pcall(Filter.Install)
		end
	end)
end
