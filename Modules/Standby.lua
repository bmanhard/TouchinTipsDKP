if select(2, ...).AbortLoadForMigration then return end
local _, core = ...;
local _G = _G;
local CommDKP = core.CommDKP;
local L = core.L;

local function CMD_Handler(...)
	local _, cmd = string.split(" ", ..., 2)

	if tonumber(cmd) then
		cmd = tonumber(cmd) -- converts it to a number if it's a valid numeric string
	end

	return cmd;
end

------------------------------------------------
-- CDKP-037 (AD-43 §7A, BR-37.6): Community Team standby opt-in. Only the raid leader with standby.edit runs it;
-- the wipe and every add are synced STANDBY ops. Guild Mode keeps the bodies of the two functions below.
------------------------------------------------
local OPTIN_SECONDS = 120
local ANNOUNCE_RETRIES = 30
local TEAM_BEGIN = " has been killed. Whisper me !standby (or !standby First Last) to be placed on standby. Opt in will expire in 120 seconds."

local teamOptIn;		-- { ctx } of the open team opt-in; session memory only

-- D-38.15 (AD-42 §16.2 R-1): read by CommDKP:TeamChatOwned.
function CommDKP:TeamOptInOpen() return teamOptIn ~= nil end

local function InTeamContext()
	local PRM = CommDKP.PRM
	return PRM ~= nil and PRM:IsPRMContext(PRM:GetExecContext())
end

local function TeamEligible()
	return CommDKP:CheckRaidLeader() and CommDKP:CanManage("standby.edit")
end

local function PrintRosterFail(why)
	CommDKP:Print((L["ROSTER_FAIL"] or "That roster change could not be made: %s."):format(tostring(why)))
end

local function Settle(teamId)
	if CommDKP.PRM.Ops:IsPending(teamId) then CommDKP.PRM.Ops:MaterializeNow(teamId) end
end

-- BOSS_KILL can arrive while chat is still locked, and SendChat drops the line then: wait for it to open.
local function AnnounceWhenOpen(record, msg, retries)
	if teamOptIn ~= record then return end			-- superseded by a newer boss kill
	if not CommDKP:IsMessagingRestricted() then
		CommDKP:SendChat(msg, "RAID")
	elseif retries < ANNOUNCE_RETRIES then
		C_Timer.After(1, CommDKP.PRM:CaptureContext(function() AnnounceWhenOpen(record, msg, retries + 1) end))
	else
		CommDKP:Print(L["CHATLOCKED"])
	end
end

local function TeamClose(bossName)
	if not TeamEligible() then return end
	CommDKP:SendChat(L["STANDBYOPTINEND"]..bossName, "RAID")
	if core.DB.DKPBonus.AutoIncStandby then
		CommDKP:AutoAward(2, core.DB.DKPBonus.BossKillBonus, core.DB.bossargs.CurrentRaidZone..": "..core.DB.bossargs.LastKilledBoss)
	end
end

local function TeamAnnounce(bossName)
	if not TeamEligible() then return end
	local PRM = CommDKP.PRM
	local ctx = PRM:GetExecContext()

	local op, why, ops = PRM.Ops:Append(ctx.teamId, "STANDBY", { list = {} })		-- the synced wipe
	if not op then
		PrintRosterFail(why)
		return										-- not recorded: no opt-in
	end
	for _, built in ipairs(ops or { op }) do PRM.Wire:Send(ctx.teamId, "OP", built) end
	Settle(ctx.teamId)
	if PRM:SameContext(PRM:GetActiveContext(), ctx) and CommDKP.FilterDKPTable then
		CommDKP:FilterDKPTable(core.currentSort, "reset")
	end

	local record = { ctx = ctx }
	teamOptIn = record
	core.StandbyActive = true
	C_Timer.After(OPTIN_SECONDS, function()
		if teamOptIn ~= record then return end
		teamOptIn = nil								-- closed even if the team context can no longer be entered
		core.StandbyActive = false
		PRM:WithContext(record.ctx, TeamClose, bossName)
	end)
	AnnounceWhenOpen(record, bossName..(L["STANDBYOPTINBEGIN_TEAM"] or TEAM_BEGIN), 0)
end

-- Runs in the opt-in's team context. Names match the team's active roster only (no guild roster lookup).
local function TeamWhisper(text, sender)
	if type(sender) ~= "string" or string.find(text, "!standby") ~= 1 or not TeamEligible() then return end
	local PRM = CommDKP.PRM
	local teamId = PRM:GetExecContext().teamId

	local arg = strtrim(tostring(CMD_Handler(text)))
	local named = arg ~= "nil" and arg ~= ""
	local target = PRM.Store.CanonicalName(named and arg or sender)

	Settle(teamId)
	local rowName
	if target then
		local want = target:lower()
		for _, row in ipairs(CommDKP:GetTable(CommDKP_DKPTable, true)) do
			if type(row.player) == "string" and row.player:lower() == want then
				rowName = row.player
				break
			end
		end
	end

	local resp;
	if not rowName then
		resp = named and "STANDBYWHISPERRESP3" or "STANDBYWHISPERRESP6"
	else
		local ok, why = PRM.Roster:SetStandby(teamId, { rowName }, true)
		if not ok then
			-- a refused append is already reported by PRM.Roster; report its earlier refusals here
			if why == "no_team" or why == "not_allowed" or why == "readonly" then PrintRosterFail(why) end
			return
		end
		if why == "same" then
			resp = named and "STANDBYWHISPERRESP2" or "STANDBYWHISPERRESP5"
		else
			resp = named and "STANDBYWHISPERRESP1" or "STANDBYWHISPERRESP4"
		end
	end

	local response = "TouchinTips DKP: "..(named and (rowName or arg).." " or "")..L[resp]
	CommDKP:SendChat(response, "WHISPER", nil, CommDKP:NormalizeName(sender) or sender)
end

-- D-38.15 (BR-38.88): closes the Guild opt-in. Always run under PRM:RunGM, whatever context is viewed.
local function GuildClose(bossName)
	core.StandbyActive = false;  -- deactivates opt in
	if CommDKP:CheckRaidLeader() then
		CommDKP:SendGuildChat(L["STANDBYOPTINEND"]..bossName, CommDKP.PRM.GM_CTX) -- only raid leader announces
		if core.DB.DKPBonus.AutoIncStandby then
			CommDKP:AutoAward(2, core.DB.DKPBonus.BossKillBonus, core.DB.bossargs.CurrentRaidZone..": "..core.DB.bossargs.LastKilledBoss)
		end
	end
end

function CommDKP_Standby_Announce(bossName)
	if InTeamContext() then return TeamAnnounce(bossName) end
	core.StandbyActive = true; -- activates opt in
	table.wipe(CommDKP:GetTable(CommDKP_Standby, true));
	if CommDKP:CheckRaidLeader() then
		CommDKP:SendGuildChat(bossName..L["STANDBYOPTINBEGIN"], CommDKP.PRM.GM_CTX) -- only raid leader announces
	end
	C_Timer.After(120, function() CommDKP.PRM:RunGM(GuildClose, bossName) end)
end

-- AD-15.4(a): registered once at file scope (was re-registered on every handler call).
ChatFrame_AddMessageEventFilter("CHAT_MSG_WHISPER_INFORM", function(self, event, msg, ...)		-- suppresses outgoing whisper responses to limit spam
	if issecretvalue and issecretvalue(msg) then return false end
	if core.StandbyActive and core.DB and core.DB.defaults.SuppressTells then
		if type(msg) == "string" and (strfind(msg, "TouchinTips DKP: ", 1, true) == 1 or strfind(msg, "CommunityDKP: ", 1, true) == 1) then
			return true
		end
	end
end)

function CommDKP_Standby_Handler(text, ...)
	local name = ...;
	if issecretvalue and (issecretvalue(text) or (name ~= nil and issecretvalue(name))) then return end  -- AD-15.4
	if type(text) ~= "string" then return end
	if teamOptIn then return CommDKP.PRM:WithContext(teamOptIn.ctx, TeamWhisper, text, name) end  -- AD-43 §7A
	if InTeamContext() then return end
	local cmd;
	local response = L["ERRORPROCESSING"];

	name = CommDKP:ResolveRosterName(name) or CommDKP:NormalizeName(name) or name	-- AD-15.4 / AD-9.6

	if string.find(text, "!standby") == 1 and CommDKP:CanManage("standby.edit") then
		cmd = tostring(CMD_Handler(text))

		if cmd and strtrim(cmd) ~= "nil" and strtrim(cmd) ~= "" then
			-- if it's !standby *name*
			cmd = strtrim(cmd)											-- keep the inner First/Last space
			cmd = CommDKP:ResolveRosterName(cmd) or cmd
			local search = CommDKP:Table_Search(CommDKP:GetTable(CommDKP_DKPTable, true), cmd, "player")
			local verify = CommDKP:Table_Search(CommDKP:GetTable(CommDKP_Standby, true), cmd, "player")
			if search then cmd = CommDKP:GetTable(CommDKP_DKPTable, true)[search[1][1]].player end  -- canonical casing in the reply

			if search and not verify then
				table.insert(CommDKP:GetTable(CommDKP_Standby, true), CommDKP:GetTable(CommDKP_DKPTable, true)[search[1][1]])
				response = "TouchinTips DKP: "..cmd.." "..L["STANDBYWHISPERRESP1"]
			elseif search and verify then
				response = "TouchinTips DKP: "..cmd.." "..L["STANDBYWHISPERRESP2"]
			else
				response = "TouchinTips DKP: "..cmd.." "..L["STANDBYWHISPERRESP3"];
			end
		else
			-- if it's just !standby
			local search = CommDKP:Table_Search(CommDKP:GetTable(CommDKP_DKPTable, true), name, "player")
			local verify = CommDKP:Table_Search(CommDKP:GetTable(CommDKP_Standby, true), name, "player")

			if search and not verify then
				table.insert(CommDKP:GetTable(CommDKP_Standby, true), CommDKP:GetTable(CommDKP_DKPTable, true)[search[1][1]])
				response = "TouchinTips DKP: "..L["STANDBYWHISPERRESP4"]
			elseif search and verify then
				response = "TouchinTips DKP: "..L["STANDBYWHISPERRESP5"]
			else
				response = "TouchinTips DKP: "..L["STANDBYWHISPERRESP6"];
			end
		end
		if CommDKP:CheckRaidLeader() then 						 -- only raid leader responds to add.
			CommDKP:SendChat(response, "WHISPER", nil, name)
		end
	end
end
