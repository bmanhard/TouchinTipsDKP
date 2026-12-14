-------------------------------------
-- Modules/PlusOneRoll.lua
-- Touchin Tips Non-DKP MS > OS (+1) + Soft-Reserve + Tank/Healer Guardrail Loot Roll Manager.
--
-- Design invariants:
--   * Guarded by core.AbortLoadForMigration at the top of the file.
--   * Pure logic exposed on core.CommDKP.PlusOne for headless execution without WoW frames.
--   * SavedVariables isolation: reads/writes ONLY TouchinTipsDKP_PlusOne (zero DKP table/history/loot reads or writes).
--   * UI (TouchinTipsPlusOneWindow) is created lazily via CommDKP:CreateForeverWindow on first /ttroll or /dkp roll.
-------------------------------------
local addonName, core = ...
if core and core.AbortLoadForMigration then return end

local _G = _G
core = core or {}
core.CommDKP = core.CommDKP or {}
local CommDKP = core.CommDKP
local L = core.L or {}

local PlusOne = CommDKP.PlusOne or {}
CommDKP.PlusOne = PlusOne

local type, tostring, tonumber, pairs, ipairs, pcall, select = type, tostring, tonumber, pairs, ipairs, pcall, select
local tinsert, tsort = table.insert, table.sort
local floor, max, min = math.floor, math.max, math.min

-------------------------------------
-- Constants & Pure Helpers
-------------------------------------
PlusOne.TIER_RANK = { SR = 3, MS = 2, OS = 1 }
PlusOne.DEFAULT_DURATION = 20

local TIER_RANK = PlusOne.TIER_RANK

local function IsSecret(v)
	local fn = _G.issecretvalue
	return fn ~= nil and v ~= nil and fn(v) and true or false
end

local function Trim(s)
	if type(s) ~= "string" then return nil end
	return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function TodayDate()
	if type(_G.date) == "function" then
		return _G.date("%Y-%m-%d")
	end
	return "1970-01-01"
end

local function NowTime()
	if type(_G.time) == "function" then
		return _G.time()
	end
	return 0
end

local function GetEngineTime()
	if type(_G.GetTime) == "function" then
		return _G.GetTime()
	end
	return 0
end

local function SafePrint(msg)
	if IsSecret(msg) then return end
	if CommDKP and type(CommDKP.Print) == "function" then
		CommDKP:Print(msg)
	elseif type(_G.print) == "function" then
		_G.print("|cff00cc66[TouchinTips Roll]|r " .. tostring(msg))
	end
end

local function SafeSendChat(msg, chatType)
	if type(msg) ~= "string" or msg == "" or IsSecret(msg) then return false end
	if CommDKP and type(CommDKP.SendChat) == "function" then
		return CommDKP:SendChat(msg, chatType or "RAID")
	end
	SafePrint(msg)
	return true
end

-------------------------------------
-- SavedVariables Isolation (TouchinTipsDKP_PlusOne ONLY)
-------------------------------------
function PlusOne.EnsureDB()
	if type(_G.TouchinTipsDKP_PlusOne) ~= "table" then
		_G.TouchinTipsDKP_PlusOne = {}
	end
	local db = _G.TouchinTipsDKP_PlusOne
	if type(db.raidDate) ~= "string" or db.raidDate == "" then
		db.raidDate = TodayDate()
	end
	if type(db.plusOnes) ~= "table" then db.plusOnes = {} end
	if type(db.history) ~= "table" then db.history = {} end
	if type(db.softRes) ~= "table" then db.softRes = {} end
	if type(db.config) ~= "table" then db.config = {} end
	if db.config.duration == nil then db.config.duration = PlusOne.DEFAULT_DURATION end
	if db.config.srUsesPlusOne == nil then db.config.srUsesPlusOne = false end
	return db
end

function PlusOne.GetDB()
	return PlusOne.EnsureDB()
end

-------------------------------------
-- Name & Item Normalization (Works for ANY party/raid member)
-------------------------------------
local function StripRealmFallback(name)
	if type(name) ~= "string" then return nil end
	local stripped = name:match("^([^%-]+)") or name
	return Trim(stripped)
end

local function FindInGroupRoster(norm)
	if not norm or norm == "" then return nil, nil end
	local lower = norm:lower()
	local hasSpace = norm:find(" ", 1, true) ~= nil
	local firstHit, firstClass, ambig

	if type(_G.IsInRaid) == "function" and _G.IsInRaid() and type(_G.GetNumGroupMembers) == "function" and type(_G.GetRaidRosterInfo) == "function" then
		local n = _G.GetNumGroupMembers() or 0
		for i = 1, n do
			local rName, _, _, _, _, fileName = _G.GetRaidRosterInfo(i)
			if type(rName) == "string" and not IsSecret(rName) then
				local rn = (CommDKP.NormalizeName and CommDKP:NormalizeName(rName)) or StripRealmFallback(rName)
				if rn and rn ~= "" then
					local rl = rn:lower()
					if rl == lower then
						return rn, (not IsSecret(fileName)) and fileName or nil
					end
					if not hasSpace and rl:match("^(%S+)") == lower then
						if firstHit and firstHit ~= rn then ambig = true end
						firstHit = rn
						firstClass = (not IsSecret(fileName)) and fileName or nil
					end
				end
			end
		end
	elseif type(_G.IsInGroup) == "function" and _G.IsInGroup() then
		local candidates = {}
		local me = CommDKP.GetPlayerName and CommDKP:GetPlayerName()
		if type(me) == "string" and me ~= "" and not IsSecret(me) then
			local _, myClass = _G.UnitClass and _G.UnitClass("player")
			tinsert(candidates, { name = me, class = (not IsSecret(myClass)) and myClass or nil })
		end
		local sub = (_G.GetNumSubgroupMembers and _G.GetNumSubgroupMembers()) or 0
		for i = 1, sub do
			local unit = "party" .. i
			local full = (CommDKP.GetUnitFullName and CommDKP:GetUnitFullName(unit))
				or (_G.UnitName and _G.UnitName(unit))
			if type(full) == "string" and full ~= "" and not IsSecret(full) then
				local pn = (CommDKP.NormalizeName and CommDKP:NormalizeName(full)) or StripRealmFallback(full)
				if pn and pn ~= "" then
					local _, pClass = _G.UnitClass and _G.UnitClass(unit)
					tinsert(candidates, { name = pn, class = (not IsSecret(pClass)) and pClass or nil })
				end
			end
		end
		for _, c in ipairs(candidates) do
			local cl = c.name:lower()
			if cl == lower then
				return c.name, c.class
			end
			if not hasSpace and cl:match("^(%S+)") == lower then
				if firstHit and firstHit ~= c.name then ambig = true end
				firstHit = c.name
				firstClass = c.class
			end
		end
	elseif type(_G.UnitName) == "function" then
		local me = (CommDKP.GetPlayerName and CommDKP:GetPlayerName())
			or (CommDKP.GetUnitFullName and CommDKP:GetUnitFullName("player"))
			or _G.UnitName("player")
		if type(me) == "string" and me ~= "" and not IsSecret(me) then
			local mn = (CommDKP.NormalizeName and CommDKP:NormalizeName(me)) or StripRealmFallback(me)
			if mn and mn:lower() == lower then
				local _, myClass = _G.UnitClass and _G.UnitClass("player")
				return mn, (not IsSecret(myClass)) and myClass or nil
			end
		end
	end

	if firstHit and not ambig then
		return firstHit, firstClass
	end
	return nil, nil
end

function PlusOne.NormalizeName(name)
	if IsSecret(name) or type(name) ~= "string" then return nil end
	local n = (CommDKP.NormalizeName and CommDKP:NormalizeName(name)) or StripRealmFallback(name)
	if not n or n == "" then return nil end

	local groupHit, groupClass = FindInGroupRoster(n)
	if groupHit then
		return groupHit, groupClass
	end

	if CommDKP.ResolveRosterName then
		local ok, resolved = pcall(CommDKP.ResolveRosterName, CommDKP, n)
		if ok and type(resolved) == "string" and resolved ~= "" and not IsSecret(resolved) then
			n = resolved
		end
	end

	-- Also preserve exact casing if already present in TouchinTipsDKP_PlusOne.plusOnes or softRes
	local db = _G.TouchinTipsDKP_PlusOne
	if type(db) == "table" then
		local ln = n:lower()
		if type(db.plusOnes) == "table" then
			for k in pairs(db.plusOnes) do
				if type(k) == "string" and k:lower() == ln then return k, nil end
			end
		end
		if type(db.softRes) == "table" then
			for k in pairs(db.softRes) do
				if type(k) == "string" and k:lower() == ln then return k, nil end
			end
		end
	end

	return n, nil
end

local function FindPlayerKey(tbl, normName)
	if type(tbl) ~= "table" or type(normName) ~= "string" or normName == "" then return nil end
	if tbl[normName] ~= nil then return normName end
	local lower = normName:lower()
	for k in pairs(tbl) do
		if type(k) == "string" and k:lower() == lower then
			return k
		end
	end
	return nil
end

function PlusOne.ParseItem(item)
	if item == nil or IsSecret(item) then return nil end
	if type(item) == "number" then
		local id = floor(item)
		if id <= 0 then return nil end
		item = tostring(id)
	end
	if type(item) ~= "string" then return nil end
	local trimmed = Trim(item)
	if not trimmed or trimmed == "" then return nil end

	local itemName, itemLink, itemIcon, itemID, itemKey
	if CommDKP.ParseItemLink and (trimmed:find("|Hitem:", 1, true) or trimmed:find("^%d+$")) then
		local ok, n, l, ic, id, key = pcall(CommDKP.ParseItemLink, CommDKP, trimmed)
		if ok then
			itemName, itemLink, itemIcon, itemID, itemKey = n, l, ic, id, key
		end
	end

	if not itemID then
		local idFromLink = trimmed:match("item:(%d+)")
		if idFromLink then
			itemID = tonumber(idFromLink)
		elseif trimmed:find("^%d+$") then
			itemID = tonumber(trimmed)
		end
	end

	if itemID and not itemKey then
		itemKey = tostring(itemID)
	end

	if not itemName then
		itemName = trimmed:match("|h%[(.-)%]|h")
	end

	if itemID and _G.C_Item then
		if (not itemName or not itemLink or not itemIcon) and type(_G.C_Item.GetItemInfo) == "function" then
			local ok, n, l, _, _, _, _, _, _, _, ic = pcall(_G.C_Item.GetItemInfo, trimmed:find("^%d+$") and itemID or trimmed)
			if ok then
				itemName = itemName or (not IsSecret(n) and n) or nil
				itemLink = itemLink or (not IsSecret(l) and l) or nil
				itemIcon = itemIcon or (not IsSecret(ic) and ic) or nil
			end
		end
		if not itemIcon and type(_G.C_Item.GetItemIconByID) == "function" then
			local ok, ic = pcall(_G.C_Item.GetItemIconByID, itemID)
			if ok and not IsSecret(ic) then itemIcon = ic end
		end
	end

	if not itemLink and trimmed:find("|Hitem:", 1, true) then
		itemLink = trimmed
	end

	if not itemName and not itemID then
		itemName = trimmed
	end

	if not itemLink then
		itemLink = itemName or (itemID and ("Item #" .. tostring(itemID))) or trimmed
	end

	return itemName, itemLink, itemIcon, itemID, itemKey
end

-------------------------------------
-- Session State (Active Roll + Corpse Loot)
-------------------------------------
local state = {
	active = false,
	itemLink = nil,
	itemName = nil,
	itemNameLower = nil,
	itemID = nil,
	itemKey = nil,
	itemIcon = nil,
	rollers = {},
	seen = {},
	selectedPlayer = nil,
	duration = PlusOne.DEFAULT_DURATION,
	startedAt = 0,
	endsAt = 0,
	rollToken = 0,
	seqCounter = 0,
	corpseLoot = {},
}

PlusOne._state = state

local RefreshWindow -- forward declaration

-------------------------------------
-- +1 Counters & Soft-Reserves
-------------------------------------
function PlusOne.GetPlusOne(player)
	local db = PlusOne.EnsureDB()
	local norm = PlusOne.NormalizeName(player)
	if not norm then return 0 end
	local key = FindPlayerKey(db.plusOnes, norm)
	return (key and tonumber(db.plusOnes[key])) or 0
end

function PlusOne.SetPlusOne(player, value)
	local db = PlusOne.EnsureDB()
	local norm = PlusOne.NormalizeName(player)
	if not norm then return nil end
	local key = FindPlayerKey(db.plusOnes, norm) or norm
	local v = max(0, floor(tonumber(value) or 0))
	db.plusOnes[key] = v
	for _, r in ipairs(state.rollers) do
		if r.playerKey == key:lower() then
			r.plusOne = v
		end
	end
	if RefreshWindow then RefreshWindow() end
	return v, key
end

function PlusOne.AdjustPlusOne(player, delta)
	local cur = PlusOne.GetPlusOne(player)
	local nextVal, key = PlusOne.SetPlusOne(player, cur + (tonumber(delta) or 0))
	return nextVal, key
end

local function BuildItemRecord(item)
	local name, link, icon, id, key = PlusOne.ParseItem(item)
	if not name and not id then return nil end
	return {
		itemID = id,
		itemKey = key,
		itemName = name and name:lower() or nil,
		displayName = name or link,
		link = link,
		icon = icon,
	}
end

function PlusOne.RecordSoftRes(player, item)
	local db = PlusOne.EnsureDB()
	local norm = PlusOne.NormalizeName(player)
	if not norm then return false, "invalid_player" end
	local rec = BuildItemRecord(item)
	if not rec then return false, "invalid_item" end

	local key = FindPlayerKey(db.softRes, norm) or norm
	if type(db.softRes[key]) ~= "table" then
		db.softRes[key] = {}
	end
	local list = db.softRes[key]
	-- Normalize if someone stored a single entry table instead of a list
	if list.itemID ~= nil or list.itemName ~= nil then
		list = { list }
		db.softRes[key] = list
	end

	for _, existing in ipairs(list) do
		if type(existing) == "table" then
			if rec.itemID and existing.itemID and tonumber(existing.itemID) == tonumber(rec.itemID) then
				return true, existing
			end
			if rec.itemName and existing.itemName and existing.itemName:lower() == rec.itemName then
				return true, existing
			end
		end
	end

	tinsert(list, rec)
	-- Re-promote any matching active MS roller to SR if rolling right now
	if state.active then
		local pLower = key:lower()
		for _, r in ipairs(state.rollers) do
			if r.playerKey == pLower and r.low == 1 and r.high == 100 then
				if PlusOne.HasSoftRes(key, state) then
					r.tier = "SR"
				end
			end
		end
	end
	if RefreshWindow then RefreshWindow() end
	return true, rec
end

local function EntryMatchesItem(entry, itemID, itemNameLower)
	if type(entry) == "table" then
		local eid = tonumber(entry.itemID or entry.id)
		if eid and itemID and eid == tonumber(itemID) then
			return true
		end
		local ename = entry.itemName or entry.name
		if type(ename) == "string" and ename ~= "" and itemNameLower and ename:lower() == itemNameLower then
			return true
		end
		if type(entry.link) == "string" then
			local lid = tonumber(entry.link:match("item:(%d+)"))
			if lid and itemID and lid == tonumber(itemID) then return true end
			local lname = entry.link:match("|h%[(.-)%]|h")
			if lname and itemNameLower and lname:lower() == itemNameLower then return true end
		end
		return false
	elseif type(entry) == "number" then
		return itemID ~= nil and tonumber(entry) == tonumber(itemID)
	elseif type(entry) == "string" and entry ~= "" then
		local eid, ename
		local n, _, _, id = PlusOne.ParseItem(entry)
		eid = id
		ename = n and n:lower() or entry:lower()
		if eid and itemID and tonumber(eid) == tonumber(itemID) then return true end
		if ename and itemNameLower and ename == itemNameLower then return true end
	end
	return false
end

function PlusOne.HasSoftRes(player, item)
	local db = PlusOne.EnsureDB()
	local norm = PlusOne.NormalizeName(player)
	if not norm then return false end
	local key = FindPlayerKey(db.softRes, norm)
	if not key then return false end
	local stored = db.softRes[key]
	if stored == nil then return false end

	local targetID, targetNameLower
	if type(item) == "table" then
		targetID = tonumber(item.itemID)
		local tn = item.itemNameLower or item.itemName
		targetNameLower = type(tn) == "string" and tn ~= "" and tn:lower() or nil
		if not targetID and type(item.itemLink) == "string" then
			local n, _, _, id = PlusOne.ParseItem(item.itemLink)
			targetID = id
			targetNameLower = targetNameLower or (n and n:lower() or nil)
		end
	else
		local n, _, _, id = PlusOne.ParseItem(item)
		targetID = id
		targetNameLower = n and n:lower() or nil
	end

	if not targetID and not targetNameLower then return false end

	if type(stored) == "table" then
		if stored.itemID ~= nil or stored.itemName ~= nil or stored.link ~= nil then
			if EntryMatchesItem(stored, targetID, targetNameLower) then
				return true, stored
			end
		end
		for _, entry in ipairs(stored) do
			if EntryMatchesItem(entry, targetID, targetNameLower) then
				return true, entry
			end
		end
	else
		if EntryMatchesItem(stored, targetID, targetNameLower) then
			return true, stored
		end
	end
	return false
end

function PlusOne.ClearSoftRes()
	local db = PlusOne.EnsureDB()
	db.softRes = {}
	if RefreshWindow then RefreshWindow() end
	return true
end

function PlusOne.ResetSession(clearSR)
	local db = PlusOne.EnsureDB()
	db.plusOnes = {}
	db.raidDate = TodayDate()
	if clearSR == true then
		db.softRes = {}
	end
	for _, r in ipairs(state.rollers) do
		r.plusOne = 0
	end
	if RefreshWindow then RefreshWindow() end
	return true
end

function PlusOne.SetSRUsesPlusOne(enabled)
	local db = PlusOne.EnsureDB()
	db.config.srUsesPlusOne = enabled and true or false
	if RefreshWindow then RefreshWindow() end
	return db.config.srUsesPlusOne
end

-------------------------------------
-- Roll Parsing & Exact Ordering Comparator
-------------------------------------
function PlusOne.ParseRollMessage(text)
	if text == nil or IsSecret(text) or type(text) ~= "string" then return nil end

	local rollResult
	if type(_G.GetLocale) == "function" and _G.GetLocale() == "deDE" then
		rollResult = "%s w\195\188rfelt. Ergebnis: %d (%d-%d)"
	else
		rollResult = _G.RANDOM_ROLL_RESULT or "%s rolls %d (%d-%d)"
	end

	local pattern = rollResult:gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1")
	pattern = pattern:gsub("%%%%s", "(.+)")
	pattern = pattern:gsub("%%%%d", "(%%d+)")

	local rawPlayer, rollStr, lowStr, highStr = text:match("^" .. pattern .. "$")
	if not rawPlayer then
		-- Fallback to standard English pattern in case locale string differs
		if rollResult ~= "%s rolls %d (%d-%d)" then
			rawPlayer, rollStr, lowStr, highStr = text:match("^(.+) rolls (%d+) %((%d+)%-(%d+)%)$")
		end
		if not rawPlayer then return nil end
	end

	local roll = tonumber(rollStr)
	local low = tonumber(lowStr)
	local high = tonumber(highStr)
	if not roll or not low or not high then return nil end

	return {
		player = Trim(rawPlayer) or rawPlayer,
		roll = roll,
		low = low,
		high = high,
	}
end

function PlusOne.ClassifyBracket(low, high, player, itemInfo)
	low = tonumber(low)
	high = tonumber(high)
	if low ~= 1 then return nil end
	if high == 100 then
		if player and PlusOne.HasSoftRes(player, itemInfo) then
			return "SR"
		end
		return "MS"
	elseif high == 99 or high == 50 then
		return "OS"
	end
	return nil
end

local function EffectivePlusOne(entry, opts)
	local tier = entry and entry.tier
	if tier == "MS" then
		return tonumber(entry.plusOne) or 0
	elseif tier == "SR" then
		local srUses = false
		if type(opts) == "table" and opts.srUsesPlusOne ~= nil then
			srUses = opts.srUsesPlusOne and true or false
		elseif type(_G.TouchinTipsDKP_PlusOne) == "table" and type(_G.TouchinTipsDKP_PlusOne.config) == "table" then
			srUses = _G.TouchinTipsDKP_PlusOne.config.srUsesPlusOne == true
		end
		return srUses and (tonumber(entry.plusOne) or 0) or 0
	elseif tier == "OS" then
		local osUses = (type(opts) == "table" and opts.osUsesPlusOne == true) or false
		return osUses and (tonumber(entry.plusOne) or 0) or 0
	end
	return tonumber(entry and entry.plusOne) or 0
end

-- Strict weak ordering for table.sort:
-- 1. Tier: SR (3) > MS (2) > OS (1)
-- 2. Lowest +1 count wins for MS (and SR when srUsesPlusOne is enabled)
-- 3. Highest numeric roll
-- 4. Deterministic alphabetical name
function PlusOne.CompareRollers(a, b, opts)
	if a == b then return false end
	local tA = TIER_RANK[a and a.tier] or 0
	local tB = TIER_RANK[b and b.tier] or 0
	if tA ~= tB then
		return tA > tB
	end

	local pA = EffectivePlusOne(a, opts)
	local pB = EffectivePlusOne(b, opts)
	if pA ~= pB then
		return pA < pB
	end

	local rA = tonumber(a and a.roll) or 0
	local rB = tonumber(b and b.roll) or 0
	if rA ~= rB then
		return rA > rB
	end

	local nA = tostring((a and (a.player or a.name)) or ""):lower()
	local nB = tostring((b and (b.player or b.name)) or ""):lower()
	if nA ~= nB then
		return nA < nB
	end

	local sA = tonumber(a and a.seq) or 0
	local sB = tonumber(b and b.seq) or 0
	return sA < sB
end

function PlusOne.AreTied(a, b, opts)
	if not a or not b then return false end
	local tA = TIER_RANK[a.tier] or 0
	local tB = TIER_RANK[b.tier] or 0
	if tA ~= tB then return false end
	if EffectivePlusOne(a, opts) ~= EffectivePlusOne(b, opts) then return false end
	return (tonumber(a.roll) or 0) == (tonumber(b.roll) or 0)
end

function PlusOne.GetTopContenders(rollers, opts)
	local list = {}
	for i, r in ipairs(rollers or {}) do
		list[i] = r
	end
	if #list == 0 then return {}, false end
	tsort(list, function(a, b) return PlusOne.CompareRollers(a, b, opts) end)
	local top = { list[1] }
	for i = 2, #list do
		if PlusOne.AreTied(list[1], list[i], opts) then
			tinsert(top, list[i])
		else
			break
		end
	end
	return top, #top > 1
end

function PlusOne.GetSortedRollers(opts)
	local list = {}
	for _, r in ipairs(state.rollers) do
		r.plusOne = PlusOne.GetPlusOne(r.player)
		tinsert(list, r)
	end
	tsort(list, function(a, b) return PlusOne.CompareRollers(a, b, opts) end)
	return list
end

local function FormatTierBadge(entry)
	if entry.tier == "SR" then
		local db = PlusOne.EnsureDB()
		if db.config.srUsesPlusOne then
			return "SR +" .. tostring(entry.plusOne or 0)
		end
		return "SR"
	elseif entry.tier == "MS" then
		return "MS +" .. tostring(entry.plusOne or 0)
	else
		return "OS"
	end
end

-------------------------------------
-- Roll Session Lifecycle & CHAT_MSG_SYSTEM Capture
-------------------------------------
function PlusOne.SetActiveItem(itemInput)
	local name, link, icon, id, key = PlusOne.ParseItem(itemInput)
	if not name and not id then
		state.itemLink = nil
		state.itemName = nil
		state.itemNameLower = nil
		state.itemID = nil
		state.itemKey = nil
		state.itemIcon = nil
		if RefreshWindow then RefreshWindow() end
		return false
	end
	state.itemName = name
	state.itemNameLower = name and name:lower() or nil
	state.itemLink = link or name
	state.itemID = id
	state.itemKey = key
	state.itemIcon = icon
	if RefreshWindow then RefreshWindow() end
	return true
end

function PlusOne.ClearRollers()
	state.rollers = {}
	state.seen = {}
	state.selectedPlayer = nil
	state.seqCounter = 0
	if RefreshWindow then RefreshWindow() end
end

local function AnnounceRollOutcome(closedLabel)
	local sorted = PlusOne.GetSortedRollers()
	local itemLabel = state.itemLink or state.itemName or "item"
	if #sorted == 0 then
		return "[TouchinTips] " .. closedLabel .. " for " .. itemLabel .. " — no rolls."
	end
	local top, isTie = PlusOne.GetTopContenders(sorted)
	if isTie then
		local names = {}
		for _, e in ipairs(top) do tinsert(names, e.player) end
		return string.format(
			"[TouchinTips] %s for %s — TIE: %s (%s, rolled %d). Roll off!",
			closedLabel,
			itemLabel,
			table.concat(names, ", "),
			FormatTierBadge(top[1]),
			tonumber(top[1].roll) or 0
		)
	end
	local w = top[1]
	return string.format(
		"[TouchinTips] %s for %s — Top: %s (%s, rolled %d).",
		closedLabel,
		itemLabel,
		w.player,
		FormatTierBadge(w),
		tonumber(w.roll) or 0
	)
end

function PlusOne.StopRoll(opts)
	state.rollToken = state.rollToken + 1
	local wasActive = state.active
	state.active = false
	if wasActive and not (opts and opts.silent) then
		SafeSendChat(AnnounceRollOutcome("Roll closed"), "RAID_WARNING")
	end
	if RefreshWindow then RefreshWindow() end
	return true
end

function PlusOne.StartRoll(itemInput, durationSec, opts)
	local db = PlusOne.EnsureDB()
	if itemInput ~= nil and itemInput ~= "" then
		if not PlusOne.SetActiveItem(itemInput) then
			if not (opts and opts.silent) then
				SafePrint("Specify a valid item link, item ID, or item name first.")
			end
			return false, "invalid_item"
		end
	elseif not state.itemLink then
		if not (opts and opts.silent) then
			SafePrint("Specify an item link, item ID, or item name first.")
		end
		return false, "no_item"
	end

	local dur = tonumber(durationSec) or tonumber(db.config.duration) or PlusOne.DEFAULT_DURATION
	dur = max(5, min(120, floor(dur)))
	db.config.duration = dur

	state.rollers = {}
	state.seen = {}
	state.selectedPlayer = nil
	state.seqCounter = 0
	state.duration = dur
	state.startedAt = GetEngineTime()
	state.endsAt = state.startedAt + dur
	state.active = true
	state.rollToken = state.rollToken + 1
	local myToken = state.rollToken

	if not (opts and opts.silent) then
		local itemText = state.itemLink or state.itemName
		SafeSendChat(
			string.format("[TouchinTips] Rolling %s — MS: /roll 100 | OS: /roll 99 (MS > OS +1)", itemText),
			"RAID_WARNING"
		)
		if _G.C_Timer and type(_G.C_Timer.After) == "function" then
			if dur >= 6 then
				for rem = 3, 1, -1 do
					_G.C_Timer.After(dur - rem, function()
						if state.active and state.rollToken == myToken then
							SafeSendChat(tostring(rem) .. "...", "RAID")
						end
					end)
				end
			end
			_G.C_Timer.After(dur, function()
				if state.active and state.rollToken == myToken then
					PlusOne.StopRoll()
				end
			end)
		end
	end

	if RefreshWindow then RefreshWindow() end
	return true
end

function PlusOne.ProcessSystemRoll(text)
	if not state.active then return false, "inactive" end
	if text == nil or IsSecret(text) then return false, "secret" end

	local parsed = PlusOne.ParseRollMessage(text)
	if not parsed then return false, "not_a_roll" end

	local player, classToken = PlusOne.NormalizeName(parsed.player)
	if not player or player == "" then return false, "invalid_player" end

	local tier = PlusOne.ClassifyBracket(parsed.low, parsed.high, player, state)
	if not tier then
		return false, "invalid_range"
	end

	local pKey = player:lower()
	if state.seen[pKey] then
		return false, "duplicate"
	end
	state.seen[pKey] = true
	state.seqCounter = state.seqCounter + 1

	local entry = {
		player = player,
		playerKey = pKey,
		class = classToken,
		tier = tier,
		plusOne = PlusOne.GetPlusOne(player),
		roll = parsed.roll,
		low = parsed.low,
		high = parsed.high,
		seq = state.seqCounter,
	}
	tinsert(state.rollers, entry)
	tsort(state.rollers, PlusOne.CompareRollers)

	if RefreshWindow then RefreshWindow() end
	return true, entry
end

-------------------------------------
-- Master Loot & Awarding (ZERO DKP Touch)
-------------------------------------
local function TryGiveMasterLoot(winner, itemInput)
	if type(_G.GetNumLootItems) ~= "function"
		or type(_G.GetLootSlotLink) ~= "function"
		or type(_G.GetMasterLootCandidate) ~= "function"
		or type(_G.GiveMasterLoot) ~= "function"
	then
		return false, "unavailable"
	end

	local numLoot = _G.GetNumLootItems() or 0
	if numLoot <= 0 then return false, "no_loot_open" end

	local targetName, targetLink, _, targetID = PlusOne.ParseItem(itemInput)
	local targetLower = targetName and targetName:lower() or nil

	local lootIndex
	for i = 1, numLoot do
		local slotLink = _G.GetLootSlotLink(i)
		if type(slotLink) == "string" and not IsSecret(slotLink) then
			if targetLink and slotLink == targetLink then
				lootIndex = i
				break
			end
			local sName, _, _, sID = PlusOne.ParseItem(slotLink)
			if not lootIndex and targetID and sID and tonumber(targetID) == tonumber(sID) then
				lootIndex = i
			elseif not lootIndex and targetLower and sName and sName:lower() == targetLower then
				lootIndex = i
			end
		end
	end
	if not lootIndex then return false, "item_not_found" end

	local normWinner = PlusOne.NormalizeName(winner)
	if not normWinner then return false, "invalid_winner" end

	local maxMembers = (_G.IsInRaid and _G.IsInRaid()) and (_G.MAX_RAID_MEMBERS or 40) or (_G.MAX_PARTY_MEMBERS or 4)
	local candidateIndex
	for i = 1, maxMembers do
		local cand = _G.GetMasterLootCandidate(lootIndex, i)
		if type(cand) == "string" and not IsSecret(cand) then
			local normCand = PlusOne.NormalizeName(cand)
			if normCand and normCand:lower() == normWinner:lower() then
				candidateIndex = i
				break
			end
		end
	end
	if not candidateIndex then return false, "candidate_not_eligible" end

	local ok, err = pcall(_G.GiveMasterLoot, lootIndex, candidateIndex)
	if not ok then
		return false, err
	end
	return true
end

local function ResolveAwardTarget(winner, item)
	local w = winner
	if not w or w == "" then
		if state.selectedPlayer and state.selectedPlayer ~= "" then
			w = state.selectedPlayer
		else
			local sorted = PlusOne.GetSortedRollers()
			if sorted[1] then w = sorted[1].player end
		end
	end
	local normWinner = PlusOne.NormalizeName(w)
	local resolvedItem = item
	if resolvedItem == nil or resolvedItem == "" then
		resolvedItem = state.itemLink or state.itemName
	end
	return normWinner, resolvedItem
end

local function AppendHistory(db, player, itemLink, itemID, modeLabel, delta, plusOneAfter, note)
	local by = (CommDKP.GetPlayerName and CommDKP:GetPlayerName())
		or (_G.UnitName and _G.UnitName("player"))
		or "Unknown"
	if IsSecret(by) then by = "Unknown" end
	local rec = {
		timestamp = NowTime(),
		date = TodayDate(),
		player = player,
		item = itemLink,
		itemID = itemID,
		mode = modeLabel,
		delta = delta,
		plusOneAfter = plusOneAfter,
		awardedBy = by,
		note = note,
	}
	tinsert(db.history, rec)
	return rec
end

function PlusOne.AwardMS(winner, item, note, opts)
	local db = PlusOne.EnsureDB()
	local normWinner, resolvedItem = ResolveAwardTarget(winner, item)
	if not normWinner then
		if not (opts and opts.silent) then SafePrint("Select or specify a winner first.") end
		return nil, "no_winner"
	end
	local name, link, _, id = PlusOne.ParseItem(resolvedItem or "Item")
	local displayItem = link or name or tostring(resolvedItem or "Item")

	local newVal, storedName = PlusOne.AdjustPlusOne(normWinner, 1)
	local hist = AppendHistory(db, storedName or normWinner, displayItem, id, "MS", 1, newVal, note)

	if state.active then
		state.rollToken = state.rollToken + 1
		state.active = false
	end

	if not (opts and opts.silent) then
		SafeSendChat(
			string.format("[TouchinTips] Awarded %s to %s (MS, now +%d).", displayItem, storedName or normWinner, newVal),
			"RAID_WARNING"
		)
	end

	local mlOk, mlReason = TryGiveMasterLoot(storedName or normWinner, displayItem)
	if not mlOk and mlReason == "candidate_not_eligible" and not (opts and opts.silent) then
		SafePrint("Master Loot could not deliver to " .. tostring(storedName or normWinner) .. " (ineligible or out of range).")
	end

	if RefreshWindow then RefreshWindow() end
	return newVal, hist
end

function PlusOne.AwardPrioOrOS(winner, item, reason, opts)
	local db = PlusOne.EnsureDB()
	local normWinner, resolvedItem = ResolveAwardTarget(winner, item)
	if not normWinner then
		if not (opts and opts.silent) then SafePrint("Select or specify a winner first.") end
		return nil, "no_winner"
	end
	local name, link, _, id = PlusOne.ParseItem(resolvedItem or "Item")
	local displayItem = link or name or tostring(resolvedItem or "Item")

	local key = FindPlayerKey(db.plusOnes, normWinner) or normWinner
	local cur = PlusOne.GetPlusOne(key)
	local modeLabel = (type(reason) == "string" and reason ~= "") and reason or "OS / Tank-Healer Prio"
	local hist = AppendHistory(db, key, displayItem, id, modeLabel, 0, cur, reason)

	if state.active then
		state.rollToken = state.rollToken + 1
		state.active = false
	end

	if not (opts and opts.silent) then
		SafeSendChat(
			string.format("[TouchinTips] Awarded %s to %s (OS / Tank-Healer Prio, +%d unchanged).", displayItem, key, cur),
			"RAID_WARNING"
		)
	end

	local mlOk, mlReason = TryGiveMasterLoot(key, displayItem)
	if not mlOk and mlReason == "candidate_not_eligible" and not (opts and opts.silent) then
		SafePrint("Master Loot could not deliver to " .. tostring(key) .. " (ineligible or out of range).")
	end

	if RefreshWindow then RefreshWindow() end
	return cur, hist
end

-------------------------------------
-- Corpse Loot Capture (LOOT_OPENED for ML / RL)
-------------------------------------
local function IsMasterLooterOrLeader()
	if CommDKP.IsLootAnnouncer then
		local ok, isML = pcall(CommDKP.IsLootAnnouncer, CommDKP)
		if ok and isML then return true end
	end
	if type(_G.UnitIsGroupLeader) == "function" and _G.UnitIsGroupLeader("player") then
		return true
	end
	if type(_G.IsInRaid) == "function" and _G.IsInRaid()
		and type(_G.UnitIsGroupAssistant) == "function" and _G.UnitIsGroupAssistant("player")
	then
		return true
	end
	if core.IsOfficer == true then return true end
	return false
end

function PlusOne.CaptureOpenLoot()
	if type(_G.GetNumLootItems) ~= "function" or type(_G.GetLootSlotLink) ~= "function" then
		return {}
	end
	if type(_G.IsInGroup) == "function" and _G.IsInGroup() and not IsMasterLooterOrLeader() then
		return state.corpseLoot
	end

	local items = {}
	local n = _G.GetNumLootItems() or 0
	for i = 1, n do
		local has = (type(_G.LootSlotHasItem) ~= "function") or _G.LootSlotHasItem(i)
		if has then
			local link = _G.GetLootSlotLink(i)
			if type(link) == "string" and not IsSecret(link) and link ~= "" then
				local icon, name, _, _, quality
				if type(_G.GetLootSlotInfo) == "function" then
					icon, name, _, _, quality = _G.GetLootSlotInfo(i)
					if IsSecret(icon) then icon = nil end
					if IsSecret(name) then name = nil end
					if IsSecret(quality) then quality = nil end
				end
				if quality == nil or quality >= 2 then
					local pName, pLink, pIcon, pID, pKey = PlusOne.ParseItem(link)
					tinsert(items, {
						slot = i,
						link = pLink or link,
						name = pName or name or link,
						icon = pIcon or icon,
						itemID = pID,
						itemKey = pKey,
						quality = quality or 0,
					})
				end
			end
		end
	end

	-- Prioritize higher quality (Epic > Rare > Uncommon), preserving slot order on ties
	tsort(items, function(a, b)
		if a.quality ~= b.quality then return a.quality > b.quality end
		return a.slot < b.slot
	end)
	while #items > 8 do
		table.remove(items)
	end

	state.corpseLoot = items
	if not state.active and #items > 0 and (state.itemLink == nil or state.itemLink == "") then
		PlusOne.SetActiveItem(items[1].link)
	elseif RefreshWindow then
		RefreshWindow()
	end
	return items
end

-------------------------------------
-- Forever-Themed UI (Lazy Creation)
-------------------------------------
local winFrame
local UI_W, UI_H = 450, 560
local CARD_W = 426
local MAX_LOOT_BTNS = 8

local TIER_COLORS = {
	SR = { 0.784, 0.502, 0.941, 1 }, -- violet/purple
	MS0 = { 0.424, 0.796, 0.373, 1 }, -- green (+0 priority)
	MS1 = { 0.941, 0.635, 0.231, 1 }, -- amber (+1 or higher)
	OS = { 0.580, 0.610, 0.660, 1 }, -- muted slate
}

local function GetTierColor(entry)
	if entry.tier == "SR" then return TIER_COLORS.SR end
	if entry.tier == "MS" then
		return (tonumber(entry.plusOne) or 0) == 0 and TIER_COLORS.MS0 or TIER_COLORS.MS1
	end
	return TIER_COLORS.OS
end

local function GetPlayerColor(classToken)
	if classToken and CommDKP.GetCColors then
		local c = CommDKP:GetCColors(classToken)
		if c and c.r then return c.r, c.g, c.b, 1 end
	end
	if classToken and _G.RAID_CLASS_COLORS and _G.RAID_CLASS_COLORS[classToken] then
		local c = _G.RAID_CLASS_COLORS[classToken]
		return c.r, c.g, c.b, 1
	end
	return 0.95, 0.90, 0.81, 1
end

local function SetTooltipHyperlink(owner, link)
	if not (_G.GameTooltip and type(link) == "string" and not IsSecret(link) and link:find("|Hitem:", 1, true)) then
		return
	end
	_G.GameTooltip:SetOwner(owner, "ANCHOR_RIGHT")
	pcall(_G.GameTooltip.SetHyperlink, _G.GameTooltip, link)
	_G.GameTooltip:Show()
end

local function HideTooltip()
	if _G.GameTooltip then _G.GameTooltip:Hide() end
end

local function UpdateControlTimers(f)
	if not f or not f.TimerBar then return end
	if state.active then
		local now = GetEngineTime()
		local rem = max(0, (state.endsAt or 0) - now)
		local dur = max(1, tonumber(state.duration) or PlusOne.DEFAULT_DURATION)
		local pct = max(0, min(100, (rem / dur) * 100))
		f.TimerBar:SetValue(pct)
		if f.TimerBar.Text then
			f.TimerBar.Text:SetText(string.format("%.1fs", rem))
		end
	else
		f.TimerBar:SetValue(0)
		if f.TimerBar.Text then
			f.TimerBar.Text:SetText(#state.rollers > 0 and "Closed" or "Idle")
		end
	end
end

RefreshWindow = function()
	local f = winFrame
	if not f then return end

	-- Sync item header
	if f.ItemEdit and not f.ItemEdit:HasFocus() then
		local curText = f.ItemEdit:GetText() or ""
		local want = state.itemLink or ""
		if curText ~= want then
			f.ItemEdit:SetText(want)
		end
	end
	if f.ItemIcon then
		f.ItemIcon:SetTexture(state.itemIcon or "Interface\\Icons\\INV_Misc_QuestionMark")
	end

	-- Sync corpse loot buttons
	local loot = state.corpseLoot or {}
	if f.LootEmptyLabel then
		f.LootEmptyLabel:SetShown(#loot == 0)
	end
	if f.LootBtns then
		for i = 1, MAX_LOOT_BTNS do
			local btn = f.LootBtns[i]
			local item = loot[i]
			if item then
				btn.itemData = item
				btn.Icon:SetTexture(item.icon or "Interface\\Icons\\INV_Misc_QuestionMark")
				local selected = (state.itemLink == item.link) or (state.itemID and item.itemID and state.itemID == item.itemID)
				if CommDKP.SetPixelBorderColor and btn.Edges then
					local pal = core.Palette or (core.Palettes and core.Palettes.Forever)
					local c = selected and (pal and pal.trim or { 1, 0.82, 0, 1 }) or (pal and pal.trimQuiet or { 0.45, 0.36, 0.2, 1 })
					CommDKP:SetPixelBorderColor(btn.Edges, c)
				end
				btn:Show()
			else
				btn.itemData = nil
				btn:Hide()
			end
		end
	end

	-- Sync controls
	local db = PlusOne.EnsureDB()
	if f.DurationEdit and not f.DurationEdit:HasFocus() then
		f.DurationEdit:SetText(tostring(db.config.duration or PlusOne.DEFAULT_DURATION))
	end
	if f.StartBtn then
		if state.active then
			f.StartBtn:SetText("Stop")
		else
			local dur = tonumber(db.config.duration) or PlusOne.DEFAULT_DURATION
			f.StartBtn:SetText("Start Roll (" .. tostring(dur) .. "s)")
		end
	end
	if f.SRCheck then
		f.SRCheck:SetChecked(db.config.srUsesPlusOne == true)
	end
	UpdateControlTimers(f)

	-- Sync rollers list
	local sorted = PlusOne.GetSortedRollers()
	-- Keep selection if still present, otherwise auto-select #1
	local selFound = false
	if state.selectedPlayer then
		local sl = state.selectedPlayer:lower()
		for _, r in ipairs(sorted) do
			if r.playerKey == sl then
				selFound = true
				state.selectedPlayer = r.player
				break
			end
		end
	end
	if not selFound then
		state.selectedPlayer = sorted[1] and sorted[1].player or nil
	end

	if f.StatusText then
		if #sorted == 0 then
			f.StatusText:SetText(state.active and "Waiting for rolls..." or "Ready")
		else
			local top, isTie = PlusOne.GetTopContenders(sorted)
			if isTie then
				local names = {}
				for _, e in ipairs(top) do tinsert(names, e.player) end
				f.StatusText:SetText("TIE: " .. table.concat(names, ", ") .. " (" .. tostring(top[1].roll) .. ")")
			else
				local w = top[1]
				f.StatusText:SetText("Top: " .. w.player .. " [" .. FormatTierBadge(w) .. "] (" .. tostring(w.roll) .. ")")
			end
		end
	end

	if f.SelectedHint then
		f.SelectedHint:SetText(state.selectedPlayer and ("Target: " .. state.selectedPlayer) or "No target")
	end

	if f.RowPool and f.ScrollChild then
		local W = CommDKP.Widgets
		local rowH = 22
		local count = #sorted
		local lastRow
		for i = 1, max(count, #f.RowPool) do
			local row = f.RowPool[i]
			local entry = sorted[i]
			if entry then
				if not row then
					row = _G.CreateFrame("Button", nil, f.ScrollChild)
					row:SetHeight(rowH)
					row:SetPoint("LEFT", f.ScrollChild, "LEFT", 0, 0)
					row:SetPoint("RIGHT", f.ScrollChild, "RIGHT", 0, 0)
					if i == 1 then
						row:SetPoint("TOPLEFT", f.ScrollChild, "TOPLEFT", 0, 0)
					else
						row:SetPoint("TOPLEFT", f.RowPool[i - 1], "BOTTOMLEFT", 0, 0)
					end
					if W and W.StyleRow then W.StyleRow(row, i) end

					row.NameText = W.CreateText(row, "caption", "", "LEFT")
					row.NameText:SetPoint("LEFT", row, "LEFT", 6, 0)
					row.NameText:SetWidth(144)
					if row.NameText.SetWordWrap then row.NameText:SetWordWrap(false) end

					row.TierText = W.CreateText(row, "caption", "", "CENTER")
					row.TierText:SetPoint("LEFT", row, "LEFT", 150, 0)
					row.TierText:SetWidth(60)

					row.PlusOneText = W.CreateText(row, "caption", "", "CENTER", "textMuted")
					row.PlusOneText:SetPoint("LEFT", row, "LEFT", 212, 0)
					row.PlusOneText:SetWidth(34)

					row.RollText = W.CreateText(row, "caption", "", "RIGHT")
					row.RollText:SetPoint("LEFT", row, "LEFT", 248, 0)
					row.RollText:SetWidth(74)

					row.PlusBtn = W.CreateButton(row, "+1", function(btn)
						local p = btn:GetParent().playerName
						if p then PlusOne.AdjustPlusOne(p, 1) end
					end, { width = 26 })
					row.PlusBtn:SetHeight(18)
					row.PlusBtn:SetPoint("RIGHT", row, "RIGHT", -32, 0)

					row.MinusBtn = W.CreateButton(row, "-1", function(btn)
						local p = btn:GetParent().playerName
						if p then PlusOne.AdjustPlusOne(p, -1) end
					end, { width = 26 })
					row.MinusBtn:SetHeight(18)
					row.MinusBtn:SetPoint("RIGHT", row, "RIGHT", -4, 0)

					row:SetScript("OnClick", function(self)
						if self.playerName then
							state.selectedPlayer = self.playerName
							RefreshWindow()
						end
					end)
					f.RowPool[i] = row
				end

				row.playerName = entry.player
				row.NameText:SetText(W.SafeText(entry.player))
				row.NameText:SetTextColor(GetPlayerColor(entry.class))
				row.TierText:SetText("[" .. FormatTierBadge(entry) .. "]")
				local tc = GetTierColor(entry)
				row.TierText:SetTextColor(tc[1], tc[2], tc[3], tc[4] or 1)
				row.PlusOneText:SetText("+" .. tostring(entry.plusOne or 0))
				row.RollText:SetText(string.format("%d (%d-%d)", entry.roll, entry.low, entry.high))
				if W and W.SetRowSelected then
					W.SetRowSelected(row, state.selectedPlayer and entry.playerKey == state.selectedPlayer:lower())
				end
				row:Show()
				lastRow = row
			elseif row then
				row.playerName = nil
				row:Hide()
			end
		end

		f.ScrollChild:SetHeight(max(1, count * rowH))
		if lastRow and W and W.FitScrollChild then
			W.FitScrollChild(f.ScrollChild, lastRow, 2)
		end
		if f.ScrollFrame and f.ScrollFrame.UpdateRail then
			f.ScrollFrame:UpdateRail()
		end
	end
end

local function CreatePlusOneWindow()
	if winFrame then return winFrame end
	if type(_G.CreateFrame) ~= "function" or not CommDKP.CreateForeverWindow or not CommDKP.Widgets then
		return nil
	end

	local W = CommDKP.Widgets
	local db = PlusOne.EnsureDB()

	local f, content = CommDKP:CreateForeverWindow(
		"TouchinTipsPlusOneWindow",
		UI_W,
		UI_H,
		"TouchinTips MS > OS (+1)",
		{ group = "plusone" }
	)
	winFrame = f
	PlusOne.Window = f

	if CommDKP.PlaceSaved then
		CommDKP:PlaceSaved(f, db.windowPos, { "CENTER", _G.UIParent, "CENTER", 0, 40 })
	else
		f:SetPoint("CENTER", _G.UIParent, "CENTER", 0, 40)
	end

	f:HookScript("OnDragStop", function(self)
		self:StopMovingOrSizing()
		local point, _, relativePoint, xOff, yOff = self:GetPoint(1)
		local d = PlusOne.EnsureDB()
		d.windowPos = { point = point, relativePoint = relativePoint, x = xOff, y = yOff }
	end)

	-- Card 1: Item & Corpse Loot
	local itemCard = W.CreateCard(content, "Item & Corpse Loot", CARD_W, 120)
	itemCard:SetPoint("TOPLEFT", content, "TOPLEFT", 0, 0)
	local ib = itemCard.Body

	local iconBtn = _G.CreateFrame("Button", nil, ib)
	iconBtn:SetSize(32, 32)
	iconBtn:SetPoint("TOPLEFT", ib, "TOPLEFT", 8, -8)
	local iconTex = iconBtn:CreateTexture(nil, "ARTWORK")
	iconTex:SetAllPoints()
	iconTex:SetTexture("Interface\\Icons\\INV_Misc_QuestionMark")
	iconTex:SetTexCoord(0.08, 0.92, 0.08, 0.92)
	if CommDKP.CreatePixelBorder then
		local pal = core.Palette or (core.Palettes and core.Palettes.Forever)
		iconBtn.Edges = CommDKP:CreatePixelBorder(iconBtn, (pal and pal.trimQuiet) or { 0.45, 0.36, 0.2, 1 })
	end
	iconBtn:SetScript("OnEnter", function(self) SetTooltipHyperlink(self, state.itemLink) end)
	iconBtn:SetScript("OnLeave", HideTooltip)
	iconBtn:SetScript("OnClick", function()
		if state.itemLink and _G.HandleModifiedItemClick then
			pcall(_G.HandleModifiedItemClick, state.itemLink)
		end
	end)
	f.ItemIcon = iconTex

	local itemEdit = _G.CreateFrame("EditBox", nil, ib, "BackdropTemplate")
	itemEdit:SetPoint("LEFT", iconBtn, "RIGHT", 8, 0)
	itemEdit:SetSize(256, W.H)
	itemEdit:SetAutoFocus(false)
	itemEdit:SetMultiLine(false)
	itemEdit:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
	itemEdit:SetScript("OnEnterPressed", function(self)
		PlusOne.SetActiveItem(self:GetText())
		self:ClearFocus()
	end)
	itemEdit:SetScript("OnReceiveDrag", function(self)
		if type(_G.GetCursorInfo) == "function" then
			local kind, _, link = _G.GetCursorInfo()
			if kind == "item" and link then
				PlusOne.SetActiveItem(link)
				if _G.ClearCursor then _G.ClearCursor() end
				self:ClearFocus()
			end
		end
	end)
	W.StyleEditBox(itemEdit, { placeholder = "Shift-click, paste link, or item ID..." })
	f.ItemEdit = itemEdit

	if type(_G.hooksecurefunc) == "function" and not f.cdkpInsertHooked then
		f.cdkpInsertHooked = true
		_G.hooksecurefunc("ChatEdit_InsertLink", function(text)
			if winFrame and winFrame.ItemEdit and winFrame.ItemEdit:IsVisible() and winFrame.ItemEdit:HasFocus() then
				if type(text) == "string" and not IsSecret(text) then
					winFrame.ItemEdit:SetText(text)
					PlusOne.SetActiveItem(text)
				end
			end
		end)
	end

	local setBtn = W.CreateButton(ib, "Set", function()
		PlusOne.SetActiveItem(itemEdit:GetText())
		itemEdit:ClearFocus()
	end, { width = 46 })
	setBtn:SetPoint("LEFT", itemEdit, "RIGHT", 6, 0)

	local clearItemBtn = W.CreateButton(ib, "Clear", function()
		if state.active then
			SafePrint("Stop the active roll before clearing the item.")
			return
		end
		PlusOne.SetActiveItem(nil)
		PlusOne.ClearRollers()
	end, { width = 50 })
	clearItemBtn:SetPoint("LEFT", setBtn, "RIGHT", 4, 0)

	local lootLbl = W.CreateText(ib, "label", "Loot:", "LEFT", "textMuted")
	lootLbl:SetPoint("TOPLEFT", ib, "TOPLEFT", 8, -54)

	f.LootEmptyLabel = W.CreateText(ib, "caption", "Open corpse loot (ML/RL) or drop item link above.", "LEFT", "textDisabled")
	f.LootEmptyLabel:SetPoint("LEFT", lootLbl, "RIGHT", 6, 0)

	f.LootBtns = {}
	for i = 1, MAX_LOOT_BTNS do
		local lb = _G.CreateFrame("Button", nil, ib)
		lb:SetSize(28, 28)
		lb:SetPoint("TOPLEFT", ib, "TOPLEFT", 48 + (i - 1) * 34, -48)
		lb.Icon = lb:CreateTexture(nil, "ARTWORK")
		lb.Icon:SetAllPoints()
		lb.Icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
		if CommDKP.CreatePixelBorder then
			local pal = core.Palette or (core.Palettes and core.Palettes.Forever)
			lb.Edges = CommDKP:CreatePixelBorder(lb, (pal and pal.trimQuiet) or { 0.45, 0.36, 0.2, 1 })
		end
		lb:SetScript("OnEnter", function(self)
			if self.itemData then SetTooltipHyperlink(self, self.itemData.link) end
		end)
		lb:SetScript("OnLeave", HideTooltip)
		lb:SetScript("OnClick", function(self)
			if not self.itemData then return end
			if _G.IsModifiedClick and _G.IsModifiedClick("CHATLINK") and _G.HandleModifiedItemClick then
				pcall(_G.HandleModifiedItemClick, self.itemData.link)
				return
			end
			if state.active then
				SafePrint("Stop the active roll before switching items.")
				return
			end
			PlusOne.SetActiveItem(self.itemData.link)
		end)
		lb:Hide()
		f.LootBtns[i] = lb
	end

	-- Card 2: Roll Session Controls
	local ctrlCard = W.CreateCard(content, "Roll Session", CARD_W, 84)
	ctrlCard:SetPoint("TOPLEFT", itemCard, "BOTTOMLEFT", 0, -8)
	local cb = ctrlCard.Body

	local durEdit = _G.CreateFrame("EditBox", nil, cb, "BackdropTemplate")
	durEdit:SetPoint("TOPLEFT", cb, "TOPLEFT", 8, -8)
	durEdit:SetSize(36, W.H)
	durEdit:SetNumeric(true)
	durEdit:SetMaxLetters(3)
	durEdit:SetAutoFocus(false)
	durEdit:SetText(tostring(db.config.duration or PlusOne.DEFAULT_DURATION))
	durEdit:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
	durEdit:SetScript("OnEnterPressed", function(self)
		local d = PlusOne.EnsureDB()
		d.config.duration = max(5, min(120, floor(self:GetNumber() or PlusOne.DEFAULT_DURATION)))
		self:ClearFocus()
		RefreshWindow()
	end)
	W.StyleEditBox(durEdit, { numeric = true })
	f.DurationEdit = durEdit

	local secLbl = W.CreateText(cb, "caption", "s", "LEFT", "textMuted")
	secLbl:SetPoint("LEFT", durEdit, "RIGHT", 3, 0)

	local startBtn = W.CreateButton(cb, "Start Roll (20s)", function()
		if state.active then
			PlusOne.StopRoll()
		else
			local d = PlusOne.EnsureDB()
			local dur = durEdit:GetNumber()
			if not dur or dur <= 0 then dur = d.config.duration or PlusOne.DEFAULT_DURATION end
			local text = itemEdit:GetText()
			if text and Trim(text) ~= "" and text ~= state.itemLink then
				PlusOne.SetActiveItem(text)
			end
			PlusOne.StartRoll(state.itemLink or text, dur)
		end
	end, { tone = "primary", width = 128 })
	startBtn:SetPoint("LEFT", secLbl, "RIGHT", 8, 0)
	f.StartBtn = startBtn

	local bar = W.CreateProgressBar(cb, 212, W.H)
	bar.Holder:SetPoint("LEFT", startBtn, "RIGHT", 8, 0)
	bar.Holder:SetPoint("RIGHT", cb, "RIGHT", -8, 0)
	f.TimerBar = bar

	local srCheck = W.CreateCheckbox(cb, nil, "SR uses +1", function(self)
		PlusOne.SetSRUsesPlusOne(self:GetChecked())
	end)
	srCheck:SetPoint("TOPLEFT", cb, "TOPLEFT", 8, -36)
	f.SRCheck = srCheck

	local statusText = W.CreateText(cb, "caption", "Ready", "RIGHT", "textMuted")
	statusText:SetPoint("LEFT", srCheck, "RIGHT", 108, 0)
	statusText:SetPoint("RIGHT", cb, "RIGHT", -8, 0)
	if statusText.SetWordWrap then statusText:SetWordWrap(false) end
	f.StatusText = statusText

	local elapsedAccum = 0
	ctrlCard:SetScript("OnUpdate", function(_, elapsed)
		if not state.active then return end
		elapsedAccum = elapsedAccum + (elapsed or 0)
		if elapsedAccum >= 0.05 then
			elapsedAccum = 0
			UpdateControlTimers(f)
		end
	end)

	-- Card 3: Live Rollers & Award Footer
	local rollersCard = W.CreateCard(content, "Rollers (SR > MS +0 > MS +1 > OS)", CARD_W, 298, { footer = 64 })
	rollersCard:SetPoint("TOPLEFT", ctrlCard, "BOTTOMLEFT", 0, -8)
	local rb, rf = rollersCard.Body, rollersCard.Footer

	local strip = W.CreateColumnStrip(rb, 20)
	strip:SetPoint("TOPLEFT", rb, "TOPLEFT", 0, 0)
	strip:SetPoint("TOPRIGHT", rb, "TOPRIGHT", 0, 0)

	local hPlayer = W.CreateText(strip, "label", "Player", "LEFT")
	hPlayer:SetPoint("LEFT", strip, "LEFT", 8, 0)
	local hTier = W.CreateText(strip, "label", "Tier", "CENTER")
	hTier:SetPoint("LEFT", strip, "LEFT", 154, 0)
	hTier:SetWidth(60)
	local hPlus = W.CreateText(strip, "label", "+1", "CENTER")
	hPlus:SetPoint("LEFT", strip, "LEFT", 216, 0)
	hPlus:SetWidth(34)
	local hRoll = W.CreateText(strip, "label", "Roll", "RIGHT")
	hRoll:SetPoint("LEFT", strip, "LEFT", 252, 0)
	hRoll:SetWidth(74)
	local hAdj = W.CreateText(strip, "label", "Adj", "CENTER")
	hAdj:SetPoint("RIGHT", strip, "RIGHT", -16, 0)
	hAdj:SetWidth(56)

	local sf = W.CreateScrollRegion(rb, { step = 22 })
	sf:SetPoint("TOPLEFT", rb, "TOPLEFT", 4, -22)
	sf:SetPoint("BOTTOMRIGHT", rb, "BOTTOMRIGHT", -14, 4)
	f.ScrollFrame = sf
	f.ScrollChild = sf.ScrollChild
	f.RowPool = {}

	-- Footer row 1: Award buttons
	local awardMSBtn = W.CreateButton(rf, "Award MS (+1)", function()
		PlusOne.AwardMS(nil, nil)
	end, { tone = "primary", width = 128 })
	awardMSBtn:SetPoint("TOPLEFT", rf, "TOPLEFT", 8, -6)

	local awardOSBtn = W.CreateButton(rf, "Award OS / Prio (No +1)", function()
		PlusOne.AwardPrioOrOS(nil, nil, "OS / Tank-Healer Prio")
	end, { width = 186 })
	awardOSBtn:SetPoint("LEFT", awardMSBtn, "RIGHT", 6, 0)

	local clearRollsBtn = W.CreateButton(rf, "Clear", function()
		if state.active then PlusOne.StopRoll({ silent = true }) end
		PlusOne.ClearRollers()
	end, { width = 80 })
	clearRollsBtn:SetPoint("LEFT", awardOSBtn, "RIGHT", 6, 0)

	-- Footer row 2: Reset + Lists + Selected target
	local resetBtn = W.CreateButton(rf, "Reset +1s", function()
		if _G.StaticPopupDialogs then
			_G.StaticPopupDialogs["TTDKP_PLUSONE_RESET"] = {
				text = "Reset all +1 counts for this raid session?",
				button1 = L["YES"] or "Yes",
				button2 = L["NO"] or "No",
				OnAccept = function()
					PlusOne.ResetSession()
					SafePrint("Session +1 counts reset.")
				end,
				timeout = 0,
				whileDead = true,
				hideOnEscape = true,
				preferredIndex = 3,
			}
			if CommDKP.ShowPopupOverFloaters then
				CommDKP:ShowPopupOverFloaters("TTDKP_PLUSONE_RESET", f)
			elseif _G.StaticPopup_Show then
				_G.StaticPopup_Show("TTDKP_PLUSONE_RESET")
			end
		end
	end, { width = 90 })
	resetBtn:SetPoint("TOPLEFT", rf, "TOPLEFT", 8, -34)

	local listBtn = W.CreateButton(rf, "Print +1s", function()
		PlusOne.PrintStandings()
	end, { width = 84 })
	listBtn:SetPoint("LEFT", resetBtn, "RIGHT", 6, 0)

	local srBtn = W.CreateButton(rf, "Print SRs", function()
		PlusOne.PrintSoftReserves()
	end, { width = 84 })
	srBtn:SetPoint("LEFT", listBtn, "RIGHT", 6, 0)

	local selHint = W.CreateText(rf, "caption", "No target", "RIGHT", "textMuted")
	selHint:SetPoint("LEFT", srBtn, "RIGHT", 8, 0)
	selHint:SetPoint("RIGHT", rf, "RIGHT", -8, 0)
	if selHint.SetWordWrap then selHint:SetWordWrap(false) end
	f.SelectedHint = selHint

	f:HookScript("OnShow", function()
		RefreshWindow()
	end)

	RefreshWindow()
	return f
end

function PlusOne.GetWindow()
	return CreatePlusOneWindow()
end

function PlusOne.ShowWindow()
	local f = CreatePlusOneWindow()
	if not f then return nil end
	f:Show()
	if CommDKP.FocusWindow then CommDKP:FocusWindow(f) end
	RefreshWindow()
	return f
end

function PlusOne.HideWindow()
	if winFrame and winFrame.Hide then winFrame:Hide() end
end

function PlusOne.ToggleWindow()
	if winFrame and winFrame:IsShown() then
		winFrame:Hide()
	else
		PlusOne.ShowWindow()
	end
end

-------------------------------------
-- Reporting & Slash Commands
-------------------------------------
function PlusOne.PrintStandings()
	local db = PlusOne.EnsureDB()
	local list = {}
	for player, cnt in pairs(db.plusOnes) do
		local n = tonumber(cnt) or 0
		if n > 0 then
			tinsert(list, { player = player, count = n })
		end
	end
	tsort(list, function(a, b)
		if a.count ~= b.count then return a.count > b.count end
		return a.player:lower() < b.player:lower()
	end)
	if #list == 0 then
		SafePrint("PlusOne (" .. tostring(db.raidDate) .. "): all players at +0.")
		return list
	end
	local parts = {}
	for _, e in ipairs(list) do
		tinsert(parts, e.player .. " (+" .. tostring(e.count) .. ")")
	end
	SafePrint("PlusOne (" .. tostring(db.raidDate) .. "): " .. table.concat(parts, ", "))
	return list
end

function PlusOne.PrintSoftReserves()
	local db = PlusOne.EnsureDB()
	local rows = {}
	for player, entries in pairs(db.softRes) do
		local labels = {}
		if type(entries) == "table" then
			if entries.itemID ~= nil or entries.itemName ~= nil then
				tinsert(labels, entries.link or entries.displayName or entries.itemName or tostring(entries.itemID))
			else
				for _, e in ipairs(entries) do
					if type(e) == "table" then
						tinsert(labels, e.link or e.displayName or e.itemName or tostring(e.itemID))
					else
						tinsert(labels, tostring(e))
					end
				end
			end
		end
		if #labels > 0 then
			tinsert(rows, { player = player, label = table.concat(labels, ", ") })
		end
	end
	tsort(rows, function(a, b) return a.player:lower() < b.player:lower() end)
	if #rows == 0 then
		SafePrint("Soft-Reserves: none recorded.")
		return rows
	end
	SafePrint("Soft-Reserves (" .. tostring(#rows) .. " players):")
	for _, r in ipairs(rows) do
		SafePrint("  " .. r.player .. ": " .. r.label)
	end
	return rows
end

local function ParseSRAddArgs(rest)
	if type(rest) ~= "string" then return nil, nil end
	rest = Trim(rest)
	if not rest or rest == "" then return nil, nil end

	-- Case 1: item link present (supports multi-word Forever player names)
	local linkStart = rest:find("|c%x%x%x%x%x%x%x%x|Hitem:") or rest:find("|Hitem:")
	if linkStart and linkStart > 1 then
		local p = Trim(rest:sub(1, linkStart - 1))
		local item = Trim(rest:sub(linkStart))
		return p, item
	end

	-- Case 2: quoted player name ("Oz Magus" Item Name)
	local qPlayer, qItem = rest:match('^"([^"]+)"%s+(.+)$')
	if qPlayer and qItem then
		return Trim(qPlayer), Trim(qItem)
	end

	-- Case 3: trailing numeric itemID (Oz Magus 19375)
	local pNum, idStr = rest:match("^(.-)%s+(%d+)$")
	if pNum and idStr and Trim(pNum) ~= "" then
		return Trim(pNum), idStr
	end

	-- Case 4: split tokens; try 2-word Forever name match in group/guild/DB before 1-word split
	local tokens = {}
	for tok in rest:gmatch("%S+") do tinsert(tokens, tok) end
	if #tokens < 2 then return nil, nil end
	if #tokens >= 3 then
		local twoWord = tokens[1] .. " " .. tokens[2]
		if FindInGroupRoster(twoWord) then
			return twoWord, table.concat(tokens, " ", 3)
		end
		local db = PlusOne.EnsureDB()
		if FindPlayerKey(db.plusOnes, twoWord) or FindPlayerKey(db.softRes, twoWord) then
			return twoWord, table.concat(tokens, " ", 3)
		end
	end
	return tokens[1], table.concat(tokens, " ", 2)
end

function PlusOne.HandleSlashCommand(msg)
	local raw = Trim(type(msg) == "string" and msg or "")
	if not raw or raw == "" then
		PlusOne.ToggleWindow()
		return true
	end

	local lower = raw:lower()
	if lower == "help" or lower == "?" then
		SafePrint("TouchinTips Roll commands:")
		SafePrint("  /ttroll - toggle MS > OS (+1) window")
		SafePrint("  /ttroll <itemLink> - set item & start 20s roll")
		SafePrint("  /ttroll stop - stop active roll")
		SafePrint("  /ttroll +1 <Player> | /ttroll -1 <Player>")
		SafePrint("  /ttroll sr add <Player> <Item> | /ttroll sr clear | /ttroll sr list")
		SafePrint("  /ttroll list - show current +1 counts")
		SafePrint("  /ttroll reset confirm - reset all +1 counts")
		return true
	elseif lower == "stop" then
		PlusOne.StopRoll()
		return true
	elseif lower == "list" then
		PlusOne.PrintStandings()
		return true
	elseif lower == "reset" then
		SafePrint("Confirmation required: type /ttroll reset confirm to clear all +1 counts.")
		return true
	elseif lower == "reset confirm" then
		PlusOne.ResetSession()
		SafePrint("All +1 counts cleared for " .. tostring(PlusOne.EnsureDB().raidDate) .. ".")
		return true
	elseif lower:sub(1, 3) == "+1 " then
		local target = Trim(raw:sub(4))
		if not target or target == "" then
			SafePrint("Usage: /ttroll +1 <Player>")
			return false
		end
		local newVal, key = PlusOne.AdjustPlusOne(target, 1)
		SafePrint(tostring(key) .. " is now +" .. tostring(newVal) .. ".")
		return true
	elseif lower:sub(1, 3) == "-1 " then
		local target = Trim(raw:sub(4))
		if not target or target == "" then
			SafePrint("Usage: /ttroll -1 <Player>")
			return false
		end
		local newVal, key = PlusOne.AdjustPlusOne(target, -1)
		SafePrint(tostring(key) .. " is now +" .. tostring(newVal) .. ".")
		return true
	elseif lower == "sr clear" then
		PlusOne.ClearSoftRes()
		SafePrint("All Soft-Reserves cleared.")
		return true
	elseif lower == "sr list" then
		PlusOne.PrintSoftReserves()
		return true
	elseif lower:sub(1, 7) == "sr add " then
		local player, item = ParseSRAddArgs(raw:sub(8))
		if not player or not item then
			SafePrint("Usage: /ttroll sr add <Player> <Item>")
			return false
		end
		local ok, recOrErr = PlusOne.RecordSoftRes(player, item)
		if ok then
			local normP = PlusOne.NormalizeName(player) or player
			SafePrint("Soft-Reserve added: " .. normP .. " -> " .. tostring(recOrErr.link or recOrErr.displayName or item))
		else
			SafePrint("Could not add Soft-Reserve (" .. tostring(recOrErr) .. ").")
		end
		return ok
	elseif lower:sub(1, 4) == "set " then
		local item = Trim(raw:sub(5))
		PlusOne.SetActiveItem(item)
		PlusOne.ShowWindow()
		return true
	else
		-- /ttroll <itemLink|itemID|itemName>
		PlusOne.ShowWindow()
		PlusOne.StartRoll(raw)
		return true
	end
end

function PlusOne.HandleDKPRollCommand(...)
	local parts = {}
	local n = select("#", ...)
	for i = 1, n do
		local v = select(i, ...)
		if type(v) == "string" and v ~= "" then
			tinsert(parts, v)
		end
	end
	return PlusOne.HandleSlashCommand(table.concat(parts, " "))
end

function PlusOne.HookCommands()
	_G.SLASH_TTDKPROLL1 = "/ttroll"
	if type(_G.SlashCmdList) == "table" then
		_G.SlashCmdList.TTDKPROLL = function(msg)
			PlusOne.HandleSlashCommand(msg)
		end
	end
	if type(CommDKP.Commands) == "table" then
		CommDKP.Commands["roll"] = function(...)
			PlusOne.HandleDKPRollCommand(...)
		end
	end
end

PlusOne.HookCommands()

-------------------------------------
-- Event Wiring (Guarded for Headless Safety)
-------------------------------------
local eventFrame
local function EnsureEventFrame()
	if eventFrame or type(_G.CreateFrame) ~= "function" then return end
	eventFrame = _G.CreateFrame("Frame", "TouchinTipsPlusOneEventFrame")
	eventFrame:RegisterEvent("ADDON_LOADED")
	eventFrame:RegisterEvent("CHAT_MSG_SYSTEM")
	eventFrame:RegisterEvent("LOOT_OPENED")
	eventFrame:SetScript("OnEvent", function(_, event, arg1)
		if event == "ADDON_LOADED" then
			if arg1 == addonName then
				PlusOne.EnsureDB()
				PlusOne.HookCommands()
			end
		elseif event == "CHAT_MSG_SYSTEM" then
			if state.active then
				PlusOne.ProcessSystemRoll(arg1)
			end
		elseif event == "LOOT_OPENED" then
			PlusOne.CaptureOpenLoot()
		end
	end)
end

EnsureEventFrame()
