if select(2, ...).AbortLoadForMigration then return end
-- LootSource.lua: shared loot-source name resolver (AD-51, CDKP-048). Session memory only; writes only core.DB.bossargs.LastKilledNPC (Recent Kills).
local _, core = ...
local CommDKP = core.CommDKP

local LS = {}
CommDKP.LootSource = LS

LS.ENCOUNTER_WINDOW = 120
LS.GUID_CAP, LS.NPC_CAP = 256, 512

local function IsSecret(v)
	return issecretvalue ~= nil and v ~= nil and issecretvalue(v) and true or false
end

-- non-secret, non-empty string or nil
local function GoodStr(v)
	if type(v) == "string" and not IsSecret(v) and v ~= "" then return v end
	return nil
end

local function LDMax()
	return (CommDKP.LootDrop and CommDKP.LootDrop.MAX_NAME) or 64
end

local function StripEsc(s)
	local W = CommDKP.Widgets
	if W and W.StripEscapes then return W.StripEscapes(s) end
	if type(s) ~= "string" then return "" end
	s = s:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):gsub("|T.-|t", ""):gsub("|A.-|a", "")
		:gsub("|H.-|h", ""):gsub("|h", ""):gsub("|K.-|k", ""):gsub("|n", ""):gsub("|", "")
	return (s:gsub("[%z\1-\31]", ""))
end

-- Cut to at most n bytes without leaving a broken trailing UTF-8 sequence.
local function Utf8Cut(s, n)
	if n < 0 then n = 0 end
	if #s <= n then return s end
	s = s:sub(1, n)
	local len = #s
	for i = len, math.max(len - 3, 1), -1 do
		local b = s:byte(i)
		if b >= 192 then
			local need = (b >= 240 and 4) or (b >= 224 and 3) or 2
			if len - i + 1 < need then s = s:sub(1, i - 1) end
			break
		elseif b < 128 then
			break
		end
	end
	return s
end

------------------------------------------------
-- Session caches (memory only, FIFO-capped)
------------------------------------------------
local byGuid, guidOrder = {}, {}
local byNpc, npcOrder = {}, {}
local lastEnc = nil
local memo = nil

local function KindOf(guid) return guid:match("^(%a+)%-") end
local function NpcOf(guid) return guid:match("^%a+%-%d+%-%d+%-%d+%-%d+%-(%d+)%-") end

local function Store(guid, name)
	local kind = KindOf(guid)
	if kind ~= "Creature" and kind ~= "Vehicle" then return end
	if byGuid[guid] == nil then
		guidOrder[#guidOrder + 1] = guid
		if #guidOrder > LS.GUID_CAP then
			local old = table.remove(guidOrder, 1)
			byGuid[old] = nil
		end
	end
	byGuid[guid] = name
	local npc = NpcOf(guid)
	if npc then
		if byNpc[npc] == nil then
			npcOrder[#npcOrder + 1] = npc
			if #npcOrder > LS.NPC_CAP then
				local old = table.remove(npcOrder, 1)
				byNpc[old] = nil
			end
		end
		byNpc[npc] = name
	end
end

function LS:Learn(unit)
	if type(unit) ~= "string" or IsSecret(unit) then return end
	pcall(function()
		if not UnitExists(unit) then return end
		local g, n = GoodStr(UnitGUID(unit)), GoodStr(UnitName(unit))
		if g and n then Store(g, n) end
	end)
end

function LS:NoteEncounter(name)
	name = GoodStr(name)
	if not name then return end
	lastEnc = { name = name, t = GetTime() }
end

function LS:NameForGUID(guid)
	guid = GoodStr(guid)
	if not guid then return nil end
	if byGuid[guid] then return byGuid[guid] end
	if type(UnitTokenFromGUID) == "function" then
		local ok, name = pcall(function()
			local tok = GoodStr(UnitTokenFromGUID(guid))
			return tok and GoodStr(UnitName(tok)) or nil
		end)
		if ok and name then Store(guid, name); return name end
	end
	for _, u in ipairs({ "target", "mouseover", "focus" }) do
		local ok, name = pcall(function()
			if UnitExists(u) and GoodStr(UnitGUID(u)) == guid then return GoodStr(UnitName(u)) end
		end)
		if ok and name then Store(guid, name); return name end
	end
	local kind = KindOf(guid)
	if kind == "Creature" or kind == "Vehicle" then
		local npc = NpcOf(guid)
		if npc and byNpc[npc] then return byNpc[npc] end
	end
	return nil
end

------------------------------------------------
-- Resolution
------------------------------------------------
local function DeadHostile(u)
	local ok, res = pcall(function()
		if not UnitExists(u) then return nil end
		local dead, friend = UnitIsDead(u), UnitIsFriend("player", u)
		if IsSecret(dead) or IsSecret(friend) then return nil end
		if dead == true and friend == false then return GoodStr(UnitName(u)) end
	end)
	return ok and res or nil
end

function LS:Resolve()
	local L = core.L or {}
	local ok, res = pcall(function()
		LS:Learn("target"); LS:Learn("mouseover")

		local groups, order, anyGuid = {}, {}, false
		local num = 0
		if type(GetNumLootItems) == "function" then num = GetNumLootItems() or 0 end
		for slot = 1, num do
			if LootSlotHasItem(slot) then
				local g
				if type(GetLootSourceInfo) == "function" then
					local ok2, v = pcall(GetLootSourceInfo, slot)
					if ok2 then g = GoodStr(v) end
				end
				if g then
					anyGuid = true
					if not groups[g] then order[#order + 1] = g; groups[g] = 0 end
					groups[g] = groups[g] + 1
				end
			end
		end
		local distinct = #order

		local primary, how
		local names, seen, bestN = {}, {}, -1
		for _, g in ipairs(order) do
			local n = LS:NameForGUID(g)
			if n then
				if not seen[n] then seen[n] = true; names[#names + 1] = n end
				if groups[g] > bestN then primary, bestN, how = n, groups[g], "guid" end
			end
		end

		if not primary and not anyGuid then
			for _, u in ipairs({ "target", "mouseover" }) do
				local n = DeadHostile(u)
				if n then
					primary, how = n, "unit"
					names[#names + 1] = n
					break
				end
			end
		end

		if not primary and lastEnc and (GetTime() - lastEnc.t) <= LS.ENCOUNTER_WINDOW then
			primary, how = lastEnc.name, "encounter"
		end
		if not primary then
			primary, how = L.LOOT_SOURCE_UNKNOWN or "Unknown source", "unknown"
		end

		local more = math.max(distinct - 1, 0)
		local max = LDMax()
		primary = Utf8Cut(StripEsc(primary), max)
		local name = primary
		if more > 0 then
			local suffix = (L.LOOT_SOURCE_MORE or "%s (+%d more)"):format("", more)
			name = Utf8Cut(primary, max - #suffix) .. suffix
		end
		return { name = name, primary = primary, more = more, how = how, names = names }
	end)
	if ok and res then return res end
	local u = L.LOOT_SOURCE_UNKNOWN or "Unknown source"
	return { name = u, primary = u, more = 0, how = "unknown", names = {} }
end

function LS:ForOpenLoot()
	local now = GetTime()
	if memo and memo.t == now then return memo.res end
	local res = LS:Resolve()
	memo = { t = now, res = res }
	if (res.how == "guid" or res.how == "unit") and type(IsInGroup) == "function" and IsInGroup() then
		for _, n in ipairs(res.names) do CommDKP:RecordKilledNPC(n) end
	end
	return res
end

function LS:Reset()
	memo = nil
end

------------------------------------------------
-- Recent Kills + session loot source
------------------------------------------------
function CommDKP:RecordKilledNPC(name)
	if IsSecret(name) or type(name) ~= "string" or name == "" then return end
	local list = core.DB and core.DB.bossargs and core.DB.bossargs.LastKilledNPC
	if not list or CommDKP:Table_Search(list, name) then return end
	table.insert(list, 1, name)
	for i = #list, 16, -1 do
		table.remove(list, i)
	end
end

local byCtx = {}
local function CtxKey()
	local P = CommDKP.PRM
	local ctx = P and P.GetExecContext and P:GetExecContext()
	if P and ctx and P.IsPRMContext and P:IsPRMContext(ctx) and type(ctx.teamId) == "string" then return ctx.teamId end
	return "g"
end

function CommDKP:SetLootSource(name)
	name = GoodStr(name)
	if not name then return end
	byCtx[CtxKey()] = Utf8Cut(StripEsc(name), 64)
end

function CommDKP:GetLootSourceName()
	return byCtx[CtxKey()]
end

------------------------------------------------
-- Events (read-only on unit data)
------------------------------------------------
function LS:OnEvent(event, a1, a2, a5)
	if event == "PLAYER_TARGET_CHANGED" then
		LS:Learn("target")
	elseif event == "UPDATE_MOUSEOVER_UNIT" then
		LS:Learn("mouseover")
	elseif event == "NAME_PLATE_UNIT_ADDED" then
		if GoodStr(a1) then LS:Learn(a1) end
	elseif event == "INSTANCE_ENCOUNTER_ENGAGE_UNIT" then
		for i = 1, 5 do LS:Learn("boss" .. i) end
	elseif event == "BOSS_KILL" then
		LS:NoteEncounter(a2)
	elseif event == "ENCOUNTER_END" then
		if a5 == 1 then LS:NoteEncounter(a2) end
	elseif event == "LOOT_CLOSED" then
		LS:Reset()
	end
end

if type(CreateFrame) == "function" then
	local f = CreateFrame("Frame")
	LS.frame = f
	for _, e in ipairs({ "PLAYER_TARGET_CHANGED", "UPDATE_MOUSEOVER_UNIT", "NAME_PLATE_UNIT_ADDED",
			"INSTANCE_ENCOUNTER_ENGAGE_UNIT", "BOSS_KILL", "ENCOUNTER_END", "LOOT_CLOSED" }) do
		f:RegisterEvent(e)
	end
	f:SetScript("OnEvent", function(_, event, a1, a2, _, _, a5) pcall(LS.OnEvent, LS, event, a1, a2, a5) end)
end
