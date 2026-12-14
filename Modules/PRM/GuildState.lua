if select(2, ...).AbortLoadForMigration then return end
--[[
	CDKP-034 (AD-40 §4.2): guild state lifecycle. Tri-state readiness (5 s after the last PLAYER_ENTERING_WORLD),
	login restore of the saved mode, live unlock on join and the (possibly delayed) switch after losing the guild.
	Forced fallbacks and the login restore never write the saved mode or team (R40-2). Session state only.
--]]

local _, core = ...
local CommDKP = core.CommDKP
local PRM = CommDKP.PRM
local L = core.L

local GS = {}
PRM.GuildState = GS

GS.pewAt, GS.decided, GS.last = nil, false, nil     -- session only
GS.READY_SECONDS, GS.CONFIRM_SECONDS = 5, 2
local EVALUATE_DELAY = GS.READY_SECONDS + 0.05
local INIT_TRIES = 30

local function Evaluate()
	GS:Evaluate()
end

-- "guilded" | "unguilded" | "unknown" (UX §2.17.2 ruling 7)
function GS:State()
	if IsInGuild() then return "guilded" end
	local identityReady = core.GuildStateReady
	if identityReady and self.pewAt and (GetTime() - self.pewAt) >= self.READY_SECONDS and not self.loading then
		return "unguilded"
	end
	return "unknown"
end

-- AD-40 §9A C5: once known unguilded, zoning (State() "unknown" for 5 s) does not unlock the Guild tab
function GS:IsGuildLocked()
	if core.GuildLossPending == true then return true end
	if IsInGuild() then return false end
	return self.last == "unguilded" or self:State() == "unguilded"
end

local function OfficerNow()
	return (core.GMIsOfficer or core.IsOfficer) == true
end

-- AC-34.13: a guild first joined mid-session has an empty settings bucket (only login initialises it), and the guild
-- startup that follows a join lists its teams. Same initialiser as OnInitialize; only when the team list is missing.
local function EnsureGuildSettings()
	PRM:RunGM(function()
		GS.settingsSkipped = not GetGuildInfo("player") or nil
		if GS.settingsSkipped then return end                -- name not known yet; a later roster tick retries
		local db = CommDKP:GetTable(CommDKP_DB, false)
		if db and db.teams == nil then CommDKP:InitializeCommDKPDB(db) end
	end)
end

function GS:StopPolling()
	if self.ticker then
		self.ticker:Cancel()
		self.ticker = nil
	end
end

-- BR-34.11: joining unlocks the Guild tab live. The active mode, team and session are left alone.
function GS:Joined()
	core.GuildLossPending, core.GuildLossWasOfficer = nil, nil
	self:StopPolling()
	self.last = "guilded"
	PRM.ContextBar:Refresh()
	CommDKP:UpdateGuildUIState(true)
end

-- BR-34.10 / BR-34.12: the saved mode is not overwritten, so Guild Mode returns at the next guilded login.
function GS:ShowCommunity()
	return CommDKP:SetUIMode("PRM", { persist = false, force = true })
end

function GS:ForceCommunity()
	core.GuildLossPending, core.GuildLossWasOfficer = nil, nil
	self:ShowCommunity()
	CommDKP:UpdateGuildUIState(true)
	CommDKP:Print(L["GUILDLOSTSWITCHED"] or "You are no longer in a guild. Showing Community Teams.")
end

-- 1 s poll while a switch waits for the running auction, award or raid timer to end or be cancelled
function GS.Poll()
	if IsInGuild() then
		GS:Joined()
	elseif not PRM:IsContextLocked() then
		GS:StopPolling()
		GS:ForceCommunity()
	end
end

function GS:Lost(wasOfficer)
	if PRM.uiMode == "PRM" then
		PRM.ContextBar:Refresh()                             -- only the Guild tab locks
		return
	end
	core.GuildLossWasOfficer = wasOfficer
	if not PRM:IsContextLocked() then return self:ForceCommunity() end
	core.GuildLossPending = true
	CommDKP:Print(L["GUILDLOSTPENDING"]
		or "You left your guild. Community Teams will open when the current auction or raid timer ends.")
	self:StopPolling()
	self.ticker = C_Timer.NewTicker(1, GS.Poll)
	CommDKP:UpdateGuildUIState(true)                         -- officer panes (end/cancel) and the notice
end

-- The first decision: restore the saved mode (AC-34.4, 34.11, 34.12, 34.16)
function GS:Restore(state)
	local entry = PRM.ContextBar:Entry()
	if state == "unguilded" then
		self:ShowCommunity()
	elseif entry and entry.mode == "PRM" then
		CommDKP:SetUIMode("PRM", { persist = false })        -- entry.active, or the empty state
	end
end

function GS:Evaluate()
	if not core.Initialized then
		self.tries = self.tries or 0
		if not self.retrying and self.tries < INIT_TRIES then
			self.tries, self.retrying = self.tries + 1, true
			C_Timer.After(1, function()
				GS.retrying = nil
				GS:Evaluate()
			end)
		end
		return
	end
	local state = self:State()
	if state == "unknown" then return end                    -- no lock, no switch, no write
	if state == "guilded" then EnsureGuildSettings() end
	local wasOfficer = self.officerAtEvent
	if wasOfficer == nil then wasOfficer = OfficerNow() end
	self.officerAtEvent = nil
	local before = self.last
	self.last = state                                        -- recorded first: the handlers below fire UI refreshes
	if not self.decided then
		self.decided = true
		self:Restore(state)
	elseif state ~= before then
		if state == "guilded" then self:Joined() else self:Lost(wasOfficer) end
	end
end

-- captured before the ~1 s guild UI refresh resolves IsOfficer to false; a loss is confirmed after 2 s
local function ConfirmLater()
	if GS.officerAtEvent == nil then GS.officerAtEvent = OfficerNow() end
	C_Timer.After(GS.CONFIRM_SECONDS, Evaluate)
end

local handlers = {
	PLAYER_ENTERING_WORLD = function()
		GS.pewAt = GetTime()                                 -- every PEW restarts the readiness window
		C_Timer.After(EVALUATE_DELAY, Evaluate)
	end,
	LOADING_SCREEN_ENABLED = function()
		GS.loading = true
	end,
	LOADING_SCREEN_DISABLED = function()
		GS.loading = false
		C_Timer.After(EVALUATE_DELAY, Evaluate)              -- a screen that outlasted the PEW timer still decides
	end,
	PLAYER_GUILD_UPDATE = function(unit)
		if unit ~= nil and unit ~= "player" then return end
		ConfirmLater()
	end,
	-- AD-40 §9A C4: only a join is evaluated at once; a loss always waits for the confirmation window
	GUILD_ROSTER_UPDATE = function()
		if not IsInGuild() then
			if GS.last == "guilded" then ConfirmLater() end
		elseif GS.last ~= "guilded" then
			GS:Evaluate()
		elseif GS.settingsSkipped then
			EnsureGuildSettings()
		end
	end,
}

local events = CreateFrame("Frame")
for event in pairs(handlers) do events:RegisterEvent(event) end
events:SetScript("OnEvent", function(_, event, ...) handlers[event](...) end)
GS.Frame = events
