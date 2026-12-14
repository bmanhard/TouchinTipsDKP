if select(2, ...).AbortLoadForMigration then return end
local _, core = ...;
local _G = _G;
local CommDKP = core.CommDKP;
local L = core.L;

local awards = 0;  		-- counts the number of hourly DKP awards given
local timer = 0;
local SecondTracker = 0;
local MinuteCount = 0;
local SecondCount = 0;
local StartAwarded = false;
local StartBonus = 0;
local totalAwarded = 0;
local remote = false;			-- AD-42 §5.1: true only while ApplyRemoteRaidTimer runs; the hooks below never send then

-- AD-42 §5.1: a start, pause or stop made on this client. Community Team: one RTIMER message plus the claim.
-- Guild: the claim is recorded in session memory only (v1.0.0 wire is untouched). mirrored: driven by another client.
local function TimerHook(op, mirrored, el, aw)
	local PRM = CommDKP.PRM
	local Raid = PRM and PRM.Raid
	if not Raid then return end
	if remote or mirrored then
		if op == "stop" then
			Raid.timerTeam = nil
			if remote then		-- Community Team only: a mirrored Guild stop leaves the claim alone
				local ctx = PRM:GetExecContext()
				if PRM:IsPRMContext(ctx) then Raid:ReleaseIf(ctx.teamId) end
			end
		end
		return
	end
	local ctx = PRM:GetExecContext()
	if PRM:IsPRMContext(ctx) then
		Raid:SendTimer(op, { el = math.floor(el), aw = aw })
		if op == "start" then
			Raid:Claim(ctx.teamId)
		elseif op == "stop" then
			Raid.timerTeam = nil
			Raid:Release()
		end
	elseif op ~= "pause" then
		Raid:NoteGMClaim(CommDKP:GetPlayerName(), op)
	end
end

local function SecondsToClock(seconds)
  local seconds = tonumber(seconds)

  if seconds <= 0 then
    return "00:00:00";
  else
    hours = string.format("%02.f", math.floor(seconds/3600));
    mins = string.format("%02.f", math.floor(seconds/60 - (hours*60)));
    secs = string.format("%02.f", math.floor(seconds - hours*3600 - mins *60));
    
    if tonumber(mins) <= 0 then
    	return secs
    elseif tonumber(hours) <= 0 then
    	return mins..":"..secs
    else
    	return hours..":"..mins..":"..secs
    end
  end
end

function CommDKP:AwardPlayer(name, amount)
	local search = CommDKP:Table_Search(CommDKP:GetTable(CommDKP_DKPTable, true), name, "player")
	local path;

	if search then
		path = CommDKP:GetTable(CommDKP_DKPTable, true)[search[1][1]]
		path.dkp = path.dkp + amount
		path.lifetime_gained = path.lifetime_gained + amount;
	end
end

local function AwardRaid(amount, reason)
	if UnitAffectingCombat("player") then
		C_Timer.After(5, function() AwardRaid(amount, reason) end)
		return;
	end

	CommDKP:GateCommit{
		action = "dkp.adjust",
		automated = true,
		describe = ("%s DKP raid bonus (%s)"):format(tostring(amount), tostring(reason)),
		commit = function()
			local tempName
			local tempList = "";
			local tempList2 = "";
			local curTime = time();
			local curOfficer = CommDKP:GetPlayerName()
			if not curOfficer then return end  -- AD-10.4

			local OnlineOnly = core.DB.modes.OnlineOnly
			local limitToZone = core.DB.modes.SameZoneOnly
			local pct = tonumber(core.DB and core.DB.DKPBonus and core.DB.DKPBonus.StandbyPercentage) or 100
			if pct < 1 then pct = 1 elseif pct > 100 then pct = 100 end
			local rounding = (core.DB and core.DB.modes and core.DB.modes.rounding) or 0
			local standbyAmount = (pct == 100) and amount or CommDKP_round(amount * pct / 100, rounding)

			for i=1, 40 do
				local tempName, _rank, _subgroup, _level, _class, _fileName, zone, online = GetRaidRosterInfo(i)
				tempName = tempName and CommDKP:NormalizeName(tempName)	-- AD-15.3(a)

				if tempName then
					local search_DKP = CommDKP:Table_Search(CommDKP:GetTable(CommDKP_DKPTable, true), tempName, "player")
					local isSameZone = zone == GetRealZoneText()

					if search_DKP and (not OnlineOnly or online) and (not limitToZone or isSameZone) then
						CommDKP:AwardPlayer(tempName, amount)
						tempList = tempList..tempName..",";
					end
				end
			end

			local standbyTbl = CommDKP:GetTable(CommDKP_Standby, true)
			if #standbyTbl > 0 and core.DB.DKPBonus.IncStandby then
				local paidLookup = "," .. string.lower(tempList)
				for i=1, #standbyTbl do
					local standbyProfile = standbyTbl[i] and standbyTbl[i].player
					-- Persistent Standby roster: award non-duplicate checked-in players without removing them mid-raid.
					if standbyProfile and not strfind(paidLookup, "," .. string.lower(standbyProfile) .. ",", 1, true) then
						local isOnline = UnitIsConnected(standbyProfile) or CommDKP:IsGuildMemberOnline(standbyProfile)
						if not OnlineOnly or isOnline then
							CommDKP:AwardPlayer(standbyProfile, standbyAmount)
							if pct < 100 then
								tempList2 = tempList2..standbyProfile..",";
							else
								tempList = tempList..standbyProfile..",";
							end
						end
					end
				end
			end

			if tempList ~= "" or tempList2 ~= "" then
				if tempList ~= "" then
					local newIndex = curOfficer.."-"..curTime
					tinsert(CommDKP:GetTable(CommDKP_DKPHistory, true), 1, {players=tempList, dkp=amount, reason=reason, date=curTime, index=newIndex})

					CommDKP.Sync:SendData("CommDKPDKPDist", CommDKP:GetTable(CommDKP_DKPHistory, true)[1])

					CommDKP.Sync:SendData("CommDKPBCastMsg", L["RAIDDKPADJUSTBY"].." "..amount.." "..L["FORREASON"]..": "..reason)
					CommDKP:Print(L["RAIDDKPADJUSTBY"].." "..amount.." "..L["FORREASON"]..": "..reason)
				end

				if tempList2 ~= "" then
					local standbyTime = curTime + 1
					local standbyIndex = curOfficer.."-"..standbyTime
					tinsert(CommDKP:GetTable(CommDKP_DKPHistory, true), 1, {players=tempList2, dkp=standbyAmount, reason=reason.." (Standby)", date=standbyTime, index=standbyIndex})

					CommDKP.Sync:SendData("CommDKPDKPDist", CommDKP:GetTable(CommDKP_DKPHistory, true)[1])

					CommDKP.Sync:SendData("CommDKPBCastMsg", L["STANDBYADJUSTBY"].." "..standbyAmount.." "..L["FORREASON"]..": "..reason)
					CommDKP:Print(L["STANDBYADJUSTBY"].." "..standbyAmount.." "..L["FORREASON"]..": "..reason)
				end

				if CommDKP.ConfigTab6.history and CommDKP.ConfigTab6:IsShown() then
					CommDKP:DKPHistory_Update(true)
				end
				CommDKP:DKPTable_Update()
			end
		end,
	}
end

-- F-2 (AD-42 §5.5): in a Community Team the raid leader's bonus always reaches GateCommit, so an archived team
-- prints that it was held. Guild: unchanged, timer.run only.
local function LeaderMayCommit()
	if CommDKP:CanManage("timer.run") then return true end
	local PRM = CommDKP.PRM
	return PRM ~= nil and PRM:IsPRMContext(PRM:GetActiveContext())
end

-- nil unless the timer is running: what a sync message reports.
function CommDKP:RaidTimerState()
	if not core.RaidInProgress then return nil end
	return { el = math.floor(timer), aw = totalAwarded }
end

function CommDKP:StopRaidTimer(mirrored)
	local el, aw = timer, totalAwarded
	if CommDKP.RaidTimer then
		CommDKP.RaidTimer:SetScript("OnUpdate", nil)
	end
	core.RaidInProgress = false
	core.RaidInPause = false
	core.StandbyActive = false
	if core.DB then
		core.DB.RaidSession = { active = false, mode = "ended", updatedAt = time() }
	end
	if CommDKP.ClearCheckedInStandby then
		local bcast = (not mirrored) and CommDKP.GuildCommitAllowed and CommDKP:GuildCommitAllowed()
		CommDKP:ClearCheckedInStandby(bcast)
	end
	local rtc = CommDKP.ConfigTab2 and CommDKP.ConfigTab2.RaidTimerContainer
	if rtc then
		rtc.OutputHeader:SetText(L["RAIDENDED"]..":")
		rtc.StartTimer:SetText(L["INITRAID"])
		rtc.Output:SetText("|cff00ff00"..strsub(rtc.Output:GetText(), 11, -3).."|r")
		if CommDKP.RaidTimerPopout and CommDKP.RaidTimerPopout.Output then
			CommDKP.RaidTimerPopout.Output:SetText(rtc.Output:GetText())
		end
		rtc.PauseTimer:Hide()
		rtc.BonusHeader:SetText(L["TOTALDKPAWARD"]..":")
	end
	timer = 0;
	awards = 0;
	StartAwarded = false;
	MinuteCount = 0;
	SecondCount = 0;
	SecondTracker = 0;
	StartBonus = 0;

	if not CommDKP:GuildCommitAllowed() and core.DB.DKPBonus.GiveRaidEnd then   -- AD-40 C18: no guild, no completion bonus
		CommDKP:Print((L.GUILDLEFTREFUSED or "You are no longer in a guild. Guild DKP was not changed: %s."):format(tostring(core.DB.DKPBonus.CompletionBonus).." DKP completion bonus"))
		totalAwarded = 0;
	elseif IsInRaid() and CommDKP:CheckRaidLeader() and LeaderMayCommit() then
		if core.DB.DKPBonus.GiveRaidEnd then -- Award Raid Completion Bonus
			AwardRaid(core.DB.DKPBonus.CompletionBonus, L["RAIDCOMPLETIONBONUS"])
			totalAwarded = totalAwarded + tonumber(core.DB.DKPBonus.CompletionBonus);
			CommDKP.ConfigTab2.RaidTimerContainer.Bonus:SetText("|cff00ff00"..totalAwarded.."|r")
		end
		totalAwarded = 0;
	elseif IsInRaid() and CommDKP:CanManage("timer.run") then
		if core.DB.DKPBonus.GiveRaidEnd then
			totalAwarded = totalAwarded + tonumber(core.DB.DKPBonus.CompletionBonus);
			CommDKP.ConfigTab2.RaidTimerContainer.Bonus:SetText("|cff00ff00"..totalAwarded.."|r")
		end
		totalAwarded = 0;
	end
	TimerHook("stop", mirrored, el, aw)		-- after the completion bonus: it is judged while the claim stands
end

function CommDKP:StartRaidTimer(pause, syncTimer, syncSecondCount, syncMinuteCount, syncAward, mirrored)
	local increment;
	
	local rtc = CommDKP.ConfigTab2 and CommDKP.ConfigTab2.RaidTimerContainer
	CommDKP.RaidTimer = CommDKP.RaidTimer or CreateFrame("StatusBar", nil, UIParent)
	if not syncTimer then
		if not pause then -- pause == false
			if rtc then
				rtc.StartTimer:SetText(L["ENDRAID"])
				rtc.OutputHeader:SetText(L["TIMEELAPSED"]..":")
				rtc.OutputHeader:Show()
				if core.DB.DKPBonus.GiveRaidStart and not StartAwarded then
					totalAwarded = totalAwarded + tonumber(core.DB.DKPBonus.OnTimeBonus)
					rtc.Bonus:SetText("|cff00ff00"..totalAwarded.."|r")
				else
					if totalAwarded == 0 then
						rtc.Bonus:SetText("|cffff0000"..totalAwarded.."|r")
					else
						rtc.Bonus:SetText("|cff00ff00"..totalAwarded.."|r")
					end
				end
				rtc.BonusHeader:SetText(L["BONUSAWARDED"]..":")
				rtc.BonusHeader:Show()
				rtc.PauseTimer:Show()
			end
			increment = core.DB.modes.increment;
			core.RaidInProgress = true
			core.RaidInPause = false
			core.StandbyActive = true
			if core.DB then
				core.DB.RaidSession = { active = true, mode = "dkp", updatedAt = time() }
			end
			if not mirrored then
				local canLead = (CommDKP.IsDesignatedDKPLogger and CommDKP:IsDesignatedDKPLogger()) or CommDKP:CheckRaidLeader()
				if CommDKP.CheckInCurrentRaidToStandby then
					CommDKP:CheckInCurrentRaidToStandby(canLead and "force" or false)
				end
				if canLead and IsInGuild() and CommDKP.SendGuildChat then
					CommDKP:SendGuildChat("TouchinTips DKP: Main 20-Man DKP raid started! Current raid checked in; bench players whisper !standby (or type !standby in /g) to check in for +10 DKP per boss kill.", CommDKP.PRM and CommDKP.PRM.GM_CTX)
				end
			end
			if CommDKP.RefreshCheckedInUI then
				CommDKP:RefreshCheckedInUI()
			end
		else -- pause == true
			CommDKP.RaidTimer:SetScript("OnUpdate", nil)
			if rtc then
				rtc.StartTimer:SetText(L["CONTINUERAID"])
				rtc.OutputHeader:SetText(L["RAIDPAUSED"]..":")
				rtc.PauseTimer:Hide()
				rtc.Output:SetText("|cffff0000"..strsub(rtc.Output:GetText(), 11, -3).."|r")
				if CommDKP.RaidTimerPopout and CommDKP.RaidTimerPopout.Output then
					CommDKP.RaidTimerPopout.Output:SetText(rtc.Output:GetText())
				end
			end
			core.RaidInProgress = false
			core.RaidInPause = true
			if core.DB then
				core.DB.RaidSession = { active = false, paused = true, mode = "dkp", updatedAt = time() }
			end
			TimerHook("pause", mirrored, timer, totalAwarded)
			return;
		end
		TimerHook("start", mirrored, timer, totalAwarded)		-- before the on-time bonus: the claim covers it
		if IsInRaid() and CommDKP:CheckRaidLeader() and not pause and LeaderMayCommit() then
			if not StartAwarded and core.DB.DKPBonus.GiveRaidStart then -- Award On Time Bonus
				AwardRaid(core.DB.DKPBonus.OnTimeBonus, L["ONTIMEBONUS"])
				StartBonus = core.DB.DKPBonus.OnTimeBonus;
				StartAwarded = true;
			end
		else
			if not StartAwarded and core.DB.DKPBonus.GiveRaidStart then
				StartBonus = core.DB.DKPBonus.OnTimeBonus;
				StartAwarded = true;
			end
		end
	else
		if core.RaidInProgress == false and timer == 0 and SecondCount == 0 and MinuteCount == 0 then
			timer = tonumber(syncTimer);
			SecondCount = tonumber(syncSecondCount);
			MinuteCount = tonumber(syncMinuteCount);
			totalAwarded = tonumber(syncAward) - tonumber(core.DB.DKPBonus.OnTimeBonus);

			if rtc then
				rtc.StartTimer:SetText(L["ENDRAID"])
				rtc.OutputHeader:SetText(L["TIMEELAPSED"]..":")
				rtc.OutputHeader:Show()
				if core.DB.DKPBonus.GiveRaidStart and not StartAwarded then
					totalAwarded = totalAwarded + tonumber(core.DB.DKPBonus.OnTimeBonus)
					rtc.Bonus:SetText("|cff00ff00"..totalAwarded.."|r")
				else
					rtc.Bonus:SetText("|cffff0000"..totalAwarded.."|r")
				end
				rtc.BonusHeader:SetText(L["BONUSAWARDED"]..":")
				rtc.BonusHeader:Show()
				rtc.PauseTimer:Show()
			end
			increment = core.DB.modes.increment;
			StartBonus = core.DB.DKPBonus.OnTimeBonus;
			core.RaidInProgress = true
			core.RaidInPause = false
			core.StandbyActive = true
			if core.DB then
				core.DB.RaidSession = { active = true, mode = "dkp", updatedAt = time() }
			end
			if CommDKP.RefreshCheckedInUI then
				CommDKP:RefreshCheckedInUI()
			end
			if not StartAwarded and core.DB.DKPBonus.GiveRaidStart then
				StartAwarded = true;
			end
		else
			return;
		end
	end
	
	CommDKP.RaidTimer:SetScript("OnUpdate", function(self, elapsed)
		timer = timer + elapsed
		SecondTracker = SecondTracker + elapsed

		if SecondTracker >= 1 then
			local curTicker = SecondsToClock(timer);
			local box = CommDKP.ConfigTab2 and CommDKP.ConfigTab2.RaidTimerContainer
			if box and box.Output then box.Output:SetText("|cff00ff00"..curTicker.."|r") end
			if CommDKP.RaidTimerPopout and CommDKP.RaidTimerPopout.Output then
				CommDKP.RaidTimerPopout.Output:SetText("|cff00ff00"..curTicker.."|r")
			end
			SecondTracker = 0;
			SecondCount = SecondCount + 1;
		end

		if SecondCount >= 60 then						-- counds minutes past toward interval
			SecondCount = 0;
			MinuteCount = MinuteCount + 1;
			local PRM = CommDKP.PRM                       -- BR-36.11: a Community Team sends nothing per minute
			if CommDKP:GuildCommitAllowed() and not (PRM and PRM:IsPRMContext(PRM:GetExecContext())) then  -- AD-40 C13b: no guild, no channel
				CommDKP.Sync:SendData("CommDKPRaidTime", "sync "..timer.." "..SecondCount.." "..MinuteCount.." "..totalAwarded)
			end
			--print("Minute has passed!!!!")
		end

		if MinuteCount >= increment and increment > 0 then				-- apply bonus once increment value has been met
			MinuteCount = 0;
			totalAwarded = totalAwarded + tonumber(core.DB.DKPBonus.IntervalBonus)
			CommDKP.ConfigTab2.RaidTimerContainer.BonusHeader:Show();
			CommDKP.ConfigTab2.RaidTimerContainer.Bonus:SetText("|cff00ff00"..totalAwarded.."|r");

			if IsInRaid() and CommDKP:CheckRaidLeader() and core.RaidInProgress then
				AwardRaid(core.DB.DKPBonus.IntervalBonus, L["TIMEINTERVALBONUS"])
			end
		end
	end)
end

------------------------------------------------
-- AD-42 §5.1: another officer's Community Team timer (RTIMER; Shell has checked the team and the sender)
------------------------------------------------
-- The local counters at elapsed seconds into a timer whose interval is du seconds (0: no interval bonus).
local function Seek(elapsed, du)
	local increment = math.floor(du / 60)
	timer = elapsed
	SecondTracker = 0
	SecondCount = math.floor(elapsed % 60)
	MinuteCount = increment > 0 and (math.floor(elapsed / 60) % increment) or 0
end

local function ShowClock(box)
	local clock = timer >= 1 and SecondsToClock(math.floor(timer)) or "00:00:00"
	box.Output:SetText("|cff00ff00"..clock.."|r")
	CommDKP.RaidTimerPopout.Output:SetText("|cff00ff00"..clock.."|r")
end

-- The settings a v1.0.0 "start" carries; a field that was not sent leaves the local value alone.
local function ApplySettings(box, x)
	local increment = math.floor(x.du / 60)
	box.interval:SetNumber(increment)
	core.DB.modes.increment = increment
	if x.ib then
		box.bonusvalue:SetNumber(x.ib)
		core.DB.DKPBonus.IntervalBonus = x.ib
	end
	if x.gs ~= nil then
		box.StartBonus:SetChecked(x.gs)
		core.DB.DKPBonus.GiveRaidStart = x.gs
	end
	if x.ge ~= nil then
		box.EndRaidBonus:SetChecked(x.ge)
		core.DB.DKPBonus.GiveRaidEnd = x.ge
	end
	if x.sb ~= nil then
		box.StandbyInclude:SetChecked(x.sb)
		core.DB.DKPBonus.IncStandby = x.sb
	end
end

local function ShowAwarded(box, aw)
	if not aw then return end
	totalAwarded = aw
	box.BonusHeader:Show()
	box.Bonus:SetText((aw == 0 and "|cffff0000" or "|cff00ff00")..aw.."|r")
end

local function ApplyRemote(box, x)
	if x.op == "stop" then
		Seek(x.el, x.du)
		ShowClock(box)
		CommDKP:StopRaidTimer()				-- the completion bonus stays on the raid leader's own client
		return
	end

	local elapsed = x.op == "pause" and x.el or math.max(0, GetServerTime() - x.st)
	if x.op == "sync" and core.RaidInProgress then		-- already counting: only correct real drift
		if math.abs(timer - elapsed) > 2 then
			Seek(elapsed, x.du)
			ShowClock(box)
		end
		return
	end

	ApplySettings(box, x)
	if x.op == "start" then
		local Raid = CommDKP.PRM and CommDKP.PRM.Raid
		if Raid then Raid.timerTeam = nil end		-- the sender runs this timer now
		Seek(elapsed, x.du)
		ShowClock(box)
		CommDKP:StartRaidTimer(false)				-- the raid leader's on-time bonus, as in v1.0.0
	elseif x.op == "pause" then
		Seek(elapsed, x.du)
		ShowClock(box)
		box.OutputHeader:Show()
		CommDKP:StartRaidTimer(true)
		if core.DB.DKPBonus.GiveRaidStart then StartAwarded = true end	-- a resume must not award it again
	else											-- sync: join a running timer; nothing is awarded
		Seek(0, x.du)
		core.RaidInProgress = false
		CommDKP:StartRaidTimer(nil, elapsed, elapsed % 60, 0, x.aw or 0)
		Seek(elapsed, x.du)
		core.RaidInProgress = true
		core.RaidInPause = false
		ShowClock(box)
	end
	ShowAwarded(box, x.aw)
end

-- Officers who may run the timer mirror it; everyone else ignores it, as v1.0.0 raiders do.
function CommDKP:ApplyRemoteRaidTimer(x, from)
	local box = CommDKP.ConfigTab2 and CommDKP.ConfigTab2.RaidTimerContainer
	if not (box and type(x) == "table" and CommDKP:CanManage("timer.run")) then return false end
	local was = remote
	remote = true
	local ok = xpcall(function() ApplyRemote(box, x) end, geterrorhandler())
	remote = was
	return ok
end
