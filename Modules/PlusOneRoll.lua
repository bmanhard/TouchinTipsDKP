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
PlusOne.SESSION_TTL = 43200 -- 12h inactivity preserves overnight raids and clears before next raid night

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
	db.config.duration = PlusOne.DEFAULT_DURATION
	db.config.srUsesPlusOne = false
	db.config.maxSRPerPlayer = 2
	return db
end

function PlusOne.GetDB()
	return PlusOne.EnsureDB()
end

function PlusOne.TouchSessionActivity(nowOverride)
	local db = PlusOne.EnsureDB()
	local now = tonumber(nowOverride) or NowTime()
	if now and now > 0 then
		db.lastActivityAt = now
	end
	db.raidDate = TodayDate()
	return db.lastActivityAt
end

function PlusOne.CheckSessionExpiry(nowOverride, silent)
	if state and state.active then
		return false
	end
	local db = PlusOne.EnsureDB()
	if next(db.plusOnes) == nil then
		return false
	end
	local now = tonumber(nowOverride) or NowTime()
	local last = tonumber(db.lastActivityAt)
	local today = TodayDate()
	local ttl = tonumber(PlusOne.SESSION_TTL) or 43200
	local expired = false
	if last and now and now > last and (now - last) >= ttl then
		expired = true
	elseif not last and type(db.raidDate) == "string" and db.raidDate ~= "" and db.raidDate ~= today then
		expired = true
	end
	if not expired then
		return false
	end
	local oldDate = db.raidDate
	db.plusOnes = {}
	db.raidDate = today
	if now and now > 0 then
		db.lastActivityAt = now
	end
	if state and type(state.rollers) == "table" then
		for _, r in ipairs(state.rollers) do
			r.plusOne = 0
		end
	end
	if RefreshWindow then RefreshWindow() end
	if not silent then
		SafePrint("[TouchinTips] Auto-reset expired +1 counts from previous raid (" .. tostring(oldDate) .. ").")
	end
	return true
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
local RefreshSRWindow -- forward declaration

-------------------------------------
-- +1 Counters & Soft-Reserves (2x SR)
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
	PlusOne.TouchSessionActivity()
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
		count = 1,
	}
end

local function NormalizePlayerSRList(stored)
	if type(stored) ~= "table" then
		if type(stored) == "number" or (type(stored) == "string" and stored ~= "") then
			local r = BuildItemRecord(stored)
			return r and { r } or {}
		end
		return {}
	end
	if stored.itemID ~= nil or stored.itemName ~= nil or stored.link ~= nil then
		if stored.count == nil then stored.count = 1 end
		return { stored }
	end
	local out = {}
	for _, entry in ipairs(stored) do
		if type(entry) == "table" then
			if entry.count == nil then entry.count = 1 end
			tinsert(out, entry)
		elseif type(entry) == "number" or (type(entry) == "string" and entry ~= "") then
			local r = BuildItemRecord(entry)
			if r then tinsert(out, r) end
		end
	end
	return out
end

local function ExtractTargetItem(item)
	local targetID, targetNameLower
	if type(item) == "table" then
		targetID = tonumber(item.itemID or item.id)
		local tn = item.itemNameLower or item.itemName
		targetNameLower = type(tn) == "string" and tn ~= "" and tn:lower() or nil
		local link = item.itemLink or item.link
		if (not targetID or not targetNameLower) and type(link) == "string" then
			local n, _, _, id = PlusOne.ParseItem(link)
			targetID = targetID or id
			targetNameLower = targetNameLower or (n and n:lower() or nil)
		end
	else
		local n, _, _, id = PlusOne.ParseItem(item)
		targetID = id
		targetNameLower = n and n:lower() or nil
	end
	return targetID, targetNameLower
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
		local n, _, _, eid = PlusOne.ParseItem(entry)
		local ename = n and n:lower() or entry:lower()
		if eid and itemID and tonumber(eid) == tonumber(itemID) then return true end
		if ename and itemNameLower and ename == itemNameLower then return true end
	end
	return false
end

function PlusOne.GetPlayerTotalSRCount(player)
	local db = PlusOne.EnsureDB()
	local norm = PlusOne.NormalizeName(player)
	if not norm then return 0 end
	local key = FindPlayerKey(db.softRes, norm)
	if not key then return 0 end
	local list = NormalizePlayerSRList(db.softRes[key])
	local total = 0
	for _, entry in ipairs(list) do
		total = total + max(1, floor(tonumber(entry.count) or 1))
	end
	return total
end

function PlusOne.GetTotalSRCount()
	local db = PlusOne.EnsureDB()
	local total = 0
	for _, stored in pairs(db.softRes) do
		local list = NormalizePlayerSRList(stored)
		for _, entry in ipairs(list) do
			total = total + max(1, floor(tonumber(entry.count) or 1))
		end
	end
	return total
end

function PlusOne.GetSoftResCount(player, item)
	local db = PlusOne.EnsureDB()
	local norm = PlusOne.NormalizeName(player)
	if not norm then return 0, nil end
	local key = FindPlayerKey(db.softRes, norm)
	if not key then return 0, nil end
	local targetID, targetNameLower = ExtractTargetItem(item)
	if not targetID and not targetNameLower then return 0, nil end
	local list = NormalizePlayerSRList(db.softRes[key])
	local count, matched = 0, nil
	for _, entry in ipairs(list) do
		if EntryMatchesItem(entry, targetID, targetNameLower) then
			count = count + max(1, floor(tonumber(entry.count) or 1))
			matched = matched or entry
		end
	end
	return count, matched
end

function PlusOne.HasSoftRes(player, item)
	local count, matched = PlusOne.GetSoftResCount(player, item)
	if count > 0 then
		return true, matched, count
	end
	return false
end

function PlusOne.GetItemSoftReservers(item)
	local db = PlusOne.EnsureDB()
	local targetID, targetNameLower = ExtractTargetItem(item)
	if not targetID and not targetNameLower then return {} end
	local out = {}
	for player, stored in pairs(db.softRes) do
		local list = NormalizePlayerSRList(stored)
		local count = 0
		for _, entry in ipairs(list) do
			if EntryMatchesItem(entry, targetID, targetNameLower) then
				count = count + max(1, floor(tonumber(entry.count) or 1))
			end
		end
		if count > 0 then
			tinsert(out, { player = player, count = count })
		end
	end
	tsort(out, function(a, b) return a.player:lower() < b.player:lower() end)
	return out
end

local function SyncActiveRollersForPlayer(playerKey)
	if not state.active then return end
	local pLower = playerKey:lower()
	local srCount = PlusOne.GetSoftResCount(playerKey, state)
	for _, r in ipairs(state.rollers) do
		if r.playerKey == pLower and r.low == 1 and r.high == 100 then
			if srCount > 0 then
				r.tier = "SR"
				r.srCount = srCount
			else
				r.tier = "MS"
				r.srCount = 0
			end
		end
	end
	tsort(state.rollers, PlusOne.CompareRollers)
end

function PlusOne.RecordSoftRes(player, item, opts)
	local db = PlusOne.EnsureDB()
	local norm = PlusOne.NormalizeName(player)
	if not norm then return false, "invalid_player" end
	local rec = BuildItemRecord(item)
	if not rec then return false, "invalid_item" end

	local key = FindPlayerKey(db.softRes, norm) or norm
	local list = NormalizePlayerSRList(db.softRes[key])
	db.softRes[key] = list

	local maxCap = (opts and opts.ignoreCap) and 99 or max(1, floor(tonumber(db.config.maxSRPerPlayer) or 2))
	local used = 0
	for _, existing in ipairs(list) do
		used = used + max(1, floor(tonumber(existing.count) or 1))
	end
	if used >= maxCap then
		return false, "sr_cap_reached"
	end

	for _, existing in ipairs(list) do
		if type(existing) == "table" then
			local same = false
			if rec.itemID and existing.itemID and tonumber(existing.itemID) == tonumber(rec.itemID) then
				same = true
			elseif rec.itemName and existing.itemName and existing.itemName:lower() == rec.itemName then
				same = true
			end
			if same then
				existing.count = max(1, floor(tonumber(existing.count) or 1)) + 1
				SyncActiveRollersForPlayer(key)
				if RefreshWindow then RefreshWindow() end
				if RefreshSRWindow then RefreshSRWindow() end
				return true, existing
			end
		end
	end

	rec.count = 1
	tinsert(list, rec)
	SyncActiveRollersForPlayer(key)
	if RefreshWindow then RefreshWindow() end
	if RefreshSRWindow then RefreshSRWindow() end
	return true, rec
end

function PlusOne.RemoveSoftRes(player, item)
	local db = PlusOne.EnsureDB()
	local norm = PlusOne.NormalizeName(player)
	if not norm then return false end
	local key = FindPlayerKey(db.softRes, norm)
	if not key then return false end

	if item == nil or item == "" then
		db.softRes[key] = nil
		SyncActiveRollersForPlayer(key)
		if RefreshWindow then RefreshWindow() end
		if RefreshSRWindow then RefreshSRWindow() end
		return true
	end

	local targetID, targetNameLower = ExtractTargetItem(item)
	if not targetID and not targetNameLower then return false end
	local list = NormalizePlayerSRList(db.softRes[key])
	local removed = false
	for i = #list, 1, -1 do
		if EntryMatchesItem(list[i], targetID, targetNameLower) then
			table.remove(list, i)
			removed = true
		end
	end
	if #list == 0 then
		db.softRes[key] = nil
	else
		db.softRes[key] = list
	end
	if removed then
		SyncActiveRollersForPlayer(key)
		if RefreshWindow then RefreshWindow() end
		if RefreshSRWindow then RefreshSRWindow() end
	end
	return removed
end

function PlusOne.ConsumeSoftRes(player, item)
	local db = PlusOne.EnsureDB()
	local norm = PlusOne.NormalizeName(player)
	if not norm then return false, 0 end
	local key = FindPlayerKey(db.softRes, norm)
	if not key then return false, 0 end
	local targetID, targetNameLower = ExtractTargetItem(item)
	if not targetID and not targetNameLower then return false, 0 end

	local list = NormalizePlayerSRList(db.softRes[key])
	for i, entry in ipairs(list) do
		if EntryMatchesItem(entry, targetID, targetNameLower) then
			local c = max(1, floor(tonumber(entry.count) or 1))
			local rem = max(0, c - 1)
			if rem > 0 then
				entry.count = rem
			else
				table.remove(list, i)
			end
			if #list == 0 then
				db.softRes[key] = nil
			else
				db.softRes[key] = list
			end
			SyncActiveRollersForPlayer(key)
			if RefreshWindow then RefreshWindow() end
			if RefreshSRWindow then RefreshSRWindow() end
			return true, rem
		end
	end
	return false, 0
end

function PlusOne.ClearSoftRes()
	local db = PlusOne.EnsureDB()
	db.softRes = {}
	if state.active then
		for _, r in ipairs(state.rollers) do
			if r.tier == "SR" then
				r.tier = "MS"
				r.srCount = 0
			end
		end
		tsort(state.rollers, PlusOne.CompareRollers)
	end
	if RefreshWindow then RefreshWindow() end
	if RefreshSRWindow then RefreshSRWindow() end
	return true
end

function PlusOne.ResetSession(clearSR)
	local db = PlusOne.EnsureDB()
	db.plusOnes = {}
	db.raidDate = TodayDate()
	PlusOne.TouchSessionActivity()
	if clearSR == true then
		db.softRes = {}
	end
	for _, r in ipairs(state.rollers) do
		r.plusOne = 0
	end
	if RefreshWindow then RefreshWindow() end
	if RefreshSRWindow then RefreshSRWindow() end
	return true
end

function PlusOne.SetSRUsesPlusOne(_)
	local db = PlusOne.EnsureDB()
	db.config.srUsesPlusOne = false
	tsort(state.rollers, PlusOne.CompareRollers)
	if RefreshWindow then RefreshWindow() end
	return false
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
		local mult = (tonumber(entry.srCount) or 1) > 1 and (" x" .. tostring(entry.srCount)) or ""
		if db.config.srUsesPlusOne then
			return "SR" .. mult .. " +" .. tostring(entry.plusOne or 0)
		end
		return "SR" .. mult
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
		if not state.active and #state.rollers == 0 then
			state.selectedPlayer = nil
		end
		if RefreshWindow then RefreshWindow() end
		return false
	end
	state.itemName = name
	state.itemNameLower = name and name:lower() or nil
	state.itemLink = link or name
	state.itemID = id
	state.itemKey = key
	state.itemIcon = icon
	if not state.active and #state.rollers == 0 then
		local reservers = PlusOne.GetItemSoftReservers(state)
		if #reservers == 1 then
			state.selectedPlayer = reservers[1].player
		else
			state.selectedPlayer = nil
		end
	end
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
	PlusOne.TouchSessionActivity()

	if not (opts and opts.silent) then
		local itemText = state.itemLink or state.itemName
		local reservers = PlusOne.GetItemSoftReservers(state)
		if #reservers > 0 then
			local names = {}
			for _, r in ipairs(reservers) do
				tinsert(names, r.count > 1 and (r.player .. " (x" .. tostring(r.count) .. ")") or r.player)
			end
			SafeSendChat(
				string.format("[TouchinTips] Rolling %s — SR (%s): /roll 100 | Open MS (/roll 100) & OS (/roll 99) if SRs pass", itemText, table.concat(names, ", ")),
				"RAID_WARNING"
			)
		else
			SafeSendChat(
				string.format("[TouchinTips] Rolling %s — MS: /roll 100 | OS: /roll 99 (MS > OS +1)", itemText),
				"RAID_WARNING"
			)
		end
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
	local srCount = (tier == "SR") and max(1, PlusOne.GetSoftResCount(player, state)) or 0
	local maxRolls = (tier == "SR") and srCount or 1
	local prevRolls = tonumber(state.seen[pKey]) or 0
	if prevRolls >= maxRolls then
		return false, "duplicate"
	end
	state.seen[pKey] = prevRolls + 1

	local entry
	if prevRolls == 0 then
		state.seqCounter = state.seqCounter + 1
		entry = {
			player = player,
			playerKey = pKey,
			class = classToken,
			tier = tier,
			srCount = srCount,
			plusOne = PlusOne.GetPlusOne(player),
			roll = parsed.roll,
			rolls = { parsed.roll },
			low = parsed.low,
			high = parsed.high,
			seq = state.seqCounter,
		}
		tinsert(state.rollers, entry)
	else
		for _, r in ipairs(state.rollers) do
			if r.playerKey == pKey then
				entry = r
				break
			end
		end
		if not entry then
			return false, "duplicate"
		end
		entry.rolls = entry.rolls or { entry.roll }
		tinsert(entry.rolls, parsed.roll)
		entry.roll = max(tonumber(entry.roll) or 0, parsed.roll)
		entry.srCount = srCount
	end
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

local function PostAwardCleanup(winner, awardedItem, mlOk, mlReason)
	if not mlOk and mlReason == "no_loot_open"
		and core.DB and core.DB.defaults and core.DB.defaults.AutoAwardLoot
		and CommDKP.QueuePendingTradeLoot
	then
		pcall(CommDKP.QueuePendingTradeLoot, CommDKP, winner, awardedItem)
	end
	if type(state.corpseLoot) == "table" and #state.corpseLoot > 0 then
		local _, awardedLink, _, awardedID = PlusOne.ParseItem(awardedItem)
		for i = 1, #state.corpseLoot do
			local entry = state.corpseLoot[i]
			if entry and ((awardedLink and entry.link == awardedLink) or (awardedID and entry.itemID and tonumber(entry.itemID) == tonumber(awardedID))) then
				table.remove(state.corpseLoot, i)
				break
			end
		end
		if not state.active and #state.corpseLoot > 0 then
			PlusOne.ClearRollers()
			PlusOne.SetActiveItem(state.corpseLoot[1].link)
		end
	end
end

function PlusOne.AwardSR(winner, item, note, opts)
	local db = PlusOne.EnsureDB()
	local normWinner, resolvedItem = ResolveAwardTarget(winner, item)
	if not normWinner then
		local reservers = PlusOne.GetItemSoftReservers(resolvedItem or state)
		if #reservers == 1 then
			normWinner = reservers[1].player
			if not resolvedItem then
				resolvedItem = state.itemLink or state.itemName
			end
		end
	end
	if not normWinner then
		if not (opts and opts.silent) then SafePrint("Select or specify a winner first.") end
		return nil, "no_winner"
	end
	local name, link, _, id = PlusOne.ParseItem(resolvedItem or "Item")
	local displayItem = link or name or tostring(resolvedItem or "Item")

	local useP1 = (db.config.srUsesPlusOne == true)
	local newVal, storedName, delta
	if useP1 then
		newVal, storedName = PlusOne.AdjustPlusOne(normWinner, 1)
		delta = 1
	else
		storedName = FindPlayerKey(db.plusOnes, normWinner) or FindPlayerKey(db.softRes, normWinner) or normWinner
		newVal = PlusOne.GetPlusOne(storedName)
		delta = 0
	end

	PlusOne.ConsumeSoftRes(storedName, resolvedItem or state)
	local hist = AppendHistory(db, storedName, displayItem, id, "SR", delta, newVal, note)
	PlusOne.TouchSessionActivity()

	if state.active then
		state.rollToken = state.rollToken + 1
		state.active = false
	end

	if not (opts and opts.silent) then
		if delta == 1 then
			SafeSendChat(
				string.format("[TouchinTips] Awarded %s to %s (SR +1, now +%d).", displayItem, storedName, newVal),
				"RAID_WARNING"
			)
		else
			SafeSendChat(
				string.format("[TouchinTips] Awarded %s to %s (SR, +%d unchanged).", displayItem, storedName, newVal),
				"RAID_WARNING"
			)
		end
	end

	local mlOk, mlReason = TryGiveMasterLoot(storedName, displayItem)
	if not mlOk and mlReason == "candidate_not_eligible" and not (opts and opts.silent) then
		SafePrint("Master Loot could not deliver to " .. tostring(storedName) .. " (ineligible or out of range).")
	end
	PostAwardCleanup(storedName, displayItem, mlOk, mlReason)

	if RefreshWindow then RefreshWindow() end
	if RefreshSRWindow then RefreshSRWindow() end
	return newVal, hist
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
	PlusOne.TouchSessionActivity()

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
	PostAwardCleanup(storedName or normWinner, displayItem, mlOk, mlReason)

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
	PlusOne.TouchSessionActivity()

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
	PostAwardCleanup(key, displayItem, mlOk, mlReason)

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

function PlusOne.ShouldAutoOpenOnLoot()
	if type(_G.IsInRaid) ~= "function" or not _G.IsInRaid() then return false end
	if CommDKP.IsMessagingRestricted and CommDKP:IsMessagingRestricted() then return false end
	if not (CommDKP.GetActiveLootSystem and CommDKP:GetActiveLootSystem() == "PLUSONE") then return false end
	if not (CommDKP.IsLootAnnouncer and CommDKP:IsLootAnnouncer(nil) == true) then return false end
	return true
end

function PlusOne.CaptureOpenLoot(fromLootOpened)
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
	if not state.active and #items > 0 then
		local curOnCorpse = false
		if state.itemLink and state.itemLink ~= "" then
			for _, it in ipairs(items) do
				if it.link == state.itemLink or (state.itemID and it.itemID and tonumber(it.itemID) == tonumber(state.itemID)) then
					curOnCorpse = true
					break
				end
			end
		end
		if not curOnCorpse or state.itemLink == nil or state.itemLink == "" then
			PlusOne.ClearRollers()
			PlusOne.SetActiveItem(items[1].link)
		elseif RefreshWindow then
			RefreshWindow()
		end
	elseif RefreshWindow then
		RefreshWindow()
	end

	if fromLootOpened == true and #items > 0 and PlusOne.ShouldAutoOpenOnLoot() then
		local hasBossDrop = false
		for _, it in ipairs(items) do
			if (tonumber(it.quality) or 0) >= 3 then
				hasBossDrop = true
				break
			end
		end
		if hasBossDrop then
			local function OpenDeferred()
				if PlusOne.ShouldAutoOpenOnLoot() then
					PlusOne.ShowWindow()
				end
			end
			if _G.C_Timer and type(_G.C_Timer.After) == "function" then
				_G.C_Timer.After(0, OpenDeferred)
			else
				OpenDeferred()
			end
		end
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
	if f.SRMgrBtn then
		f.SRMgrBtn:SetText("Soft Reserves (" .. tostring(PlusOne.GetTotalSRCount()) .. ")")
	end
	UpdateControlTimers(f)

	-- Sync rollers list
	local sorted = PlusOne.GetSortedRollers()
	-- Keep selection if still present, otherwise auto-select #1 (or uncontested SR holder)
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
		if not selFound and #sorted == 0 and state.itemLink then
			for _, res in ipairs(PlusOne.GetItemSoftReservers(state)) do
				if res.player:lower() == sl then
					selFound = true
					state.selectedPlayer = res.player
					break
				end
			end
		end
	end
	if not selFound then
		if sorted[1] then
			state.selectedPlayer = sorted[1].player
		elseif state.itemLink then
			local reservers = PlusOne.GetItemSoftReservers(state)
			state.selectedPlayer = (#reservers == 1) and reservers[1].player or nil
		else
			state.selectedPlayer = nil
		end
	end

	if f.StatusText then
		if #sorted == 0 then
			if state.active then
				f.StatusText:SetText("Waiting for rolls...")
			else
				local reservers = state.itemLink and PlusOne.GetItemSoftReservers(state) or {}
				if #reservers == 1 then
					local r1 = reservers[1]
					local lbl = r1.count > 1 and (r1.player .. " (x" .. tostring(r1.count) .. ")") or r1.player
					f.StatusText:SetText("UNCONTESTED SR: " .. lbl .. " — click Award SR or Start Roll")
				elseif #reservers > 1 then
					local labels = {}
					for _, r in ipairs(reservers) do
						tinsert(labels, r.count > 1 and (r.player .. " (x" .. tostring(r.count) .. ")") or r.player)
					end
					f.StatusText:SetText("SR (" .. tostring(#reservers) .. "): " .. table.concat(labels, ", "))
				else
					f.StatusText:SetText("Ready · MS: /roll 100 | OS: /roll 99")
				end
			end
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
					row.NameText:SetWidth(140)
					if row.NameText.SetWordWrap then row.NameText:SetWordWrap(false) end

					row.TierText = W.CreateText(row, "caption", "", "CENTER")
					row.TierText:SetPoint("LEFT", row, "LEFT", 146, 0)
					row.TierText:SetWidth(66)

					row.PlusOneText = W.CreateText(row, "caption", "", "CENTER", "textMuted")
					row.PlusOneText:SetPoint("LEFT", row, "LEFT", 212, 0)
					row.PlusOneText:SetWidth(32)

					row.RollText = W.CreateText(row, "caption", "", "RIGHT")
					row.RollText:SetPoint("LEFT", row, "LEFT", 244, 0)
					row.RollText:SetWidth(84)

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
				if entry.rolls and #entry.rolls > 1 then
					row.RollText:SetText(string.format("%d [%s]", entry.roll, table.concat(entry.rolls, ",")))
				else
					row.RollText:SetText(string.format("%d (%d-%d)", entry.roll, entry.low, entry.high))
				end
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

local srFrame

local function HookChatInsertLinkOnce()
	if PlusOne._insertHooked or type(_G.hooksecurefunc) ~= "function" then return end
	PlusOne._insertHooked = true
	_G.hooksecurefunc("ChatEdit_InsertLink", function(text)
		if type(text) ~= "string" or IsSecret(text) then return end
		if srFrame and srFrame.ItemEdit and srFrame.ItemEdit:IsVisible() and srFrame.ItemEdit:HasFocus() then
			srFrame.ItemEdit:SetText(text)
			return
		end
		if winFrame and winFrame.ItemEdit and winFrame.ItemEdit:IsVisible() and winFrame.ItemEdit:HasFocus() then
			winFrame.ItemEdit:SetText(text)
			PlusOne.SetActiveItem(text)
		end
	end)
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
		"TouchinTips SR & MS > OS (+1)",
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
	HookChatInsertLinkOnce()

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

	-- Card 2: Roll Session Controls (locked 20s / 2x SR / MS +1)
	local ctrlCard = W.CreateCard(content, "Roll Session", CARD_W, 98)
	ctrlCard:SetPoint("TOPLEFT", itemCard, "BOTTOMLEFT", 0, -8)
	local cb = ctrlCard.Body

	local startBtn = W.CreateButton(cb, "Start Roll (20s)", function()
		if state.active then
			PlusOne.StopRoll()
		else
			local d = PlusOne.EnsureDB()
			local dur = tonumber(d.config.duration) or PlusOne.DEFAULT_DURATION
			local text = itemEdit:GetText()
			if text and Trim(text) ~= "" and text ~= state.itemLink then
				PlusOne.SetActiveItem(text)
			end
			PlusOne.StartRoll(state.itemLink or text, dur)
		end
	end, { tone = "primary", width = 136 })
	startBtn:SetPoint("TOPLEFT", cb, "TOPLEFT", 8, -6)
	f.StartBtn = startBtn

	local bar = W.CreateProgressBar(cb, 212, W.H)
	bar.Holder:SetPoint("LEFT", startBtn, "RIGHT", 8, 0)
	bar.Holder:SetPoint("RIGHT", cb, "RIGHT", -8, 0)
	f.TimerBar = bar

	local ruleText = W.CreateText(cb, "caption", "Locked: 20s Roll · 2x SR Max · MS +1 (SR & OS +0)", "LEFT", "gold")
	ruleText:SetPoint("TOPLEFT", cb, "TOPLEFT", 8, -34)
	ruleText:SetPoint("TOPRIGHT", cb, "TOPRIGHT", -8, -34)
	if ruleText.SetWordWrap then ruleText:SetWordWrap(false) end
	f.RuleText = ruleText

	local statusText = W.CreateText(cb, "caption", "Ready · MS: /roll 100 | OS: /roll 99", "LEFT", "textMuted")
	statusText:SetPoint("TOPLEFT", cb, "TOPLEFT", 8, -51)
	statusText:SetPoint("TOPRIGHT", cb, "TOPRIGHT", -8, -51)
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
	local rollersCard = W.CreateCard(content, "Rollers (SR > MS +0 > MS +1 > OS)", CARD_W, 284, { footer = 64 })
	rollersCard:SetPoint("TOPLEFT", ctrlCard, "BOTTOMLEFT", 0, -8)
	local rb, rf = rollersCard.Body, rollersCard.Footer

	local strip = W.CreateColumnStrip(rb, 20)
	strip:SetPoint("TOPLEFT", rb, "TOPLEFT", 0, 0)
	strip:SetPoint("TOPRIGHT", rb, "TOPRIGHT", 0, 0)

	local hPlayer = W.CreateText(strip, "label", "Player", "LEFT")
	hPlayer:SetPoint("LEFT", strip, "LEFT", 8, 0)
	local hTier = W.CreateText(strip, "label", "Tier", "CENTER")
	hTier:SetPoint("LEFT", strip, "LEFT", 150, 0)
	hTier:SetWidth(66)
	local hPlus = W.CreateText(strip, "label", "+1", "CENTER")
	hPlus:SetPoint("LEFT", strip, "LEFT", 216, 0)
	hPlus:SetWidth(32)
	local hRoll = W.CreateText(strip, "label", "Roll", "RIGHT")
	hRoll:SetPoint("LEFT", strip, "LEFT", 248, 0)
	hRoll:SetWidth(84)
	local hAdj = W.CreateText(strip, "label", "Adj", "CENTER")
	hAdj:SetPoint("RIGHT", strip, "RIGHT", -16, 0)
	hAdj:SetWidth(56)

	local sf = W.CreateScrollRegion(rb, { step = 22 })
	sf:SetPoint("TOPLEFT", rb, "TOPLEFT", 4, -22)
	sf:SetPoint("BOTTOMRIGHT", rb, "BOTTOMRIGHT", -14, 4)
	f.ScrollFrame = sf
	f.ScrollChild = sf.ScrollChild
	f.RowPool = {}

	-- Footer row 1: Award buttons (SR, MS +1, OS/Prio, Clear)
	local awardSRBtn = W.CreateButton(rf, "Award SR", function()
		PlusOne.AwardSR(nil, nil)
	end, { width = 92 })
	awardSRBtn:SetPoint("TOPLEFT", rf, "TOPLEFT", 8, -6)

	local awardMSBtn = W.CreateButton(rf, "Award MS (+1)", function()
		PlusOne.AwardMS(nil, nil)
	end, { tone = "primary", width = 114 })
	awardMSBtn:SetPoint("LEFT", awardSRBtn, "RIGHT", 6, 0)

	local awardOSBtn = W.CreateButton(rf, "Award OS / Prio", function()
		PlusOne.AwardPrioOrOS(nil, nil, "OS / Tank-Healer Prio")
	end, { width = 124 })
	awardOSBtn:SetPoint("LEFT", awardMSBtn, "RIGHT", 6, 0)

	local clearRollsBtn = W.CreateButton(rf, "Clear", function()
		if state.active then PlusOne.StopRoll({ silent = true }) end
		PlusOne.ClearRollers()
	end, { width = 62 })
	clearRollsBtn:SetPoint("LEFT", awardOSBtn, "RIGHT", 6, 0)

	-- Footer row 2: Soft Reserves Manager + Reset + Print + Target
	local srMgrBtn = W.CreateButton(rf, "Soft Reserves (0)", function()
		if PlusOne.ToggleSRWindow then PlusOne.ToggleSRWindow() end
	end, { width = 124 })
	srMgrBtn:SetPoint("TOPLEFT", rf, "TOPLEFT", 8, -34)
	f.SRMgrBtn = srMgrBtn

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
	end, { width = 82 })
	resetBtn:SetPoint("LEFT", srMgrBtn, "RIGHT", 6, 0)

	local listBtn = W.CreateButton(rf, "Print +1s", function()
		PlusOne.PrintStandings()
	end, { width = 78 })
	listBtn:SetPoint("LEFT", resetBtn, "RIGHT", 6, 0)

	local selHint = W.CreateText(rf, "caption", "No target", "RIGHT", "textMuted")
	selHint:SetPoint("LEFT", listBtn, "RIGHT", 6, 0)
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
	PlusOne.CheckSessionExpiry()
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
-- Soft-Reserve Bulk Importer (softres.it Gargul, CSV/TSV, Discord lines)
-------------------------------------
local B64_MAP = {}
do
	local chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	for i = 1, #chars do
		B64_MAP[chars:sub(i, i)] = i - 1
	end
	B64_MAP["-"] = 62
	B64_MAP["_"] = 63
end

local function DecodeBase64(input)
	if type(input) ~= "string" then return nil end
	local clean = input:gsub("%s+", "")
	if clean == "" then return nil end
	local out = {}
	local n = #clean
	local i = 1
	while i <= n do
		local c1 = clean:sub(i, i)
		local c2 = clean:sub(i + 1, i + 1)
		local c3 = clean:sub(i + 2, i + 2)
		local c4 = clean:sub(i + 3, i + 3)
		if c1 == "" or c2 == "" then break end
		local a = B64_MAP[c1]
		local b = B64_MAP[c2]
		if a == nil or b == nil then return nil end
		local c = (c3 ~= "" and c3 ~= "=") and B64_MAP[c3] or nil
		local d = (c4 ~= "" and c4 ~= "=") and B64_MAP[c4] or nil
		if (c3 ~= "" and c3 ~= "=" and c == nil) or (c4 ~= "" and c4 ~= "=" and d == nil) then
			return nil
		end
		local acc = a * 262144 + b * 4096 + (c or 0) * 64 + (d or 0)
		tinsert(out, string.char(floor(acc / 65536) % 256))
		if c ~= nil then
			tinsert(out, string.char(floor(acc / 256) % 256))
		end
		if d ~= nil then
			tinsert(out, string.char(acc % 256))
		end
		i = i + 4
	end
	return table.concat(out)
end

local function Utf8FromCodePoint(cp)
	if cp < 128 then
		return string.char(cp)
	elseif cp < 2048 then
		return string.char(192 + floor(cp / 64), 128 + (cp % 64))
	elseif cp < 65536 then
		return string.char(224 + floor(cp / 4096), 128 + (floor(cp / 64) % 64), 128 + (cp % 64))
	elseif cp <= 1114111 then
		return string.char(240 + floor(cp / 262144), 128 + (floor(cp / 4096) % 64), 128 + (floor(cp / 64) % 64), 128 + (cp % 64))
	end
	return "?"
end

local function DecodeJSON(str)
	if type(str) ~= "string" then return nil, "not_string" end
	local len = #str
	local pos = 1

	local function SkipWS()
		while pos <= len do
			local c = str:sub(pos, pos)
			if c == " " or c == "\t" or c == "\n" or c == "\r" then
				pos = pos + 1
			else
				break
			end
		end
	end

	local ParseValue

	local function ParseString()
		pos = pos + 1 -- skip opening "
		local buf = {}
		while pos <= len do
			local c = str:sub(pos, pos)
			if c == '"' then
				pos = pos + 1
				return table.concat(buf)
			elseif c == "\\" then
				pos = pos + 1
				local esc = str:sub(pos, pos)
				if esc == '"' or esc == "\\" or esc == "/" then
					tinsert(buf, esc)
				elseif esc == "b" then
					tinsert(buf, "\b")
				elseif esc == "f" then
					tinsert(buf, "\f")
				elseif esc == "n" then
					tinsert(buf, "\n")
				elseif esc == "r" then
					tinsert(buf, "\r")
				elseif esc == "t" then
					tinsert(buf, "\t")
				elseif esc == "u" then
					local hex = str:sub(pos + 1, pos + 4)
					local cp = tonumber(hex, 16)
					if not cp then return nil, "bad_unicode" end
					tinsert(buf, Utf8FromCodePoint(cp))
					pos = pos + 4
				else
					tinsert(buf, esc)
				end
				pos = pos + 1
			else
				tinsert(buf, c)
				pos = pos + 1
			end
		end
		return nil, "unterminated_string"
	end

	local function ParseNumber()
		local s, e = str:find("^%-?%d+%.?%d*[eE]?[%+%-]?%d*", pos)
		if not s then return nil, "bad_number" end
		local num = tonumber(str:sub(s, e))
		pos = e + 1
		return num
	end

	local function ParseArray()
		pos = pos + 1 -- skip [
		local arr = {}
		SkipWS()
		if str:sub(pos, pos) == "]" then
			pos = pos + 1
			return arr
		end
		while pos <= len do
			local val, err = ParseValue()
			if err then return nil, err end
			tinsert(arr, val)
			SkipWS()
			local c = str:sub(pos, pos)
			if c == "," then
				pos = pos + 1
			elseif c == "]" then
				pos = pos + 1
				return arr
			else
				return nil, "bad_array"
			end
		end
		return nil, "unterminated_array"
	end

	local function ParseObject()
		pos = pos + 1 -- skip {
		local obj = {}
		SkipWS()
		if str:sub(pos, pos) == "}" then
			pos = pos + 1
			return obj
		end
		while pos <= len do
			SkipWS()
			if str:sub(pos, pos) ~= '"' then return nil, "expected_key" end
			local key, kerr = ParseString()
			if kerr then return nil, kerr end
			SkipWS()
			if str:sub(pos, pos) ~= ":" then return nil, "expected_colon" end
			pos = pos + 1
			local val, verr = ParseValue()
			if verr then return nil, verr end
			obj[key] = val
			SkipWS()
			local c = str:sub(pos, pos)
			if c == "," then
				pos = pos + 1
			elseif c == "}" then
				pos = pos + 1
				return obj
			else
				return nil, "bad_object"
			end
		end
		return nil, "unterminated_object"
	end

	ParseValue = function()
		SkipWS()
		local c = str:sub(pos, pos)
		if c == '"' then return ParseString()
		elseif c == "{" then return ParseObject()
		elseif c == "[" then return ParseArray()
		elseif c == "t" and str:sub(pos, pos + 3) == "true" then pos = pos + 4; return true
		elseif c == "f" and str:sub(pos, pos + 4) == "false" then pos = pos + 5; return false
		elseif c == "n" and str:sub(pos, pos + 3) == "null" then pos = pos + 4; return nil
		elseif c == "-" or (c >= "0" and c <= "9") then return ParseNumber()
		else return nil, "unexpected_char"
		end
	end

	local res, err = ParseValue()
	if err then return nil, err end
	return res
end

local function ParseCSVLine(line, sep)
	local fields = {}
	local cur = {}
	local inQuotes = false
	local n = #line
	local i = 1
	while i <= n do
		local c = line:sub(i, i)
		if inQuotes then
			if c == '"' then
				if line:sub(i + 1, i + 1) == '"' then
					tinsert(cur, '"')
					i = i + 1
				else
					inQuotes = false
				end
			else
				tinsert(cur, c)
			end
		else
			if c == '"' then
				inQuotes = true
			elseif c == sep then
				tinsert(fields, Trim(table.concat(cur)) or "")
				cur = {}
			else
				tinsert(cur, c)
			end
		end
		i = i + 1
	end
	tinsert(fields, Trim(table.concat(cur)) or "")
	return fields
end

local function TryDecodeGargulExport(text)
	local trimmed = Trim(text)
	if not trimmed or trimmed == "" or trimmed:find("[\r\n]") or trimmed:find("[,;\t]") then
		return nil
	end
	local raw = DecodeBase64(trimmed)
	if not raw then return nil end
	local LD = _G.LibStub and _G.LibStub:GetLibrary("LibDeflate", true)
	local jsonStr
	if LD and type(LD.DecompressZlib) == "function" then
		local ok, decomp = pcall(LD.DecompressZlib, LD, raw)
		if ok and type(decomp) == "string" then jsonStr = decomp end
		if not jsonStr and type(LD.DecompressDeflate) == "function" then
			local ok2, decomp2 = pcall(LD.DecompressDeflate, LD, raw)
			if ok2 and type(decomp2) == "string" then jsonStr = decomp2 end
		end
	end
	if not jsonStr and raw:sub(1, 1) == "{" then
		jsonStr = raw
	end
	if not jsonStr then return nil end
	local data = DecodeJSON(jsonStr)
	if type(data) ~= "table" or type(data.softreserves) ~= "table" then
		return nil
	end
	return data
end

local function TryParseCSVOrTSV(lines)
	if #lines == 0 then return nil end
	local first = lines[1]
	local sep = first:find("\t", 1, true) and "\t" or (first:find(",", 1, true) and "," or nil)
	if not sep then return nil end

	local headerFields = ParseCSVLine(first, sep)
	local colMap = {}
	for idx, col in ipairs(headerFields) do
		colMap[col:lower():gsub("[%s_%-]", "")] = idx
	end
	local itemCol = colMap.itemid or colMap.item
	local nameCol = colMap.name or colMap.character or colMap.player or colMap.attendee or colMap.raider
	local plusCol = colMap.plus or colMap.plusones or colMap.plusone
	if not (itemCol and nameCol) then
		return nil
	end

	local parsed = {}
	for i = 2, #lines do
		local row = ParseCSVLine(lines[i], sep)
		local pName = Trim(row[nameCol])
		local itemVal = Trim(row[itemCol])
		local plusVal = plusCol and tonumber(row[plusCol]) or nil
		if pName and pName ~= "" and itemVal and itemVal ~= "" then
			tinsert(parsed, { player = pName, item = itemVal, plusOnes = plusVal })
		end
	end
	return parsed, (#lines >= 2 and sep == "\t" and "tsv" or "csv")
end

local function ParsePlainLine(line)
	local s = Trim(line)
	if not s or s == "" then return nil end
	if s:sub(1, 1) == "#" or s:sub(1, 2) == "//" then return nil end

	-- 1) Tab-separated headerless: Player\tItem1, Item2
	local tPlayer, tRest = s:match("^([^\t]+)\t+(.+)$")
	if tPlayer and tRest then
		return Trim(tPlayer), Trim(tRest)
	end

	-- 2) Colon/Dash separator: "Player - Item" or "Player: Item" (allows spaces in Forever names)
	local sepPlayer, sepRest = s:match("^(.-)%s+[%-%–—:]%s+(.+)$")
	if not (sepPlayer and sepRest) then
		sepPlayer, sepRest = s:match("^([^:]+):%s*(.+)$")
	end
	if sepPlayer and sepRest and Trim(sepPlayer) ~= "" and Trim(sepRest) ~= "" then
		return Trim(sepPlayer), Trim(sepRest)
	end

	-- 3) Comma-separated headerless: Player,Item
	local cPlayer, cRest = s:match("^([^,]+),%s*(.+)$")
	if cPlayer and cRest and not cPlayer:find("^%d+$") then
		return Trim(cPlayer), Trim(cRest)
	end

	-- 4) Existing ParseSRAddArgs fallback (item link / quoted name / trailing numeric ID)
	local p, item = nil, nil
	local linkStart = s:find("|c%x%x%x%x%x%x%x%x|Hitem:") or s:find("|Hitem:")
	if linkStart and linkStart > 1 then
		p = Trim(s:sub(1, linkStart - 1))
		item = Trim(s:sub(linkStart))
	else
		local qp, qi = s:match('^"([^"]+)"%s+(.+)$')
		if qp and qi then
			p, item = Trim(qp), Trim(qi)
		else
			local pn, idStr = s:match("^(.-)%s+(%d+)$")
			if pn and idStr and Trim(pn) ~= "" then
				p, item = Trim(pn), idStr
			end
		end
	end
	if p and item and p ~= "" and item ~= "" then
		return p, item
	end
	return nil
end

local function SplitMultiItems(rest)
	local items = {}
	if type(rest) ~= "string" then return items end
	-- Preserve item links intact when splitting on comma/semicolon/slash
	local pos = 1
	local n = #rest
	local cur = {}
	local inLink = false
	while pos <= n do
		if rest:sub(pos, pos + 6) == "|Hitem:" then
			inLink = true
		elseif inLink and rest:sub(pos, pos + 1) == "|r" then
			inLink = false
		elseif inLink and rest:sub(pos, pos + 1) == "|h" and not rest:sub(pos + 2):find("^%[") then
			inLink = false
		end
		local c = rest:sub(pos, pos)
		if not inLink and (c == "," or c == ";" or c == "|") then
			local tok = Trim(table.concat(cur))
			if tok and tok ~= "" then tinsert(items, tok) end
			cur = {}
		else
			tinsert(cur, c)
		end
		pos = pos + 1
	end
	local last = Trim(table.concat(cur))
	if last and last ~= "" then tinsert(items, last) end
	if #items == 0 and Trim(rest) ~= "" then
		tinsert(items, Trim(rest))
	end
	return items
end

function PlusOne.ImportSoftResText(rawText, opts)
	local text = Trim(type(rawText) == "string" and rawText or "")
	if not text or text == "" then
		return false, "empty"
	end

	local entries = {}
	local fmt = "lines"

	local gargul = TryDecodeGargulExport(text)
	if gargul then
		fmt = "gargul"
		for _, entry in pairs(gargul.softreserves) do
			if type(entry) == "table" and type(entry.name) == "string" and entry.name ~= "" and type(entry.items) == "table" then
				local plusVal = tonumber(entry.plusOnes)
				for _, item in pairs(entry.items) do
					if type(item) == "table" and tonumber(item.id) and tonumber(item.id) > 0 then
						local mult = max(1, floor(tonumber(item.count) or 1))
						for _ = 1, mult do
							tinsert(entries, { player = entry.name, item = tostring(tonumber(item.id)), plusOnes = plusVal })
						end
					elseif type(item) == "number" and item > 0 then
						tinsert(entries, { player = entry.name, item = tostring(item), plusOnes = plusVal })
					end
				end
			end
		end
	else
		local lines = {}
		for line in text:gmatch("[^\r\n]+") do
			local t = Trim(line)
			if t and t ~= "" then tinsert(lines, t) end
		end
		local csvEntries, csvFmt = TryParseCSVOrTSV(lines)
		if csvEntries then
			fmt = csvFmt
			entries = csvEntries
		else
			fmt = "lines"
			for _, line in ipairs(lines) do
				local p, rest = ParsePlainLine(line)
				if p and rest then
					for _, itemTok in ipairs(SplitMultiItems(rest)) do
						local baseTok, multStr = itemTok:match("^(.-)%s*[xX](%d+)$")
						local mult = tonumber(multStr) or 1
						local cleanTok = (baseTok and Trim(baseTok) ~= "") and Trim(baseTok) or itemTok
						for _ = 1, max(1, min(6, mult)) do
							tinsert(entries, { player = p, item = cleanTok })
						end
					end
				end
			end
		end
	end

	if #entries == 0 then
		return false, "unrecognized_format"
	end

	if not (opts and opts.append) then
		PlusOne.ClearSoftRes()
	end

	local playersSeen = {}
	local reservesCount = 0
	for _, rec in ipairs(entries) do
		local ok = PlusOne.RecordSoftRes(rec.player, rec.item, { ignoreCap = true })
		if ok then
			reservesCount = reservesCount + 1
			local np = PlusOne.NormalizeName(rec.player) or rec.player
			playersSeen[np:lower()] = true
			if rec.plusOnes and rec.plusOnes > 0 and PlusOne.GetPlusOne(np) == 0 then
				PlusOne.SetPlusOne(np, rec.plusOnes)
			end
		end
	end

	if reservesCount == 0 then
		return false, "no_valid_entries"
	end

	local playerCount = 0
	for _ in pairs(playersSeen) do playerCount = playerCount + 1 end
	if RefreshWindow then RefreshWindow() end
	if RefreshSRWindow then RefreshSRWindow() end
	return true, { players = playerCount, reserves = reservesCount, format = fmt }
end

-------------------------------------
-- Reporting, Announcing & Soft-Reserve Manager Window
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

local function FormatSREntryLabel(e)
	if type(e) ~= "table" then return tostring(e) end
	local base = e.link or e.displayName or e.itemName or (e.itemID and ("Item #" .. tostring(e.itemID))) or "Item"
	local c = max(1, floor(tonumber(e.count) or 1))
	return c > 1 and (base .. " x" .. tostring(c)) or base
end

local function BuildSoftResRows()
	local db = PlusOne.EnsureDB()
	local rows = {}
	for player, entries in pairs(db.softRes) do
		local list = NormalizePlayerSRList(entries)
		local labels = {}
		local slots = 0
		for _, e in ipairs(list) do
			tinsert(labels, FormatSREntryLabel(e))
			slots = slots + max(1, floor(tonumber(e.count) or 1))
		end
		if #labels > 0 then
			tinsert(rows, { player = player, count = slots, label = table.concat(labels, ", ") })
		end
	end
	tsort(rows, function(a, b) return a.player:lower() < b.player:lower() end)
	return rows
end

function PlusOne.PrintSoftReserves()
	local rows = BuildSoftResRows()
	if #rows == 0 then
		SafePrint("Soft-Reserves: none recorded.")
		return rows
	end
	SafePrint("Soft-Reserves (" .. tostring(#rows) .. " players, " .. tostring(PlusOne.GetTotalSRCount()) .. " total):")
	for _, r in ipairs(rows) do
		SafePrint("  " .. r.player .. ": " .. r.label)
	end
	return rows
end

function PlusOne.AnnounceSoftReserves()
	local rows = BuildSoftResRows()
	if #rows == 0 then
		SafePrint("Soft-Reserves: none recorded to announce.")
		return false
	end
	SafeSendChat("[TouchinTips] Active Soft-Reserves (" .. tostring(PlusOne.GetTotalSRCount()) .. "):", "RAID")
	for _, r in ipairs(rows) do
		SafeSendChat("  " .. r.player .. ": " .. r.label, "RAID")
	end
	return true
end

RefreshSRWindow = function()
	local f = srFrame
	if not f then return end
	local rows = BuildSoftResRows()
	if f.ActiveCardTitle then
		f.ActiveCardTitle:SetText("Active Soft-Reserves (" .. tostring(#rows) .. " players / " .. tostring(PlusOne.GetTotalSRCount()) .. " total)")
	end
	if f.EmptyLabel then
		f.EmptyLabel:SetShown(#rows == 0)
	end
	if f.RowPool and f.ScrollChild then
		local W = CommDKP.Widgets
		local rowH = 22
		local count = #rows
		local lastRow
		for i = 1, max(count, #f.RowPool) do
			local row = f.RowPool[i]
			local entry = rows[i]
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
					row.NameText:SetWidth(116)
					if row.NameText.SetWordWrap then row.NameText:SetWordWrap(false) end

					row.ItemsText = W.CreateText(row, "caption", "", "LEFT", "textMuted")
					row.ItemsText:SetPoint("LEFT", row, "LEFT", 124, 0)
					row.ItemsText:SetPoint("RIGHT", row, "RIGHT", -54, 0)
					if row.ItemsText.SetWordWrap then row.ItemsText:SetWordWrap(false) end

					row.ClearBtn = W.CreateButton(row, "Clear", function(btn)
						local p = btn:GetParent().playerName
						if p then PlusOne.RemoveSoftRes(p) end
					end, { width = 46 })
					row.ClearBtn:SetHeight(18)
					row.ClearBtn:SetPoint("RIGHT", row, "RIGHT", -4, 0)
					f.RowPool[i] = row
				end
				row.playerName = entry.player
				row.NameText:SetText(W.SafeText(entry.player))
				row.ItemsText:SetText(W.SafeText(entry.label))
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

local function CreateSRWindow()
	if srFrame then return srFrame end
	if type(_G.CreateFrame) ~= "function" or not CommDKP.CreateForeverWindow or not CommDKP.Widgets then
		return nil
	end
	local W = CommDKP.Widgets
	local SR_W, SR_H, SR_CARD_W = 460, 500, 436
	local db = PlusOne.EnsureDB()

	local f, content = CommDKP:CreateForeverWindow(
		"TouchinTipsSRWindow",
		SR_W,
		SR_H,
		"TouchinTips Soft-Reserves (2x SR)",
		{ group = "plusone" }
	)
	srFrame = f
	PlusOne.SRWindow = f

	if CommDKP.PlaceSaved then
		CommDKP:PlaceSaved(f, db.srWindowPos, { "CENTER", _G.UIParent, "CENTER", 420, 20 })
	else
		f:SetPoint("CENTER", _G.UIParent, "CENTER", 420, 20)
	end
	f:HookScript("OnDragStop", function(self)
		self:StopMovingOrSizing()
		local point, _, relativePoint, xOff, yOff = self:GetPoint(1)
		local d = PlusOne.EnsureDB()
		d.srWindowPos = { point = point, relativePoint = relativePoint, x = xOff, y = yOff }
	end)
	HookChatInsertLinkOnce()

	-- Card 1: Quick Add
	local addCard = W.CreateCard(content, "Quick Add (Max 2x SR per Player)", SR_CARD_W, 88)
	addCard:SetPoint("TOPLEFT", content, "TOPLEFT", 0, 0)
	local ab = addCard.Body

	local playerEdit = _G.CreateFrame("EditBox", nil, ab, "BackdropTemplate")
	playerEdit:SetPoint("TOPLEFT", ab, "TOPLEFT", 8, -8)
	playerEdit:SetSize(164, W.H)
	playerEdit:SetAutoFocus(false)
	playerEdit:SetMultiLine(false)
	playerEdit:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
	W.StyleEditBox(playerEdit, { placeholder = "Player Name" })
	f.PlayerEdit = playerEdit

	local targetBtn = W.CreateButton(ab, "Target", function()
		if type(_G.UnitName) == "function" then
			local t = _G.UnitName("target")
			if type(t) == "string" and t ~= "" and not IsSecret(t) then
				local norm = PlusOne.NormalizeName(t) or t
				playerEdit:SetText(norm)
			end
		end
	end, { width = 62 })
	targetBtn:SetPoint("LEFT", playerEdit, "RIGHT", 6, 0)

	local addStatus = W.CreateText(ab, "caption", "Shift-click item below", "LEFT", "textMuted")
	addStatus:SetPoint("LEFT", targetBtn, "RIGHT", 8, 0)
	addStatus:SetPoint("RIGHT", ab, "RIGHT", -8, 0)
	if addStatus.SetWordWrap then addStatus.SetWordWrap(false) end

	local srItemEdit = _G.CreateFrame("EditBox", nil, ab, "BackdropTemplate")
	srItemEdit:SetPoint("TOPLEFT", ab, "TOPLEFT", 8, -36)
	srItemEdit:SetSize(316, W.H)
	srItemEdit:SetAutoFocus(false)
	srItemEdit:SetMultiLine(false)
	srItemEdit:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
	srItemEdit:SetScript("OnReceiveDrag", function(self)
		if type(_G.GetCursorInfo) == "function" then
			local kind, _, link = _G.GetCursorInfo()
			if kind == "item" and link then
				self:SetText(link)
				if _G.ClearCursor then _G.ClearCursor() end
			end
		end
	end)
	W.StyleEditBox(srItemEdit, { placeholder = "Shift-click item, link, or item ID..." })
	f.ItemEdit = srItemEdit

	local addBtn = W.CreateButton(ab, "Add SR", function()
		local p = Trim(playerEdit:GetText())
		local item = Trim(srItemEdit:GetText())
		if not p or p == "" or not item or item == "" then
			addStatus:SetText("Enter player + item.")
			return
		end
		local ok, res = PlusOne.RecordSoftRes(p, item)
		if ok then
			addStatus:SetText("Added (" .. tostring(res.count or 1) .. "x).")
			srItemEdit:SetText("")
		elseif res == "sr_cap_reached" then
			addStatus:SetText("Cap reached (max 2 SR).")
		else
			addStatus:SetText("Error: " .. tostring(res))
		end
	end, { tone = "primary", width = 92 })
	addBtn:SetPoint("LEFT", srItemEdit, "RIGHT", 6, 0)

	-- Card 2: Bulk Import
	local impCard = W.CreateCard(content, "Bulk Import (softres.it Gargul / CSV / Discord lines)", SR_CARD_W, 142)
	impCard:SetPoint("TOPLEFT", addCard, "BOTTOMLEFT", 0, -8)
	local imb = impCard.Body

	local impBox = _G.CreateFrame("Frame", nil, imb)
	impBox:SetPoint("TOPLEFT", imb, "TOPLEFT", 8, -6)
	impBox:SetPoint("TOPRIGHT", imb, "TOPRIGHT", -8, -6)
	impBox:SetHeight(70)
	local impFill = impBox:CreateTexture(nil, "BACKGROUND")
	impFill:SetAllPoints()
	local pal = core.Palette or (core.Palettes and core.Palettes.Forever)
	local bg0 = (pal and pal.bg0) or { 0.08, 0.07, 0.06, 0.95 }
	local lineCol = (pal and pal.line) or { 0.35, 0.30, 0.22, 1 }
	impFill:SetColorTexture(bg0[1], bg0[2], bg0[3], bg0[4] or 1)
	if CommDKP.CreatePixelBorder then CommDKP:CreatePixelBorder(impBox, lineCol) end

	local impSF = W.CreateScrollRegion(impBox, { step = 28 })
	impSF:SetPoint("TOPLEFT", impBox, "TOPLEFT", 4, -4)
	impSF:SetPoint("BOTTOMRIGHT", impBox, "BOTTOMRIGHT", -14, 4)

	local impEdit = _G.CreateFrame("EditBox", nil, impSF.ScrollChild)
	impEdit:SetMultiLine(true)
	impEdit:SetAutoFocus(false)
	impEdit:SetMaxBytes(65535)
	impEdit:SetWidth(SR_CARD_W - 40)
	impEdit:SetPoint("TOPLEFT", impSF.ScrollChild, "TOPLEFT", 0, 0)
	if W.FONT and W.FONT.caption then impEdit:SetFontObject(W.FONT.caption) end
	if impEdit.SetTextColor then impEdit:SetTextColor(0.95, 0.90, 0.81, 1) end
	impEdit:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
	impEdit:SetScript("OnTextChanged", function(self)
		impSF.ScrollChild:SetHeight(max(60, (self:GetHeight() or 60) + 8))
		if impSF.UpdateRail then impSF:UpdateRail() end
	end)
	impSF.ScrollChild:SetHeight(60)
	f.ImportEdit = impEdit

	local impStatus = W.CreateText(imb, "caption", "Paste above", "RIGHT", "textMuted")
	local function RunBulkImport(append)
		local ok, info = PlusOne.ImportSoftResText(impEdit:GetText(), { append = append })
		if ok then
			impStatus:SetText(string.format("%d players / %d SR (%s)", info.players, info.reserves, info.format))
		else
			impStatus:SetText("Import failed: " .. tostring(info))
		end
	end

	local impBtn = W.CreateButton(imb, "Import (Replace)", function() RunBulkImport(false) end, { tone = "primary", width = 122 })
	impBtn:SetPoint("TOPLEFT", impBox, "BOTTOMLEFT", 0, -6)

	local appBtn = W.CreateButton(imb, "Append", function() RunBulkImport(true) end, { width = 76 })
	appBtn:SetPoint("LEFT", impBtn, "RIGHT", 6, 0)

	local clrBoxBtn = W.CreateButton(imb, "Clear Box", function()
		impEdit:SetText("")
		impStatus:SetText("Cleared")
	end, { width = 76 })
	clrBoxBtn:SetPoint("LEFT", appBtn, "RIGHT", 6, 0)

	impStatus:SetPoint("LEFT", clrBoxBtn, "RIGHT", 6, 0)
	impStatus:SetPoint("RIGHT", imb, "RIGHT", -8, 0)
	if impStatus.SetWordWrap then impStatus.SetWordWrap(false) end

	-- Card 3: Active Soft-Reserves List
	local activeCard = W.CreateCard(content, "Active Soft-Reserves", SR_CARD_W, 200, { footer = 36 })
	activeCard:SetPoint("TOPLEFT", impCard, "BOTTOMLEFT", 0, -8)
	f.ActiveCardTitle = activeCard.Title
	local acb, acf = activeCard.Body, activeCard.Footer

	local srSF = W.CreateScrollRegion(acb, { step = 22 })
	srSF:SetPoint("TOPLEFT", acb, "TOPLEFT", 4, -4)
	srSF:SetPoint("BOTTOMRIGHT", acb, "BOTTOMRIGHT", -14, 4)
	f.ScrollFrame = srSF
	f.ScrollChild = srSF.ScrollChild
	f.RowPool = {}

	local emptyLbl = W.CreateText(acb, "caption", "No Soft-Reserves recorded. Add or bulk import above.", "CENTER", "textDisabled")
	emptyLbl:SetPoint("CENTER", acb, "CENTER", 0, 0)
	f.EmptyLabel = emptyLbl

	local printSRBtn = W.CreateButton(acf, "Print SRs", function()
		PlusOne.PrintSoftReserves()
	end, { width = 92 })
	printSRBtn:SetPoint("TOPLEFT", acf, "TOPLEFT", 8, -6)

	local annSRBtn = W.CreateButton(acf, "Announce (/raid)", function()
		PlusOne.AnnounceSoftReserves()
	end, { width = 128 })
	annSRBtn:SetPoint("LEFT", printSRBtn, "RIGHT", 6, 0)

	local clearAllSRBtn = W.CreateButton(acf, "Clear All SRs", function()
		PlusOne.ClearSoftRes()
		SafePrint("All Soft-Reserves cleared.")
	end, { width = 112 })
	clearAllSRBtn:SetPoint("RIGHT", acf, "RIGHT", -8, -6)

	f:HookScript("OnShow", function()
		RefreshSRWindow()
	end)

	RefreshSRWindow()
	return f
end

function PlusOne.ShowSRWindow()
	local f = CreateSRWindow()
	if not f then return nil end
	f:Show()
	if CommDKP.FocusWindow then CommDKP:FocusWindow(f) end
	RefreshSRWindow()
	return f
end

function PlusOne.HideSRWindow()
	if srFrame and srFrame.Hide then srFrame:Hide() end
end

function PlusOne.ToggleSRWindow()
	if srFrame and srFrame:IsShown() then
		srFrame:Hide()
	else
		PlusOne.ShowSRWindow()
	end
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
		SafePrint("TouchinTips Roll commands (2x SR + MS > OS +1):")
		SafePrint("  /ttroll - toggle SR & MS > OS (+1) window")
		SafePrint("  /ttroll <itemLink> - set item & start 20s roll")
		SafePrint("  /ttroll stop - stop active roll")
		SafePrint("  /ttroll +1 <Player> | /ttroll -1 <Player>")
		SafePrint("  /ttroll sr - toggle Soft-Reserves manager (quick add + bulk import)")
		SafePrint("  /ttroll sr add <Player> <Item> | /ttroll sr remove <Player>")
		SafePrint("  /ttroll sr list | /ttroll sr clear")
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
	elseif lower == "sr" then
		PlusOne.ToggleSRWindow()
		return true
	elseif lower == "sr clear" then
		PlusOne.ClearSoftRes()
		SafePrint("All Soft-Reserves cleared.")
		return true
	elseif lower == "sr list" then
		PlusOne.PrintSoftReserves()
		return true
	elseif lower:sub(1, 10) == "sr remove " then
		local target = Trim(raw:sub(11))
		if not target or target == "" then
			SafePrint("Usage: /ttroll sr remove <Player>")
			return false
		end
		if PlusOne.RemoveSoftRes(target) then
			SafePrint("Removed Soft-Reserves for " .. tostring(PlusOne.NormalizeName(target) or target) .. ".")
			return true
		end
		SafePrint("No Soft-Reserves found for " .. tostring(target) .. ".")
		return false
	elseif lower:sub(1, 7) == "sr add " then
		local player, item = ParseSRAddArgs(raw:sub(8))
		if not player or not item then
			SafePrint("Usage: /ttroll sr add <Player> <Item>")
			return false
		end
		local ok, recOrErr = PlusOne.RecordSoftRes(player, item)
		if ok then
			local normP = PlusOne.NormalizeName(player) or player
			local cnt = (type(recOrErr) == "table" and tonumber(recOrErr.count)) or 1
			local mult = cnt > 1 and (" (x" .. tostring(cnt) .. ")") or ""
			SafePrint("Soft-Reserve added: " .. normP .. " -> " .. tostring(recOrErr.link or recOrErr.displayName or item) .. mult)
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
-- !sr Whisper Responder & Event Wiring (Guarded for Headless Safety)
-------------------------------------
local function FormatPlayerSoftResList(player)
	local db = PlusOne.EnsureDB()
	local norm = PlusOne.NormalizeName(player)
	if not norm then return nil, nil end
	local key = FindPlayerKey(db.softRes, norm)
	if not key then return nil, nil end
	local list = NormalizePlayerSRList(db.softRes[key])
	if #list == 0 then return nil, nil end
	local labels = {}
	for _, e in ipairs(list) do
		tinsert(labels, FormatSREntryLabel(e))
	end
	return key, labels
end

function PlusOne.HandleWhisper(msg, sender)
	if IsSecret(msg) or IsSecret(sender) then return false end
	if CommDKP.IsMessagingRestricted and CommDKP:IsMessagingRestricted() then return false end
	if not IsMasterLooterOrLeader() then return false end
	local db = PlusOne.EnsureDB()
	if next(db.softRes) == nil then return false end
	local cmd = Trim(tostring(msg or ""))
	if not cmd or cmd == "" then return false end
	local lc = cmd:lower()
	if lc == "!sr" or lc == "!softres" or lc == "!softreserve" then
		local _, labels = FormatPlayerSoftResList(sender)
		local reply = labels and ("[TouchinTips] Your Soft-Reserves: " .. table.concat(labels, ", "))
			or "[TouchinTips] You have no active Soft-Reserves recorded."
		if type(_G.SendChatMessage) == "function" then
			pcall(_G.SendChatMessage, reply, "WHISPER", nil, sender)
		elseif type(_G.C_ChatInfo) == "table" and type(_G.C_ChatInfo.SendChatMessage) == "function" then
			pcall(_G.C_ChatInfo.SendChatMessage, reply, "WHISPER", nil, sender)
		end
		return true
	end
	return false
end

local eventFrame
local function EnsureEventFrame()
	if eventFrame or type(_G.CreateFrame) ~= "function" then return end
	eventFrame = _G.CreateFrame("Frame", "TouchinTipsPlusOneEventFrame")
	eventFrame:RegisterEvent("ADDON_LOADED")
	eventFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
	eventFrame:RegisterEvent("CHAT_MSG_SYSTEM")
	eventFrame:RegisterEvent("CHAT_MSG_WHISPER")
	eventFrame:RegisterEvent("LOOT_OPENED")
	eventFrame:SetScript("OnEvent", function(_, event, arg1, arg2)
		if event == "ADDON_LOADED" then
			if arg1 == addonName then
				PlusOne.EnsureDB()
				PlusOne.CheckSessionExpiry()
				PlusOne.HookCommands()
			end
		elseif event == "PLAYER_ENTERING_WORLD" then
			PlusOne.CheckSessionExpiry()
		elseif event == "CHAT_MSG_SYSTEM" then
			if state.active then
				PlusOne.ProcessSystemRoll(arg1)
			end
		elseif event == "CHAT_MSG_WHISPER" then
			PlusOne.HandleWhisper(arg1, arg2)
		elseif event == "LOOT_OPENED" then
			PlusOne.CheckSessionExpiry()
			PlusOne.CaptureOpenLoot(true)
		end
	end)
end

EnsureEventFrame()
