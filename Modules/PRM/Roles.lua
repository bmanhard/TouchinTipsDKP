if select(2, ...).AbortLoadForMigration then return end
--[[
	PRM permissions: action enum, role x action matrix and CanManage (AD-37 §6).
	No mutable module state. In Guild Mode CanManage ignores the action and answers exactly as v1.0.0 did.
--]]

local _, core = ...
local CommDKP = core.CommDKP
CommDKP.PRM = CommDKP.PRM or {}
local PRM = CommDKP.PRM
PRM.Roles = PRM.Roles or {}
local Roles = PRM.Roles

------------------------------------------------
-- AD-37.6.1: action enum (canonical strings; constant names for readability)
------------------------------------------------
PRM.ACTIONS = {
	ROSTER_EDIT = "roster.edit", STANDBY_EDIT = "standby.edit", DKP_ADJUST = "dkp.adjust", DKP_DECAY = "dkp.decay",
	LOOT_AWARD = "loot.award", BID_RUN = "bid.run", TIMER_RUN = "timer.run", HISTORY_DELETE = "history.delete",
	PRICE_EDIT = "price.edit", SETTINGS_EDIT = "settings.edit", ROLES_EDIT = "roles.edit",
	TEAM_TRANSFER = "team.transfer", TEAM_DISSOLVE = "team.dissolve", TEAM_RENAME = "team.rename",
	ANY_OFFICER = "any.officer",      -- pseudo-action: "is an officer of the team" (context-derived core.IsOfficer)
}
local A = PRM.ACTIONS

------------------------------------------------
-- AD-37.6.2: matrix. A role that is absent from a row is denied; so is RAIDER (and a stored STANDBY).
------------------------------------------------
Roles.MATRIX = {
	[A.ROSTER_EDIT]    = { CREATOR = true, CO_LEADER = true },
	[A.STANDBY_EDIT]   = { CREATOR = true, CO_LEADER = true },
	[A.DKP_ADJUST]     = { CREATOR = true, CO_LEADER = true },
	[A.DKP_DECAY]      = { CREATOR = true, CO_LEADER = true },
	[A.LOOT_AWARD]     = { CREATOR = true, CO_LEADER = true, MASTER_LOOTER = true },
	[A.BID_RUN]        = { CREATOR = true, CO_LEADER = true, MASTER_LOOTER = true },
	[A.TIMER_RUN]      = { CREATOR = true, CO_LEADER = true, MASTER_LOOTER = true },
	[A.HISTORY_DELETE] = { CREATOR = true, CO_LEADER = true },
	[A.PRICE_EDIT]     = { CREATOR = true, CO_LEADER = true, MASTER_LOOTER = true },
	[A.SETTINGS_EDIT]  = { CREATOR = true },
	[A.ROLES_EDIT]     = { CREATOR = true },
	[A.TEAM_TRANSFER]  = { CREATOR = true },
	[A.TEAM_DISSOLVE]  = { CREATOR = true },
	[A.TEAM_RENAME]    = { CREATOR = true },
	[A.ANY_OFFICER]    = { CREATOR = true, CO_LEADER = true, MASTER_LOOTER = true },
}

------------------------------------------------
-- AD-37.6.3: pure core
------------------------------------------------
-- "CREATOR" | "CO_LEADER" | "MASTER_LOOTER" | "RAIDER". Anything unrecognised fails closed to RAIDER.
function Roles.RoleOf(team, name)
	local c = PRM.Store.CanonicalName(name)
	if not c or type(team) ~= "table" or type(team.roles) ~= "table" then return "RAIDER" end
	if team.roles.creator == c then return "CREATOR" end
	local officers = team.roles.officers
	local r = type(officers) == "table" and officers[c]
	return (r == "CO_LEADER" or r == "MASTER_LOOTER") and r or "RAIDER"
end

-- AD-38 §8.2: role of name at roles version rv (rv >= current: RoleOf). Older versions come from Trust's replay of
-- the roles chain; a version it cannot reconstruct fails closed to RAIDER.
function Roles.RoleAt(team, name, rv)
	if type(team) ~= "table" or type(team.roles) ~= "table" or type(rv) ~= "number" then return "RAIDER" end
	if rv >= team.roles.rv then return Roles.RoleOf(team, name) end
	local past = PRM.Trust and PRM.Trust.Snapshot and PRM.Trust:Snapshot(team, rv)
	if not past then return "RAIDER" end
	return Roles.RoleOf(past, name)
end

-- Unknown action: false.
function Roles.Allows(role, action)
	local row = Roles.MATRIX[action]
	return row ~= nil and row[role] == true
end

-- AD-52 D-52.2: display rank of a team role. idx: 1 Leader, 2 Officer, 3 Member.
Roles.RANK = { CREATOR = 1, CO_LEADER = 2, MASTER_LOOTER = 2, RAIDER = 3 }

-- Pure: idx, role ("CREATOR" | "CO_LEADER" | "MASTER_LOOTER" | "RAIDER"). Never errors (RoleOf fails closed).
function Roles.RankOf(team, name)
	local role = Roles.RoleOf(team, name)
	return Roles.RANK[role] or 3, role
end

------------------------------------------------
-- AD-37.6.3: glue
------------------------------------------------
-- Uses the team's current roles. A team that is not active (dissolved, frozen) is read-only.
function PRM:RoleAllows(teamId, who, action)
	if self.Store:IsTeamReadOnly(teamId) then return false end          -- AD-75 §4.2: fail closed
	local team = self:ResolveTeam(teamId)
	if not team then return false end
	if type(team.meta) ~= "table" or team.meta.state ~= "active" then return false end
	return Roles.Allows(Roles.RoleOf(team, who), action)
end

-- May who (nil: me) perform action in ctx (nil: the execution context)?
function CommDKP:CanManage(action, who, ctx)
	ctx = ctx or PRM:GetExecContext()
	if not PRM:IsPRMContext(ctx) then
		if PRM.routing then                                           -- AD-37.6.3 (PR1 MF-1): GM answer needs GM state
			return PRM:RunGM(CommDKP.CanManage, CommDKP, action, who, PRM.GM_CTX) == true
		end
		if who == nil then return core.IsOfficer == true end          -- exactly the v1.0.0 UI gate
		return CommDKP:ValidateSender(who) and true or false          -- exactly the v1.0.0 comm gate
	end
	if who == nil then
		local key = PRM.Store:GetMyCharKey()
		if not key then return false end                              -- full name not ready: deny
		local entry = PRM.Store:GetCharEntry(key)
		local membership = entry and entry.member and entry.member[ctx.teamId]
		if not membership or membership.state ~= "active" then return false end    -- left, removed or archived
		who = CommDKP:GetPlayerName()
	end
	return PRM:RoleAllows(ctx.teamId, who, action)
end

-- Guard for call sites that have no Guild Mode permission check: always false in Guild Mode.
function CommDKP:PRMDenies(action)
	return PRM.routing == true and not CommDKP:CanManage(action)
end

-- AD-52: the Rank text for player in ctx (nil: the execution context).
-- Community Team: label, idx, exactLabel   (derived live from roles; never stored)
-- Guild Mode:     CommDKP:GetGuildRank(player) verbatim (unchanged v1.0.0 behaviour)
function CommDKP:GetDisplayRank(player, ctx)
	ctx = ctx or PRM:GetExecContext()
	if not (ctx and PRM:IsPRMContext(ctx) and type(ctx.teamId) == "string") then
		return CommDKP:GetGuildRank(player)
	end
	local L = core.L or {}
	local idx, role = Roles.RankOf(PRM:ResolveTeam(ctx.teamId), player)
	local label = (idx == 1 and (L["CTEAM_ROLE_LEADER"] or "Leader"))
		or (idx == 2 and (L["CTEAM_RANK_OFFICER"] or "Officer"))
		or (L["CTEAM_RANK_MEMBER"] or "Member")
	local exact = (role == "CREATOR" and (L["CTEAM_ROLE_LEADER"] or "Leader"))
		or (role == "CO_LEADER" and (L["CTEAM_ROLE_COLEADER"] or "Co-Leader"))
		or (role == "MASTER_LOOTER" and (L["CTEAM_ROLE_ML"] or "Master Looter"))
		or (L["CTEAM_RANK_MEMBER"] or "Member")
	return label, idx, exact
end
