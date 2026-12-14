if select(2, ...).AbortLoadForMigration then return end
-- LootDrop/LootTest.lua: hidden `/dkp loottest <item link> [item link ...]` (AD-48 §4.5, BR-44.21 / AC-44.21, CDKP-044 chunk 48G).
-- Local-only QA aid: feeds Model.AddSection a `localTest` section and repaints the Loot Drops window.
-- It never reaches the producer / chat / filter code and sends nothing. Writes ONLY LD.session and LT.counter.
-- Load order: after Modules/LootDrop/Window.lua (Model/Window/session are resolved at call time through CommDKP.LootDrop).
local _, core = ...
local CommDKP = core.CommDKP

local LD = CommDKP.LootDrop or {}
CommDKP.LootDrop = LD
local LT = LD.LootTest or {}
LD.LootTest = LT

local pcall, type, ipairs, tonumber = pcall, type, ipairs, tonumber

-- Plain English test data (not localized).
LT.BOSSES = { "Onyxia", "Ragnaros", "Nefarian", "Pyroguard Emberseer", "Lord Valthalak", "Chromaggus",
  "Kel'Thuzad", "Baron Geddon", "Azuregos", "Lord Kazzak", "Patchwerk", "C'Thun" }

local function IsSecret(v) return issecretvalue ~= nil and issecretvalue(v) == true end

local function GetInfo(link)
	local fn = (C_Item and C_Item.GetItemInfo) or GetItemInfo
	if not fn then return nil end
	local ok, name, _, quality, _, _, _, _, _, _, icon = pcall(fn, link)
	if not ok then return nil end
	return name, quality, icon
end

function LT.Run(raw)
	local L = core.L or {}
	local links = {}
	if type(raw) == "string" and not IsSecret(raw) then
		for link in raw:gmatch("|c[^|]+|Hitem:[^|]+|h%[[^%]]+%]|h|r") do links[#links + 1] = link end
	end
	if #links == 0 then
		CommDKP:Print(L.LOOTTEST_USAGE or "Usage: /dkp loottest <item link> [item link ...]")
		return
	end

	local maxItems = LD.MAX_ITEMS or 16
	if #links > maxItems then
		CommDKP:Print((L.LOOTTEST_CAPPED or "Loot test: only the first %d items are shown."):format(maxItems))
		for i = #links, maxItems + 1, -1 do links[i] = nil end
	end

	local Model = LD.Model
	if not Model or not LD.session then return end

	local boss = LT.BOSSES[math.random(#LT.BOSSES)]
	local items = {}
	for _, link in ipairs(links) do
		local itemKey = link:match("|Hitem:(%d+)")
		if itemKey then
			local name, quality, icon = GetInfo(link)
			if not icon and C_Item and C_Item.GetItemIconByID then
				local ok, ic = pcall(C_Item.GetItemIconByID, tonumber(itemKey))
				if ok then icon = ic end
			end
			items[#items + 1] = {
				link = link, itemKey = itemKey, icon = icon or LD.FALLBACK_ICON,
				quality = type(quality) == "number" and quality or 1,
				name = type(name) == "string" and name or nil,
			}
		end
	end

	local me = CommDKP:GetPlayerName()
	LT.counter = (LT.counter or 0) + 1
	-- R-48.9 c.6: stamped at run time with the raid's claimed context, else the active context (nil without PRM); pure reads.
	local C = LD.Ctx
	local cid = C and C.IdOf(C.RaidAttached() or C.Active()) or nil
	local sec = Model.AddSection(LD.session, {
		cid = cid, name = boss, announcer = me, kind = "ML", localTest = true,
		key = "localtest|" .. LT.counter, items = items,
	}, GetTime())
	if not sec then return end

	C_Timer.After(0, function()
		local W = LD.Window
		if W and W.ShowPassive then
			pcall(W.ShowPassive, W)
			if W.Refresh then pcall(W.Refresh, W) end
		end
	end)
	CommDKP:Print((L.LOOTTEST_LOADED or "Loot test: %d item(s) from %s (local only, nothing sent)."):format(#items, boss))
end
