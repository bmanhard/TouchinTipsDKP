if select(2, ...).AbortLoadForMigration then return end
local addonName, core = ...;
local _G = _G;
local CommDKP = core.CommDKP;
local L = core.L;
local waitTable = {};
local waitFrame = nil;
local lockouts = CreateFrame("Frame", "LockoutsFrame");
local eventDelay = {};

-- CDKP-003 (Decision 3): the combat log is unavailable on the 12.x engine, so the "last 15
-- NPCs killed in raid" list is fed from BOSS_KILL / ENCOUNTER_END and LOOT_OPENED instead.
local function IsSecret(v)
	return issecretvalue ~= nil and v ~= nil and issecretvalue(v) and true or false
end

-- AD-51 (CDKP-048): the body moved to Modules/LootSource.lua (CommDKP:RecordKilledNPC); local name kept for call sites.
local function RecordKilledNPC(name)
	if CommDKP.RecordKilledNPC then CommDKP:RecordKilledNPC(name) end
end

-- Chat events whose text/sender may arrive as Secret Values during restricted encounter contexts.
local SECRET_CHAT_EVENTS = { CHAT_MSG_WHISPER = true, CHAT_MSG_RAID = true, CHAT_MSG_RAID_LEADER = true, CHAT_MSG_GUILD = true }
local lastSecretNotice = 0

local CANONICAL_RAID_ZONES = {
	["Hyjal Summit"] = "Hyjal Summit",
	["Mount Hyjal"] = "Hyjal Summit",
	["Onyxia's Lair"] = "Onyxia's Lair",
	["The Barrow Deeps"] = "The Barrow Deeps",
	["Barrow Deeps"] = "The Barrow Deeps",
}

local RAID_SESSION_TTL = 21600 -- 6 hours
local recentBossKillAt = {}
local resumedNoticePrinted = false

local function GetNowSeconds()
	if type(GetTime) == "function" then
		local t = GetTime()
		if type(t) == "number" then return t end
	end
	return type(time) == "function" and time() or 0
end

function CommDKP:ShouldProcessBossKill(encounterID, bossName, now)
	local nid = tonumber(encounterID)
	local key = nid and tostring(nid) or (type(bossName) == "string" and bossName ~= "" and bossName:lower() or nil)
	if not key then return true end
	local t = tonumber(now) or GetNowSeconds()
	local prev = recentBossKillAt[key]
	if prev and (t - prev) >= 0 and (t - prev) < 30 then
		return false
	end
	recentBossKillAt[key] = t
	return true
end

local function SyncCurrentRaidZoneFromInstance()
	if not (core.DB and core.DB.bossargs) then return nil end
	local inst = GetInstanceInfo and (GetInstanceInfo()) or nil
	local z = GetRealZoneText and GetRealZoneText() or nil
	local canonical = (not IsSecret(inst) and CANONICAL_RAID_ZONES[inst])
		or (not IsSecret(z) and CANONICAL_RAID_ZONES[z])
		or nil
	if canonical then
		core.DB.bossargs.CurrentRaidZone = canonical
		core.CurrentRaidZone = canonical
		local dd = CommDKP.ConfigTab2 and CommDKP.ConfigTab2.BossKilledDropdown
		if dd and dd:IsShown() and CommDKP.DD then
			CommDKP.DD:UIDropDownMenu_SetText(dd, canonical..": "..(core.LastKilledBoss or ""))
		end
	end
	return canonical
end

local function EnsureRaidCombatLogging()
	if not (core.DB and core.DB.defaults and core.DB.defaults.AutoLog) then return end
	if type(IsInRaid) == "function" and not IsInRaid() then return end
	local _, instType = (IsInInstance and IsInInstance()) or nil
	local zoneText = GetRealZoneText and GetRealZoneText() or nil
	local instName = GetInstanceInfo and (GetInstanceInfo()) or nil
	local knownZone = (not IsSecret(zoneText) and (CANONICAL_RAID_ZONES[zoneText] ~= nil
		or CommDKP:Table_Search(core.ZoneList, zoneText)
		or (type(core.DB.CustomEncounters) == "table" and core.DB.CustomEncounters[zoneText] ~= nil)))
		or (not IsSecret(instName) and CANONICAL_RAID_ZONES[instName] ~= nil)
	if instType == "raid" or knownZone then
		if type(LoggingCombat) == "function" and not LoggingCombat() then
			LoggingCombat(1)
			CommDKP:Print(L["NOWLOGGINGCOMBAT"])
		end
	end
end

local function RestoreRaidSessionState(syncUI)
	if not core.DB then return end
	local inRaid = type(IsInRaid) == "function" and IsInRaid() or false
	local s = core.DB.RaidSession
	if not inRaid then
		if type(s) == "table" and s.active then
			s.active = false
			s.updatedAt = time()
		end
		core.RaidInProgress = false
		core.RaidInPause = false
		return
	end
	if type(s) == "table" and s.active == true and not core.RaidInProgress then
		local age = time() - (tonumber(s.updatedAt) or 0)
		if age >= 0 and age < RAID_SESSION_TTL then
			core.RaidInProgress = true
			core.RaidInPause = false
			core.StandbyActive = true
			if syncUI and CommDKP.ConfigTab2 and CommDKP.StartRaidTimer then
				core.RaidInProgress = false
				pcall(CommDKP.StartRaidTimer, CommDKP, false)
				core.RaidInProgress = true
			end
			if syncUI and CommDKP.RefreshCheckedInUI then
				pcall(CommDKP.RefreshCheckedInUI, CommDKP)
			end
			if syncUI and not resumedNoticePrinted then
				resumedNoticePrinted = true
				CommDKP:Print("Resumed active Main 20-Man DKP session (+10 DKP per boss kill armed).")
			end
		else
			s.active = false
			core.StandbyActive = false
			if CommDKP.ClearCheckedInStandby then
				pcall(CommDKP.ClearCheckedInStandby, CommDKP, false)
			end
		end
	elseif type(s) == "table" and not s.active then
		local age = time() - (tonumber(s.updatedAt) or 0)
		if age >= RAID_SESSION_TTL and CommDKP.ClearCheckedInStandby then
			pcall(CommDKP.ClearCheckedInStandby, CommDKP, false)
		end
	end
end

StaticPopupDialogs["TTDKP_HYJAL_MODE"] = {
	text = "Hyjal Summit Raid Detected\n\nArm automatic +10 Boss Kill DKP (100% Bench/Standby included) for Main 20-Man, or keep DKP off for JV / Non-DKP (/ttroll)?",
	button1 = "Main 20 (Auto +10 DKP)",
	button2 = "JV / Non-DKP (/ttroll)",
	OnAccept = function()
		if not core.DB then return end
		core.DB.RaidSession = { active = true, mode = "dkp", updatedAt = time() }
		core.RaidInProgress = true
		core.RaidInPause = false
		core.StandbyActive = true
		if CommDKP.GuildCommitAllowed and CommDKP:GuildCommitAllowed() and CommDKP.Sync and CommDKP.Sync.SendData then
			CommDKP.Sync:SendData("CommDKPRaidTime", "start,false 0 0 false false true")
		end
		if CommDKP.ConfigTab2 and CommDKP.StartRaidTimer then
			core.RaidInProgress = false
			pcall(CommDKP.StartRaidTimer, CommDKP, false)
		elseif CommDKP.CheckInCurrentRaidToStandby then
			local canLead = (CommDKP.IsDesignatedDKPLogger and CommDKP:IsDesignatedDKPLogger()) or CommDKP:CheckRaidLeader()
			CommDKP:CheckInCurrentRaidToStandby(canLead and "force" or false)
		end
		core.RaidInProgress = true
		core.StandbyActive = true
		if CommDKP.RefreshCheckedInUI then CommDKP:RefreshCheckedInUI() end
		CommDKP:Print("Main 20-Man DKP armed: +10 DKP per Hyjal boss kill (100% Bench/Standby included).")
	end,
	OnCancel = function()
		if core.DB then
			core.DB.RaidSession = { active = false, mode = "nondkp", updatedAt = time() }
		end
		core.RaidInProgress = false
		CommDKP:Print("Hyjal non-DKP mode selected: automatic boss-kill DKP is OFF for this run. Use /ttroll for loot.")
	end,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
	preferredIndex = 3,
}

local function CheckHyjalSessionPrompt()
	if not (core.Initialized and IsInRaid and IsInRaid()) then return end
	if core.InEncounter or core.RaidInProgress then return end
	if type(CommDKP.CheckOfficer) == "function" then CommDKP:CheckOfficer() end
	if core.IsOfficer ~= true then return end
	local canonical = SyncCurrentRaidZoneFromInstance()
	if canonical ~= "Hyjal Summit" then return end
	local s = core.DB and core.DB.RaidSession
	if type(s) == "table" and (s.mode == "nondkp" or s.mode == "ended") then
		local age = time() - (tonumber(s.updatedAt) or 0)
		if age >= 0 and age < RAID_SESSION_TTL then return end
	end
	if StaticPopup_Visible and StaticPopup_Visible("TTDKP_HYJAL_MODE") then return end
	if StaticPopup_Show then StaticPopup_Show("TTDKP_HYJAL_MODE") end
end

local function ProcessBossKillEvent(encounterID, boss_name)
	if IsSecret(encounterID) or IsSecret(boss_name) then return end	-- AD-11.5: never index/store/print Secret Values
	if not CommDKP:ShouldProcessBossKill(encounterID, boss_name) then return end
	if core.DB and type(core.DB.RaidSession) == "table" and core.DB.RaidSession.active then
		core.DB.RaidSession.updatedAt = time()
	end
	local inRaid, inGroup = IsInRaid(), IsInGroup()
	local _, instType = IsInInstance()
	local dungeon = (instType == "party")
	if inGroup and type(boss_name) == "string" and boss_name ~= "" then
		RecordKilledNPC(boss_name)			-- AC-1: LastKilledNPC holds the boss name (AD-51 D-51.11: was IsInRaid)
	end
	CommDKP:CheckOfficer()
	-- AD-51 D-51.10: discovery is local menu data for every client in a raid/party instance (outdoors: raid only)
	local discover = instType == "raid" or dungeon or ((instType == nil or instType == "none") and inRaid)
	local zone, bossName, source, isNew
	if discover or (core.IsOfficer and inRaid) then
		-- AD-11.5: static IDs, known world bosses by name, and discovered Forever encounters
		zone, bossName, source, isNew = CommDKP:ResolveOrRegisterEncounter(encounterID, boss_name)
	end
	if inGroup and (not boss_name or boss_name == "") and type(bossName) == "string" and bossName ~= "" then
		RecordKilledNPC(bossName)
	end
	if dungeon then
		-- 5-man: context only, never Standby / AutoAward (even with a raid group inside the party instance)
		if zone and core.IsOfficer then
			if isNew then
				CommDKP:Print("Discovered new WoW Forever dungeon encounter: "..zone.." - "..bossName.." (ID: "..tostring(encounterID)..")")
			end
			CommDKP:ApplyBossContext(zone, bossName)
		end
	elseif core.IsOfficer and inRaid then
		if zone then
			if isNew then
				CommDKP:Print("Discovered new WoW Forever raid encounter: "..zone.." - "..bossName.." (ID: "..tostring(encounterID)..")")
			end
			CommDKP:ApplyBossContext(zone, bossName)		-- works with or without ConfigTab2

			if core.DB.modes.StandbyOptIn and core.RaidInProgress then
				CommDKP_Standby_Announce(bossName or boss_name)
			end

			if core.DB.modes.AutoAward and core.RaidInProgress then
				local awardReason = core.DB.bossargs.CurrentRaidZone..": "..core.DB.bossargs.LastKilledBoss
				if not core.DB.modes.StandbyOptIn and core.DB.DKPBonus.IncStandby then
					CommDKP:AutoAward(3, core.DB.DKPBonus.BossKillBonus, awardReason)
				else
					CommDKP:AutoAward(1, core.DB.DKPBonus.BossKillBonus, awardReason)
				end
			end
		else
			CommDKP:Print("Event ID: "..tostring(encounterID).." - > "..tostring(boss_name).." Killed. Please report this Event ID at https://github.com/bmanhard/TouchinTipsDKP/issues to update raid event handlers.")
		end
	elseif inRaid and type(bossName or boss_name) == "string" and (bossName or boss_name) ~= "" then
		core.DB.bossargs.LastKilledBoss = bossName or boss_name
	end
end

function CommDKP:ApplyRaidPreset()
	if not (core.DB and core.DB.modes and core.DB.DKPBonus and core.DB.MinBidBySlot) then
		return false, "Database not initialized."
	end
	if CommDKP.EnforceLockedBaselines then
		CommDKP:EnforceLockedBaselines()
	end

	if CommDKP.Sync and CommDKP.Sync.SendData then
		CommDKP.Sync:SendData("CommDKPDKPModes", { core.DB.modes, core.DB.DKPBonus, core.DB.raiders })
		if CommDKP.BuildBidBroadcastData then
			CommDKP.Sync:SendData("CommDKPMinBid", CommDKP:BuildBidBroadcastData("min"))
		end
	end
	if CommDKP.RefreshOptionsUI then CommDKP:RefreshOptionsUI() end
	if CommDKP.RefreshModesWindow then pcall(CommDKP.RefreshModesWindow, CommDKP) end
	return true
end

function CommDKP:ApplyVarsityPreset()
	return CommDKP:ApplyRaidPreset()
end

function CommDKP:ComputeMedianPositiveDKP(dkpTable)
	local positives = {}
	for _, row in ipairs(dkpTable or {}) do
		if type(row) == "table" then
			local d = tonumber(row.dkp)
			if d and d > 0 then
				positives[#positives + 1] = d
			end
		end
	end
	table.sort(positives)
	local n = #positives
	if n == 0 then return 0, 0 end
	if n % 2 == 1 then
		return positives[(n + 1) / 2], n
	end
	local mid = n / 2
	return (positives[mid] + positives[mid + 1]) / 2, n
end

function CommDKP:ComputePromotionFloor(median, pct)
	local p = tonumber(pct) or 60
	return math.floor((median * (p / 100)) / 5 + 0.5) * 5
end

function CommDKP:PromotePlayer(rawName, pct, force)
	if not (core.DB and core.DB.defaults) then
		return false, "Database not initialized."
	end
	if type(rawName) ~= "string" or rawName == "" then
		return false, "Usage: /dkp promote <Player Name> [pct] [force]"
	end
	local p = tonumber(pct) or 60
	if p < 1 or p > 100 then
		return false, "Invalid promotion percentage (must be 1-100)."
	end

	local dkpTable = CommDKP:GetTable(CommDKP_DKPTable, true, "0")
	local history = CommDKP:GetTable(CommDKP_DKPHistory, true, "0")
	local normalized = CommDKP:NormalizeName(rawName) or rawName
	local playerName = CommDKP:ResolveRosterName(normalized)

	if not CommDKP:Table_Search(dkpTable, playerName, "player") then
		local targetLower = playerName:lower()
		for _, r in ipairs(dkpTable) do
			if type(r) == "table" and type(r.player) == "string" and r.player:lower() == targetLower then
				playerName = r.player
				break
			end
		end
	end

	local median, count = CommDKP:ComputeMedianPositiveDKP(dkpTable)
	if count == 0 then
		return false, "No positive DKP balances found in Team 0."
	end
	local floorDkp = CommDKP:ComputePromotionFloor(median, p)

	if not force then
		local targetLower = playerName:lower()
		for _, entry in ipairs(history) do
			if type(entry) == "table" and not entry.deletedby and not entry.deletes
			   and type(entry.reason) == "string" and entry.reason:find("Promotion Floor", 1, true)
			   and type(entry.players) == "string" then
				local playersLower = "," .. entry.players:lower()
				if playersLower:find("," .. targetLower .. ",", 1, true) then
					return false, playerName .. " already has a Promotion Floor entry (" .. entry.reason .. "). Add 'force' to override."
				end
			end
		end
	end

	local search = CommDKP:Table_Search(dkpTable, playerName, "player")
	if not search then
		CommDKP_Profile_Create(playerName, nil, nil, nil, "0")
		search = CommDKP:Table_Search(dkpTable, playerName, "player")
	end
	if not search then
		return false, "Could not create or locate profile for " .. playerName .. " in Team 0."
	end

	local row = dkpTable[search[1][1]]
	local curDkp = tonumber(row.dkp) or 0
	local delta = floorDkp - curDkp
	if delta <= 0 then
		return false, playerName .. " already has " .. curDkp .. " DKP (>= " .. p .. "% floor of " .. floorDkp .. " DKP)."
	end

	local rounding = (core.DB.modes and core.DB.modes.rounding) or 0
	row.dkp = CommDKP_round(curDkp + delta, rounding)
	row.lifetime_gained = CommDKP_round((tonumber(row.lifetime_gained) or 0) + delta, rounding)

	local curOfficer = CommDKP:GetPlayerName() or "Officer"
	local curTime = time()
	local reason = "Promotion Floor (" .. p .. "% Median)"
	local entry = {
		players = playerName .. ",",
		dkp = delta,
		reason = reason,
		date = curTime,
		index = curOfficer .. "-" .. curTime,
	}
	tinsert(history, 1, entry)

	if CommDKP.ConfigTab6 and CommDKP.ConfigTab6.history and CommDKP.ConfigTab6:IsShown() then
		CommDKP:DKPHistory_Update(true)
	end
	if CommDKP.FilterDKPTable then
		CommDKP:FilterDKPTable(core.currentSort, "reset")
	elseif CommDKP.DKPTable_Update then
		CommDKP:DKPTable_Update()
	end

	if CommDKP.Sync and CommDKP.Sync.SendData then
		local prevTeam = core.DB.defaults.CurrentTeam
		core.DB.defaults.CurrentTeam = "0"
		local ok, err = pcall(CommDKP.Sync.SendData, CommDKP.Sync, "CommDKPDKPDist", entry)
		core.DB.defaults.CurrentTeam = prevTeam
		if not ok then error(err) end
	end

	return true, ("Promoted %s: +%d DKP (%d -> %d, %d%% of %.1f median)"):format(playerName, delta, curDkp, row.dkp, p, median)
end

--------------------------------------
-- Slash Command
--------------------------------------
CommDKP.Commands = {
  ["config"] = function()
    if not CommDKP:GetMainWindow() then
      CommDKP:ExplainWindowUnavailable()
      return
    end
    local pass, err = pcall(CommDKP.Toggle)
    if not pass then
      CommDKP:Print(err)
      local ui = CommDKP:GetMainWindow(); if ui then ui:SetShown(false) end
      StaticPopupDialogs["SUGGEST_RELOAD"] = {
        text = "|CFFFF0000"..L["WARNING"].."|r: "..L["MUSTRELOADUI"],
        button1 = L["YES"],
        button2 = L["NO"],
        OnAccept = function()
          ReloadUI();
        end,
        timeout = 0,
        whileDead = true,
        hideOnEscape = true,
        preferredIndex = 3,
      }
      StaticPopup_Show ("SUGGEST_RELOAD")
    end
  end,
  ["reset"] = CommDKP.ResetPosition,
  ["bid"] = function(...)
    if core.Initialized then
      local item = strjoin(" ", ...)
      CommDKP:CheckOfficer()
      CommDKP:StatusVerify_Update()

      -- AD-12.4: officers get the Bidding window only; raiders get their Submit Bid window.
      if core.IsOfficer then
        if item == "" then                       -- `... == nil` tested only the first vararg; test the joined string
          if core.BidAuctioneer then CommDKP:ToggleBidWindow() else CommDKP:BidInterface_Toggle() end
        else
          local itemName, itemLink, itemIcon = CommDKP:ParseItemLink(item)
          if not itemLink then CommDKP:Print(L["AWARDWARNING"]) return end
          CommDKP:Print("Opening Bid Window for: " .. itemLink)
          CommDKP:ToggleBidWindow(itemLink, itemIcon, itemName)
        end
      else
        CommDKP:BidInterface_Toggle()           -- raiders: open their Submit Bid window
      end
    else
      CommDKP:Print("TouchinTips DKP has not completed initialization.")
    end 
  end,
  ["repairtables"] = function(...)       -- test new features
    local cmd = ...
    if core.IsOfficer then
      if cmd == "true" then
        CommDKP:RepairTables(cmd)
      else
        CommDKP:RepairTables()
      end
    end
  end,
  ["award"] = function (name, ...)
    if core.IsOfficer and core.Initialized then
      CommDKP:StatusVerify_Update()
      
      if not name or not strfind(name, ":::::") then
        CommDKP:Print(L["AWARDWARNING"])
        return
	  end
      local item = strjoin(" ", ...)
      if not item then return end
      item = name.." "..item;
	  -- AD-12.3: cold-cache safe; MinBids is keyed by the STRING item ID.
	  local itemName, itemLink, _, _, itemKey = CommDKP:ParseItemLink(item)
	  if not itemKey then CommDKP:Print(L["AWARDWARNING"]) return end
	  local cost = CommDKP:GetMinBid(item) or 0;

	  CommDKP:AwardConfirm(nil, cost, CommDKP:GetLootSourceName() or core.DB.bossargs.LastKilledBoss, core.DB.bossargs.CurrentRaidZone, item)	-- AD-51 D-51.6
    else
      CommDKP:Print(L["NOPERMISSION"])
    end
  end,
  ["lockouts"] = function()
    lockouts:RegisterEvent("UPDATE_INSTANCE_INFO");
    lockouts:SetScript("OnEvent", CommDKP_OnEvent);
    RequestRaidInfo()
  end,
  ["timer"] = function(time, ...)
    if time == nil then
      CommDKP:BroadcastTimer(1, "...")
    else
      local title = strjoin(" ", ...)
      CommDKP:BroadcastTimer(tonumber(time), title)
    end
  end,
  ["export"] = function(time, ...)
    CommDKP:ToggleExportWindow()
  end,
  ["modes"] = function()
    if not (core.Initialized and core.DB and core.DB.modes and core.DB.DKPBonus) then
      CommDKP:Print("TouchinTips DKP has not completed initialization.")
      return
    end
    if CommDKP.EnforceLockedBaselines then CommDKP:EnforceLockedBaselines() end
    CommDKP:Print("Touchin Tips DKP Baselines (Locked / Read-Only):")
    CommDKP:Print("  Mode: Minimum Bid Values | Integer | First Bidder | Raid Chat | 30s Timer | 15s Anti-Snipe")
    CommDKP:Print("  Bonuses: Boss +10, First Kill +10, Decay 20%, Absence -20, Standby 100% (Auto-Inc ON)")
    CommDKP:Print("  Min Bids: 2H 35 | 1H/Trinket 25 | Head/Chest/Legs 20 | Armor/Jewel/OH/Range 15 | Other 10 (Max 0)")
    CommDKP:Print("  PlusOne (/ttroll): 20s Roll | 2x SR Max | MS +1 (SR & OS +0)")
  end,
  -- CDKP-042 (AD-47): /dkp lootmodes is the primary name; /dkp modes stays as a hidden alias.
  ["lootmodes"] = function(...) return CommDKP.Commands.modes(...) end,
  -- CDKP-006 (AD-6.4): open the Options -> AddOns launcher; `config` keeps opening the main window.
  ["settings"] = function()
    if InCombatLockdown() then CommDKP:Print(L["SETTINGSCOMBAT"]) return end   -- the Settings panel can't open in combat
    if core.SettingsCategoryID and Settings and Settings.OpenToCategory then
      Settings.OpenToCategory(core.SettingsCategoryID)
    else
      CommDKP:OpenOptionsTab()   -- fallback: main window on the Options tab
    end
  end,
  -- CDKP-005 (AD-6.3 step 6): Gate 2 review aid, persisted per guild. Not listed in /dkp help.
  ["palette"] = function(name)
    local chosen = CommDKP:SetPalette(name)
    if chosen then
      CommDKP:Print(string.format(L["PALETTESET"], chosen))
    else
      CommDKP:Print(L["PALETTEUSAGE"])
    end
  end,
  -- CDKP-006 F6-a (AD-7): Guild-Leader-only in-game diagnostic. Not listed in /dkp help.
  ["test"] = function()
    CommDKP:RunSelfTest()
  end,
  -- CDKP-044 (AD-48 §4.5, BR-44.21): local Loot Drops test harness. Hidden: NOT listed in /dkp help.
  ["loottest"] = function(...)
    if CommDKP.LootDrop and CommDKP.LootDrop.LootTest then
      CommDKP.LootDrop.LootTest.Run(strjoin(" ", ...))
    end
  end,
  -- CDKP-044 (AD-48 R-48.10): reopen the last boss's loot for the ACTIVE context. `lootdrops` is a hidden alias.
  ["loot"] = function()
    local W = CommDKP.LootDrop and CommDKP.LootDrop.Window
    if W and W.SlashToggle then W:SlashToggle() end
  end,
  ["lootdrops"] = function(...) return CommDKP.Commands.loot(...) end,
  -- CDKP-022 (AD-30.1.7): session-only comm trace. Not listed in /dkp help.
  ["trace"] = function() CommDKP:ToggleCommTrace() end,
  ["standbypct"] = function()
    if not (core.DB and core.DB.DKPBonus) then
      CommDKP:Print("TouchinTips DKP has not completed initialization.")
      return
    end
    if CommDKP.EnforceLockedBaselines then CommDKP:EnforceLockedBaselines() end
    CommDKP:Print("Standby DKP Percentage is locked at 100% (IncStandby ON, AutoIncStandby ON).")
    CommDKP:Print("Mode: Minimum Bid Values | Boss +10 | Decay 20% | Bid Timer 30s | Min Bids: 35/25/20/15/10")
  end,
  ["preset"] = function(name)
    if not (core.DB and core.DB.modes) then
      CommDKP:Print("TouchinTips DKP has not completed initialization.")
      return
    end
    CommDKP:CheckOfficer()
    if not core.IsOfficer then
      CommDKP:Print(L["NOPERMISSION"])
      return
    end
    local arg = type(name) == "string" and name:lower() or "raid"
    if arg == "raid" or arg == "varsity" then
      local ok, err = CommDKP:ApplyRaidPreset()
      if ok then
        CommDKP:Print("Applied Touchin Tips Open-Bid Raid Chat preset and broadcast settings + MinBidBySlot via Sync.")
      else
        CommDKP:Print(err or "Failed to apply raid preset.")
      end
    else
      CommDKP:Print("Usage: /dkp preset [raid]")
    end
  end,
  ["promote"] = function(...)
    if not (core.DB and core.DB.defaults) then
      CommDKP:Print("TouchinTips DKP has not completed initialization.")
      return
    end
    CommDKP:CheckOfficer()
    if not core.IsOfficer then
      CommDKP:Print(L["NOPERMISSION"])
      return
    end
    local tokens = { ... }
    local force = false
    if #tokens > 0 and tokens[#tokens]:lower() == "force" then
      force = true
      table.remove(tokens)
    end
    local pct
    if #tokens >= 2 and tonumber(tokens[#tokens]) then
      pct = tonumber(table.remove(tokens))
    end
    if not force and #tokens > 0 and tokens[#tokens]:lower() == "force" then
      force = true
      table.remove(tokens)
    end
    local rawName = table.concat(tokens, " ")
    local ok, msg = CommDKP:PromotePlayer(rawName, pct, force)
    CommDKP:Print(msg)
  end,
  ["checkin"] = function(...)
    if not (core.DB and core.DB.defaults) then
      CommDKP:Print("TouchinTips DKP has not completed initialization.")
      return
    end
    CommDKP:CheckOfficer()
    if not core.IsOfficer then
      CommDKP:Print(L["NOPERMISSION"])
      return
    end
    local rawName = strjoin(" ", ...)
    rawName = rawName and strtrim(rawName) or ""
    if rawName == "" then
      local added = (CommDKP.CheckInCurrentRaidToStandby and CommDKP:CheckInCurrentRaidToStandby("force")) or 0
      local total, inRaid, onBench = CommDKP:GetCheckedInCounts()
      CommDKP:Print(("Checked-In Roster updated (+%d new): %d total (%d in raid, %d bench/standby)."):format(added, total, inRaid, onBench))
    else
      local ok, status, resolved = CommDKP:CheckInPlayerToStandby(rawName, nil, true)
      if ok then
        local total, inRaid, onBench = CommDKP:GetCheckedInCounts()
        local verb = (status == "already") and "already checked in" or "checked in"
        CommDKP:Print(("%s %s onto tonight's Standby / DKP list (%d total: %d in raid, %d bench)."):format(resolved or rawName, verb, total, inRaid, onBench))
      else
        CommDKP:Print(status or "Could not check in player.")
      end
    end
  end,
  ["standby"] = function(...) return CommDKP.Commands.checkin(...) end,
  ["help"] = function()
    CommDKP:Print(" ");
    CommDKP:Print(L["SLASHCOMMANDLIST"]..":")
    CommDKP:Print("|cff00cc66/dkp|r (/ttdkp) - "..L["DKPLAUNCH"]);
    CommDKP:Print("|cff00cc66/dkp ?|r - "..L["HELPINFO"]);
    CommDKP:Print("|cff00cc66/dkp settings|r - "..L["SETTINGSHELP"]);
    CommDKP:Print("|cff00cc66/dkp reset|r - "..L["DKPRESETPOS"]);
    CommDKP:Print("|cff00cc66/dkp lockouts|r - "..L["DKPLOCKOUT"]);
    CommDKP:Print("|cff00cc66/dkp timer|r - "..L["CREATERAIDTIMER"]);
    CommDKP:Print("|cff00cc66/dkp bid|r - "..L["OPENBIDWINDOWHELP"]);
    CommDKP:Print("|cff00cc66/dkp bid [itemlink]|r - "..L["OPENAUCWINHELP"]);
    CommDKP:Print("|cff00cc66/dkp award [item link]|r - "..L["DKPAWARDHELP"]);
    CommDKP:Print("|cff00cc66/dkp lootmodes|r - Print locked Touchin Tips DKP baselines");
    CommDKP:Print("|cff00cc66/dkp loot|r - "..L["LOOTDROPSHELP"]);
    CommDKP:Print("|cff00cc66/dkp export|r - "..L["DKPEXPORTHELP"]);
    CommDKP:Print("|cff00cc66/dkp standbypct|r - Print locked Standby DKP percentage (100%)");
    CommDKP:Print("|cff00cc66/dkp preset [raid]|r - Apply Touchin Tips Open-Bid Raid Chat preset");
    CommDKP:Print("|cff00cc66/dkp checkin [Player]|r - Check in current raid or bench player for tonight's boss DKP");
    CommDKP:Print("|cff00cc66/dkp promote <Player> [pct] [force]|r - Apply Team 0 promotion floor");
    CommDKP:Print("|cff00cc66/ttroll|r - Open MS>OS (+1) roll manager");
    CommDKP:Print(" ");
    CommDKP:Print(L["WHISPERCMDSHELP"]);
    CommDKP:Print("|cff00cc66!bid (or !bid <"..L["VALUE"]..">)|r - "..L["BIDHELP"]);
    CommDKP:Print("|cff00cc66!dkp (or !dkp <"..L["PLAYERNAME"]..">)|r - "..L["DKPCMDHELP"]);
  end,
};

local function HandleSlashCommands(str)
  if (#str == 0) then
    CommDKP.Commands.config();
    return;
  end  
  
  local args = {};
  for _, arg in ipairs({ string.split(' ', str) }) do
    if (#arg > 0) then
      table.insert(args, arg);
    end
  end
  
  local path = CommDKP.Commands;
  
  for id, arg in ipairs(args) do
    if (#arg > 0) then
      arg = arg:lower();      
      if (path[arg]) then
        if (type(path[arg]) == "function") then
          path[arg](select(id + 1, unpack(args))); 
          return;          
        elseif (type(path[arg]) == "table") then        
          path = path[arg];
        end
      else
        CommDKP.Commands.help();
        return;
      end
    end
  end
end

ChatFrame_AddMessageEventFilter("CHAT_MSG_WHISPER_INFORM", function(self, event, msg, ...)      -- suppresses outgoing whisper responses to limit spam
	
	if core.DB == nil then
		return false;
	end

	if core.DB.defaults.SuppressTells then
		if core.BidInProgress then
			if strfind(msg, L["YOURBIDOF"]) == 1 then
			  return true
			elseif strfind(msg, L["BIDDENIEDFILTER"]) == 1 then
			  return true
			elseif strfind(msg, L["BIDACCEPTEDFILTER"]) == 1 then
			  return true;
			elseif strfind(msg, L["NOTSUBMITTEDBID"]) == 1 then
			  return true;
			elseif strfind(msg, L["ONLYONEROLLWARN"]) == 1 then
			  return true;
			elseif strfind(msg, L["ROLLNOTACCEPTED"]) == 1 then
			  return true;
			elseif strfind(msg, L["YOURBID"].." "..L["MANUALLYDENIED"]) == 1 then
			  return true;
			elseif strfind(msg, L["CANTCANCELROLL"]) == 1 then
			  return true;
			end
		end
	  
		if strfind(msg, "TouchinTips DKP: ", 1, true) == 1 or strfind(msg, "CommunityDKP: ", 1, true) == 1 then
			return true
		elseif strfind(msg, L["DKPAVAILABLE"]) ~= nil and strfind(msg, '%[') ~= nil and strfind(msg, '%]') ~= nil then
			return true
		elseif strfind(msg, L["NOBIDINPROGRESS"]) == 1 then
			return true
		elseif strfind(msg, L["BIDCANCELLED"]) == 1 then
			return true
		end
	end
end)

ChatFrame_AddMessageEventFilter("CHAT_MSG_WHISPER", function(self, event, msg, ...)      -- suppresses incoming whisper responses to limit spam

	if core.DB == nil then
		return false;
	end

	if core.DB.defaults.SuppressTells then
		if core.BidInProgress then
			if strfind(msg, "!bid") == 1 then
			  return true
			end
		end

		if strfind(msg, "!dkp") == 1 then
			return true
		end
	end
end)


function CommDKP_wait(delay, func, ...)
	if(type(delay)~="number" or type(func)~="function") then
		return false;
	end
	if(waitFrame == nil) then
		waitFrame = CreateFrame("Frame","WaitFrame", UIParent);
		waitFrame:SetScript("onUpdate",function (self,elapse)
		local count = #waitTable;
		local i = 1;
		while(i<=count) do
			local waitRecord = tremove(waitTable,i);
			local d = tremove(waitRecord,1);
			local f = tremove(waitRecord,1);
			local p = tremove(waitRecord,1);
			if(d>elapse) then
			tinsert(waitTable,i,{d-elapse,f,p});
			i = i + 1;
			else
			count = count - 1;
			f(unpack(p));
			end
		end
		end);
  end
  tinsert(waitTable,{delay,func,{...}});
  return true;
end

local function DoInit(event, arg1)
	-- AD-9.4: runs before anything (MonolithMigration, OnInitialize:803) can create an empty real bucket.
	CommDKP:RepairIdentityBuckets()
	if CommDKP:MonolithMigration() then
		return -- Legacy MonolithDKP addon detected: don't initialise any further!
	end
	CommDKP:OnInitialize(event, arg1);
end

-- AD-9.3: wait (1 s ticks, max 30) until realm, faction and guild are known before binding core.DB.
local function DoInitWhenReady(event, arg1, tries)
	if CommDKP:IsIdentityReady() or tries >= 30 then
		if tries >= 30 then CommDKP:PrintAlways("TouchinTips DKP: guild info not ready after 30s; continuing.") end
		core.GuildStateReady = true   -- AD-20.2.1 (CDKP-013a): the single "identity ready" point (both branches)
		return DoInit(event, arg1)
	end
	if IsInGuild() and C_GuildInfo and C_GuildInfo.GuildRoster then C_GuildInfo.GuildRoster() end
	C_Timer.After(1, function() DoInitWhenReady(event, arg1, tries + 1) end)
end

local function DoGuildUpdate()
	if IsInGuild() and not core.InitStart then
		C_GuildInfo.GuildRoster()
		core.InitStart = true

		-- Prints info after all addons have loaded. Circumvents addons that load saved chat messages pushing info out of view.
		local function RunGuildStartup(retries)
			if CommDKP.PRM and CommDKP.PRM.routing then return CommDKP.PRM:RunGM(RunGuildStartup, retries) end   -- AD-37.4.7: GM only
			if not core.Initialized and (retries or 0) < 10 then
				C_Timer.After(1, function() RunGuildStartup((retries or 0) + 1) end)
				return
			end
			CommDKP:UpdateGuildUIState()   -- AD-20.2.2: resolves IsOfficer and refreshes tabs/notice if /dkp was built while nil
			if CommDKP.ApplyLoginTeamDefault then CommDKP:ApplyLoginTeamDefault() end   -- AD-36.5.6 (BR-28.17): before the sorts + startup sends
			CommDKP:SortLootTable()
			CommDKP:SortDKPHistoryTable()
			CommDKP:Print("TouchinTips DKP "..core.SemVer.." (forked from CommunityDKPForever by Vapok)");
			CommDKP:Print(L["LOADED"].." "..#CommDKP:GetTable(CommDKP_DKPTable, true).." "..L["PLAYERRECORDS"]..", "..#CommDKP:GetTable(CommDKP_Loot, true).." "..L["LOOTHISTRECORDS"].." "..#CommDKP:GetTable(CommDKP_DKPHistory, true).." "..L["DKPHISTRECORDS"]..".");
			CommDKP:Print(L["USE"].." /dkp ? "..L["SUBMITBUGS"].." @ https://github.com/bmanhard/TouchinTipsDKP/issues");
			CommDKP.Sync:SendData("CommDKPBuild", tostring(core.BuildNumber)) -- broadcasts build number to guild to check if a newer version is available
			CommDKP:SendTalentsAndRole()

			-- send seed for every team in guild
			-- this basically sends index of latest entry in loot and DKP tables to everyone online in guild,
			-- if they have this entry it does nothing since they are up to date, if they dont it changes seed in those tables to the index being sent
			CommDKP:SendSeedData();
		end
		C_Timer.After(3, function() RunGuildStartup(0) end)
	end
end

function CommDKP:SendSeedData()

	local latestIndexForTeam = {}
	local _teams = CommDKP:GetGuildTeamList();
	local _numberOfTeams = CommDKP:tablelength(_teams);

	for i=1, _numberOfTeams do

		latestIndexForTeam[tostring(_teams[i][1])] = {}

		if 	#CommDKP:GetTable(CommDKP_DKPHistory, true, tostring(_teams[i][1])) > 0 and type(CommDKP:GetTable(CommDKP_DKPHistory, true, tostring(_teams[i][1]))[1]) == "table" and type(CommDKP:GetTable(CommDKP_DKPHistory, true, tostring(_teams[i][1]))[1].index) == "string" and strfind(CommDKP:GetTable(CommDKP_DKPHistory, true, tostring(_teams[i][1]))[1].index, "-") then   -- AD-36.4.1 (BR-28.11, CM-24)
			local off1,date1 = strsplit("-", CommDKP:GetTable(CommDKP_DKPHistory, true, tostring(_teams[i][1]))[1].index)
			if CommDKP:ValidateSender(off1) then
				latestIndexForTeam[tostring(_teams[i][1])]["DKPHistory"] = CommDKP:GetTable(CommDKP_DKPHistory, true, tostring(_teams[i][1]))[1].index
			else
				latestIndexForTeam[tostring(_teams[i][1])]["DKPHistory"] = "start"
			end
		else
			latestIndexForTeam[tostring(_teams[i][1])]["DKPHistory"] = "start"
		end
		
		if #CommDKP:GetTable(CommDKP_Loot, true, tostring(_teams[i][1])) > 0 and type(CommDKP:GetTable(CommDKP_Loot, true, tostring(_teams[i][1]))[1]) == "table" and type(CommDKP:GetTable(CommDKP_Loot, true, tostring(_teams[i][1]))[1].index) == "string" and strfind(CommDKP:GetTable(CommDKP_Loot, true, tostring(_teams[i][1]))[1].index, "-") then   -- AD-36.4.1 (BR-28.11, CM-24)
			local off2,date2 = strsplit("-", CommDKP:GetTable(CommDKP_Loot, true, tostring(_teams[i][1]))[1].index)
			if CommDKP:ValidateSender(off2) then
				latestIndexForTeam[tostring(_teams[i][1])]["Loot"] = CommDKP:GetTable(CommDKP_Loot, true, tostring(_teams[i][1]))[1].index
			else
				latestIndexForTeam[tostring(_teams[i][1])]["Loot"] = "start"
			end
		else
			latestIndexForTeam[tostring(_teams[i][1])]["Loot"] = "start"
		end
	end

	--[[ 
		latestIndexForTeam = {
			["0"] = {
				["Loot"] = "name-date",
				["DKPHistory"] = "name-date"
			},
			["1"] = {
				["Loot"] = "start",
				["DKPHistory"] = "start"
			}
		}
	--]]

	CommDKP.Sync:SendData("CommDKPSeed", latestIndexForTeam) -- requests role and spec data and sends current seeds (index of newest DKP and Loot entries)

end

-- AD-37.4.7: the seed is GM only. The whole payload is built from routed tables, so the entire call runs under GM.
local SendSeedDataBody = CommDKP.SendSeedData
CommDKP.SendSeedData = function(self)
	if CommDKP.PRM and CommDKP.PRM.routing then return CommDKP.PRM:RunGM(CommDKP.SendSeedData, CommDKP) end
	return SendSeedDataBody(self)
end

-- AD-36.5.6 (CDKP-028, BR-28.17 / Vapok ruling 4): once per login, a character that is a roster row of EXACTLY ONE team
-- is put on that team; 0 or 2+ teams: unchanged. Sends nothing (the startup SendTalentsAndRole / SendSeedData follow)
-- and never errors (SetCurrentTeam's UI-less path). .player rows are realm-less "First Last" (AD-9 / AD-10.3);
-- SamePlayer normalizes both sides. A bare first name is retried (2 s x 15, the BR-18.8 budget), never guessed.
function CommDKP:ApplyLoginTeamDefault(tries)
	if CommDKP.PRM and CommDKP.PRM.routing then return CommDKP.PRM:RunGM(CommDKP.ApplyLoginTeamDefault, CommDKP, tries) end   -- AD-37.4.7: GM only
	if core.LoginTeamDefaultDone or not core.Initialized or not IsInGuild() then return false end
	if not CommDKP:HasFullPlayerName() then
		tries = (tries or 0) + 1
		if tries <= 15 then C_Timer.After(2, function() CommDKP:ApplyLoginTeamDefault(tries) end)
		else core.LoginTeamDefaultDone = true end
		return false
	end
	core.LoginTeamDefaultDone = true
	local me, hit, n = CommDKP:GetPlayerName(), nil, 0
	for _, t in ipairs(CommDKP:GetGuildTeamList()) do
		local team = tostring(t[1])
		local rows = CommDKP:GetTable(CommDKP_DKPTable, true, team)
		for i = 1, #rows do
			if type(rows[i]) == "table" and CommDKP:SamePlayer(rows[i].player, me) then n = n + 1; hit = team; break end
		end
	end
	if n == 1 and hit ~= tostring(CommDKP:GetCurrentTeamIndex()) then
		CommDKP:SetCurrentTeam(hit, { noTalentSend = true })
		return true
	end
	return false
end

function CommDKP_OnEvent(self, event, arg1, ...)

	if self:IsForbidden() then return; end;

	if event == "ADDON_LOADED" then
		if (arg1 ~= addonName) then return end
		core.IsOfficer = nil
		core.Initialized = false
		C_Timer.After(2, function() DoInitWhenReady(event, arg1, 0) end);  -- AD-9.3
		---DoInit(event,arg1);
		self:UnregisterEvent("ADDON_LOADED")
		return;
	end

	-- If core.DB is nil, that means that the addon hasn't fully initialized.. so let's wait 1 second and try again.
	if core.DB == nil then
		if eventDelay[event] == nil then
			eventDelay[event] = 1;
		else
			eventDelay[event] = eventDelay[event] + 2;
		end
		C_Timer.After(eventDelay[event], function () CommDKP_OnEvent(self, event, arg1); end);
		return;
	end

	if eventDelay[event] ~= nil then
		eventDelay[event] = nil;
	end

	-- Keep CHAT_MSG_WHISPER and CHAT_MSG_GUILD registered for !standby check-ins & !dkp queries.
	if (event == "CHAT_MSG_RAID" or event == "CHAT_MSG_RAID_LEADER") and not core.DB.modes.channels.raid then
		self:UnregisterEvent("CHAT_MSG_RAID")
		self:UnregisterEvent("CHAT_MSG_RAID_LEADER")
		return
	end
	if event == "CHAT_MSG_GUILD" and CommDKP:TeamChatOwned() then return end	-- D-38.15 (BR-38.87): silent; a team never unregisters it

	-- CDKP-003 (AC-3): chat text/sender can be Secret Values in restricted contexts; any string op
	-- (strlower/strfind) on them errors. Refuse before parsing and tell the officer running an auction.
	if SECRET_CHAT_EVENTS[event] then
		local sender = ...
		if IsSecret(arg1) or IsSecret(sender) then
			if core.BidInProgress and core.IsOfficer and (GetTime() - lastSecretNotice) > 10 then
				lastSecretNotice = GetTime()
				CommDKP:Print(L["BIDDINGLOCKED"])
			end
			return
		end
	end

	if event == "TRAIT_CONFIG_UPDATED" then		-- AD-19.2 (012g): debounced live spec/role refresh (BR-12.14.6)
		if core.Initialized then CommDKP:QueueTalentRefresh() end
	elseif event == "BOSS_KILL" then
		ProcessBossKillEvent(arg1, (...))
	elseif event == "ENCOUNTER_START" then
		core.InEncounter = true
		EnsureRaidCombatLogging()
	elseif event == "ENCOUNTER_END" then
		-- args: encounterID, encounterName, difficultyID, groupSize, success
		core.InEncounter = false
		local encounterName, _, _, success = ...
		if not IsSecret(arg1) and not IsSecret(encounterName) and not IsSecret(success) and tonumber(success) == 1 then
			ProcessBossKillEvent(arg1, encounterName)
		end
	elseif event == "PLAYER_ENTERING_WORLD" or event == "ZONE_CHANGED_NEW_AREA" then   		-- logs 15 recent zones entered while in a raid party
		-- A zone change can skip ENCOUNTER_END (disconnect, release); resync the encounter flag.
		core.InEncounter = (type(IsEncounterInProgress) == "function" and IsEncounterInProgress()) and true or false
		SyncCurrentRaidZoneFromInstance()
		RestoreRaidSessionState(core.Initialized)
		if IsInRaid() and core.Initialized then					-- only processes combat log events if in raid
			CommDKP:CheckOfficer()
			if core.IsOfficer then
				local rz = SyncCurrentRaidZoneFromInstance() or GetRealZoneText()
				if rz and not IsSecret(rz) and not CommDKP:Table_Search(core.DB.bossargs.RecentZones, rz) then 	-- only adds it if it doesn't already exist in the table
					if #core.DB.bossargs.RecentZones > 14 then
						for i=15, #core.DB.bossargs.RecentZones do  		-- trims the tail end of the stack
							table.remove(core.DB.bossargs.RecentZones, i)
						end
					end
					table.insert(core.DB.bossargs.RecentZones, 1, rz)
				end
			end
			EnsureRaidCombatLogging()
			if C_Timer and C_Timer.After then
				C_Timer.After(2, CheckHyjalSessionPrompt)
			end
		elseif not IsInRaid() and StaticPopup_Hide then
			StaticPopup_Hide("TTDKP_HYJAL_MODE")
		end
		if core.Initialized then
			CommDKP:QueueTalentSend("zone")		-- AD-26.5.1 (CDKP-018a): debounced
		end
	elseif event == "PLAYER_LEVEL_UP" then		-- AD-26.5.1 / AD-26.3.2 (BR-18.6a): a new level re-arms the talent retries
		if core.Initialized then
			core.TalentRetryExhausted = false
			CommDKP:CancelTalentRetry()
			CommDKP:QueueTalentSend("levelup", 3)
		end
	elseif event == "CHAT_MSG_WHISPER" then
		CommDKP:CheckOfficer()
		if core.IsOfficer then
			arg1 = strlower(arg1)
			if string.find(arg1, "!standby") == 1 and (core.StandbyActive or core.RaidInProgress) then
				CommDKP_Standby_Handler(arg1, ...)
			elseif (core.BidInProgress and core.DB.modes.channels.whisper) or string.find(arg1, "!dkp") == 1 or string.find(arg1, "！dkp") == 1 then
				CommDKP_CHAT_MSG_WHISPER(arg1, ...)
			end
		end
	elseif event == "PLAYER_GUILD_UPDATE" then             -- AD-20.2.4 (CDKP-013a); arg1 = unitTarget (may be nil)
		if type(arg1) == "string" and arg1 ~= "player" then return end
		core.GuildStateReady = true                          -- BR-13.2.5: explicit guild event = decision allowed
		if IsInGuild() and not core.InitStart then DoGuildUpdate() end   -- BR-13.2.4: one-time guild init on join
		CommDKP:QueueGuildStateRefresh()
	elseif event == "GUILD_ROSTER_UPDATE" then
		-- AD-20.2.4: stays registered after init so guild transitions are observed; cheap compare on roster ticks.
		if not core.InitStart then DoGuildUpdate() end
		local inGuild = IsInGuild() and true or false
		if core.IsOfficer == nil or inGuild ~= core.LastInGuild then CommDKP:QueueGuildStateRefresh() end
	elseif event == "CHAT_MSG_RAID" or event == "CHAT_MSG_RAID_LEADER" then
		CommDKP:CheckOfficer()
		arg1 = strlower(arg1)
		if string.find(arg1, "!standby") == 1 and (core.StandbyActive or core.RaidInProgress) and core.IsOfficer == true then
			CommDKP_Standby_Handler(arg1, ...)
		elseif (core.BidInProgress or string.find(arg1, "!dkp") == 1 or string.find(arg1, "！dkp") == 1) and core.IsOfficer == true then
			CommDKP_CHAT_MSG_WHISPER(arg1, ...)
		end
	elseif event == "UPDATE_INSTANCE_INFO" then
		local num = GetNumSavedInstances()
		local raidString, reset, newreset, days, hours, mins, maxPlayers, numEncounter, curLength;

		if not core.DB.Lockouts then core.DB.Lockouts = {Three = 0, Five = 1570032000, Seven = 1569945600} end

		for i=1, num do 		-- corrects reset timestamp for any raids where an active lockout exists
			_,_,reset,_,_,_,_,_,maxPlayers,_,numEncounter = GetSavedInstanceInfo(i)
			newreset = time() + reset + 2 	-- returned time is 2 seconds off

			if maxPlayers == 40 and numEncounter > 1 then
				curLength = "Seven"
			elseif maxPlayers == 40 and numEncounter == 1 then
				curLength = "Five"
			elseif maxPlayers == 20 then
				curLength = "Three"
			end

			if core.DB.Lockouts[curLength] < newreset then
				core.DB.Lockouts[curLength] = newreset
			end
		end

		-- Updates lockout timer if no lockouts were found to do so.
		while core.DB.Lockouts.Three < time() do core.DB.Lockouts.Three = core.DB.Lockouts.Three + 259200 end
		while core.DB.Lockouts.Five < time() do core.DB.Lockouts.Five = core.DB.Lockouts.Five + 432000 end
		while core.DB.Lockouts.Seven < time() do core.DB.Lockouts.Seven = core.DB.Lockouts.Seven + 604800 end

		for k,v in pairs(core.DB.Lockouts) do
			reset = v - time();
			days = math.floor(reset / 86400)
			hours = math.floor(math.floor(reset % 86400) / 3600)
			mins = math.ceil((reset % 3600) / 60)
			
			if days > 1 then days = " "..days.." "..L["DAYS"] elseif days == 0 then days = "" else days = " "..days.." "..L["DAY"] end
			if hours > 1 then hours = " "..hours.." "..L["HOURS"] elseif hours == 0 then hours = "" else hours = " "..hours.." "..L["HOUR"].."." end
			if mins > 1 then mins = " "..mins.." "..L["MINUTES"].."." elseif mins == 0 then mins = "" else mins = " "..mins.." "..L["MINUTE"].."." end

			if k == "Three" then raidString = "ZG, AQ20"
			elseif k == "Five" then raidString = "Onyxia"
			elseif k == "Seven" then raidString = "MC, BWL, AQ40"
			end

			if k ~= "Three" then 	-- remove when three day raid lockouts are added
				CommDKP:Print(raidString.." "..L["RESETSIN"]..days..hours..mins.." ("..date("%A @ %H:%M:%S%p", v)..")")
			end
		end

		self:UnregisterEvent("UPDATE_INSTANCE_INFO");
	elseif event == "CHAT_MSG_GUILD" then
		CommDKP:CheckOfficer()
		if core.IsOfficer then
			arg1 = strlower(arg1)
			if string.find(arg1, "!standby") == 1 and (core.StandbyActive or core.RaidInProgress) then
				CommDKP_Standby_Handler(arg1, ...)
			elseif ((core.BidInProgress and core.DB.modes.channels.guild) or string.find(arg1, "!dkp") == 1 or string.find(arg1, "！dkp") == 1) and core.DB.modes.channels.guild then
				CommDKP_CHAT_MSG_WHISPER(arg1, ...)
			end
		end
	--elseif event == "CHAT_MSG_SYSTEM" then
		--MonoDKP_CHAT_MSG_SYSTEM(arg1)
	elseif event == "GROUP_ROSTER_UPDATE" then 			--updates raid listing if window is open
		-- AD-26.5.1 (D-5, AC-18.7): guildless group join -> re-send profile/talents to the new group.
		if not IsInGuild() and IsInGroup() then
			local n = GetNumGroupMembers() or 0
			if n > (core.LastGroupSize or 0) then CommDKP:QueueTalentSend("group", 3) end
			core.LastGroupSize = n
		elseif not IsInGroup() then
			core.LastGroupSize = 0
		end
		RestoreRaidSessionState(false)
		if core.RaidInProgress and IsInRaid and IsInRaid() then
			local canLead = (CommDKP.IsDesignatedDKPLogger and CommDKP:IsDesignatedDKPLogger()) or CommDKP:CheckRaidLeader()
			if canLead and CommDKP.CheckInCurrentRaidToStandby then
				CommDKP:CheckInCurrentRaidToStandby(true)
			end
		end
		if CommDKP.RefreshCheckedInUI then CommDKP:RefreshCheckedInUI() end
		local ui = CommDKP:GetMainWindow()
		if ui and ui:IsShown() then
			if core.CurSubView == "raid" then
				CommDKP:ViewLimited(true)
			elseif core.CurSubView == "raid and standby" then
				CommDKP:ViewLimited(true, true)
			end
		end
	elseif event == "LOOT_OPENED" then
		CommDKP:CheckOfficer();
		if core.IsOfficer then
			local lootTable = {}
			local lootList = {};

			if IsInRaid() then
				for i=1, GetNumLootItems() do
					local link = LootSlotHasItem(i) and GetLootSlotLink(i)
					if link then
						-- CDKP-004: quality comes from the loot slot itself; GetItemInfo returns nil for
						-- uncached items, which made the old `quality >= 4` comparison error.
						local quality = select(5, GetLootSlotInfo(i))
						if quality and quality >= 4 then
							table.insert(lootTable, link)
						end
					end
				end
				-- AD-51 D-51.1: one shared resolver names the loot window (never the boss cursor)
				local LS = CommDKP.LootSource
				local res = LS and LS:ForOpenLoot()
				local name = res and res.primary or (L["LOOT_SOURCE_UNKNOWN"] or "Unknown source")
				lootTable.boss = name
				if #lootTable > 0 then CommDKP:SetLootSource(name) end
				CommDKP.Sync:SendData("CommDKPBossLoot", lootTable)

				for i=1, #lootTable do
					local item = Item:CreateFromItemLink(lootTable[i]);
					item:ContinueOnItemLoad(function()
						local icon = item:GetItemIcon()
						table.insert(lootList, {icon=icon, link=item:GetItemLink()})
					end);
				end

				CommDKP:LootTable_Set(lootList)
			end
		end
	elseif core.DB.defaults.AutoAwardLoot and (event == "TRADE_SHOW" or event == "TRADE_ACCEPT_UPDATE" or event == "TRADE_CLOSED") then
		local traderName = UnitName("npc")
		if type(traderName) ~= "string" or IsSecret(traderName) or core.DB.pendingLoot == nil then
			return
		end
		local bucketKey = nil
		if core.DB.pendingLoot[traderName] ~= nil then
			bucketKey = traderName
		else
			for k in pairs(core.DB.pendingLoot) do
				if type(k) == "string" and CommDKP.SamePlayer and CommDKP:SamePlayer(k, traderName) then
					bucketKey = k
					break
				end
			end
		end
		if bucketKey == nil or core.DB.pendingLoot[bucketKey] == nil then
			return
		end
		local pendingLoot = core.DB.pendingLoot[bucketKey]
		local function LinksMatch(a, b)
			if type(a) ~= "string" or type(b) ~= "string" then return false end
			if a == b then return true end
			local aId = a:match("item:(%d+)")
			local bId = b:match("item:(%d+)")
			return aId ~= nil and aId == bId
		end

		if event == "TRADE_SHOW" then
			core.DB.pendingTradePlayer = bucketKey
			core.DB.pendingTrade = {}
			for i, lootLink in pairs(pendingLoot) do
				local awarded = false
				for containerSlot = 0, NUM_BAG_FRAMES do
					for bagSlot = 1, C_Container.GetContainerNumSlots(containerSlot) do
						local containerLink = C_Container.GetContainerItemLink(containerSlot, bagSlot)

						if not awarded and containerLink ~= nil and LinksMatch(containerLink, lootLink) then
							ClearCursor()
							C_Container.PickupContainerItem(containerSlot, bagSlot)
							local tradeSlot = TradeFrame_GetAvailableSlot()
							if tradeSlot ~= nil and tradeSlot <= 6 then
								ClickTradeButton(tradeSlot)
								pendingLoot[i] = nil
								tinsert(core.DB.pendingTrade, lootLink)
								awarded = true
							end
						end
					end
				end
			end
		elseif event == "TRADE_ACCEPT_UPDATE" then
			if arg1 ~= nil and arg1 == 1 then
				if core.DB.pendingTrade == nil then
					core.DB.pendingTrade = {}
				end
				for tradeSlot = 1, 6 do
					local tradeLink = GetTradePlayerItemLink(tradeSlot)
					for _, lootLink in pairs(pendingLoot) do
						if tradeLink ~= nil and LinksMatch(tradeLink, lootLink) then
							tinsert(core.DB.pendingTrade, tradeLink)
						end
					end
				end
			end
		elseif event == "TRADE_CLOSED" then
			if core.DB.pendingTrade == nil then
				return
			end
			for _, tradeLink in pairs(core.DB.pendingTrade) do
				for i, lootLink in pairs(pendingLoot) do
					if LinksMatch(tradeLink, lootLink) then
						pendingLoot[i] = nil
					end
				end
			end
			if next(pendingLoot) == nil then
				core.DB.pendingLoot[bucketKey] = nil
			end
			core.DB.pendingTrade = {}
			core.DB.pendingTradePlayer = nil
		end
	end
end

function CommDKP:OnInitialize(event, name)		-- This is the FIRST function to run on load triggered registered events at bottom of file
	if (name ~= addonName) then return end

	-- allows using left and right buttons to move through chat 'edit' box
	--[[for i = 1, NUM_CHAT_WINDOWS do
		_G["ChatFrame"..i.."EditBox"]:SetAltArrowKeyMode(false);
	end--]]
	
	----------------------------------
	-- Register Slash Commands
	----------------------------------
	SLASH_CommunityDKP1 = "/dkp";
	SLASH_CommunityDKP2 = "/CommDKP";
	SLASH_CommunityDKP3 = "/ttdkp";
	SlashCmdList.CommunityDKP = HandleSlashCommands;

	--[[SLASH_RELOADUI1 = "/rl"; -- new slash command for reloading UI 				-- for debugging
	SlashCmdList.RELOADUI = ReloadUI;--]]

	if(event == "ADDON_LOADED") then
		local ACTION_BAR_FRAMES = { "MultiBarLeft", "MultiBarRight", "MultiBarBottomLeft", "MultiBarBottomRight", "MainMenuBar", "MainActionBar" }   -- AD-19.2 (012g): BR-12.14.7, 1.60.1 main bar
		C_Timer.After(5, function ()
			-- CDKP-006 F6-b (AD-8.4): one UI error must not stop the addon from starting or leave a half-built window on screen.
			local ok, err = xpcall(function()
				core.CommDKPUI = CommDKP.UIConfig or CommDKP:CreateMenu();		-- creates main menu after 5 seconds (trying to initialize after raid frames are loaded)
			end, function(e) geterrorhandler()(e); return e end)			-- still reaches BugSack / the error frame
			RestoreRaidSessionState(ok)
			EnsureRaidCombatLogging()
			if ok and C_Timer and C_Timer.After then
				C_Timer.After(1, CheckHyjalSessionPrompt)
			end
			if not ok then
				core.InitError = tostring(err)
				if CommDKP.UIConfig then
					if CommDKP.UIConfig.TabMenu then CommDKP.UIConfig.TabMenu:Hide() end
					CommDKP.UIConfig:Hide()										-- no orphaned black box on screen
				end
				CommDKP:PrintAlways("UI failed to build. Type /reload. If it keeps happening, report it to the addon author. Error: " .. core.InitError)
			end
			core.KeyEventUI = CreateFrame("Frame","KeyEventFrame", UIParent);

			-- AD-17.2 (CDKP-010): officer item shortcuts run off the modifier event only. No keyboard
			-- focus or propagation, so ordinary keys never reach the addon (no per-keystroke cost, no combat keyboard taint).
			core.KeyEventUI:RegisterEvent("MODIFIER_STATE_CHANGED")
			core.KeyEventUI:SetScript("OnEvent", function(self, event, key, down)
				if event ~= "MODIFIER_STATE_CHANGED" or down ~= 1 then return end
				if key ~= "LALT" and key ~= "LSHIFT" and key ~= "LCTRL" then return end
				if not (core.Initialized and core.IsOfficer) then return end
				local bid   = (key == "LALT"  or key == "LSHIFT") and IsShiftKeyDown() and IsAltKeyDown()
				local award = (key == "LCTRL" or key == "LSHIFT") and IsShiftKeyDown() and IsControlKeyDown()
				if not (bid or award) then return end
				-- AD-8.4: Mainline renamed/rebuilt several action-bar frames; a nil global must not throw here.
				for _, n in ipairs(ACTION_BAR_FRAMES) do
					local f = _G[n]
					if f and f.IsMouseOver and f:IsShown() and f:IsMouseOver() then return end
				end
				local link = CommDKP:GetHoveredItemLink(GameTooltip)
				if not link then return end
				-- TODO: Make this a configurable keybind.
				if bid then
					local itemName, itemLink, itemIcon = CommDKP:ParseItemLink(link)	-- AD-12.3
					if itemLink then CommDKP:ToggleBidWindow(itemLink, itemIcon, itemName) end
				end
				if award then
					-- TODO: Automate the Price a Bit More
					CommDKP:AwardConfirm(nil, 0, CommDKP:GetLootSourceName() or core.DB.bossargs.LastKilledBoss, core.DB.bossargs.CurrentRaidZone, link);	-- AD-51 D-51.6
				end
			end);
		end)
		------------------------------------------------
		-- Verify DB Schemas
		------------------------------------------------\
		if not CommDKP:VerifyDBSchema(CommDKP_DB) then CommDKP_DB = CommDKP:UpgradeDBSchema(CommDKP_DB, CommDKP_DB, false, "CommDKP_DB") end;
		if CommDKP.PRM and CommDKP.PRM.Store then   -- AD-37.5.1: PRM store, then register this character (either mode)
			CommDKP.PRM.Store:MigratePRM(CommDKP_DB)
			CommDKP.PRM.Store:RegisterCharacterWhenReady(0)
		end
		if CommDKP.Theme then CommDKP.Theme:Resolve(); CommDKP.Theme:Refresh() end   -- AD-39 §1.2: saved accent (BR-33.2)
		
		-- Verify that the DB table has been initialized.
		CommDKP:SetTable(CommDKP_DB, false, CommDKP:InitializeCommDKPDB(CommDKP:GetTable(CommDKP_DB)))
		core.DB = CommDKP:GetTable(CommDKP_DB); --Player specific DB
		if CommDKP.PRM then CommDKP.PRM:BindGMDB(core.DB) end   -- AD-37.3.4: keep the Guild Mode DB reference
		if CommDKP.CreateMinimapButton then CommDKP:CreateMinimapButton() end   -- AD-19.2 (012e): needs core.DB.defaults

		-- CDKP-005 (AD-6.3): saved palette choice (/dkp palette). Applied before any frame is built
		-- (the main menu is created 5s later). Optional field; absent = core.DefaultPaletteName.
		if not CommDKP:SetPalette(core.DB.defaults.Palette or core.DefaultPaletteName) then
			CommDKP:SetPalette(core.DefaultPaletteName)
		end

		
		if not CommDKP:VerifyDBSchema(CommDKP_DKPTable) then CommDKP_DKPTable = CommDKP:UpgradeDBSchema(CommDKP_DKPTable, CommDKP_DKPTable, true, "CommDKP_DKPTable") end;
		if not CommDKP:VerifyDBSchema(CommDKP_Loot) then CommDKP_Loot = CommDKP:UpgradeDBSchema(CommDKP_Loot, CommDKP_Loot, true, "CommDKP_Loot") end;
		if not CommDKP:VerifyDBSchema(CommDKP_DKPHistory) then CommDKP_DKPHistory = CommDKP:UpgradeDBSchema(CommDKP_DKPHistory, CommDKP_DKPHistory, true, "CommDKP_DKPHistory") end;
		if not CommDKP:VerifyDBSchema(CommDKP_MinBids) then CommDKP_MinBids = CommDKP:UpgradeDBSchema(CommDKP_MinBids, CommDKP_MinBids, true, "CommDKP_MinBids") end;
		if not CommDKP:VerifyDBSchema(CommDKP_MaxBids) then CommDKP_MaxBids = CommDKP:UpgradeDBSchema(CommDKP_MaxBids, CommDKP_MaxBids, true, "CommDKP_MaxBids") end;
		if not CommDKP:VerifyDBSchema(CommDKP_Whitelist) then CommDKP_Whitelist = CommDKP:UpgradeDBSchema(CommDKP_Whitelist, CommDKP_Whitelist, false, "CommDKP_Whitelist") end;
		if not CommDKP:VerifyDBSchema(CommDKP_Standby) then CommDKP_Standby = CommDKP:UpgradeDBSchema(CommDKP_Standby, CommDKP_Standby, true, "CommDKP_Standby") end;
		if not CommDKP:VerifyDBSchema(CommDKP_Archive) then CommDKP_Archive = CommDKP:UpgradeDBSchema(CommDKP_Archive, CommDKP_Archive, true, "CommDKP_Archive") end;
		if not CommDKP:VerifyDBSchema(CommDKP_Profiles) then CommDKP_Profiles = CommDKP:UpgradeDBSchema(CommDKP_Profiles, CommDKP_Profiles, true, "CommDKP_Profiles") end;
		if CommDKP.EnforceLockedBaselines then CommDKP:EnforceLockedBaselines() end;


		------------------------------------
	    --	Import SavedVariables
	    ------------------------------------
		core.WorkingTable 		= CommDKP:GetTable(CommDKP_DKPTable, true); -- imports full DKP table to WorkingTable for list manipulation
		CommDKP:RefreshPriceTable(); -- AD-25 (S1): builds + sorts; redraw skipped until the menu exists

		for i=1, #core.WorkingTable do
			local CurPlayer = core.WorkingTable[i].player;
			local search = CommDKP:Table_Search(CommDKP:GetTable(CommDKP_DKPTable, true), CurPlayer);

			if search then
				--Set Version Info on Legacy Record First
				-- AD-26.4.4 (BR-18.13): a real row version is never replaced by a placeholder.
				local profile = CommDKP:GetTable(CommDKP_Profiles, true)[CurPlayer]
				local v = profile and profile.version
				if not CommDKP:IsPlaceholderMeta("version", v) then core.WorkingTable[i].version = v
				elseif core.WorkingTable[i].version == nil then core.WorkingTable[i].version = "Unknown" end
			end
		end


		if not CommDKP:GetTable(CommDKP_DKPHistory, true).seed then CommDKP:GetTable(CommDKP_DKPHistory, true).seed = 0 end
		if not CommDKP:GetTable(CommDKP_Loot, true).seed then CommDKP:GetTable(CommDKP_Loot, true).seed = 0 end
		if CommDKP:GetTable(CommDKP_DKPTable, true).seed then CommDKP:GetTable(CommDKP_DKPTable, true).seed = nil end


		core.CurrentRaidZone	= core.DB.bossargs.CurrentRaidZone;	-- stores raid zone as a redundency
		core.LastKilledBoss 	= core.DB.bossargs.LastKilledBoss;	-- stores last boss killed as a redundency
		SyncCurrentRaidZoneFromInstance()
		RestoreRaidSessionState(false)
		core.LastKilledNPC		= core.DB.bossargs.LastKilledNPC 		-- Stores last 30 mobs killed in raid.
		core.RecentZones		= core.DB.bossargs.RecentZones 		-- Stores last 30 zones entered within a raid party.

		table.sort(core.WorkingTable, function(a, b)
			return a["player"] < b["player"]
		end)
		CommDKP:StartBidTimer("seconds", nil)						-- initiates timer frame for use

		if CommDKP.BidTimer then CommDKP.BidTimer:SetScript("OnUpdate", nil) end

		if #CommDKP:GetTable(CommDKP_Loot, true) > core.DB.defaults.HistoryLimit then
			CommDKP:PurgeLootHistory()									-- purges Loot History entries that exceed the "HistoryLimit" option variable (oldest entries) and populates CommDKP_Archive with deleted values
		end
		if #CommDKP:GetTable(CommDKP_DKPHistory, true) > core.DB.defaults.DKPHistoryLimit then
			CommDKP:PurgeDKPHistory()									-- purges DKP History entries that exceed the "DKPHistoryLimit" option variable (oldest entries) and populates CommDKP_Archive with deleted values
		end
		core.DB.pendingLoot = {}
	end
end

function CommDKP:GetTable(dbTable, hasTeams, teamIndex)
	local PRM = CommDKP.PRM                                   -- AD-37.3.3: PRM redirect before the IsInGuild() branch
	if PRM and PRM.routing then
		local r = PRM:RouteGet(dbTable, hasTeams, teamIndex)
		if r ~= PRM.PASS then return r end
	end
	hasTeams = hasTeams or false;
	local _teamIndex;

	if IsInGuild() then
		local realmName = CommDKP:GetRealmName();
		local guildName = CommDKP:GetGuildName();

		dbTable = CommDKP:InitializeGuild(dbTable,realmName,guildName);

		if hasTeams then

			if teamIndex == nil then
				_teamIndex =  core.DB.defaults.CurrentTeam;
			else
				_teamIndex = teamIndex
			end

			if not dbTable[realmName][guildName][_teamIndex] then
				dbTable[realmName][guildName][_teamIndex] = {}
			end

			return dbTable[realmName][guildName][_teamIndex];
		else
			return dbTable[realmName][guildName];
		end
	else
		return dbTable[core.defaultTable];
	end
end

function CommDKP:SetTable(dbTable, hasTeams, value, teamIndex)
	local PRM = CommDKP.PRM                                   -- AD-37.3.3: PRM redirect before the IsInGuild() branch
	if PRM and PRM.routing then
		local r = PRM:RouteSet(dbTable, hasTeams, value, teamIndex)
		if r ~= PRM.PASS then return r end
	end
	hasTeams = hasTeams or false;
	local _teamIndex;

	if IsInGuild() then
		local realmName = CommDKP:GetRealmName();
		local guildName = CommDKP:GetGuildName();

		dbTable = CommDKP:InitializeGuild(dbTable,realmName,guildName);

		if hasTeams then
			if teamIndex == nil then
				_teamIndex =  core.DB.defaults.CurrentTeam;
			else
				_teamIndex = teamIndex
			end

			dbTable[realmName][guildName][_teamIndex] = value;
		else
			dbTable[realmName][guildName] = value;
		end
	else
		dbTable[core.defaultTable] = value;
	end
end

function CommDKP:VerifyDBSchema(dbTable)
	local verified = false;
	--Check to see if the schema node exists. If not, this is 2.1.2 database.
	local retOK, hasInfo = pcall(CommDKP_tableHasKey,dbTable,"dbinfo");

	if (not retOK) or (retOK and not hasInfo) then
		verified = false;
	elseif dbTable.dbinfo.build == core.BuildNumber then
		verified = true;
	end

	return verified;
end

function CommDKP:UpgradeDBSchema(newDbTable, oldDbTable, hasTeams, tableName)
	-- Initialize the Database for a Pre-2.2 Database
	local retOK, hasInfo = pcall(CommDKP_tableHasKey,oldDbTable,"dbinfo");
	if (not retOK) or (retOK and not hasInfo) then
		newDbTable = CommDKP:InitPlayerTable(oldDbTable, hasTeams, tableName)
	end

	-- Verify that build and priorbuild elements exist.
	if  newDbTable.dbinfo.build == nil then
		newDbTable.dbinfo.build = 0;
	end

	if  newDbTable.dbinfo.priorbuild == nil then
		newDbTable.dbinfo.priorbuild = 0;
	end
	
	--Set Prior Build
	newDbTable.dbinfo.priorbuild = newDbTable.dbinfo.build;

	-- AD-19 (CDKP-012a): 10000 is the clean 1.x epoch. Future migrations: if build >= 10000 and build < <NEW> then ... end

	-- Set Current Build Number
	newDbTable.dbinfo.build = core.BuildNumber;
	return newDbTable;
end

function CommDKP_tableHasKey(table,key)
	return table[key] ~= nil;
end

function CommDKP:InitializeCommDKPDB(dbTable)
	if dbTable == nil then
		dbTable = {}
	end
	
	if not dbTable.DKPBonus or not dbTable.DKPBonus.OnTimeBonus then
		dbTable.DKPBonus = {
			OnTimeBonus = 0, BossKillBonus = 10, CompletionBonus = 0, IntervalBonus = 0, NewBossKillBonus = 10, UnexcusedAbsence = -20, BidTimer = 30, DecayPercentage = 20, GiveRaidStart = false, GiveRaidEnd = false, IncStandby = true, AutoIncStandby = true, StandbyPercentage = 100,
		}
	end
	if dbTable.DKPBonus.StandbyPercentage == nil then dbTable.DKPBonus.StandbyPercentage = 100 end

	if not dbTable.defaults or not dbTable.defaults.HistoryLimit then
		dbTable.defaults = {
			HistoryLimit = 2500, DKPHistoryLimit = 2500, BidTimerSize = 1.0, CommDKPScaleSize = 1.0, SuppressNotifications = false, TooltipHistoryCount = 15, SuppressTells = true,
		}
	end
	if not dbTable.defaults.ChatFrames then 
		dbTable.defaults.ChatFrames = {}
		for i = 1, NUM_CHAT_WINDOWS do
			local name = GetChatWindowInfo(i)

			if name ~= "" then
				dbTable.defaults.ChatFrames[name] = true
			end
		end
	end
	if not dbTable.raiders then dbTable.raiders = {} end
	if not dbTable.MinBidBySlot or not dbTable.MinBidBySlot.Head then
		dbTable.MinBidBySlot = {
			Head = 20, Neck = 15, Shoulders = 15, Cloak = 15, Chest = 20, Bracers = 15, Hands = 15, Belt = 15, Legs = 20, Boots = 15, Ring = 15, Trinket = 25, OneHanded = 25, TwoHanded = 35, OffHand = 15, Range = 15, Other = 10,
		}
	end
	if not dbTable.MaxBidBySlot or not dbTable.MaxBidBySlot.Head then
		dbTable.MaxBidBySlot = {
			Head = 0, Neck = 0, Shoulders = 0, Cloak = 0, Chest = 0, Bracers = 0, Hands = 0, Belt = 0, Legs = 0, Boots = 0, Ring = 0, Trinket = 0, OneHanded = 0, TwoHanded = 0, OffHand = 0, Range = 0, Other = 0,
		}
	end
	if not dbTable.bossargs then local z, b = CommDKP:GetDefaultBossContext(); dbTable.bossargs = { CurrentRaidZone = z, LastKilledBoss = b } end	-- AD-18.4
	if not dbTable.modes or not dbTable.modes.mode then
		dbTable.modes = {
			mode = "Minimum Bid Values",
			costvalue = "Integer",
			CostSelection = "First Bidder",
			BroadcastBids = true,
			AnnounceBid = true,
			AnnounceBidName = true,
			DeclineLowerBids = true,
			SubZeroBidding = false,
			rounding = 0,
			AddToNegative = false,
			increment = 0,
			ZeroSumBidType = "Static",
			AllowNegativeBidders = false,
			AntiSnipe = 15,
			AutoAward = true,
			StandbyOptIn = false,
			OnlineOnly = true,
		}
	end
	if not dbTable.modes.ZeroSumBank then dbTable.modes.ZeroSumBank = { balance = 0 } end
	if not dbTable.modes.channels then dbTable.modes.channels = { raid = true, whisper = false, guild = false } end
	if not dbTable.modes.costvalue then dbTable.modes.costvalue = "Integer" end
	if not dbTable.modes.rolls or not dbTable.modes.rolls.min then dbTable.modes.rolls = { min = 1, max = 100, UsePerc = false, AddToMax = 0 } end
	if not dbTable.bossargs.LastKilledNPC then dbTable.bossargs.LastKilledNPC = {} end
	if not dbTable.bossargs.RecentZones then dbTable.bossargs.RecentZones = {} end
	if type(dbTable.CustomEncounters) ~= "table" then dbTable.CustomEncounters = {} end	-- AD-11.2: [zoneName][encounterID] = bossName
	-- AD-12.2: one-time (idempotent) prune of discovered IDs that are now in the static catalog
	for zone, bosses in pairs(dbTable.CustomEncounters) do
		if type(bosses) == "table" then
			for id in pairs(bosses) do
				if CommDKP:Table_Search(core.EncounterList, id) then bosses[id] = nil end	-- now in the static catalog
			end
			if not next(bosses) then dbTable.CustomEncounters[zone] = nil end
		end
	end
	CommDKP:RepairBossContext(dbTable.bossargs, dbTable.CustomEncounters)	-- AD-18.4 (CDKP-011): retired/stale zone -> launch default (idempotent)
	if not dbTable.defaults.HideChangeLogs then dbTable.defaults.HideChangeLogs = 0 end
	local hcl = tonumber(dbTable.defaults.HideChangeLogs); if not hcl or hcl > core.BuildNumber then dbTable.defaults.HideChangeLogs = 0 end	-- AD-19: 30209-era stamp -> show the 1.0.0 Change Log
	if not dbTable.modes.AntiSnipe then dbTable.modes.AntiSnipe = 15 end
	if not dbTable.defaults.CurrentGuild then dbTable.defaults.CurrentGuild = {} end
	if not dbTable.defaults.CurrentTeam then dbTable.defaults.CurrentTeam = "0" end;
	if not dbTable.teams then dbTable.teams = {} end;
	if not dbTable.modes.AnnounceRaidWarning then dbTable.modes.AnnounceRaidWarning = false end;
	if dbTable.defaults.CustomMaxBid == nil then dbTable.defaults.CustomMaxBid = false end;
	if dbTable.defaults.CustomMinBid == nil then dbTable.defaults.CustomMinBid = false end;

	if dbTable.defaults.installed then
		dbTable.defaults.installed = nil;
	end

	if IsInGuild() then
		if not dbTable.teams["0"] then 
			dbTable.teams["0"] = {name=CommDKP:GetGuildName()}
			dbTable.defaults.CurrentTeam = "0";
		end;
		-- AD-9.4: heal a team saved as "No Guild" before guild info had loaded.
		if dbTable.teams["0"] and dbTable.teams["0"].name == L["NOGUILD"] then local g = GetGuildInfo("player"); if g then dbTable.teams["0"].name = g end end
	end

	return dbTable;
end

function CommDKP:InitPlayerTable(globalTable, hasTeams, tableName)
	local playerTable = {};
	playerTable = CommDKP:InitDbSchema(playerTable, tableName);
	if IsInGuild() then

		local realmName = CommDKP:GetRealmName();
		local guildName = CommDKP:GetGuildName();
		

		playerTable = CommDKP:InitializeGuild(playerTable,realmName,guildName);

		if  not globalTable then
			globalTable = {};
		end

		if hasTeams then
			playerTable[realmName][guildName]["0"] = CopyTable(globalTable);
		else
			playerTable[realmName][guildName] = CopyTable(globalTable);
		end
	end
	-- Init Default Table
	playerTable[core.defaultTable] = {};
	return playerTable;
end

function CommDKP:InitializeGuild(dataTable, realmName, guildName)
	local retOK1, hasInfo1 = pcall(CommDKP_tableHasKey,dataTable,realmName);
	
	if (not retOK1) or (retOK1 and not hasInfo1) then
		dataTable[realmName] = {}
	end
	
	if guildName ~= nil then
		local retOK2, hasInfo2 = pcall(CommDKP_tableHasKey,dataTable[realmName],guildName);
		
		if (not retOK2) or (retOK2 and not hasInfo2) then
			dataTable[realmName][guildName] = {}
		end
	end
	
 	return dataTable
end

function CommDKP:InitDbSchema(dbTable, tableName)
	dbTable["dbinfo"] = {};
	dbTable.dbinfo["build"] = 0;
	dbTable.dbinfo["name"] = tableName;
	dbTable.dbinfo["priorbuild"] = 0;
	dbTable.dbinfo["needsUpgrade"] = false;
	return dbTable;
end

----------------------------------
-- Monolith Migration
----------------------------------

function CommDKP:MonolithMigration()
	local _, _, _, _, reason = C_AddOns.GetAddOnInfo("MonolithDKP")
	if reason == "MISSING" or reason == "DISABLED" then
		return false -- MonolithDKP is missing or globally disabled
	end
	
	local loaded, finished = C_AddOns.IsAddOnLoaded("MonolithDKP")
	if not loaded then
		return false -- MonolithDKP is disabled for the current character
	end

	if not finished then
		CommDKP:Print("MonolithDKP has not finished loading - please report to Discord!")
		return false -- Should not happen?! Maybe race condition ...
	end

	-- MonolithDKP is up & running - CommunityDKP will not initialise
	CommDKP:Print("Legacy MonolithDKP addon detected - please disable it to continue with TouchinTips DKP!")
	local activeCommunity = self:MonolithMigrationDbEntries("CommDKP") -- check if CommunityDKP already has table entries
	local activeCommunitySchema = CommDKP_DB ~= nil and CommDKP:GetTable(CommDKP_DB, false)["teams"] ~= nil -- check if CommunityDKP finished schema migration
	local activeMonolith21x = self:MonolithMigrationLegacySeed() > 0 -- check if there are usable MonolithDKP 2.1.x tables available
	local activeMonolith22x = self:MonolithMigrationDbBuild() > 0 and self:MonolithMigrationDbEntries("MonDKP") -- same for MonolithDKP 2.2.x

	-- check if we should offer migration
	if not activeCommunity and (activeMonolith21x or activeMonolith21x) then
		-- CommunityDKP is fresh and there are MonolithDKP 2.1.x or 2.2.x tables available
		self:MonolithMigrationLegacyDetected(function() self:MonolithMigrationProcess(false) end)
	elseif activeCommunity and activeCommunitySchema and activeMonolith21x and IsInGuild() and CommDKP:ValidateSender(CommDKP:GetPlayerName()) then
		-- CommunityDKP already has data we can import MonolithDKP 2.1.x data as a new team
		self:MonolithMigrationAsNewTeam(function() self:MonolithMigrationProcess(true) end)
	else
 		-- CommunityDKP already has table entries and there is no legacy data to add as an additional team
		self:MonolithMigrationGenericPopup(L["MIGRATIONUNAVAILABLE"])
	end

	return true -- don't initialise CommunityDKP
end

function CommDKP:MonolithMigrationProcess(asNewTeam)
	asNewTeam = asNewTeam or false;

 	-- add a new team?
	local teamIndex
	if asNewTeam then
		teamIndex = CommDKP:AddNewTeamToGuild()
	end

 	-- deep copy so we don't modify the source data
	local copyTableRecursive
	copyTableRecursive = function(obj)
		if type(obj) ~= "table" then return obj end
		local res = {}
		for k, v in pairs(obj) do res[copyTableRecursive(k)] = copyTableRecursive(v) end
		return res
	end

 	-- rename MonDKPScaleSize property to CommDKPScaleSize for each guild / team
	local migrateDefaultsRecursive
	migrateDefaultsRecursive = function(table)
		for k, v in pairs(table) do
			if k == "defaults" then
				if v.MonDKPScaleSize ~= nil then
					v.CommDKPScaleSize = v.MonDKPScaleSize
					v.MonDKPScaleSize = nil
				end
			elseif type(v) == "table" then
				migrateDefaultsRecursive(v)
			end
		end
	end

	-- copy everything from legacy addon
	if asNewTeam then
	 -- local tempDB = copyTableRecursive(MonDKP_DB)
	 -- migrateDefaultsRecursive(tempDB)
	 -- CommDKP:SetTable(CommDKP_DB,         true, tempDB,            teamIndex)

	 -- CommDKP:GetTable(CommDKP_DKPTable,   false)[teamIndex] = MonDKP_DKPTable
		CommDKP:SetTable(CommDKP_DKPTable,   true, MonDKP_DKPTable,   teamIndex)
		CommDKP:SetTable(CommDKP_Loot,       true, MonDKP_Loot,       teamIndex)
		CommDKP:SetTable(CommDKP_DKPHistory, true, MonDKP_DKPHistory, teamIndex)
		CommDKP:SetTable(CommDKP_MinBids,    true, MonDKP_MinBids,    teamIndex)
		CommDKP:SetTable(CommDKP_MaxBids,    true, MonDKP_MaxBids,    teamIndex)
		CommDKP:SetTable(CommDKP_Whitelist,  true, MonDKP_Whitelist,  teamIndex)
		CommDKP:SetTable(CommDKP_Standby,    true, MonDKP_Standby,    teamIndex)
		CommDKP:SetTable(CommDKP_Archive,    true, MonDKP_Archive,    teamIndex)
	else
		local tempDB = copyTableRecursive(MonDKP_DB)
		migrateDefaultsRecursive(tempDB)
		local keepPRM = type(CommDKP_DB) == "table" and rawget(CommDKP_DB, "__prm") or nil   -- AD-37.5.1: never delete team data
		if keepPRM ~= nil then tempDB.__prm = keepPRM end
		local keepGS = type(CommDKP_DB) == "table" and rawget(CommDKP_DB, "__gsync") or nil   -- AD-46: never delete the guild sync journal
		if keepGS ~= nil then tempDB.__gsync = keepGS end
		CommDKP_DB         = tempDB

		CommDKP_DKPTable   = MonDKP_DKPTable
		CommDKP_Loot       = MonDKP_Loot
		CommDKP_DKPHistory = MonDKP_DKPHistory
		CommDKP_MinBids    = MonDKP_MinBids
		CommDKP_MaxBids    = MonDKP_MaxBids
		CommDKP_Whitelist  = MonDKP_Whitelist
		CommDKP_Standby    = MonDKP_Standby
		CommDKP_Archive    = MonDKP_Archive
	end

	-- show completion popup
	self:MonolithMigrationGenericPopup(L["MIGRATIONCOMPLETED"])
end

function CommDKP:MonolithMigrationLegacyDetected(migration)
	StaticPopupDialogs["MONOLITH_MIGRATION_DETECTED"] = {
		text = L["MIGRATIONDETECTED"],
		button1 = L["YES"],
		button2 = L["NO"],
		OnAccept = function() self:MonolithMigrationConfirmationPopup(migration) end,
		OnCancel = function() self:MonolithMigrationCancelationPopup() end,
		timeout = 0,
		whileDead = true,
		hideOnEscape = true,
		preferredIndex = 3,
	}
	StaticPopup_Show("MONOLITH_MIGRATION_DETECTED")
end

function CommDKP:MonolithMigrationAsNewTeam(migration)
	StaticPopupDialogs["MONOLITH_MIGRATION_TEAM"] = {
		text = L["MIGRATIONTEAM"],
		button1 = L["YES"],
		button2 = L["NO"],
		OnAccept = migration,
		OnCancel = function() self:MonolithMigrationCancelationPopup() end,
		timeout = 0,
		whileDead = true,
		hideOnEscape = true,
		preferredIndex = 3,
	}
	StaticPopup_Show("MONOLITH_MIGRATION_TEAM")
end

function CommDKP:MonolithMigrationConfirmationPopup(migration)
	StaticPopupDialogs["MONOLITH_MIGRATION_CONFIRMATION"] = {
		text = "|CFFFF0000"..L["WARNING"].."|r: "..L["MIGRATIONCONFIRM"],
		button1 = L["YES"],
		button2 = L["NO"],
		OnAccept = migration,
		OnCancel = function() self:MonolithMigrationCancelationPopup() end,
		timeout = 0,
		whileDead = true,
		hideOnEscape = true,
		preferredIndex = 3,
	}
	StaticPopup_Show("MONOLITH_MIGRATION_CONFIRMATION")
end

function CommDKP:MonolithMigrationCancelationPopup()
	StaticPopupDialogs["MONOLITH_MIGRATION_CANCELED"] = {
		text = L["MIGRATIONCANCELED"],
		button1 = L["OK"],
		timeout = 0,
		whileDead = true,
		hideOnEscape = true,
		preferredIndex = 3,
	}
	StaticPopup_Show("MONOLITH_MIGRATION_CANCELED")
end

function CommDKP:MonolithMigrationGenericPopup(text)
	StaticPopupDialogs["MONOLITH_MIGRATION_GENERIC"] = {
		text = text,
		button1 = L["OK"],
		timeout = 0,
		whileDead = true,
		hideOnEscape = true,
		preferredIndex = 3,
	}
	StaticPopup_Show("MONOLITH_MIGRATION_GENERIC")
end

function CommDKP:MonolithMigrationLegacySeed()
	-- returns the latest seed timestamp (version 2.1.x) or 0 if it won't find anything
	local lootSeed = 0
	local historySeed = 0

	if MonDKP_Loot ~= nil and #MonDKP_Loot > 0 and MonDKP_Loot[1].index ~= nil and strfind(MonDKP_Loot[1].index, "-") ~= nil then
		lootSeed = tonumber(strsub(MonDKP_Loot[1].index, strfind(MonDKP_Loot[1].index, "-") + 1))
	end
	if MonDKP_DKPHistory ~= nil and #MonDKP_DKPHistory > 0 and MonDKP_DKPHistory[1].index ~= nil and strfind(MonDKP_DKPHistory[1].index, "-") ~= nil then
		historySeed = tonumber(strsub(MonDKP_DKPHistory[1].index, strfind(MonDKP_DKPHistory[1].index, "-") + 1))
	end

	return math.max(lootSeed or 0, historySeed or 0)
end

function CommDKP:MonolithMigrationDbBuild()
	-- returns the db build version (version 2.2.x) or 0 if it won't find anything
	local build = 0

	if MonDKP_DB ~= nil and MonDKP_DB.dbinfo ~= nil and MonDKP_DB.dbinfo.build ~= nil then
		build = tonumber(MonDKP_DB.dbinfo.build)
	end

	return build or 0
end

function CommDKP:MonolithMigrationDbEntries(prefix)
	-- returns true if there are already CommunityDKP entries
	local findEntryRecursive
	findEntryRecursive = function(table, entry)
		if table == nil then
			return false
		end

		for k, v in pairs(table) do
			if k == entry then
				return true -- entry found - ABORT!
			elseif type(v) == "table" and findEntryRecursive(v, entry) then
				return true -- entry in child table found - ABORT!
			end
		end

		return false
	end

	if prefix ~= nil and prefix == "MonDKP" then
		return findEntryRecursive(MonDKP_DKPHistory, "players")
			or findEntryRecursive(MonDKP_DKPTable, "player")
			or findEntryRecursive(MonDKP_Loot, "player")
	else
		return findEntryRecursive(CommDKP_DKPHistory, "players")
			or findEntryRecursive(CommDKP_DKPTable, "player")
			or findEntryRecursive(CommDKP_Loot, "player")
	end
end

----------------------------------
-- Register Events and Initiallize AddOn
----------------------------------

local events = CreateFrame("Frame", "EventsFrame");
events:RegisterEvent("ADDON_LOADED");
events:RegisterEvent("GROUP_ROSTER_UPDATE");
events:RegisterEvent("ENCOUNTER_START");      -- sets core.InEncounter (CDKP-003)
events:RegisterEvent("ENCOUNTER_END");        -- clears core.InEncounter, records killed boss (CDKP-003)
events:RegisterEvent("LOOT_OPENED")
events:RegisterEvent("CHAT_MSG_RAID")
events:RegisterEvent("CHAT_MSG_RAID_LEADER")
events:RegisterEvent("CHAT_MSG_WHISPER");
events:RegisterEvent("CHAT_MSG_GUILD")
events:RegisterEvent("GUILD_ROSTER_UPDATE")
events:RegisterEvent("PLAYER_ENTERING_WORLD")
events:RegisterEvent("ZONE_CHANGED_NEW_AREA")
events:RegisterEvent("BOSS_KILL")
events:RegisterEvent("TRADE_SHOW")
events:RegisterEvent("TRADE_ACCEPT_UPDATE")
events:RegisterEvent("TRADE_CLOSED")
pcall(events.RegisterEvent, events, "TRAIT_CONFIG_UPDATED")   -- AD-19: guarded (unknown event names throw on 12.x)
pcall(events.RegisterEvent, events, "PLAYER_GUILD_UPDATE")    -- AD-20.2.4 (CDKP-013a): live guild join/leave/rank changes
pcall(events.RegisterEvent, events, "PLAYER_LEVEL_UP")        -- AD-26.5.1 (CDKP-018a): BR-18.6a talent retry re-arm
events:SetScript("OnEvent", CommDKP_OnEvent); -- calls the above CommDKP_OnEvent function to determine what to do with the event

-- AD-37.4.5 (B-7): the lazy unregister at CommDKP_OnEvent (channels off) is permanent per session; a context switch
-- must re-register so the new context's core.DB.modes.channels decides again on the next event.
function CommDKP:ApplyChatEventRegistrations()
	for _, ev in ipairs({ "CHAT_MSG_WHISPER", "CHAT_MSG_RAID", "CHAT_MSG_RAID_LEADER", "CHAT_MSG_GUILD" }) do
		events:RegisterEvent(ev)
	end
end
