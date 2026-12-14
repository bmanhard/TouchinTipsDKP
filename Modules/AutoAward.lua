if select(2, ...).AbortLoadForMigration then return end
local _, core = ...;
local _G = _G;
local CommDKP = core.CommDKP;
local L = core.L;

function CommDKP:AutoAward(phase, amount, reason) -- phase identifies who to award (1=just raid, 2=just standby, 3=both)
	local tempList = "";
	local tempList2 = "";
	local curTime = time();
	local curOfficer = CommDKP:GetPlayerName()
	if not curOfficer then return end  -- AD-10.4

	local canAward = (CommDKP.IsDesignatedDKPLogger and CommDKP:IsDesignatedDKPLogger()) or CommDKP:CheckRaidLeader()
	if canAward then -- designated DKP logger (RL officer -> ML officer -> Assist officer -> online officer)
		CommDKP:GateCommit{
			action = "dkp.adjust",
			automated = true,
			describe = ("%s DKP boss bonus (%s)"):format(tostring(amount), tostring(reason)),
			commit = function()
				local pct = tonumber(core.DB and core.DB.DKPBonus and core.DB.DKPBonus.StandbyPercentage) or 100
				if pct < 1 then pct = 1 elseif pct > 100 then pct = 100 end
				local rounding = (core.DB and core.DB.modes and core.DB.modes.rounding) or 0
				local standbyAmount = (pct == 100) and amount or CommDKP_round(amount * pct / 100, rounding)

				-- Duplicate-kill protection: ignore duplicate AutoAward fires with the same boss reason within 60 seconds.
				local histTbl = CommDKP:GetTable(CommDKP_DKPHistory, true)
				if type(histTbl) == "table" and type(reason) == "string" and reason ~= "" then
					local standbyReason = reason .. " (Standby)"
					for hi = 1, math.min(5, #histTbl) do
						local e = histTbl[hi]
						if type(e) == "table" and not e.deletedby and not e.deletes then
							local dt = tonumber(e.date) or 0
							if math.abs(curTime - dt) <= 60 and (e.reason == reason or (phase == 2 and e.reason == standbyReason)) then
								return
							end
						end
					end
				end

				local newlyCheckedIn = 0
				if phase == 1 or phase == 3 then
					-- Snapshot everyone currently in raid onto tonight's persistent Standby list so rotations keep credit.
					if type(CommDKP.CheckInCurrentRaidToStandby) == "function" then
						newlyCheckedIn = CommDKP:CheckInCurrentRaidToStandby(false) or 0
					end
					for i=1, 40 do
						local tempName, _rank, _subgroup, _level, _class, _fileName, zone, online = GetRaidRosterInfo(i)
						tempName = tempName and CommDKP:NormalizeName(tempName)	-- AD-15.3(a)
						if tempName then
							local search_DKP = CommDKP:Table_Search(CommDKP:GetTable(CommDKP_DKPTable, true), tempName, "player")
							local OnlineOnly = core.DB.modes.OnlineOnly
							local limitToZone = core.DB.modes.SameZoneOnly
							local isSameZone = zone == GetRealZoneText()

							if search_DKP and (not OnlineOnly or online) and (not limitToZone or isSameZone) then
								CommDKP:AwardPlayer(tempName, amount)
								tempList = tempList..tempName..",";
							end
						end
					end
				end

				local standbyTbl = CommDKP:GetTable(CommDKP_Standby, true)
				if #standbyTbl > 0 and core.DB.DKPBonus.AutoIncStandby and (phase == 2 or phase == 3) then
					local paidLookup = "," .. string.lower(tempList)
					if phase == 2 then
						local raidParty = ""
						for i=1, 40 do
							local tempName = GetRaidRosterInfo(i)
							tempName = tempName and CommDKP:NormalizeName(tempName)
							if tempName then
								raidParty = raidParty .. string.lower(tempName) .. ","
							end
						end
						paidLookup = "," .. raidParty
					end
					-- Persistent Standby roster: award everyone checked in who wasn't already paid in tempList, without pruning!
					for i=1, #standbyTbl do
						local entry = standbyTbl[i]
						if type(entry) == "table" and type(entry.player) == "string" and entry.player ~= "" then
							if not strfind(paidLookup, "," .. string.lower(entry.player) .. ",", 1, true) then
								CommDKP:AwardPlayer(entry.player, standbyAmount)
								tempList2 = tempList2 .. entry.player .. ","
							end
						end
					end
				end
				if newlyCheckedIn > 0 and CommDKP.Sync and type(CommDKP.Sync.SendData) == "function" then
					CommDKP.Sync:SendData("CommDKPStand", standbyTbl)
				end
				if type(CommDKP.RefreshCheckedInUI) == "function" then
					CommDKP:RefreshCheckedInUI()
				end

				if tempList ~= "" or tempList2 ~= "" then
					if (phase == 1 or phase == 3) and tempList ~= "" then
						local newIndex = curOfficer.."-"..curTime
						tinsert(CommDKP:GetTable(CommDKP_DKPHistory, true), 1, {players=tempList, dkp=amount, reason=reason, date=curTime, index=newIndex})
						CommDKP.Sync:SendData("CommDKPBCastMsg", L["RAIDDKPADJUSTBY"].." "..amount.." "..L["FORREASON"]..": "..reason)
						CommDKP.Sync:SendData("CommDKPDKPDist", CommDKP:GetTable(CommDKP_DKPHistory, true)[1])
					end
					if (phase == 2 or phase == 3) and tempList2 ~= "" then
						local newIndex = curOfficer.."-"..curTime+1
						tinsert(CommDKP:GetTable(CommDKP_DKPHistory, true), 1, {players=tempList2, dkp=standbyAmount, reason=reason.." (Standby)", date=curTime+1, index=newIndex})
						CommDKP.Sync:SendData("CommDKPBCastMsg", L["STANDBYADJUSTBY"].." "..standbyAmount.." "..L["FORREASON"]..": "..reason)
						CommDKP.Sync:SendData("CommDKPDKPDist", CommDKP:GetTable(CommDKP_DKPHistory, true)[1])
					end

					if CommDKP.ConfigTab6.history and CommDKP.ConfigTab6:IsShown() then
						CommDKP:DKPHistory_Update(true)
					end
					CommDKP:DKPTable_Update()
				end
			end,
		}
	end
end
