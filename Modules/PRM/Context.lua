if select(2, ...).AbortLoadForMigration then return end
--[[
	PRM context model and SavedVariables router (AD-37 §3).
	Loaded directly after Core.lua. Nothing here changes Guild Mode: init.lua only calls the router
	while PRM.routing is true, i.e. while the execution context is a PRM team.
--]]

local _, core = ...
local CommDKP = core.CommDKP
CommDKP.PRM = CommDKP.PRM or {}
local PRM = CommDKP.PRM

local function Frozen(ctx)
	return setmetatable(ctx, { __newindex = function() error("PRM context objects are read-only", 2) end })
end

------------------------------------------------
-- AD-37.3.1: context objects
------------------------------------------------
PRM.GM_CTX = Frozen({ mode = "GM" })
PRM._ctxCache = {}

-- Interned: the same teamId always yields the same table. nil for an invalid teamId.
function PRM:TeamContext(teamId)
	local validate = self.Store and self.Store.IsValidTeamId
	if validate then
		if not validate(teamId) then return nil end
	elseif type(teamId) ~= "string" or teamId == "" then
		return nil
	end
	local ctx = self._ctxCache[teamId]
	if not ctx then
		ctx = Frozen({ mode = "PRM", teamId = teamId })
		self._ctxCache[teamId] = ctx
	end
	return ctx
end

function PRM:IsPRMContext(ctx)
	ctx = ctx or self:GetExecContext()
	return ctx ~= nil and ctx.mode == "PRM"
end

function PRM:SameContext(a, b)
	if a == b then return true end
	if not a or not b or a.mode ~= b.mode then return false end
	return a.mode == "GM" or (a.mode == "PRM" and a.teamId == b.teamId)
end

------------------------------------------------
-- AD-37.3.2: active context (what the user views) vs execution context (what the running code uses)
------------------------------------------------
PRM._active = PRM.GM_CTX
PRM._stack = {}          -- WithContext frames; frame.ctx is the context of that scope
PRM.routing = false      -- fast field: true only while the execution context is PRM
core.UISuppressed = false

function PRM:GetActiveContext()
	return self._active
end

function PRM:GetExecContext()
	local frame = self._stack[#self._stack]
	if frame then return frame.ctx end
	return self:GetActiveContext()
end

function PRM:IsUIActiveContext()
	return self:SameContext(self:GetExecContext(), self:GetActiveContext())
end

function PRM:InPRMExec()
	return self.routing == true
end

------------------------------------------------
-- AD-37.3.3: GetTable/SetTable router
------------------------------------------------
PRM.SV_NAMES = { DKPTable="CommDKP_DKPTable", DKPHistory="CommDKP_DKPHistory", Loot="CommDKP_Loot",
	MinBids="CommDKP_MinBids", MaxBids="CommDKP_MaxBids", Standby="CommDKP_Standby", Archive="CommDKP_Archive",
	Profiles="CommDKP_Profiles", Whitelist="CommDKP_Whitelist", DB="CommDKP_DB" }
PRM.TEAM_MAT = { "DKPTable","DKPHistory","Loot","Standby","Archive","MinBids","MaxBids","Profiles" }

PRM.PASS = {}            -- "not routed": the caller falls through to the Guild Mode body

-- Short name of a SavedVariables table, by identity. Globals are read at call time because they get reassigned.
function PRM:SVNameOf(t)
	if t == nil then return nil end
	for name, global in pairs(self.SV_NAMES) do
		if _G[global] == t then return name end
	end
	return nil
end

function PRM:ResolveTeam(teamId)
	return self.Store and self.Store.GetTeam and self.Store:GetTeam(teamId) or nil
end

local function TeamIndex(teamIndex)
	if teamIndex == nil then return "0" end
	return tostring(teamIndex)
end

-- False for a corrupt or partially written team record. Nothing is repaired here (no write on read).
local function HasMat(team, name)
	if type(team.mat) == "table" and type(team.mat[name]) == "table" then return true end
	PRM:Trace("route: team has no mat table for %s", name)
	return false
end

function PRM:RouteGet(dbTable, hasTeams, teamIndex)
	local name = self:SVNameOf(dbTable)
	if not name then return self.PASS end

	local ctx = self:GetExecContext()
	local team = self:ResolveTeam(ctx.teamId)
	if not team then
		self:Trace("route: no team")
		return {}
	end

	if name == "DB" then return team.db end
	if name == "Whitelist" then return {} end          -- Guild Mode concept; never persisted for a team
	if not HasMat(team, name) then return {} end       -- AD-37 PR1 MF-2: fail closed
	if not hasTeams then return team.mat[name] end

	local idx = TeamIndex(teamIndex)
	if idx ~= "0" then
		self:Trace("route: %s has no team index %s", name, idx)
		return {}
	end
	local bucket = team.mat[name]
	if bucket["0"] == nil then bucket["0"] = {} end
	return bucket["0"]
end

function PRM:RouteSet(dbTable, hasTeams, value, teamIndex)
	local name = self:SVNameOf(dbTable)
	if not name then return self.PASS end

	local ctx = self:GetExecContext()
	local team = self:ResolveTeam(ctx.teamId)
	if not team then
		self:Trace("route: no team")
		return
	end

	if name == "DB" then
		team.db = value
		if self.Store and self.Store.AttachDefaultsProxy then self.Store:AttachDefaultsProxy(team) end
	elseif name == "Whitelist" then
		return
	elseif not HasMat(team, name) then                 -- AD-37 PR1 MF-2: fail closed
		return
	elseif not hasTeams then
		team.mat[name] = value
	else
		local idx = TeamIndex(teamIndex)
		if idx ~= "0" then
			self:Trace("route: %s has no team index %s", name, idx)
			return
		end
		team.mat[name]["0"] = value
	end
end

------------------------------------------------
-- AD-37.3.4 / 3.5
------------------------------------------------
-- The Guild Mode core.DB reference, bound once by OnInitialize.
function PRM:BindGMDB(db)
	core.GMDB = db
end

function PRM:Trace(fmt, ...)
	if CommDKP.CommTrace then CommDKP:CommTrace(fmt, ...) end
end

------------------------------------------------
-- AD-37.4.1 / 4.2: scoped execution
------------------------------------------------
-- true, or false + reason ("invalid_ctx" | "store_readonly" | "no_team")
function PRM:ValidateContext(ctx)
	if ctx == self.GM_CTX then return true end
	if type(ctx) ~= "table" or ctx.mode ~= "PRM" then return false, "invalid_ctx" end
	if not self.Store then return false, "no_team" end
	if self.Store.readOnly then return false, "store_readonly" end
	if not self:ResolveTeam(ctx.teamId) then return false, "no_team" end
	return true
end

-- core.IsOfficer for a team context. CanManage arrives with Roles.lua (31C-1); until then nobody is an officer.
function PRM:DeriveIsOfficer(ctx)
	return CommDKP.CanManage and CommDKP:CanManage("any.officer", nil, ctx) or false
end

-- Points routing, core.DB and core.IsOfficer at ctx. Everything that can fail is read before the first write.
function PRM:_Apply(ctx)
	if self:IsPRMContext(ctx) then
		local db = self:ResolveTeam(ctx.teamId).db
		local officer = self:DeriveIsOfficer(ctx)          -- may legitimately be false: no "a and b or c" here
		self.routing, core.DB, core.IsOfficer = true, db, officer
	else
		self.routing = false
		if core.GMDB ~= nil then core.DB = core.GMDB end   -- nil before OnInitialize: leave core.DB as is
		core.IsOfficer = core.GMIsOfficer
	end
end

local function Pack(...)
	return { n = select("#", ...), ... }                   -- explicit n keeps nil holes
end

-- Same shape as comm.lua's SendData handler: the rethrown error keeps the failing frame.
local function WithStack(e)
	return (debugstack and (tostring(e) .. "\n" .. debugstack(2))) or e
end

-- Runs fn(...) with ctx as the execution context. A context that fails validation does NOT run fn.
function PRM:WithContext(ctx, fn, ...)
	local cur = self:GetExecContext()
	if self:SameContext(ctx, cur) then return fn(...) end  -- same context: no pcall, no swap
	local ok, why = self:ValidateContext(ctx)
	if not ok then self:Trace("WithContext refused (%s)", tostring(why)); return end

	local frame = { ctx = ctx, db = core.DB, sup = core.UISuppressed, wt = core.WorkingTable, routing = self.routing }
	if not self:IsPRMContext(cur) then core.GMIsOfficer = core.IsOfficer end   -- leaving GM: snapshot GM value
	self:_Apply(ctx)
	self._stack[#self._stack + 1] = frame

	local args = Pack(...)
	local res = Pack(xpcall(function()
		core.UISuppressed = not self:SameContext(ctx, self:GetActiveContext())
		-- ctx's own working table: scoped work must never edit the other context's rows
		if core.DB ~= nil then core.WorkingTable = CommDKP:GetTable(CommDKP_DKPTable, true) end
		return fn(unpack(args, 1, args.n))
	end, WithStack))

	-- pop (success and error)
	if not self:IsPRMContext(ctx) then core.GMIsOfficer = core.IsOfficer end   -- GM work may have refreshed it
	self._stack[#self._stack] = nil
	self.routing, core.DB, core.UISuppressed, core.WorkingTable = frame.routing, frame.db, frame.sup, frame.wt
	if self:IsPRMContext(cur) then
		core.IsOfficer = self:DeriveIsOfficer(cur)
	else
		core.IsOfficer = core.GMIsOfficer
	end

	if not res[1] then error(res[2], 0) end                -- rethrow AFTER restore
	return unpack(res, 2, res.n)
end

-- GM-only entry points
function PRM:RunGM(fn, ...)
	return self:WithContext(self.GM_CTX, fn, ...)
end

-- Async continuations (B-9): the returned function runs under the context that was executing when it was captured.
function PRM:CaptureContext(fn)
	local ctx = self:GetExecContext()
	return function(...) return self:WithContext(ctx, fn, ...) end
end

------------------------------------------------
-- AD-37.4.4: dirty marks (redraws owed to the active context)
------------------------------------------------
PRM._dirty = {}

local FLUSH_ORDER = {
	{ "FilterDKPTable", function() CommDKP:FilterDKPTable(core.currentSort, "reset") end },
	{ "DKPTable_Update", function() CommDKP:DKPTable_Update() end },
	{ "DKPHistory_Update", function() CommDKP:DKPHistory_Update(true) end },
	{ "LootHistory_Update", function() CommDKP:LootHistory_Update(core.L["NOFILTER"]) end },
	{ "ClassGraph_Update", function() CommDKP:ClassGraph_Update() end },
	{ "RefreshPriceTable", function() CommDKP:RefreshPriceTable(true) end },
	{ "StatusVerify_Update", function() CommDKP:StatusVerify_Update() end },
	{ "QueueRosterRedraw", function() CommDKP:QueueRosterRedraw() end },
	{ "ZeroSumBank_Update", function() CommDKP:ZeroSumBank_Update() end },
	{ "RefreshOptionsUI", function() CommDKP:RefreshOptionsUI() end },
}

-- A UI error is reported but never interrupts the caller.
local function Protected(fn)
	xpcall(fn, geterrorhandler())
end

function PRM:MarkDirty(name)
	self._dirty[name] = true
end

function PRM:FlushDirty()
	if core.UISuppressed then return end                   -- keep the marks for later
	local dirty = self._dirty
	self._dirty = {}
	for _, entry in ipairs(FLUSH_ORDER) do
		if dirty[entry[1]] and CommDKP[entry[1]] then Protected(entry[2]) end
	end
end

------------------------------------------------
-- AD-37.4.3 / 4.4: switching the active context
------------------------------------------------
function PRM:IsContextLocked()
	return core.BidInProgress == true
		or (core.AwardConfirm ~= nil and core.AwardConfirm:IsShown() == true)
		or core.RaidInProgress == true or core.RaidInPause == true
end

local function IsKnownContext(self, ctx)
	if ctx == self.GM_CTX then return true end
	return type(ctx) == "table" and ctx.mode == "PRM" and self._ctxCache[ctx.teamId] == ctx
end

-- ok, reason. Every check runs before any mutation. opts.persist is read; false = do not write entry.mode/active.
function PRM:SwitchContext(newCtx, opts)
	if not IsKnownContext(self, newCtx) then return false, "invalid_ctx" end
	local active = self:GetActiveContext()
	if self:SameContext(newCtx, active) then return true, "same" end
	if not core.Initialized or core.GMDB == nil then return false, "not_ready" end
	if #self._stack > 0 then return false, "busy" end
	if self:IsContextLocked() then return false, "locked" end
	local ok, why = self:ValidateContext(newCtx)
	if not ok then return false, why end

	local toPRM = self:IsPRMContext(newCtx)
	local Store = self.Store
	local me = Store and Store.GetMyCharKey and Store:GetMyCharKey()
	local entry = me and Store.GetCharEntry and Store:GetCharEntry(me)
	if toPRM then
		if not me then return false, "not_ready" end
		if not (entry and entry.member and entry.member[newCtx.teamId]) then return false, "not_member" end
	end

	if not self:IsPRMContext(active) then core.GMIsOfficer = core.IsOfficer end
	self:_Apply(newCtx)
	self._active = newCtx
	if entry and not (opts and opts.persist == false) then  -- AD-40 R40-2: fallbacks and login restore never persist
		entry.mode = newCtx.mode
		if toPRM then entry.active = newCtx.teamId end     -- GM keeps "active" as the last PRM team
	end

	-- The switch is committed; a UI error must not leave it half done.
	Protected(function() CommDKP:ApplyChatEventRegistrations() end)
	Protected(function() CommDKP:SetCurrentTeam(toPRM and "0" or CommDKP:GetCurrentTeamIndex(), { noTalentSend = true }) end)
	Protected(function() CommDKP:RefreshRoleGatedUI() end)
	Protected(function() self:FlushDirty() end)
	return true
end

function CommDKP:SwitchContext(newCtx, opts)
	return PRM:SwitchContext(newCtx, opts)
end

-- Re-applies role gating after a context switch (B-8).
function CommDKP:RefreshRoleGatedUI()
	if CommDKP.UpdateGuildUIState then CommDKP:UpdateGuildUIState(true) end   -- tab gating; calls CheckOfficer
	if CommDKP.RefreshOptionsUI then CommDKP:RefreshOptionsUI() end
end

------------------------------------------------
-- AD-37.7.3: UI suppression (§2.10)
------------------------------------------------
PRM.UI_REFRESHERS = { "FilterDKPTable", "DKPTable_Update", "DKPHistory_Update", "LootHistory_Update", "ClassGraph_Update",
	"RefreshPriceTable", "StatusVerify_Update", "QueueRosterRedraw", "ZeroSumBank_Update", "RefreshOptionsUI" }

-- AD-38 §7.3: redraws owed to teamId after its tables changed outside a UI handler (Materialize, receive).
function PRM:RefreshTeamUI(teamId)
	local ctx = self:TeamContext(teamId); if not ctx then return end
	for _, name in ipairs(self.UI_REFRESHERS) do self._dirty[name] = true end
	if self:SameContext(ctx, self:GetActiveContext()) and #self._stack == 0 then self:WithContext(ctx, function() self:FlushDirty() end) end
end

-- While core.UISuppressed (scoped work outside the active context), a refresher only records that a redraw is owed.
-- In Guild Mode the flag is always false and the wrapper is a transparent tail call. Idempotent.
function PRM:InstallUISuppression()
	if self._uiWrapped then return end
	self._uiWrapped = true
	for _, name in ipairs(self.UI_REFRESHERS) do
		local orig = CommDKP[name]
		if type(orig) == "function" then
			CommDKP[name] = function(addon, ...)
				if core.UISuppressed then PRM:MarkDirty(name); return end
				return orig(addon, ...)
			end
		end
	end
end

-- Installed at PLAYER_LOGIN: every addon file, and so every refresher, has loaded by then.
if CreateFrame then
	local loginFrame = CreateFrame("Frame")
	loginFrame:RegisterEvent("PLAYER_LOGIN")
	loginFrame:SetScript("OnEvent", function() PRM:InstallUISuppression() end)
end
