if select(2, ...).AbortLoadForMigration then return end
--[[
	CDKP-034 (AD-40 §7.1, §7.2): commit gating. Every DKP change goes through CommDKP:GateCommit: Guild commits are
	refused after leaving the guild, Community Team commits follow PRM:AwardGate (re-checked when the confirmation is
	accepted), and automated bonuses are held and announced rather than dropped. Session state only.
	One confirmation is on screen at a time; others wait their turn so no held bonus is overwritten.
--]]

local _, core = ...
local CommDKP = core.CommDKP
local PRM = CommDKP.PRM
local L = core.L

local Gate = {}
PRM.Gate = Gate

Gate.autoAck = {}                    -- [teamId] = true: automated bonuses confirmed for this raid session

local POPUP = "CDKP_PRM_GATE"

local active                         -- the request whose confirmation is on screen
local queue = {}                     -- requests waiting for the screen
local combatHeld = {}                -- automated requests waiting for combat to end

local function TeamName(teamId)
	local team = PRM:ResolveTeam(teamId)
	local name = team and team.meta and team.meta.name
	if not name then return L.PRMTEAMFALLBACK or "Community Team" end
	return CommDKP.Widgets.StripEscapes(name)           -- Widgets.lua loads after this file
end

local function PrintBlocked(req, reason)
	local why
	if reason == "role" then why = L.PRMGATEBLOCKROLE or "your role can't do this."
	elseif reason == "upgraded" then why = L.PRMGATEBLOCKV2 or "this team was upgraded by v2.0.0 and is read-only in this version."   -- AD-75 §4.2
	else why = L.PRMGATEBLOCKRO or "this team is read-only." end
	local line = (L.PRMGATEBLOCKLINE or "%s: %s Nothing was changed: %s."):format(TeamName(req.ctx.teamId), why, req.spec.describe)
	if req.spec.automated then line = (L.PRMBONUSHELD or "Bonus held: ") .. line end
	CommDKP:Print(line)
end

local function PrintNotAwarded(req)
	CommDKP:Print((L.PRMBONUSNOTAWARDED or "Bonus not awarded: %s (%s)."):format(req.spec.describe, TeamName(req.ctx.teamId)))
end

local function RefuseContext(req)
	CommDKP:Print(L.PRMCONTEXTCHANGED or "Mode or team changed; nothing was changed.")
	if req.spec.automated then PrintNotAwarded(req) end
end

local function ConfirmText(req)
	local g, name = req.gate, TeamName(req.ctx.teamId)
	local describe = req.spec.describe:gsub("^%l", string.upper)
	if g.reason == "offline" then
		return (L.PRMGATEOFFLINE or "No teammates heard. %s from your saved data for %s (Community Team)?"):format(describe, name)
	end
	local hint
	if g.reason == "behind" then
		hint = (L.PRMGATEBEHIND or "Missing %d ops. Balances may be wrong."):format(g.missing or 0)
	else
		hint = L.PRMGATESYNCING or "Still receiving updates."
	end
	return (L.PRMGATECONFIRM or "%s %s for %s (Community Team)?"):format(hint, describe, name)
end

-- The commit-time re-check: the context and the gate may both have changed while the request waited.
local function Accept(req)
	if not PRM:SameContext(req.ctx, PRM:GetActiveContext()) then
		RefuseContext(req)
		return
	end
	local g = PRM:AwardGate(req.ctx, req.spec.action)
	if g.decision == "BLOCK" then
		PrintBlocked(req, g.reason)
		return
	end
	if g.oncePerSession then PRM:AckAwardGate(req.ctx.teamId) end
	if req.spec.automated then Gate.autoAck[req.ctx.teamId] = true end
	req.spec.commit()
end

local Ask, ShowNext

-- Frees the screen. The next popup waits a frame: the client hides this one after its button handler returns.
local function Release(req)
	if active ~= req then return false end
	active = nil
	if #queue > 0 then C_Timer.After(0, ShowNext) end
	return true
end

-- AD-40 §9A C15: drops the on-screen manual confirmation owned by `owner` (its window closed, re-filled or committed).
function CommDKP:CancelGate(owner, quiet)
	local req = active
	if not (owner and req and not req.spec.automated and req.spec.owner == owner) then return false end
	Release(req)                                         -- first, so the popup's OnHide finds nothing to cancel
	StaticPopup_Hide(POPUP)
	if not quiet then
		CommDKP:Print((L.PRMGATECLOSED or "The award window was closed or changed. Nothing was changed: %s."):format(req.spec.describe))
	end
	return true
end

local function Cancel(req)
	if Release(req) and req.spec.automated then PrintNotAwarded(req) end
end

local function HoldForCombat(req)
	combatHeld[#combatHeld + 1] = req
	if req.announced then return end
	req.announced = true
	CommDKP:Print((L.PRMBONUSCOMBATHELD or "Bonus held until combat ends: %s (%s)."):format(req.spec.describe, TeamName(req.ctx.teamId)))
end

local function Show(req)
	active = req
	StaticPopupDialogs[POPUP] = {
		text = "%s",                                     -- the message is an argument, so a "%" in it is never formatted
		button1 = YES,
		button2 = NO,
		timeout = 0,
		whileDead = true,
		hideOnEscape = true,
		preferredIndex = 3,
		OnAccept = function()
			if Release(req) then Accept(req) end
		end,
		OnCancel = function() Cancel(req) end,
		OnHide = function(dialog)                        -- closed without either button: counts as No
			if not (dialog and dialog.IsShown and dialog:IsShown()) then Cancel(req) end
		end,
	}
	local msg = ConfirmText(req)
	local shown
	if CommDKP.ShowPopupOverFloaters then
		shown = CommDKP:ShowPopupOverFloaters(POPUP, req.spec.owner, msg)
	else
		shown = StaticPopup_Show(POPUP, msg)
	end
	if not shown and Release(req) then                   -- popup suppressed by the client: never wedge, never silent
		if req.spec.automated then PrintNotAwarded(req)
		else CommDKP:Print((L.PRMPOPUPFAILED or "The confirmation could not be shown. Nothing was changed: %s."):format(req.spec.describe)) end
	end
	return shown ~= nil
end

-- "asking", or "refused" if the client would not show the confirmation.
function Ask(req)
	if req.spec.automated then
		if InCombatLockdown() then
			HoldForCombat(req)
			return "asking"
		end
		if active then
			queue[#queue + 1] = req
			return "asking"
		end
	elseif active then
		-- A newer manual request replaces an unanswered manual one; a bonus on screen goes back in line.
		local old = active
		active = nil
		if old.spec.automated then table.insert(queue, 1, old) end
		StaticPopup_Hide(POPUP)
		if not old.spec.automated then
			CommDKP:Print((L.PRMGATEREPLACED or "Replaced by a newer request. Nothing was changed: %s."):format(old.spec.describe))
		end
	end
	return Show(req) and "asking" or "refused"
end

function ShowNext()
	if active then return end
	local req = table.remove(queue, 1)
	if not req then return end
	if not PRM:SameContext(req.ctx, PRM:GetActiveContext()) then
		RefuseContext(req)
	elseif Gate.autoAck[req.ctx.teamId] then             -- only automated requests are ever queued
		Accept(req)
	else
		local g = PRM:AwardGate(req.ctx, req.spec.action)
		if g.decision == "BLOCK" then
			PrintBlocked(req, g.reason)
		elseif g.decision == "CONFIRM" then
			req.gate = g
			Ask(req)
			if active then return end
		else
			req.spec.commit()                            -- nothing left to confirm, so nothing is acknowledged
		end
	end
	if not active and #queue > 0 then C_Timer.After(0, ShowNext) end
end

-- Guild-context commits after leaving the guild are refused (§2.17.2 ruling 9). PRM commits are never affected.
function CommDKP:GuildCommitAllowed()
	if PRM:IsPRMContext(PRM:GetExecContext()) then return true end
	return IsInGuild() == true
end

-- AD-42 §7.1 (BR-36.10): names the team a confirmation acts on. Guild context: text unchanged. Community Team
-- context: "<stem> in <Team> (Community Team)<p>", where <p> is the text's own final ?, . or ! ("?" if it had none).
-- popup = true doubles every "%" in the team name, for StaticPopupDialogs.text, which is a format string.
function CommDKP:NameTeamInConfirm(text, ctx, popup)
	ctx = ctx or PRM:GetActiveContext()
	if not PRM:IsPRMContext(ctx) then return text end
	local name = TeamName(ctx.teamId)
	if popup then name = name:gsub("%%", "%%%%") end
	local stem, mark = text, text:sub(-1)
	if mark == "?" or mark == "." or mark == "!" then stem = text:sub(1, -2)
	else mark = "?" end
	return stem .. (L.CONFIRM_TEAMSUFFIX or" in %s (Community Team)"):format(name) .. mark
end

-- AD-42 §2.6 (BR-36.6): while teams claim the raid, automated bonuses are credited only in the claimed one.
local function ClaimRefuses(spec, ctx)
	if not (spec.automated and PRM.Raid and IsInGroup()) then return false end
	local ok, label = PRM.Raid:MayCredit(ctx)
	if ok then return false end
	if PRM.Raid:Current().state == "contested" then          -- by state: a team may itself be named "contested"
		CommDKP:Print((L.RAIDCREDIT_CONTESTED or "Bonus not awarded: %s. Teams contest this raid."):format(spec.describe))
	else
		CommDKP:Print((L.RAIDCREDIT_HELD or "Bonus not awarded: %s. This raid is run as %s."):format(spec.describe, label))
	end
	return true
end

-- spec = { action = PRM.ACTIONS.*, describe = "award [item] to Mira for 40 DKP", commit = fn, automated = bool,
-- owner = window to refocus after the popup (optional) }. Returns "done" | "refused" | "asking".
function CommDKP:GateCommit(spec)
	local ctx = PRM:GetActiveContext()
	if not PRM:IsPRMContext(PRM:GetExecContext()) then ctx = PRM:GetExecContext() end   -- D-38.15: work under RunGM gates as Guild
	if ClaimRefuses(spec, ctx) then return "refused" end
	if not PRM:IsPRMContext(ctx) then
		if not CommDKP:GuildCommitAllowed() then
			CommDKP:Print((L.GUILDLEFTREFUSED or "You are no longer in a guild. Guild DKP was not changed: %s."):format(spec.describe))
			return "refused"
		end
		spec.commit()
		return "done"
	end

	local g = PRM:AwardGate(ctx, spec.action)
	local req = { spec = spec, ctx = ctx, gate = g }
	if g.decision == "BLOCK" then
		PrintBlocked(req, g.reason)
		return "refused"
	end
	if g.decision == "ALLOW" or (spec.automated and Gate.autoAck[ctx.teamId]) then
		if not spec.automated then CommDKP:CancelGate(spec.owner, true) end   -- supersedes an unanswered confirmation
		spec.commit()
		return "done"
	end
	return Ask(req)
end

local frame = CreateFrame("Frame")
frame:RegisterEvent("PLAYER_REGEN_ENABLED")
frame:RegisterEvent("GROUP_ROSTER_UPDATE")
frame:SetScript("OnEvent", function(_, event)
	if event == "GROUP_ROSTER_UPDATE" then
		-- Leaving the group ends the raid session, and with it the acknowledgement (as in Trust.lua).
		if not IsInGroup() then
			for teamId in pairs(Gate.autoAck) do Gate.autoAck[teamId] = nil end
		end
		return
	end
	if #combatHeld == 0 then return end
	local held = combatHeld
	combatHeld = {}
	for _, req in ipairs(held) do queue[#queue + 1] = req end
	ShowNext()
end)
