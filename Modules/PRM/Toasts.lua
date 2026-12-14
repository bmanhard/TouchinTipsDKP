if select(2, ...).AbortLoadForMigration then return end
--[[
	CDKP-036 (AD-42 §3): non-modal Join, Switch and Contested toasts. One toast is visible, up to three wait, and the
	rest sit in the pending tray. CDKP-037 (AD-43 §6.3, §6.4) adds the not-on-roster toast and the Review list; a click
	on their buttons is the only way an unlisted !bid bidder reaches a roster. Nothing shows in combat or lockdown (release: 3 s after it ends). While an auction,
	award, timer or bidding window is in the way, a switch offer is held instead of floating over it.
	Unprotected frames only, all anonymous. Before a Join, the only writes are this character's snooze counter and
	"never" list. Loads after ContextBar.lua, Join.lua and Raid.lua.
--]]

local _, core = ...
local CommDKP = core.CommDKP
local PRM = CommDKP.PRM
local L = core.L or {}
local W = CommDKP.Widgets
local Raid = PRM.Raid

PRM.Toasts = PRM.Toasts or {}
local Toasts = PRM.Toasts

Toasts.queue = Toasts.queue or {}            -- offers waiting for their turn (session only)
Toasts.tray = Toasts.tray or {}              -- offers the player has not answered, oldest first (session only)
Toasts.stay = Toasts.stay or {}              -- [target] = true: "Stay", until the group ends
Toasts.listeners = Toasts.listeners or {}    -- { [fn] = true }: fn("held" | "cleared" | "tray")

local WIDTH, HEIGHT, HEIGHT_WARN, HEIGHT_COMPACT = 340, 68, 82, 30
local HEIGHT_NOROSTER = 52
local TIMEOUT, UNDO_SECONDS = 20, 3
local RELEASE_SECONDS = 3
local COOLDOWN = 90                          -- between two Join toasts that appear by themselves
local QUEUE_CAP, TRAY_CAP = 3, 10
local SNOOZE_CAP, SNOOZE_SECONDS = 2, 30 * 86400
local NAME_CHARS = 28
local COMPACT_ABOVE = 5
local PICKS = 3
local LOGIN_DELAY, LOGIN_TRIES = 3, 30
local ALERT = "Interface\\DialogFrame\\UI-Dialog-Icon-AlertNew"

local autoShown = {}                         -- [teamId] = true: its Join toast already appeared by itself this login
local autoGuild = {}                         -- [teamId] = leader: asked for through guildmate auto-accept
local blockedTeams = {}                      -- [teamId] = leader blocked with "Never" this session
local lastAuto                               -- GetTime() of the last Join toast that appeared by itself
local settling = false                       -- restricted, or not yet RELEASE_SECONDS past it
local releasing                              -- generation of the pending release timer
local generation = 0
local expirySerial = 0
local polling = false
local hooked = setmetatable({}, { __mode = "k" })

local Pump, Arm, Show, Render, CheckHeld, TrayRefresh, ToggleTray, CloseReview, OnNotOnRoster

------------------------------------------------
-- State of the client
------------------------------------------------
local function Restricted()
	return (InCombatLockdown() or CommDKP:IsMessagingRestricted()) and true or false
end

local function Visible(frame)
	return frame ~= nil and frame.IsShown ~= nil and frame:IsShown() == true
end

-- AD-42 §3.6: something a switch must not interrupt.
local function IsHeld()
	return PRM:IsContextLocked() == true or core.BiddingInProgress == true
		or Visible(core.BiddingWindow) or Visible(core.BidInterface)
end

local function SwitchLike(o)
	return o.kind == "switch" or o.kind == "contested"
end

local function MyEntry(create)
	local Store = PRM.Store
	local key = Store:GetMyCharKey()
	if not key then return nil end
	if create then return Store:EnsureCharEntry(key) end          -- nil while the store is read-only
	return Store:GetCharEntry(key)
end

local function Pref(key, default)
	local entry = MyEntry()
	if not (entry and type(entry.prefs) == "table") or entry.prefs[key] == nil then return default end
	return entry.prefs[key] == true
end

local function IsActiveMember(teamId)
	local entry = MyEntry()
	local membership = entry and entry.member and entry.member[teamId]
	return membership ~= nil and membership.state == "active"
end

local function InCommunityMode()
	return PRM.uiMode == "PRM" or PRM:IsPRMContext(PRM:GetActiveContext())
end

-- AD-43 §6.5: only a viewer who may edit the team's roster is asked about unlisted bidders.
local function MayEditRoster(teamId)
	local ctx = PRM:TeamContext(teamId)
	return ctx ~= nil and CommDKP:CanManage("roster.edit", nil, ctx) == true
end

-- AD-43 §13.6: true only while the Bidding window's not-on-roster strip would show this team.
local function StripShows(teamId)
	local ctx = core.AuctionCtx
	return Visible(core.BiddingWindow) and ctx ~= nil and PRM:IsPRMContext(ctx) and ctx.teamId == teamId
		and MayEditRoster(teamId)
end

local stripHooked = setmetatable({}, { __mode = "k" })

-- A toast is held for the strip: once the window closes, every pending team is asked about again.
local function WatchStrip()
	local frame = core.BiddingWindow
	if not (frame and frame.HookScript) or stripHooked[frame] then return end
	stripHooked[frame] = true
	frame:HookScript("OnHide", function()
		local teams = {}
		for teamId in pairs(Raid.nor) do teams[#teams + 1] = teamId end
		for _, teamId in ipairs(teams) do OnNotOnRoster(teamId) end
		Pump()
	end)
end

-- The offer has nothing left to ask.
local function Satisfied(o)
	if o.kind == "join" then return IsActiveMember(o.teamId) end
	if o.kind == "notroster" then return not MayEditRoster(o.teamId) or #Raid:NotOnRoster(o.teamId) == 0 end
	if o.kind ~= "switch" then return false end
	if o.target == "gm" then return not InCommunityMode() end
	local active = PRM:GetActiveContext()
	return PRM:IsPRMContext(active) and active.teamId == o.target
end

local function KeyOf(o)
	if o.kind == "join" then return "join:" .. o.teamId end
	if o.kind == "switch" then return "switch:" .. o.target end
	if o.kind == "notroster" then return "nor:" .. o.teamId end
	return "contested:" .. table.concat(o.targets, ",")
end

------------------------------------------------
-- AD-42 §3.4: fatigue storage (RC-7), per character
------------------------------------------------
local function Snoozes(teamId)
	local entry = MyEntry()
	local s = entry and type(entry.snooze) == "table" and entry.snooze[teamId]
	if type(s) ~= "table" or type(s.n) ~= "number" or type(s.ts) ~= "number" then return 0 end
	if GetServerTime() - s.ts > SNOOZE_SECONDS then return 0 end
	return s.n
end

local function Snooze(teamId)
	local n = Snoozes(teamId)
	local entry = MyEntry(true)
	if not entry then return end
	if type(entry.snooze) ~= "table" then entry.snooze = {} end
	entry.snooze[teamId] = { n = math.min(n + 1, SNOOZE_CAP), ts = GetServerTime() }
end

local function Unsnooze(teamId)
	if PRM.Store.readOnly then return end
	local entry = MyEntry()
	if entry and type(entry.snooze) == "table" then entry.snooze[teamId] = nil end
end

function Toasts:PruneSnoozes()
	if PRM.Store.readOnly then return end
	local entry = MyEntry()
	if not (entry and type(entry.snooze) == "table") then return end
	for teamId, s in pairs(entry.snooze) do
		if type(s) ~= "table" or type(s.ts) ~= "number" or GetServerTime() - s.ts > SNOOZE_SECONDS then
			entry.snooze[teamId] = nil
		end
	end
end

local function Blocked(o)
	local entry = MyEntry()
	local never = entry and type(entry.never) == "table" and entry.never
	if not never then return false end
	return (o.by ~= nil and never[o.by] == true) or (o.c ~= nil and never[o.c] == true)
end

local function Stayed(o)
	if o.kind == "switch" then return Toasts.stay[o.target] == true end
	if o.kind ~= "contested" then return false end
	for _, target in ipairs(o.targets) do
		if not Toasts.stay[target] then return false end
	end
	return true
end

------------------------------------------------
-- Listeners, tray model (AD-42 §3.7) and Context Bar dot
------------------------------------------------
local function Notify(event)
	for fn in pairs(Toasts.listeners) do
		xpcall(function() fn(event) end, geterrorhandler())
	end
end

function Toasts:Count()
	return #self.tray
end

-- The click target over the Context Bar's dot. Built on first use; ContextBar.lua only draws the dot.
local function TrayButton(dot)
	local bar = dot.GetParent and dot:GetParent()
	if not bar then return nil end
	if not bar.TrayButton then
		local b = CreateFrame("Button", nil, bar)
		b:SetSize(16, 16)
		b:SetPoint("CENTER", dot, "CENTER", 0, 0)
		b:SetScript("OnClick", function(self) ToggleTray(self) end)
		bar.TrayButton = b
	end
	return bar.TrayButton
end

local function UpdateDot()
	local waiting = Toasts:Count() > 0
	local dot = PRM.ContextBar and PRM.ContextBar.TrayDot
	if dot then
		dot:SetShown(waiting)
		local b = TrayButton(dot)
		if b then b:SetShown(waiting) end
	end
	if CommDKP.UpdateMinimapTray then CommDKP:UpdateMinimapTray() end
end

local function TrayChanged()
	UpdateDot()
	TrayRefresh()
	Notify("tray")
end

-- Removes every entry of list that matches. true if any did.
local function Sweep(list, match)
	local removed = false
	for i = #list, 1, -1 do
		if match(list[i]) then
			table.remove(list, i)
			removed = true
		end
	end
	return removed
end

local function Untray(match)
	if Sweep(Toasts.tray, match) then TrayChanged() end
end

local function ToTray(o)
	o.remaining, o.shown = nil, nil
	if not o.invite then o.forced = nil end                      -- an officer's invite stays asked for
	Sweep(Toasts.tray, function(other) return other.key == o.key end)
	Toasts.tray[#Toasts.tray + 1] = o
	while #Toasts.tray > TRAY_CAP do table.remove(Toasts.tray, 1) end
	TrayChanged()
end

local function TrimQueue()
	while #Toasts.queue > QUEUE_CAP do ToTray(table.remove(Toasts.queue)) end
end

------------------------------------------------
-- Names (untrusted)
------------------------------------------------
local function Cut(s)
	s = W.StripEscapes(s)
	local count = 0
	for i = 1, #s do
		local b = s:byte(i)
		if b < 128 or b >= 192 then
			count = count + 1
			if count > NAME_CHARS then return s:sub(1, i - 1) .. "…", s end
		end
	end
	return s, nil
end

-- The name to show for a target, and the full name if it had to be cut.
local function TargetName(target, heard)
	if target == "gm" then return Raid:Label("gm"), nil end
	local team = PRM.Store:GetTeam(target)
	local name = team and team.meta and team.meta.name or heard
	if not name then return Raid:Label(target), nil end
	return Cut(name)
end

local function ViewingLabel()
	local active = PRM:GetActiveContext()
	if PRM:IsPRMContext(active) then return (TargetName(active.teamId)) end
	return Raid:Label("gm")
end

------------------------------------------------
-- AD-42 §3.6: held offers (the Bidding footer reads these)
------------------------------------------------
local function ClearHeld()
	if not Toasts.held then return end
	Toasts.held = nil
	Notify("cleared")
end

local function HookHide(frame)
	if not (frame and frame.HookScript) or hooked[frame] then return end
	hooked[frame] = true
	frame:HookScript("OnHide", function() C_Timer.After(0, function() CheckHeld() end) end)
end

local function SetHeld(o)
	o.remaining, o.shown, o.forced = nil, nil, nil
	Toasts.held = o                                              -- latest wins
	HookHide(core.BiddingWindow)
	HookHide(core.BidInterface)
	Notify("held")
	Arm()
end

CheckHeld = function()
	local o = Toasts.held
	if not o then return end
	if Satisfied(o) then return ClearHeld() end
	if IsHeld() then return end
	ClearHeld()
	if not Pref("switchToasts", true) then return ToTray(o) end
	Untray(function(other) return other.key == o.key end)
	table.insert(Toasts.queue, 1, o)
	Pump()
	TrimQueue()
	Arm()
end

-- nil | { label, ctx, kind }
function Toasts:HeldOffer()
	local o = self.held
	if not o then return nil end
	if o.kind == "contested" then
		return { kind = o.kind, label = L["TRAY_CONTEST_ROW"] or "Teams claim this raid" }
	end
	return { kind = o.kind, label = (TargetName(o.target)), ctx = Raid:TargetContext(o.target) }
end

------------------------------------------------
-- Actions
------------------------------------------------
local function SwitchTo(target)
	if target == "gm" then return CommDKP:SetUIMode("GM", { persist = true }) end
	return CommDKP:SetUIMode("PRM", { teamId = target, persist = true })
end

local function Forget(key)
	Sweep(Toasts.queue, function(o) return o.key == key end)
	Untray(function(o) return o.key == key end)
	if Toasts.held and Toasts.held.key == key then ClearHeld() end
end

local function TrySwitch(o)
	local ok, why = SwitchTo(o.target)
	if ok then
		Forget(o.key)
	elseif why == "locked" then
		SetHeld(o)
	else
		PRM:Trace("raid: switch refused (%s)", tostring(why))
	end
	return ok, why
end

-- ok, why
function Toasts:AcceptHeld()
	local o = self.held
	if not o then return false, "no_offer" end
	if o.kind == "contested" then
		if PRM:IsContextLocked() then return false, "locked" end
		ClearHeld()
		o.forced = true
		Show(o)
		return true
	end
	local ok, why = SwitchTo(o.target)
	if ok then
		Forget(o.key)
		if self.current and self.current.key == o.key then self:Dismiss() end
	end
	return ok, why
end

-- Sends the join request. ok, why
local function RequestJoin(o)
	local ok, why = PRM.Join:Request(o.teamId, o.by)
	if ok then Unsnooze(o.teamId) end
	return ok, why
end

local function Hide()
	expirySerial = expirySerial + 1
	Toasts.current = nil
	if Toasts.frame then Toasts.frame:Hide() end
end

-- Closes the visible toast without answering it.
function Toasts:Dismiss()
	Hide()
	Pump()
	Arm()
end

local function Current(kind)
	local o = Toasts.current
	if o and (kind == nil or o.kind == kind) then return o end
	return nil
end

local function AcceptJoin(o)
	local ok, why = RequestJoin(o)
	if ok then
		Forget(o.key)
	elseif why ~= "already" then
		if why == "cap" then
			CommDKP:Print(L["CTEAM_MEMBER_CAP"] or "You're a member of 10 teams, the most allowed. Leave one to join another.")
		end
		PRM:Trace("raid: join request not sent (%s)", tostring(why))
		ToTray(o)
	end
end

local function DoJoin()
	local o = Current("join")
	if not o then return end
	Hide()
	AcceptJoin(o)
	Toasts:Dismiss()
end

-- Not Now, the close button and the timeout of a Join toast.
local function Decline(o)
	Hide()
	Snooze(o.teamId)
	ToTray(o)
	Toasts:Dismiss()
end

local function Expire()
	local o = Toasts.current
	if not o then return end
	if o.kind == "join" then return Decline(o) end
	Hide()
	if SwitchLike(o) or o.kind == "notroster" then ToTray(o) end -- a switch timeout is not "Stay"
	Toasts:Dismiss()
end

local function Remaining(o)
	if o.deadline then return math.max(0, o.deadline - GetTime()) end
	return o.remaining or TIMEOUT
end

local function StartExpiry(o)
	expirySerial = expirySerial + 1
	local serial = expirySerial
	o.deadline = GetTime() + o.remaining
	C_Timer.After(o.remaining, function()
		if serial == expirySerial and Toasts.current == o then Expire() end
	end)
end

-- The Review list is open under the toast: the toast waits for it.
local function ReviewOnToast()
	local panel = Toasts.review
	return panel ~= nil and panel:IsShown() == true and panel.anchor == Toasts.frame
end

local function Pause()
	local o = Toasts.current
	if not (o and o.deadline) then return end
	o.remaining, o.deadline = Remaining(o), nil
	expirySerial = expirySerial + 1
end

local function Resume()
	local o = Toasts.current
	if o and not o.deadline and not ReviewOnToast() then StartExpiry(o) end
end

local function DoNever()
	local o = Current("join")
	local entry = o and o.by and MyEntry(true)
	if not entry then return end
	entry.never[o.by] = true                                     -- at once; Undo takes it back
	o.remaining, o.deadline = Remaining(o), nil
	local function FromLeader(other) return other.kind == "join" and other.by == o.by end
	blockedTeams[o.teamId] = o.by
	for _, list in ipairs({ Toasts.queue, Toasts.tray }) do
		for _, other in ipairs(list) do
			if FromLeader(other) then blockedTeams[other.teamId] = o.by end
		end
	end
	Sweep(Toasts.queue, FromLeader)
	Untray(FromLeader)
	Notify("tray")                                               -- the blocked list changed
	Show({ kind = "undo", key = "undo:" .. o.key, original = o, remaining = UNDO_SECONDS })
end

local function DoUndo()
	local u = Current("undo")
	if not u then return end
	local o = u.original
	local entry = MyEntry(true)
	if entry then entry.never[o.by] = nil end
	Unsnooze(o.teamId)
	blockedTeams[o.teamId] = nil
	Notify("tray")
	Show(o)                                                      -- the original toast, with its remaining time
end

local function DoSwitch()
	local o = Current("switch")
	if not o then return end
	Hide()
	TrySwitch(o)
	Toasts:Dismiss()
end

local function SetStay(target)
	Toasts.stay[target] = true
	local function ForTarget(o) return o.kind == "switch" and o.target == target end
	Sweep(Toasts.queue, ForTarget)
	Untray(ForTarget)
	if Toasts.held and ForTarget(Toasts.held) then ClearHeld() end
end

local function DoStay()
	local o = Current("switch")
	if not o then return end
	Hide()
	SetStay(o.target)
	Toasts:Dismiss()
end

local function DoNeither()
	local o = Current("contested")
	if not o then return end
	Hide()
	Forget(o.key)
	for _, target in ipairs(o.targets) do SetStay(target) end
	Toasts:Dismiss()
end

local function DoPick(index)
	local o = Current("contested")
	local target = o and o.targets[index]
	if not target then return end
	if target == "gm" or IsActiveMember(target) then
		Hide()
		Forget(o.key)
		TrySwitch({ kind = "switch", target = target, key = "switch:" .. target })
		return Toasts:Dismiss()
	end
	local join = Raid:JoinOffer(target)
	if not join then return end                                  -- unverified: the picker stays
	join.key, join.forced = KeyOf(join), true                    -- asked for: no cooldown, no snooze limit
	Forget(o.key)
	Forget(join.key)
	Show(join)
end

------------------------------------------------
-- AD-43 §6.2: Add to Roster for an unlisted bidder (strip, toast and Review). Always a click; never automatic.
------------------------------------------------
local function TeamName(teamId)
	local team = PRM.Store:GetTeam(teamId)
	local name = team and team.meta and team.meta.name
	return name and W.StripEscapes(name) or Raid:Label(teamId)
end

local PRE_REFUSALS = { no_team = true, not_allowed = true, readonly = true }   -- PRM.Roster prints the others

-- true if the name no longer needs asking about
function Toasts:AddNotOnRoster(teamId, name, cl)
	local result, why = PRM.Roster:Add(teamId, { { player = name, class = cl, src = "bid" } }, { standby = false })
	if not result then
		if PRE_REFUSALS[why] then
			CommDKP:Print((L["ROSTER_FAIL"] or "That roster change could not be made: %s."):format(tostring(why)))
		end
		return false
	end
	if result.added == 0 and result.already == 0 then return false end
	Raid:ResolveNotOnRoster(teamId, name)
	if result.added > 0 then
		CommDKP:Print((L["NOROSTER_ADDED_CHAT"] or "%s added to %s. Ask them to bid again."):format(
			W.StripEscapes(name), TeamName(teamId)))
	end
	return true
end

-- The one name the toast's Add to Roster and Ignore speak for.
local function SoleBidder()
	local o = Current("notroster")
	local list = o and Raid:NotOnRoster(o.teamId)
	if list and #list == 1 then return list[1], o.teamId end
	return nil
end

local function DoNorAdd()
	local entry, teamId = SoleBidder()
	if entry then Toasts:AddNotOnRoster(teamId, entry.name, entry.cl) end
end

local function DoNorIgnore()
	local entry, teamId = SoleBidder()
	if entry then Raid:IgnoreNotOnRoster(teamId, entry.name) end
end

local function DoNorReview()
	local o = Current("notroster")
	if o then Toasts:OpenNotOnRosterReview(Toasts.frame, o.teamId) end
end

-- Options → Community Teams: takes a leader off the "Never" list and forgets the snoozes of the teams they led.
function Toasts:Unblock(name)
	local entry = not PRM.Store.readOnly and MyEntry()
	if not (entry and type(entry.never) == "table") then return false end
	entry.never[name] = nil
	for teamId, by in pairs(blockedTeams) do
		if by == name then
			Unsnooze(teamId)
			blockedTeams[teamId] = nil
		end
	end
	for teamId in pairs(Raid.seen) do
		local join = Raid:JoinOffer(teamId)
		if join and join.by == name then Unsnooze(teamId) end
	end
	for _, o in ipairs(self.tray) do
		if o.by == name and o.teamId then Unsnooze(o.teamId) end
	end
	Notify("tray")
	return true
end

------------------------------------------------
-- AD-42 §3.1: the frame
------------------------------------------------
local function Colour(token, alpha)
	local r, g, b, a = CommDKP.Theme:Color(token)
	return r, g, b, alpha or a
end

local function Paint(f)
	f.Fill:SetColorTexture(Colour("prmDeep"))
	CommDKP:SetPixelBorderColor(f.Edges, { Colour("prm") })
	f.Rail:SetColorTexture(Colour("prm"))
	f.Bar:SetColorTexture(Colour("prm"))
	f.Glyph:SetVertexColor(Colour(f.warn and "warning" or "prm"))
	f.More.Fill:SetColorTexture(Colour("prmDeep"))
	CommDKP:SetPixelBorderColor(f.More.Edges, { Colour("prm") })
end

-- Hovering pauses the timeout; a cut name is shown in full.
local function Hover(widget)
	widget:SetScript("OnEnter", function(self)
		Pause()
		if self.cdkpFull and GameTooltip then
			GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
			GameTooltip:SetText(W.SafeText(self.cdkpFull))
			GameTooltip:Show()
		end
	end)
	widget:SetScript("OnLeave", function(self)
		if self.cdkpFull and GameTooltip then GameTooltip:Hide() end
		Resume()
	end)
end

local function Button(f, text, width, onClick, tone)
	local b = W.CreateButton(f, text, onClick, { width = width, tone = tone })
	b:SetHeight(20)
	local fs = b.GetFontString and b:GetFontString()
	if fs then
		fs:SetWidth(width - 8)
		if fs.SetWordWrap then fs:SetWordWrap(false) end
	end
	Hover(b)
	return b
end

local function Line(f, role, colorRole)
	local fs = W.CreateText(f, role, nil, "LEFT", colorRole)
	if fs.SetWordWrap then fs:SetWordWrap(false) end
	return fs
end

local function SavePosition(f)
	local db = type(CommDKP_DB) == "table" and rawget(CommDKP_DB, "__prm")
	if PRM.Store.readOnly or type(db) ~= "table" then return end
	local point, _, _, x, y = f:GetPoint(1)
	if not point then return end
	if type(db.prefs) ~= "table" then db.prefs = {} end
	db.prefs.toastPos = { point = point, x = x, y = y }
end

local function Place(f)
	local db = type(CommDKP_DB) == "table" and rawget(CommDKP_DB, "__prm")
	local pos = type(db) == "table" and type(db.prefs) == "table" and db.prefs.toastPos
	f:ClearAllPoints()
	if type(pos) == "table" and type(pos.point) == "string" and type(pos.x) == "number" and type(pos.y) == "number" then
		f:SetPoint(pos.point, UIParent, pos.point, pos.x, pos.y)
	else
		f:SetPoint("TOP", UIParent, "TOP", 0, -140)              -- clear of raid frames, minimap and raid warnings
	end
end

local function Build()
	local f = CreateFrame("Frame", nil, UIParent, "BackdropTemplate")
	Toasts.frame = f
	f.cdkpIsPRM = true                                           -- kit buttons take the Community Teams tint
	f:SetSize(WIDTH, HEIGHT)
	f:SetFrameStrata("MEDIUM")
	f:SetClampedToScreen(true)
	f:SetMovable(true)
	f:EnableMouse(false)
	Place(f)

	f.Fill = f:CreateTexture(nil, "BACKGROUND")
	f.Fill:SetAllPoints()
	f.Edges = CommDKP:CreatePixelBorder(f, core.Palette and core.Palette.line)
	f.Rail = f:CreateTexture(nil, "BORDER")
	f.Rail:SetPoint("TOPLEFT")
	f.Rail:SetPoint("BOTTOMLEFT")
	f.Rail:SetWidth(3)
	f.Bar = f:CreateTexture(nil, "ARTWORK")
	f.Bar:SetPoint("BOTTOMLEFT")
	f.Bar:SetHeight(2)
	f.Glyph = f:CreateTexture(nil, "ARTWORK")
	f.Glyph:SetSize(20, 20)
	f.Glyph:SetPoint("TOPLEFT", f, "TOPLEFT", 10, -5)

	f.Title = Line(f, "heading")
	f.Body = Line(f, "caption")
	f.Warn = Line(f, "caption", "warning")

	local grip = CreateFrame("Frame", nil, f)
	grip:SetSize(220, 20)
	grip:SetPoint("TOPLEFT")
	grip:EnableMouse(true)
	grip:RegisterForDrag("LeftButton")
	grip:SetScript("OnDragStart", function()
		if IsShiftKeyDown() then f.moving = true; f:StartMoving() end
	end)
	grip:SetScript("OnDragStop", function()
		if not f.moving then return end
		f.moving = false
		f:StopMovingOrSizing()
		SavePosition(f)
	end)
	Hover(grip)
	f.Grip = grip

	f.Join = Button(f, L["RAIDJOIN_JOIN"] or "Join", 64, DoJoin, "primary")
	f.NotNow = Button(f, L["RAIDJOIN_NOTNOW"] or "Not Now", 72, function()
		local o = Current("join")
		if o then Decline(o) end
	end)
	f.Close = W.CreateCloseButton(f, function()
		local o = Current("join")
		if o then Decline(o) end
	end)
	f.Close:HookScript("OnEnter", Pause)                         -- hooked: the kit's own hover paint stays
	f.Close:HookScript("OnLeave", Resume)
	f.Undo = Button(f, L["RAIDJOIN_UNDO"] or "Undo", 64, DoUndo)
	f.Switch = Button(f, L["RAIDSWITCH_SWITCH"] or "Switch", 64, DoSwitch, "primary")
	f.Stay = Button(f, L["RAIDSWITCH_STAY"] or "Stay", 64, DoStay)
	f.Picks = {}
	for i = 1, PICKS do f.Picks[i] = Button(f, "", 72, function() DoPick(i) end) end
	f.Neither = Button(f, L["RAIDCONTEST_NEITHER"] or "Neither", 60, DoNeither)
	f.NorAdd = Button(f, L["NOROSTER_ADD"] or "Add to Roster", 96, DoNorAdd, "primary")
	f.NorIgnore = Button(f, L["NOROSTER_IGNORE"] or "Ignore", 60, DoNorIgnore)
	f.NorReview = Button(f, L["NOROSTER_REVIEW"] or "Review", 70, DoNorReview)

	local never = CreateFrame("Button", nil, f)
	never.Text = W.CreateText(never, "caption", nil, "RIGHT", "textMuted")
	never.Text:SetPoint("RIGHT")
	never:SetSize(150, 14)
	never:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -8, 9)
	never:SetScript("OnClick", DoNever)
	Hover(never)
	f.Never = never

	local more = CreateFrame("Frame", nil, f)
	more:SetSize(80, 16)
	more:SetPoint("TOPRIGHT", f, "BOTTOMRIGHT", 0, -2)
	more.Fill = more:CreateTexture(nil, "BACKGROUND")
	more.Fill:SetAllPoints()
	more.Edges = CommDKP:CreatePixelBorder(more, core.Palette and core.Palette.line)
	more.Text = W.CreateText(more, "caption", nil, "CENTER")
	more.Text:SetPoint("CENTER")
	f.More = more

	f:SetScript("OnUpdate", function(self)
		local o = Toasts.current
		if not o then return end
		local frac = math.min(1, Remaining(o) / (o.kind == "undo" and UNDO_SECONDS or TIMEOUT))
		self.Bar:SetWidth(math.max(1, WIDTH * frac))
	end)
	f:Hide()
	CommDKP.Theme:Register(f, Paint)
	return f
end

local function UpdateMore()
	local f = Toasts.frame
	if not f then return end
	local n = #Toasts.queue
	f.More.Text:SetText((L["TOAST_MORE"] or "+%d more"):format(n))
	f.More:SetShown(n > 0)
end

local function At(widget, f, x, y)
	widget:ClearAllPoints()
	widget:SetPoint("TOPLEFT", f, "TOPLEFT", x, y)
	widget:Show()
end

local function Text(f, fs, text, y, width)
	At(fs, f, 36, y)
	fs:SetWidth(width or WIDTH - 44)
	fs:SetText(W.SafeText(text))
end

local function LeaderName()
	for name, r in pairs(Raid.roster) do
		if r.rank == 2 then return name end
	end
	return nil
end

local function IsCompact(o)
	if o.invite then return false end
	if (GetNumGroupMembers() or 0) <= COMPACT_ABOVE then return false end
	local r = Raid.roster[o.by]
	return not (r and (r.guild or r.friend))
end

local function RenderJoin(f, o)
	local team, fullTeam = TargetName(o.teamId, o.nm)
	local by, fullBy = Cut(o.by)
	f.Grip.cdkpFull = (fullTeam or fullBy) and ((fullTeam or team) .. " (" .. (fullBy or by) .. ")") or nil
	if IsCompact(o) then
		f:SetHeight(HEIGHT_COMPACT)
		Text(f, f.Title, (L["RAIDJOIN_COMPACT"] or "%s (%s)"):format(team, by), -9, 182)
		At(f.Join, f, 224, -5)
		At(f.Close, f, 316, -7)
		return
	end
	local warn = not o.invite and o.c and LeaderName() ~= o.c
	f:SetHeight(warn and HEIGHT_WARN or HEIGHT)
	Text(f, f.Title, (L["RAIDJOIN_TITLE"] or 'Join "%s"?'):format(team), -8)
	if o.invite then
		Text(f, f.Body, (L["RAIDJOIN_INVITE_BODY"] or "%s invited you. You're on the roster."):format(by), -24)
	elseif o.n and o.n > 0 then
		Text(f, f.Body, (L["RAIDJOIN_BODY"] or "Leader: %s · %d on roster · you're not on it"):format(by, o.n), -24)
	else
		Text(f, f.Body, (L["RAIDJOIN_BODY_NOCOUNT"] or "Leader: %s · you're not on it"):format(by), -24)
	end
	if warn then
		Text(f, f.Warn, (L["RAIDJOIN_WARN"] or "Creator %s is not the raid leader."):format((Cut(o.c))), -38)
	end
	local y = warn and -54 or -40
	At(f.Join, f, 36, y)
	At(f.NotNow, f, 106, y)
	f.Never.Text:SetText((L["RAIDJOIN_NEVER"] or "Never for %s"):format(by))
	f.Never.cdkpFull = fullBy
	f.Never:Show()
end

local function RenderUndo(f, u)
	local by, full = Cut(u.original.by)
	f.Grip.cdkpFull = full
	f:SetHeight(HEIGHT)
	Text(f, f.Title, (L["RAIDJOIN_UNDOLINE"] or "Won't ask again for %s."):format(by), -8)
	At(f.Undo, f, 36, -40)
end

local function RenderSwitch(f, o)
	local name, full = TargetName(o.target)
	f.Grip.cdkpFull = full
	f:SetHeight(HEIGHT)
	Text(f, f.Title, (L["RAIDSWITCH_TITLE"] or "Raid active: %s"):format(name), -8)
	Text(f, f.Body, (L["RAIDSWITCH_BODY"] or "You're viewing %s."):format(ViewingLabel()), -24)
	At(f.Switch, f, 36, -40)
	At(f.Stay, f, 106, -40)
end

local function RenderContested(f, o)
	f.Grip.cdkpFull = nil
	f:SetHeight(HEIGHT)
	local title = L["RAIDCONTEST_TITLE"] or "Two teams claim this raid"
	if #o.targets > 2 then title = (L["RAIDCONTEST_TITLE_N"] or "%d teams claim this raid"):format(#o.targets) end
	Text(f, f.Title, title, -8)
	Text(f, f.Body, L["RAIDCONTEST_BODY"] or "Nothing switches until you choose.", -24)
	local x = 36
	for i = 1, math.min(PICKS, #o.targets) do
		local name, full = TargetName(o.targets[i])
		local b = f.Picks[i]
		b:SetText(W.SafeText(name))
		b.cdkpFull = full or name                                -- the button is narrower than a long name
		At(b, f, x, -40)
		x = x + 75
	end
	At(f.Neither, f, x, -40)
end

-- AD-43 §6.3. Every name this toast speaks for counts as asked: it raises no second toast.
local function RenderNotOnRoster(f, o)
	local list = Raid:NotOnRoster(o.teamId)
	f:SetHeight(HEIGHT_NOROSTER)
	local title, full
	if #list == 1 then
		local name
		name, full = Cut(list[1].name)
		title = (L["NOROSTER_ONE"] or "%s bid via !bid (not on roster)"):format(name)
		At(f.NorAdd, f, 32, -27)
		At(f.NorIgnore, f, 134, -27)
	else
		title = (L["NOROSTER_MANY"] or "%d bidders not on roster"):format(#list)
		At(f.NorReview, f, 32, -27)
	end
	f.Grip.cdkpFull = full
	At(f.Title, f, 32, -9)
	f.Title:SetWidth(WIDTH - 40)
	f.Title:SetText(W.SafeText(title))
	for _, entry in ipairs(list) do Raid:MarkToasted(o.teamId, entry.name) end
end

local RENDER = { join = RenderJoin, undo = RenderUndo, switch = RenderSwitch, contested = RenderContested,
	notroster = RenderNotOnRoster }

Render = function(o)
	local f = Toasts.frame or Build()
	local nor = o.kind == "notroster"
	if ReviewOnToast() and not (nor and Toasts.review.teamId == o.teamId) then CloseReview() end
	for _, widget in ipairs({ f.Title, f.Body, f.Warn, f.Join, f.NotNow, f.Close, f.Undo, f.Switch, f.Stay, f.Neither,
		f.Never, f.Picks[1], f.Picks[2], f.Picks[3], f.NorAdd, f.NorIgnore, f.NorReview }) do
		widget:Hide()
	end
	f.warn = o.kind == "contested" or nor
	f.Glyph:SetSize(nor and 12 or 20, nor and 12 or 20)
	f.Glyph:ClearAllPoints()
	f.Glyph:SetPoint("TOPLEFT", f, "TOPLEFT", nor and 14 or 10, nor and -9 or -5)
	if nor then
		W.SetGlyph(f.Glyph, "bidwave")
	elseif f.warn then
		f.Glyph:SetTexture(ALERT)
		f.Glyph:SetTexCoord(0, 1, 0, 1)
	else
		W.SetGlyph(f.Glyph, "banner")
	end
	RENDER[o.kind](f, o)
	Paint(f)
	f.Bar:SetWidth(math.max(1, WIDTH * math.min(1, (o.remaining or TIMEOUT) / (o.kind == "undo" and UNDO_SECONDS or TIMEOUT))))
	UpdateMore()
	f:Show()
end

Show = function(o)
	if o.kind == "join" and not (o.shown or o.forced) then
		autoShown[o.teamId], lastAuto = true, GetTime()
	end
	o.shown = true
	o.remaining, o.deadline = o.remaining or TIMEOUT, nil
	Toasts.current = o
	Render(o)
	StartExpiry(o)
	Arm()
end

------------------------------------------------
-- AD-42 §3.3: the offer pipeline
------------------------------------------------
local function Fatigued(o)
	return Snoozes(o.teamId) >= SNOOZE_CAP or autoShown[o.teamId] == true
end

local function Cooling()
	return lastAuto ~= nil and GetTime() - lastAuto < COOLDOWN
end

-- Shows the first waiting offer that may appear now (steps 6..9).
Pump = function()
	if Toasts.current or settling then return UpdateMore() end
	if Restricted() then
		settling = true
		return
	end
	local i = 1
	while Toasts.queue[i] do
		local o = Toasts.queue[i]
		if Satisfied(o) then
			table.remove(Toasts.queue, i)
		elseif SwitchLike(o) and IsHeld() and not o.forced then
			table.remove(Toasts.queue, i)
			SetHeld(o)
		elseif o.kind == "join" and not (o.shown or o.forced) and Fatigued(o) then
			table.remove(Toasts.queue, i)
			ToTray(o)
		elseif o.kind == "join" and (IsHeld() or (Cooling() and not (o.shown or o.forced))) then
			i = i + 1
		elseif o.kind == "notroster" and not o.forced and StripShows(o.teamId) then
			WatchStrip()
			i = i + 1                                                -- the window's strip is the surface
		else
			table.remove(Toasts.queue, i)
			return Show(o)
		end
	end
end

-- Steps 4: true if the request was made (or is already under way) without a toast.
local function AutoJoin(o)
	local askFirst = Pref("askBeforeJoin", true)
	local r = Raid.roster[o.by]
	local guildmate = askFirst and Pref("autoAcceptGuildmates", false) and r ~= nil and r.guild == true
	if askFirst and not guildmate then return false end
	local team, by = TargetName(o.teamId, o.nm), Cut(o.by)
	if guildmate then autoGuild[o.teamId] = o.by end             -- before the request: the answer may be immediate
	local ok, why = RequestJoin(o)
	if ok then
		local text = guildmate
			and (L["RAIDJOIN_AUTO"] or "Asked to join %s (leader: %s, guildmate). Auto-accept from guildmates is on.")
			or (L["RAIDJOIN_AUTO_ALL"] or "Asked to join %s (leader: %s). Ask before joining is off.")
		CommDKP:Print(text:format(team, by))
		return true
	end
	autoGuild[o.teamId] = nil
	PRM:Trace("raid: automatic join request not sent (%s)", tostring(why))
	return why == "already" or why == "rate"
end

local function PendingInvite(key)
	local current = Toasts.current
	if current and current.invite and current.key == key then return true end
	for _, list in ipairs({ Toasts.queue, Toasts.tray }) do
		for _, o in ipairs(list) do
			if o.invite and o.key == key then return true end
		end
	end
	return false
end

-- The visible toast is redrawn with a newer offer of the same key, keeping its remaining time.
local function ReplaceCurrent(o)
	local current = Toasts.current
	o.shown, o.forced = true, o.forced or current.forced
	o.remaining, o.deadline = current.remaining, current.deadline
	expirySerial = expirySerial + 1
	o.remaining, o.deadline = Remaining(o), nil
	Toasts.current = o
	Render(o)
	StartExpiry(o)
	if ReviewOnToast() then Pause() end
end

-- CDKP-066 (AD-71 §7.3): an officer's INVITE. No group, cooldown, snooze or auto-join step: it is asked for.
-- The caller (PRM.Invite) has already applied the "never" list and its rate limits. o: { teamId, by, nm }
function Toasts:OfferInvite(o)
	if PRM.Store.readOnly or PRM.Store:IsTeamReadOnly(o.teamId) then return false end   -- AD-75 §4.2
	local offer = { kind = "join", invite = true, forced = true, teamId = o.teamId, by = o.by, nm = o.nm }
	if Satisfied(offer) then return false end
	offer.key = KeyOf(offer)
	if self.current and self.current.key == offer.key then
		ReplaceCurrent(offer)
		return true
	end
	Forget(offer.key)
	table.insert(self.queue, 1, offer)
	Pump()
	TrimQueue()
	UpdateMore()
	Arm()
	return true
end

-- True after "Never" on this team's prompt, this session.
function Toasts:IsTeamBlocked(teamId)
	return blockedTeams[teamId] ~= nil
end

-- offer: { kind = "join", teamId, by, nm, c, n } | { kind = "switch", target, by, c } | { kind = "contested", targets }
--        | { kind = "notroster", teamId }
function Toasts:Offer(o)
	if PRM.Store.readOnly or not IsInGroup() then return false end
	if (o.teamId and PRM.Store:IsTeamReadOnly(o.teamId))                  -- AD-75 §4.2: no offer for a read-only team
		or (o.target and PRM.Store:IsTeamReadOnly(o.target)) then return false end
	if Blocked(o) or Stayed(o) or Satisfied(o) then return false end
	o.key = KeyOf(o)
	if PendingInvite(o.key) then return true end                 -- the invite already asks
	if o.kind == "join" then
		if PRM.Join:RateLeft(o.teamId) > 0 then return false end   -- already asked
		if AutoJoin(o) then
			Forget(o.key)
			return true
		end
	end

	if self.current and self.current.key == o.key then           -- a newer offer replaces the older one in place
		ReplaceCurrent(o)
		return true
	end
	Forget(o.key)

	if SwitchLike(o) and not Pref("switchToasts", true) then      -- tray only; the footer line still appears
		ToTray(o)
		if IsHeld() then SetHeld(o) end
		return true
	end
	if o.kind == "join" and Fatigued(o) then
		ToTray(o)
		return true
	end
	self.queue[#self.queue + 1] = o
	Pump()
	TrimQueue()
	UpdateMore()
	Arm()
	return true
end

-- The raid's result changed: switch, picker and unforced Join offers that no longer describe it are dropped.
-- A forced Join (chosen in the contested picker) and an officer's invite stay.
function Toasts:Prune(res)
	local contested = res.state == "contested" and KeyOf({ kind = "contested", targets = res.targets })
	local function Stale(o)
		if o.invite then return false end
		if o.kind == "switch" then return not (res.state == "won" and res.target == o.target) end
		if o.kind == "contested" then return o.key ~= contested end
		if o.kind == "join" then return not o.forced and not (res.state == "won" and res.target == o.teamId) end
		return false
	end
	Sweep(self.queue, Stale)
	Untray(Stale)
	if self.held and Stale(self.held) then ClearHeld() end
	if self.current and Stale(self.current) then Hide() end
	Pump()
	Arm()
end

-- AD-42 §2.1: the group ended. Officer invites do not depend on the group and are kept.
function Toasts:Reset()
	local current = self.current
	if current and current.invite then
		current.remaining, current.deadline = Remaining(current), nil
	end
	CloseReview()
	Hide()
	self.stay = {}
	local function FromGroup(o) return not o.invite end
	Sweep(self.queue, FromGroup)
	Sweep(self.tray, FromGroup)
	if current and current.invite then table.insert(self.queue, 1, current) end
	ClearHeld()
	TrayChanged()
	Pump()
	TrimQueue()
	Arm()
end

------------------------------------------------
-- AD-42 §3.7: the pending tray popover
------------------------------------------------
-- A list-kit level no dropdown uses: its panel is ours alone, and the kit's catcher and CloseLists(1) close it.
local TRAY_LEVEL = 9
local TRAY_W, TRAY_ROW, TRAY_ROWS, TRAY_PAD, TRAY_HEAD = 280, 22, 6, 6, 20
local TRAY_ACTION_W = 60
local anchored = setmetatable({}, { __mode = "k" })
local RenderTray

local function TrayOpen()
	return Toasts.popover ~= nil and Toasts.popover:IsShown() == true
end

-- The tray's own action: the same as the toast button, without the cooldown and snooze limits.
local function TrayAccept(o)
	local current = Toasts.current
	local showing = current ~= nil and current.key == o.key
	if o.kind == "contested" or o.kind == "notroster" then      -- "Choose" brings the toast back
		if showing then return end
		Forget(o.key)
		o.forced = true
		if settling or Restricted() then
			table.insert(Toasts.queue, 1, o)                         -- nothing appears in combat
			TrimQueue()
			return Arm()
		end
		if current and current.kind ~= "undo" then
			current.remaining, current.deadline = Remaining(current), nil
			table.insert(Toasts.queue, 1, current)
		end
		Hide()
		Show(o)
		return TrimQueue()
	end
	if showing then Hide() end
	if o.kind == "join" then
		Untray(function(other) return other.key == o.key end)        -- put back if the request is not sent
		AcceptJoin(o)
	else
		TrySwitch(o)
	end
	if showing then Toasts:Dismiss() end
end

-- text, full text when a name was cut, glyph (nil: the warning icon), action label
local function RowText(o)
	if o.kind == "join" then
		local team, fullTeam = TargetName(o.teamId, o.nm)
		local by, fullBy = Cut(o.by)
		local full = (fullTeam or fullBy) and ((fullTeam or team) .. " (" .. (fullBy or by) .. ")") or nil
		return (L["TRAY_JOIN_ROW"] or 'Join "%s" (%s)'):format(team, by), full, "banner", L["RAIDJOIN_JOIN"] or "Join"
	elseif o.kind == "switch" then
		local name, full = TargetName(o.target)
		return (L["TRAY_SWITCH_ROW"] or "Raid active: %s"):format(name), full, o.target == "gm" and "crest" or "banner",
			L["RAIDSWITCH_SWITCH"] or "Switch"
	elseif o.kind == "notroster" then
		local list = Raid:NotOnRoster(o.teamId)
		local text, full
		if #list == 1 then
			local name
			name, full = Cut(list[1].name)
			text = (L["NOROSTER_TRAY_ROW"] or "Not on roster: %s"):format(name)
		else
			text = (L["NOROSTER_MANY"] or "%d bidders not on roster"):format(#list)
		end
		return text, full, "bidwave", L["TRAY_CHOOSE"] or "Choose"
	end
	return L["TRAY_CONTEST_ROW"] or "Teams claim this raid", nil, nil, L["TRAY_CHOOSE"] or "Choose"
end

local function NewTrayRow(panel)
	local row = CreateFrame("Frame", nil, panel)
	row:SetHeight(TRAY_ROW)
	row.Glyph = row:CreateTexture(nil, "ARTWORK")
	row.Glyph:SetSize(14, 14)
	row.Glyph:SetPoint("LEFT", row, "LEFT", 2, 0)
	row.Text = Line(row, "caption")
	row.Text:SetPoint("LEFT", row.Glyph, "RIGHT", 6, 0)
	row.Action = W.CreateButton(row, "", function()
		local o = row.offer
		if not o then return end
		W.CloseLists(1)
		TrayAccept(o)
	end, { width = TRAY_ACTION_W })
	row.Action:SetHeight(18)
	row.Action:SetPoint("RIGHT", row, "RIGHT", 0, 0)
	row:EnableMouse(true)
	row:SetScript("OnEnter", function(self)
		if not (self.cdkpFull and GameTooltip) then return end
		GameTooltip:SetOwner(self, "ANCHOR_LEFT")
		GameTooltip:SetText(W.SafeText(self.cdkpFull))
		GameTooltip:Show()
	end)
	row:SetScript("OnLeave", function(self)
		if self.cdkpFull and GameTooltip then GameTooltip:Hide() end
	end)
	return row
end

local function PaintTray(panel)
	if panel.SetBackdropColor then panel:SetBackdropColor(Colour("prmBgWindow")) end
	if panel.SetBackdropBorderColor then panel:SetBackdropBorderColor(Colour("prm")) end
	if panel:IsShown() then RenderTray(panel) end
end

RenderTray = function(panel)
	local total = Toasts:Count()
	local visible, range = math.min(total, TRAY_ROWS), math.max(0, total - TRAY_ROWS)
	panel.trayOffset = math.max(0, math.min(range, panel.trayOffset or 0))
	local right = TRAY_PAD + (range > 0 and W.LIST_RAIL_COL or 0)
	local textWidth = TRAY_W - TRAY_PAD - right - TRAY_ACTION_W - 28
	panel.Title:SetText(W.SafeText((L["TRAY_TITLE"] or "Waiting for you (%d)"):format(total)))
	for i = 1, TRAY_ROWS do
		local row = panel.TrayRows[i]
		local o = i <= visible and Toasts.tray[i + panel.trayOffset] or nil
		if o then
			if not row then
				row = NewTrayRow(panel)
				panel.TrayRows[i] = row
			end
			local y = -TRAY_PAD - TRAY_HEAD - (i - 1) * TRAY_ROW
			row:ClearAllPoints()
			row:SetPoint("TOPLEFT", panel, "TOPLEFT", TRAY_PAD, y)
			row:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -right, y)
			local text, full, glyph, action = RowText(o)
			if glyph then
				W.SetGlyph(row.Glyph, glyph)
				row.Glyph:SetVertexColor(Colour(glyph == "crest" and "gold" or glyph == "bidwave" and "warning" or "prm"))
			else
				row.Glyph:SetTexture(ALERT)
				row.Glyph:SetTexCoord(0, 1, 0, 1)
				row.Glyph:SetVertexColor(Colour("warning"))
			end
			row.offer, row.cdkpFull = o, full
			row.Text:SetWidth(textWidth)
			row.Text:SetText(W.SafeText(text))
			row.Action:SetText(W.SafeText(action))
			row:Show()
		elseif row then
			row.offer, row.cdkpFull = nil, nil
			row:Hide()
		end
	end
	panel:SetSize(TRAY_W, 2 * TRAY_PAD + TRAY_HEAD + visible * TRAY_ROW)
	panel.rail:ClearAllPoints()
	panel.rail:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -3, -TRAY_PAD - TRAY_HEAD)
	panel.rail:SetPoint("BOTTOMRIGHT", panel, "BOTTOMRIGHT", -3, TRAY_PAD)
	panel.rail:SetShown(range > 0)
	panel.traySyncing = true
	panel.rail:SetMinMaxValues(0, range)
	panel.rail:SetValue(panel.trayOffset)
	panel.rail:SetViewport(TRAY_ROWS, range)
	panel.traySyncing = false
end

local function SetUpTray(panel)
	Toasts.popover = panel
	panel.cdkpIsPRM = true                                           -- kit buttons take the Community Teams tint
	panel.TrayRows = {}
	panel.Title = W.CreateText(panel, "label", nil, "LEFT", "gold")
	panel.Title:SetPoint("TOPLEFT", panel, "TOPLEFT", TRAY_PAD + 2, -TRAY_PAD - 2)
	panel:SetScript("OnMouseWheel", function(self, delta)
		self.trayOffset = (self.trayOffset or 0) - delta
		RenderTray(self)
	end)
	panel.rail:SetScript("OnValueChanged", function(_, v)
		if panel.traySyncing then return end
		panel.trayOffset = math.floor((v or 0) + 0.5)
		RenderTray(panel)
	end)
end

function Toasts:OpenTray(anchor)
	if not anchor or self:Count() == 0 then return false end
	W.CloseLists(1)
	local panel = W.OpenList(anchor, TRAY_LEVEL)
	if not panel then return false end
	local first = self.popover ~= panel
	if first then SetUpTray(panel) end
	panel.anchor, panel.trayOffset = anchor, 0
	panel:ClearAllPoints()
	panel:SetPoint("TOPRIGHT", anchor, "BOTTOMRIGHT", 0, -2)
	if not anchored[anchor] and anchor.HookScript then
		anchored[anchor] = true
		anchor:HookScript("OnHide", function(a)
			if TrayOpen() and Toasts.popover.anchor == a then W.CloseLists(1) end
		end)
	end
	if first then CommDKP.Theme:Register(panel, PaintTray) else PaintTray(panel) end
	return true
end

ToggleTray = function(anchor)
	if TrayOpen() and Toasts.popover.anchor == anchor then return W.CloseLists(1) end
	Toasts:OpenTray(anchor)
end

TrayRefresh = function()
	if not TrayOpen() then return end
	if Toasts:Count() == 0 then return W.CloseLists(1) end
	RenderTray(Toasts.popover)
end

------------------------------------------------
-- AD-43 §6.4: the Review list, one anonymous popover for the strip and the toast
------------------------------------------------
local REVIEW_MIN_W, REVIEW_ROW, REVIEW_ROWS = 340, 26, 8
local REVIEW_PAD, REVIEW_HEAD, REVIEW_FOOT = 6, 22, 16
local REVIEW_NAME_W, REVIEW_BID_W = 150, 34
local REVIEW_BUTTONS_W = 96 + 4 + 60 + REVIEW_PAD
local reviewAnchors = setmetatable({}, { __mode = "k" })

CloseReview = function()
	local panel = Toasts.review
	if not (panel and panel.anchor) then return end
	local onToast = panel.anchor == Toasts.frame
	panel.anchor, panel.teamId = nil, nil
	panel:Hide()
	if onToast then Resume() end
end

local function PaintReview(panel)
	panel.Fill:SetColorTexture(Colour("prmBgWindow"))
	CommDKP:SetPixelBorderColor(panel.Edges, { Colour("prm") })
end

local function NewReviewRow(panel)
	local row = CreateFrame("Frame", nil, panel)
	row:SetHeight(REVIEW_ROW)
	row.Name = Line(row, "caption")
	row.Name:SetPoint("LEFT", row, "LEFT", REVIEW_PAD + 2, 0)
	row.Bid = Line(row, "caption", "textMuted")
	row.Bid:SetPoint("LEFT", row.Name, "RIGHT", 6, 0)
	row.Bid:SetText("!bid")
	row.Ignore = W.CreateButton(row, L["NOROSTER_IGNORE"] or "Ignore", function()
		local entry, teamId = row.entry, panel.teamId
		if entry and teamId then Raid:IgnoreNotOnRoster(teamId, entry.name) end
	end, { width = 60 })
	row.Add = W.CreateButton(row, L["NOROSTER_ADD"] or "Add to Roster", function()
		local entry, teamId = row.entry, panel.teamId
		if entry and teamId then Toasts:AddNotOnRoster(teamId, entry.name, entry.cl) end
	end, { width = 96, tone = "primary" })
	row.Ignore:SetHeight(18)
	row.Add:SetHeight(18)
	row.Ignore:SetPoint("RIGHT", row, "RIGHT", -REVIEW_PAD, 0)
	row.Add:SetPoint("RIGHT", row.Ignore, "LEFT", -4, 0)
	return row
end

local function ClassColour(cl)
	local c = CommDKP:GetCColors(cl or "UNKNOWN")
	if c then return c.r, c.g, c.b, 1 end
	return Colour("text")
end

local function RenderReview(panel)
	if not (panel.teamId and MayEditRoster(panel.teamId)) then return CloseReview() end
	local list = Raid:NotOnRoster(panel.teamId)
	if #list == 0 then return CloseReview() end
	local nameMax = math.min(REVIEW_NAME_W, panel:GetWidth() - REVIEW_BUTTONS_W - REVIEW_BID_W - REVIEW_PAD - 8)
	local visible, extra = math.min(#list, REVIEW_ROWS), math.max(0, #list - REVIEW_ROWS)
	panel.Title:SetText(W.SafeText((L["NOROSTER_REVIEW_TITLE"] or "Bidders not on roster (%d)"):format(#list)))
	for i = 1, REVIEW_ROWS do
		local row, entry = panel.Rows[i], i <= visible and list[i] or nil
		if entry then
			if not row then
				row = NewReviewRow(panel)
				panel.Rows[i] = row
				local y = -REVIEW_PAD - REVIEW_HEAD - (i - 1) * REVIEW_ROW
				row:SetPoint("TOPLEFT", panel, "TOPLEFT", 0, y)
				row:SetPoint("TOPRIGHT", panel, "TOPRIGHT", 0, y)
			end
			row.entry = entry
			row.Name:SetWidth(0)                                     -- measure the new name unconstrained
			row.Name:SetText(W.SafeText(W.StripEscapes(entry.name)))
			local text = row.Name.GetStringWidth and row.Name:GetStringWidth() or 0
			row.Name:SetWidth(text > 0 and math.min(nameMax, math.ceil(text) + 1) or nameMax)
			row.Name:SetTextColor(ClassColour(entry.cl))
			row:Show()
		elseif row then
			row.entry = nil
			row:Hide()
		end
	end
	panel.More:SetShown(extra > 0)
	if extra > 0 then panel.More:SetText(W.SafeText((L["NOROSTER_REVIEW_MORE"] or "+%d more"):format(extra))) end
	panel:SetHeight(2 * REVIEW_PAD + REVIEW_HEAD + visible * REVIEW_ROW + (extra > 0 and REVIEW_FOOT or 0))
end

local function BuildReview()
	local panel = CreateFrame("Frame", nil, UIParent)
	panel:Hide()
	Toasts.review = panel
	panel.cdkpIsPRM = true                                           -- kit buttons take the Community Teams tint
	panel:SetFrameStrata("FULLSCREEN_DIALOG")
	panel:SetClampedToScreen(true)
	panel:EnableMouse(true)
	panel.Fill = panel:CreateTexture(nil, "BACKGROUND")
	panel.Fill:SetAllPoints()
	panel.Edges = CommDKP:CreatePixelBorder(panel, core.Palette and core.Palette.line)
	panel.Title = Line(panel, "label", "gold")
	panel.Title:SetPoint("TOPLEFT", panel, "TOPLEFT", REVIEW_PAD + 2, -REVIEW_PAD - 3)
	panel.Close = W.CreateCloseButton(panel, function() CloseReview() end)
	panel.Close:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -REVIEW_PAD, -REVIEW_PAD)
	panel.More = Line(panel, "caption", "textMuted")
	panel.More:SetPoint("BOTTOMLEFT", panel, "BOTTOMLEFT", REVIEW_PAD + 2, REVIEW_PAD)
	panel.Rows = {}
	CommDKP.Theme:Register(panel, PaintReview)
	return panel
end

-- anchor: the Bidding strip (the list opens above it) or the toast (below it)
function Toasts:OpenNotOnRosterReview(anchor, teamId)
	if not (anchor and teamId and MayEditRoster(teamId)) or #Raid:NotOnRoster(teamId) == 0 then return false end
	CloseReview()
	local panel = self.review or BuildReview()
	panel.anchor, panel.teamId = anchor, teamId
	local mine = UIParent.GetEffectiveScale and UIParent:GetEffectiveScale()
	local theirs = anchor.GetEffectiveScale and anchor:GetEffectiveScale()
	if mine and theirs and mine > 0 and theirs > 0 then panel:SetScale(theirs / mine) end
	panel:SetWidth(math.max(REVIEW_MIN_W, anchor:GetWidth() or 0))
	panel:ClearAllPoints()
	if anchor == self.frame then
		panel:SetPoint("TOP", anchor, "BOTTOM", 0, -4)
	else
		panel:SetPoint("BOTTOM", anchor, "TOP", 0, 4)
	end
	if not reviewAnchors[anchor] and anchor.HookScript then
		reviewAnchors[anchor] = true
		anchor:HookScript("OnHide", function(a)
			if Toasts.review and Toasts.review.anchor == a then CloseReview() end
		end)
	end
	panel:Show()
	if anchor == self.frame then Pause() end
	RenderReview(panel)
	return true
end

------------------------------------------------
-- AD-43 §6.3: a team's pending list changed
------------------------------------------------
OnNotOnRoster = function(teamId)
	local offer = { kind = "notroster", teamId = teamId }
	local key = KeyOf(offer)
	local showing = Toasts.current ~= nil and Toasts.current.key == key
	if Satisfied(offer) then
		Forget(key)
		if showing then Toasts:Dismiss() end
	else
		local fresh = false
		for _, entry in ipairs(Raid:NotOnRoster(teamId)) do
			if not Raid:WasToasted(teamId, entry.name) then fresh = true break end
		end
		local held = fresh and StripShows(teamId)
		if held then WatchStrip() end
		if fresh and not held then
			Toasts:Offer(offer)
		else
			if showing then Render(Toasts.current) end
			TrayRefresh()
		end
	end
	if Toasts.review and Toasts.review.anchor then RenderReview(Toasts.review) end
end

------------------------------------------------
-- AD-42 §3.5: combat and encounter deferral
------------------------------------------------
-- The visible toast goes back to the head of the queue with the time it had left.
local function Suspend()
	local o = Toasts.current
	if not o then return end
	local left = Remaining(o)
	Hide()
	if o.kind == "undo" then return end                          -- "never" is already stored
	o.remaining, o.deadline = left, nil
	table.insert(Toasts.queue, 1, o)
	TrimQueue()
	Arm()
end

local function Restrict()
	generation = generation + 1                                  -- cancels a pending release
	releasing, settling = nil, true
	Suspend()
end

local function Release()
	generation = generation + 1
	local mine = generation
	releasing, settling = mine, true
	C_Timer.After(RELEASE_SECONDS, function()
		if mine ~= generation then return end
		releasing = nil
		if Restricted() then return end
		settling = false
		Pump()
		Arm()
	end)
end

local function Tick()
	if Restricted() then
		if Toasts.current or not settling then Restrict() end
		return
	end
	if settling then
		if not releasing then Release() end                      -- a restriction that ended without an event
		return
	end
	local o = Toasts.current
	if o and Satisfied(o) then
		Hide()
	elseif o and SwitchLike(o) and not o.forced and IsHeld() then
		Hide()
		SetHeld(o)
	end
	CheckHeld()
	Pump()
end

-- A 1 s poll, alive only while there is something to watch.
Arm = function()
	if polling or not (Toasts.current or Toasts.held or #Toasts.queue > 0) then return end
	polling = true
	C_Timer.After(1, function()
		polling = false
		xpcall(Tick, geterrorhandler())
		Arm()
	end)
end

------------------------------------------------
-- Hooks and events
------------------------------------------------
if Raid.listeners then
	Raid.listeners[function(event, teamId)
		if event == "nor" and teamId then OnNotOnRoster(teamId) end
	end] = true
end

if PRM.Join and PRM.Join.listeners then
	PRM.Join.listeners[function(event, teamId)
		if event == "declined" then
			autoGuild[teamId] = nil
		elseif event == "ok" then
			local by = autoGuild[teamId]
			autoGuild[teamId] = nil
			Unsnooze(teamId)
			local key = "join:" .. teamId
			Forget(key)
			if Toasts.current and Toasts.current.key == key then Toasts:Dismiss() end
			if by then
				CommDKP:Print((L["RAIDJOIN_AUTO_OK"] or "Joined %s (leader: %s, guildmate)."):format((TargetName(teamId)), (Cut(by))))
			end
		end
	end] = true
end

local CB = PRM.ContextBar
if CB and CB.Refresh then
	local refresh = CB.Refresh
	function CB:Refresh(...)
		refresh(self, ...)
		UpdateDot()
	end
end

local function LoginWhenReady(tries)
	if PRM.Store:GetMyCharKey() then
		Toasts:PruneSnoozes()
	elseif tries < LOGIN_TRIES then
		C_Timer.After(LOGIN_DELAY, function() LoginWhenReady(tries + 1) end)
	end
end

if CreateFrame then
	local frame = CreateFrame("Frame")
	frame:RegisterEvent("PLAYER_REGEN_DISABLED")
	frame:RegisterEvent("PLAYER_REGEN_ENABLED")
	frame:RegisterEvent("ENCOUNTER_START")
	frame:RegisterEvent("ENCOUNTER_END")
	frame:RegisterEvent("PLAYER_ENTERING_WORLD")
	frame:SetScript("OnEvent", function(_, event, isInitialLogin, isReload)
		if event == "PLAYER_REGEN_DISABLED" or event == "ENCOUNTER_START" then
			Restrict()
		elseif event == "PLAYER_REGEN_ENABLED" or event == "ENCOUNTER_END" then
			Release()
		elseif isInitialLogin == true or isReload == true then
			C_Timer.After(LOGIN_DELAY, function() LoginWhenReady(1) end)
		end
	end)
end
