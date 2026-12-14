if select(2, ...).AbortLoadForMigration then return end
--[[
	CDKP-035 (AD-41 §6), CDKP-038 (AD-44 §2.4): the Community Teams Manage Team side tab. The Team pane and its
	card stack: the quarantine band (Creator and Co-Leader; §8.6), the Join requests strip (Creator and Co-Leader), the
	Team Code card (Creator and Co-Leader, active team; O-30.4), the officers card (full controls for the Creator, a
	read-only authority list for everyone else; AD-41 §7), the Team Settings card (Creator) and the Lifecycle card
	(Rename, Transfer, Dissolve for the Creator; Leave for members; Delete Local Archive on an archive; §8). In Guild Mode
	the pane is hidden. The Manage DKP Roster tab holds the roster cards only. Insecure frames only (combat-safe).
	Theme painters read their `owner` argument only (weak-key rule, Theme.lua).
--]]

local _, core = ...
local CommDKP = core.CommDKP
local PRM = CommDKP.PRM
local L = core.L or {}
local W = CommDKP.Widgets

local TeamTab = {}
PRM.TeamTab = TeamTab

TeamTab._resolved = {}                                         -- [teamId] = { [name] = { cl } }: "added" rows on show
TeamTab._listed = {}                                           -- [teamId] = { [name] = cl or false }: rows last drawn
TeamTab._armed = nil                                           -- { teamId, name, button }: the Revoke awaiting its 2nd click

local PANE_W, PANE_MIN_H = 548, 482
local CODE_CARD_H = 112
local RULES_BTN_W, CHECK_LABEL_W = 130, 360
local STRIP_ROW_H, STRIP_CHROME_H = 26, W.CARD_HDR + 14
local BTN_W = 78
local RESOLVED_SECONDS = 2
local BUCKET = "0"
local OFFICER_ROW_H, OFFICER_STRIDE, LINE_H = 18, 22, 26
local CARD_CHROME_H = W.CARD_HDR + 14
local REVOKE_SECONDS = 3
local ALT_MAX = 3
local BAND_H, BAND_RAIL_W, BAND_WASH = 26, 2, 0.15
local ALERT_ICON = "Interface\\DialogFrame\\UI-Dialog-Icon-AlertNew"
local GRANT_LABEL_W, GRANT_NAME_W, GRANT_ROLE_W = 46, 232, 140
local ROLE_RANK = { CO_LEADER = 1, MASTER_LOOTER = 2 }
local ROLE_GLYPH = { CREATOR = "crown", CO_LEADER = "star", MASTER_LOOTER = "gavel" }

local max = math.max

-- The team being viewed: id, record, context; nil outside Community Teams or with no team.
local function ActiveTeam()
	if PRM.uiMode ~= "PRM" then return nil end
	local ctx = PRM:GetActiveContext()
	if not PRM:IsPRMContext(ctx) then return nil end
	local team = PRM:ResolveTeam(ctx.teamId)
	if not (team and type(team.meta) == "table") then return nil end
	return ctx.teamId, team, ctx
end

local function TeamName(team)
	return W.StripEscapes(team.meta.name)
end

local function RosterRows(team)
	return team.mat and team.mat.DKPTable and team.mat.DKPTable[BUCKET] or {}
end

local function RosterRow(team, name)
	for _, row in pairs(RosterRows(team)) do
		if type(row) == "table" and row.player == name then return row end
	end
end

local function OnRoster(team, name)
	return RosterRow(team, name) ~= nil
end

------------------------------------------------
-- Team Code card (AD-41 §6.3; the box is the one of the Create dialog, §4.4)
------------------------------------------------
local function BuildCodeCard(pane)
	local card = W.CreateCard(pane, L["CTEAM_CODE"] or "Team Code", PANE_W, CODE_CARD_H,
		{ note = L["CTEAM_CODE_NOTE"] or "always available here" })
	local body = card.Body
	local inner = CreateFrame("Frame", nil, body)
	inner:SetPoint("TOPLEFT", body, "TOPLEFT", W.PAD, -10)
	inner:SetPoint("BOTTOMRIGHT", body, "BOTTOMRIGHT", -W.PAD, 4)
	local hint = W.CreateText(inner, "caption", L["CTEAM_CODE_CTRLC"] or "(Ctrl+C)", "LEFT", "textMuted")
	hint:SetPoint("TOPLEFT", inner, "TOPLEFT", 0, -28)
	hint:SetPoint("TOPRIGHT", inner, "TOPRIGHT", 0, -28)
	local share = W.CreateText(inner, "caption",
		L["CTEAM_CODE_SHARE"] or "Share it in chat. Raiders in your raid are also asked to join.", "LEFT", "textMuted")
	share:SetPoint("TOPLEFT", inner, "TOPLEFT", 0, -46)
	share:SetPoint("TOPRIGHT", inner, "TOPRIGHT", 0, -46)
	card.Box = PRM.Dialogs.CreateCodeBox(inner, 0, hint)
	-- This box has no dialog to release it (AD-41 §12A 35A-R2): it must never keep the keyboard once out of sight.
	card:HookScript("OnHide", function(self) self.Box:ClearFocus() end)
	return card
end

------------------------------------------------
-- Join requests strip (AD-41 §6.4)
------------------------------------------------
local function ForgetResolved(teamId, name)
	local list = TeamTab._resolved[teamId]
	if list then list[name] = nil end
end

local function MarkResolved(teamId, name, cl)
	local list = TeamTab._resolved[teamId] or {}
	TeamTab._resolved[teamId] = list
	local entry = { cl = cl or nil }
	list[name] = entry
	C_Timer.After(RESOLVED_SECONDS, function()
		if list[name] ~= entry then return end
		list[name] = nil
		TeamTab:Refresh()
	end)
end

local function Failed(why)
	CommDKP:Print(string.format(L["CTEAM_ROLES_FAIL"] or "That change could not be made: %s.", tostring(why)))
end

local function Approve(row)
	local teamId, name, cl = row.teamId, row.player, row.cl
	if not (teamId and name) then return end
	MarkResolved(teamId, name, cl)                             -- before the call: it redraws the strip itself
	local ok, why = PRM.Join:Approve(teamId, name)
	if not ok then
		ForgetResolved(teamId, name)
		Failed(why)
	end
	TeamTab:Refresh()
end

local function Decline(row)
	if not (row.teamId and row.player) then return end
	local ok, why = PRM.Join:Decline(row.teamId, row.player)
	if not ok then Failed(why) end
	TeamTab:Refresh()
end

local function BuildStripRow(card, i)
	local row = CreateFrame("Frame", nil, card.Body)
	row:SetPoint("TOPLEFT", card.Body, "TOPLEFT", W.PAD, -4 - (i - 1) * STRIP_ROW_H)
	row:SetPoint("TOPRIGHT", card.Body, "TOPRIGHT", -W.PAD, -4 - (i - 1) * STRIP_ROW_H)
	row:SetHeight(STRIP_ROW_H)
	row.Name = W.CreateText(row, "body", nil, "LEFT")
	row.Name:SetPoint("LEFT", row, "LEFT", 0, 0)
	row.Name:SetWidth(150)
	row.Wants = W.CreateText(row, "caption", nil, "LEFT", "textMuted")
	row.Wants:SetPoint("LEFT", row, "LEFT", 156, 0)
	row.Wants:SetWidth(520 - 156 - 2 * (BTN_W + W.GUT))
	for _, fs in ipairs({ row.Name, row.Wants }) do
		if fs.SetWordWrap then fs:SetWordWrap(false) end
	end
	row.Decline = W.CreateButton(row, L["CTEAM_DECLINE"] or "Decline", function() Decline(row) end, { width = BTN_W })
	row.Decline:SetPoint("RIGHT", row, "RIGHT", 0, 0)
	row.Approve = W.CreateButton(row, L["CTEAM_APPROVE"] or "Approve", function() Approve(row) end,
		{ width = BTN_W, tone = "primary" })
	row.Approve:SetPoint("RIGHT", row.Decline, "LEFT", -W.GUT, 0)
	row.Added = W.CreateText(row, "caption", nil, "LEFT")
	row.Added:SetTextColor(W.Colour("positive"))
	row.Added:SetPoint("LEFT", row, "LEFT", 0, 0)
	row.Added:SetPoint("RIGHT", row, "RIGHT", 0, 0)
	if row.Added.SetWordWrap then row.Added:SetWordWrap(false) end
	return row
end

local function BuildStrip(pane)
	local card = W.CreateCard(pane, "", PANE_W, STRIP_CHROME_H + STRIP_ROW_H,
		{ note = L["CTEAM_REQ_NOTE"] or "this session · max 20" })
	card.rows = {}
	return card
end

local function PaintName(fs, name, cl)
	fs:SetText(W.SafeText(name))
	local colour = cl and type(RAID_CLASS_COLORS) == "table" and RAID_CLASS_COLORS[cl]
	if colour then
		fs:SetTextColor(colour.r, colour.g, colour.b)
	else
		fs:SetTextColor(W.Colour("textMuted"))
	end
end

-- The strip's rows: the officer's queue, oldest first, then the requests resolved in the last 2 s.
local function StripEntries(teamId, team)
	local queue = PRM.Join and PRM.Join:Queue(teamId) or {}
	local waiting = {}
	for _, q in ipairs(queue) do waiting[q.name] = q.cl or false end
	for name, cl in pairs(TeamTab._listed[teamId] or {}) do       -- gone because another officer added them
		if waiting[name] == nil and OnRoster(team, name) and not (TeamTab._resolved[teamId] or {})[name] then
			MarkResolved(teamId, name, cl)
		end
	end
	TeamTab._listed[teamId] = waiting

	local resolved = TeamTab._resolved[teamId] or {}
	local entries, done = {}, {}
	for _, q in ipairs(queue) do
		if not resolved[q.name] then entries[#entries + 1] = { name = q.name, cl = q.cl } end
	end
	local pending = #entries
	for name in pairs(resolved) do done[#done + 1] = name end
	table.sort(done)
	for _, name in ipairs(done) do
		entries[#entries + 1] = { name = name, cl = resolved[name].cl, added = true }
	end
	return entries, pending
end

-- Returns false when there is nothing to show.
local function FillStrip(card, teamId, team)
	local entries, pending = StripEntries(teamId, team)
	if #entries == 0 then return false end
	local teamName = TeamName(team)
	card:SetTitle(string.format(L["CTEAM_REQ_TITLE"] or "Join requests (%d)", pending))
	for i, e in ipairs(entries) do
		local row = card.rows[i]
		if not row then
			row = BuildStripRow(card, i)
			card.rows[i] = row
		end
		row.teamId, row.player, row.cl = teamId, e.name, e.cl
		local added = e.added == true
		PaintName(row.Name, e.name, e.cl)
		row.Wants:SetText(string.format(L["CTEAM_REQ_ROW"] or "wants to join %s", teamName))
		row.Added:SetText(added
			and string.format(L["CTEAM_REQ_ADDED"] or "%s added to %s.", W.SafeText(e.name), teamName) or "")
		row.Name:SetShown(not added)
		row.Wants:SetShown(not added)
		row.Approve:SetShown(not added)
		row.Decline:SetShown(not added)
		row.Added:SetShown(added)
		row:Show()
	end
	for i = #entries + 1, #card.rows do card.rows[i]:Hide() end
	card:SetHeight(STRIP_CHROME_H + #entries * STRIP_ROW_H)
	return true
end

------------------------------------------------
-- Officers card (AD-41 §7.1, §7.2)
------------------------------------------------
local function RoleWord(role)
	if role == "CREATOR" then return L["CTEAM_ROLE_LEADER"] or "Leader" end
	if role == "MASTER_LOOTER" then return L["CTEAM_ROLE_ML"] or "Master Looter" end
	return L["CTEAM_ROLE_COLEADER"] or "Co-Leader"
end

-- The Leader first, then Co-Leaders before Master Looters, each by name.
local function Authority(team)
	local list = {}
	for name, role in pairs(type(team.roles.officers) == "table" and team.roles.officers or {}) do
		if ROLE_RANK[role] and name ~= team.roles.creator then list[#list + 1] = { name = name, role = role } end
	end
	table.sort(list, function(a, b)
		if a.role ~= b.role then return ROLE_RANK[a.role] < ROLE_RANK[b.role] end
		return a.name < b.name
	end)
	table.insert(list, 1, { name = team.roles.creator, role = "CREATOR" })
	return list
end

local function IsArmed(row)
	local armed = TeamTab._armed
	return armed ~= nil and armed.teamId == row.teamId and armed.name == row.player
end

local function RevokeLabel(row)
	return IsArmed(row) and (L["CTEAM_REVOKE_CONFIRM"] or "Confirm revoke?") or (L["CTEAM_REVOKE"] or "Revoke")
end

-- The button's label cannot name the team, so its tooltip does (RC-5, AC-35.10).
local function ShowRevokeTip(row)
	local team = row.teamId and PRM:ResolveTeam(row.teamId)
	if not (GameTooltip and team) then return end
	GameTooltip:SetOwner(row.Revoke, "ANCHOR_RIGHT")
	GameTooltip:SetText(string.format(L["CTEAM_REVOKE_TIP"] or "Revoke %s as %s of %s (Community Team)?",
		W.SafeText(row.player), RoleWord(row.role), TeamName(team)), 1, 0.82, 0, 1, true)
	GameTooltip:Show()
end

local function HideTip(owner)
	if GameTooltip and GameTooltip.IsOwned and GameTooltip:IsOwned(owner) then GameTooltip:Hide() end
end

local function Disarm()
	local armed = TeamTab._armed
	if not armed then return end
	TeamTab._armed = nil
	local b = armed.button
	b:SetText(L["CTEAM_REVOKE"] or "Revoke")
	if not (b:IsVisible() and b.IsMouseOver and b:IsMouseOver()) then HideTip(b) end
end

local function AuthorRole(teamId, kind, fields)
	local ok, why = PRM.Trust:AuthorRoles(teamId, kind, fields)
	if not ok then
		if why == "demote_revoke_first" then
			CommDKP:Print(string.format(L["CTEAM_GRANT_DEMOTE"] or "Revoke %s first, then grant Master Looter.",
				W.SafeText(fields.who)))
		else
			Failed(why)
		end
	end
	PRM.Dialogs:RefreshMainUI(teamId)
	return ok
end

-- First click arms the confirmation for 3 s; a second one within it revokes.
local function Revoke(row)
	local teamId, name = row.teamId, row.player
	if not (teamId and name) then return end
	if IsArmed(row) then
		Disarm()
		AuthorRole(teamId, "REVOKE", { who = name })
		return
	end
	Disarm()
	local entry = { teamId = teamId, name = name, button = row.Revoke }
	TeamTab._armed = entry
	row.Revoke:SetText(RevokeLabel(row))
	ShowRevokeTip(row)
	C_Timer.After(REVOKE_SECONDS, function()
		if TeamTab._armed ~= entry then return end
		Disarm()
		TeamTab:Refresh()
	end)
end

local function RowFrame(card, h)
	local row = CreateFrame("Frame", nil, card.Body)
	row:SetHeight(h)
	return row
end

local function PlaceRow(card, row, y)
	row:ClearAllPoints()
	row:SetPoint("TOPLEFT", card.Body, "TOPLEFT", W.PAD, -y)
	row:SetPoint("TOPRIGHT", card.Body, "TOPRIGHT", -W.PAD, -y)
	row:Show()
end

local function SmallButton(row, text, width, onClick)
	local b = W.CreateButton(row, text, onClick, { width = width })
	b:SetHeight(OFFICER_ROW_H)
	return b
end

local function BuildOfficerRow(card)
	local row = RowFrame(card, OFFICER_ROW_H)
	row.Badge = row:CreateTexture(nil, "ARTWORK")
	row.Badge:SetSize(14, 14)
	row.Badge:SetPoint("LEFT", row, "LEFT", 0, 0)
	row.Name = W.CreateText(row, "body", nil, "LEFT")
	row.Name:SetPoint("LEFT", row, "LEFT", 20, 0)
	row.Name:SetWidth(168)
	row.Role = W.CreateText(row, "caption", nil, "LEFT", "textMuted")
	row.Role:SetPoint("LEFT", row, "LEFT", 194, 0)
	row.Role:SetWidth(100)
	for _, fs in ipairs({ row.Name, row.Role }) do
		if fs.SetWordWrap then fs:SetWordWrap(false) end
	end
	row.Revoke = SmallButton(row, L["CTEAM_REVOKE"] or "Revoke", 116, function() Revoke(row) end)
	row.Revoke:SetPoint("RIGHT", row, "RIGHT", 0, 0)
	row.Revoke:HookScript("OnEnter", function() ShowRevokeTip(row) end)
	row.Revoke:HookScript("OnLeave", function(self)
		if not IsArmed(row) then HideTip(self) end              -- armed: the tooltip stays for the whole confirmation
	end)
	row.Transfer = SmallButton(row, L["CTEAM_TRANSFER_ROW"] or "Transfer…", 90, function()
		PRM.Dialogs:OpenTransfer(row.teamId, row.player)
	end)
	row.Transfer:SetPoint("RIGHT", row.Revoke, "LEFT", -W.GUT, 0)
	return row
end

local function FillOfficerRow(row, teamId, team, officer, manage)
	row.teamId, row.player, row.role = teamId, officer.name, officer.role
	W.SetGlyph(row.Badge, ROLE_GLYPH[officer.role])
	row.Name:SetText(W.SafeText(officer.name))
	local roster = RosterRow(team, officer.name)
	local colour = roster and type(RAID_CLASS_COLORS) == "table" and RAID_CLASS_COLORS[roster.class]
	if colour then
		row.Name:SetTextColor(colour.r, colour.g, colour.b)
	else
		row.Name:SetTextColor(W.Colour("text"))
	end
	row.Role:SetText(RoleWord(officer.role))
	row.Revoke:SetShown(manage and officer.role ~= "CREATOR")
	row.Transfer:SetShown(manage and officer.role == "CO_LEADER")
	row.Revoke:SetText(RevokeLabel(row))
	if IsArmed(row) and TeamTab._armed.button ~= row.Revoke then     -- the list moved under an armed confirmation
		HideTip(TeamTab._armed.button)
		TeamTab._armed.button = row.Revoke
		ShowRevokeTip(row)
	end
end

-- The roster name typed in full (any case), or nil.
local function RosterName(team, text)
	local wanted = text:lower()
	for _, row in pairs(RosterRows(team)) do
		if type(row) == "table" and type(row.player) == "string" and row.player:lower() == wanted then return row.player end
	end
end

-- The only roster name that starts with text (2 characters or more) and is longer than it, or nil.
local function Completion(team, text)
	if #text < 2 or RosterName(team, text) then return nil end
	local wanted, found = text:lower(), nil
	for _, row in pairs(RosterRows(team)) do
		local name = type(row) == "table" and row.player
		if type(name) == "string" and name:lower():sub(1, #wanted) == wanted then
			if found and found ~= name then return nil end
			found = name
		end
	end
	return found
end

local function UpdateGhost(grant)
	local team = grant.teamId and PRM:ResolveTeam(grant.teamId)
	local text = grant.Name:GetText() or ""
	local full = team and Completion(team, text) or nil
	grant.completion = full
	if not full then
		grant.Ghost:SetText("")
		return
	end
	grant.Measure:SetText(W.SafeText(text))
	local width = (grant.Measure.GetStringWidth and grant.Measure:GetStringWidth()) or 0
	grant.Ghost:ClearAllPoints()
	grant.Ghost:SetPoint("LEFT", grant.Name, "LEFT", 5 + width, 0)
	grant.Ghost:SetText(W.SafeText(full:sub(#text + 1)))
end

local function AcceptCompletion(grant)
	local full = grant.completion
	if not full then return end
	grant.Name:SetText(full)
	if grant.Name.SetCursorPosition then grant.Name:SetCursorPosition(#full) end
	UpdateGhost(grant)
end

local function SetGrantRole(grant, role)
	grant.role = role
	grant.Role:SetText(RoleWord(role))
end

local function SubmitGrant(grant)
	local teamId = grant.teamId
	local team = teamId and PRM:ResolveTeam(teamId)
	if not team then return end
	local text = (grant.Name:GetText() or ""):match("^%s*(.-)%s*$")
	if text == "" then return end
	local who = RosterName(team, text)
	if not who then
		CommDKP:Print(string.format(L["CTEAM_GRANT_NOTROSTER"] or "%s is not on this team's roster.", W.SafeText(text)))
		return
	end
	if who == team.roles.creator then
		Failed("creator")
		return
	end
	if AuthorRole(teamId, "GRANT", { who = who, role = grant.role }) then
		grant.Name:SetText("")
		grant.Name:ClearFocus()
		UpdateGhost(grant)
	end
end

local function BuildGrant(card)
	local grant = RowFrame(card, W.H)
	local label = W.CreateText(grant, "label", L["CTEAM_GRANT"] or "Grant:", "LEFT", "text")
	label:SetPoint("LEFT", grant, "LEFT", 0, 0)

	local eb = CreateFrame("EditBox", nil, grant)
	grant.Name = eb
	eb:SetPoint("LEFT", grant, "LEFT", GRANT_LABEL_W, 0)
	eb:SetSize(GRANT_NAME_W, W.H)
	eb:SetAutoFocus(false)
	eb:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
	eb:SetScript("OnTextChanged", function() UpdateGhost(grant) end)
	eb:SetScript("OnTabPressed", function() AcceptCompletion(grant) end)
	eb:SetScript("OnEnterPressed", function() AcceptCompletion(grant) end)
	W.StyleEditBox(eb, { placeholder = L["CTEAM_GRANT_HINT"] or "Name (roster autocomplete)" })
	grant.Ghost = W.CreateText(eb, "body", nil, "LEFT", "textMuted")
	grant.Ghost:SetPoint("LEFT", eb, "LEFT", 5, 0)
	grant.Measure = W.CreateText(eb, "body", nil, "LEFT")
	grant.Measure:Hide()

	grant.Role = W.CreateDropdown(grant, { width = GRANT_ROLE_W })
	grant.Role:SetPoint("LEFT", eb, "RIGHT", W.GUT, 0)
	CommDKP.DD:UIDropDownMenu_Initialize(grant.Role, function(_, level)
		local DD = CommDKP.DD
		for _, role in ipairs({ "CO_LEADER", "MASTER_LOOTER" }) do
			local info = DD:UIDropDownMenu_CreateInfo()
			info.text, info.checked = RoleWord(role), grant.role == role
			info.tooltipTitle = RoleWord(role)
			info.tooltipText = role == "CO_LEADER"
				and (L["CTEAM_TIP_COLEADER"] or "Roster, DKP, awards.\nNot: settings, officers, transfer.")
				or (L["CTEAM_TIP_ML"] or "Awards, bidding, timer, item prices only.")
			info.tooltipOnButton = true
			info.func = function() SetGrantRole(grant, role) end
			DD:UIDropDownMenu_AddButton(info, level)
		end
	end)
	SetGrantRole(grant, "CO_LEADER")

	grant.Button = W.CreateButton(grant, L["CTEAM_GRANT_BTN"] or "Grant", function() SubmitGrant(grant) end,
		{ width = 70, tone = "primary" })
	grant.Button:SetPoint("LEFT", grant.Role, "RIGHT", W.GUT, 0)
	return grant
end

-- AC-35.9: my other characters on this computer (this realm and faction) that are active on the roster and hold no
-- authority yet. Local data only: nothing here is ever sent.
local function AltCandidates(team)
	local list, archive = {}, team.mat and team.mat.Archive and team.mat.Archive[BUCKET] or {}
	for _, key in ipairs(PRM.Store:GetLocalAlts()) do
		local name = PRM.Store.CanonicalName(key:match("^[^:]*:(.+)$"))
		if name and OnRoster(team, name) and not (archive[name] and archive[name].deleted)
			and name ~= team.roles.creator and not team.roles.officers[name] then
			list[#list + 1] = name
			if #list == ALT_MAX then break end
		end
	end
	return list
end

local function BuildAltRow(card)
	local row = RowFrame(card, OFFICER_ROW_H)
	row.Button = SmallButton(row, L["CTEAM_ALT_BTN"] or "Make Co-Leader", 120, function()
		if row.teamId and row.player then AuthorRole(row.teamId, "GRANT", { who = row.player, role = "CO_LEADER" }) end
	end)
	row.Button:SetPoint("RIGHT", row, "RIGHT", 0, 0)
	row.Text = W.CreateText(row, "caption", nil, "LEFT", "textMuted")
	row.Text:SetPoint("LEFT", row, "LEFT", 0, 0)
	row.Text:SetPoint("RIGHT", row.Button, "LEFT", -W.GUT, 0)
	if row.Text.SetWordWrap then row.Text:SetWordWrap(false) end
	return row
end

local function BuildOfficersCard(pane)
	local card = W.CreateCard(pane, "", PANE_W, CARD_CHROME_H + OFFICER_STRIDE)
	card.rows, card.alts = {}, {}
	card.Grant = BuildGrant(card)
	card.Foot = W.CreateText(card.Body, "caption", L["CTEAM_ONLY_LEADER"] or "Only the Leader can change officers.",
		"LEFT", "textMuted")
	card:HookScript("OnHide", function(self)
		self.Grant.Name:ClearFocus()
		Disarm()
	end)
	return card
end

local function FillOfficers(card, teamId, team, ctx)
	local manage = CommDKP:CanManage("roles.edit", nil, ctx) and true or false
	if manage then
		card:SetTitle(L["CTEAM_OFFICERS"] or "Team Officers")
		card:SetNote(string.format(L["CTEAM_AUTHORITY"] or "Authority v%d", team.roles.rv))
	else
		card:SetTitle(L["CTEAM_WHO"] or "Who has authority")
		card:SetNote(string.format(L["CTEAM_AUTHORITY_BY"] or "Authority v%d · set by %s",
			team.roles.rv, W.SafeText(team.roles.creator)))
		Disarm()
	end

	local y, list = 4, Authority(team)
	for i, officer in ipairs(list) do
		local row = card.rows[i]
		if not row then
			row = BuildOfficerRow(card)
			card.rows[i] = row
		end
		FillOfficerRow(row, teamId, team, officer, manage)
		PlaceRow(card, row, y)
		y = y + OFFICER_STRIDE
	end
	for i = #list + 1, #card.rows do card.rows[i]:Hide() end

	local grant = card.Grant
	if grant.teamId ~= teamId then                              -- never carry a half-typed grant to another team
		grant.teamId = teamId
		grant.Name:SetText("")
		SetGrantRole(grant, "CO_LEADER")
	end
	if manage then
		card.Foot:Hide()
		PlaceRow(card, grant, y + 4)
		UpdateGhost(grant)
		y = y + 4 + LINE_H
	else
		grant.Name:ClearFocus()
		grant:Hide()
		card.Foot:ClearAllPoints()
		card.Foot:SetPoint("TOPLEFT", card.Body, "TOPLEFT", W.PAD, -y - 4)
		card.Foot:Show()
		y = y + OFFICER_STRIDE
	end

	local alts = manage and AltCandidates(team) or {}
	for i, name in ipairs(alts) do
		local row = card.alts[i]
		if not row then
			row = BuildAltRow(card)
			card.alts[i] = row
		end
		row.teamId, row.player = teamId, name
		row.Text:SetText(string.format(L["CTEAM_ALT"] or "Your alt %s is on the roster.", W.SafeText(name)))
		PlaceRow(card, row, y)
		y = y + OFFICER_STRIDE
	end
	for i = #alts + 1, #card.alts do card.alts[i]:Hide() end
	card:SetHeight(CARD_CHROME_H + y)
end

------------------------------------------------
-- Team Settings card (AD-41 §7.5; Creator only)
------------------------------------------------
local function SetDkpOthers(teamId, checked)
	local why, ops
	PRM:WithContext(PRM:TeamContext(teamId), function()
		local _
		_, why, ops = PRM.Ops:Append(teamId, "SETTINGS", { g = "team", v = { dkpOthers = checked } })
		for _, op in ipairs(ops or {}) do PRM.Wire:Send(teamId, "OP", op) end
	end)
	if not ops then Failed(why) end
	if PRM.Ops:IsPending(teamId) then PRM.Ops:MaterializeNow(teamId) end     -- the box redraws from the team's settings
	TeamTab:Refresh()
end

local function BuildSettingsCard(pane)
	local card = W.CreateCard(pane, L["CTEAM_SETTINGS"] or "Team Settings", PANE_W, CARD_CHROME_H + LINE_H,
		{ note = L["CTEAM_SETTINGS_NOTE"] or "this team only" })
	card.AllowDkp = W.CreateCheckbox(card.Body, nil, L["CTEAM_ALLOWDKP"] or "Allow !dkp for other players", function(self)
		if card.teamId then SetDkpOthers(card.teamId, self:GetChecked() and true or false) end
	end)
	card.AllowDkp:SetPoint("TOPLEFT", card.Body, "TOPLEFT", W.PAD, -8)
	local label = card.AllowDkp.Text
	label:SetWidth(CHECK_LABEL_W)                                 -- long locales must not reach the button
	label:SetJustifyH("LEFT")
	if label.SetWordWrap then label:SetWordWrap(false) end
	card.DkpRules = W.CreateButton(card.Body, L["DKPMODES"] or "Looting Modes", function()
		if CommDKP:CanManage("settings.edit") then CommDKP:ToggleDKPModesWindow() end
	end, { width = RULES_BTN_W })
	card.DkpRules:SetHeight(W.H)
	card.DkpRules:SetPoint("TOPRIGHT", card.Body, "TOPRIGHT", -W.PAD, -8)
	card.DkpRules:HookScript("OnEnter", function(self)
		if not GameTooltip then return end
		GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
		GameTooltip:SetText(L["DKPMODES"] or "Looting Modes", 1, 0.82, 0, 1, true)
		GameTooltip:AddLine(L["CTEAM_DKPRULES_TT"]
			or "Open Looting Modes for this team: how loot is priced, bid and awarded. Award values and bid defaults are on the Options tab.",
			1, 1, 1, true)
		GameTooltip:Show()
	end)
	card.DkpRules:HookScript("OnLeave", HideTip)
	return card
end

------------------------------------------------
-- Quarantine band (AD-41 §8.6, prm_08 G)
------------------------------------------------
local function BuildBand(pane)
	local band = CreateFrame("Frame", nil, pane)
	band:SetSize(PANE_W, BAND_H)
	local r, g, b = W.Colour("negative")
	band.Wash = band:CreateTexture(nil, "BACKGROUND")
	band.Wash:SetAllPoints()
	band.Wash:SetColorTexture(r, g, b, BAND_WASH)
	band.Rail = band:CreateTexture(nil, "BORDER")
	band.Rail:SetPoint("TOPLEFT", band, "TOPLEFT", 0, 0)
	band.Rail:SetPoint("BOTTOMLEFT", band, "BOTTOMLEFT", 0, 0)
	band.Rail:SetWidth(BAND_RAIL_W)
	band.Rail:SetColorTexture(r, g, b, 1)
	band.Icon = band:CreateTexture(nil, "ARTWORK")
	band.Icon:SetSize(14, 14)
	band.Icon:SetPoint("LEFT", band, "LEFT", W.PAD, 0)
	band.Icon:SetTexture(ALERT_ICON)
	band.Review = W.CreateButton(band, L["CTEAM_REVIEW"] or "Review", function()
		if band.teamId then PRM.Dialogs:OpenQuarantineReview(band.teamId) end
	end, { width = BTN_W })
	band.Review:SetPoint("RIGHT", band, "RIGHT", -W.GUT, 0)
	band.Text = W.CreateText(band, "caption", nil, "LEFT", "text")
	band.Text:SetPoint("LEFT", band, "LEFT", W.PAD + 20, 0)
	band.Text:SetPoint("RIGHT", band.Review, "LEFT", -W.GUT, 0)
	if band.Text.SetWordWrap then band.Text:SetWordWrap(false) end
	return band
end

-- Returns false when nothing is held.
local function FillBand(band, teamId, team)
	local held = type(team.quarantine) == "table" and team.quarantine or {}
	if #held == 0 then return false end
	local seen, authors, first = {}, 0, nil
	for _, q in ipairs(held) do
		if not seen[q.a] then
			seen[q.a] = true
			authors, first = authors + 1, first or q.a
		end
	end
	band.teamId = teamId
	if authors == 1 then
		band.Text:SetText(string.format(L["CTEAM_QBAND1"] or "%d ops by %s arrived after their revocation.",
			#held, W.SafeText(first)))
	else
		band.Text:SetText(string.format(L["CTEAM_QBANDN"] or "%d ops by %d former officers arrived after their revocation.",
			#held, authors))
	end
	return true
end

------------------------------------------------
-- Lifecycle card (AD-41 §6.3, §8)
------------------------------------------------
local function CardButton(card, text, width, tone, open)
	return W.CreateButton(card.Body, text, function()
		if card.teamId then PRM.Dialogs[open](PRM.Dialogs, card.teamId) end
	end, { width = width, tone = tone })
end

local function BuildLifecycleCard(pane)
	local card = W.CreateCard(pane, L["CTEAM_LIFECYCLE"] or "Team Lifecycle", PANE_W, CARD_CHROME_H + LINE_H)
	card.Rename = CardButton(card, L["CTEAM_RENAME_BTN"] or "Rename…", 100, nil, "OpenRename")
	card.Rename:SetPoint("TOPLEFT", card.Body, "TOPLEFT", W.PAD, -6)
	card.Transfer = CardButton(card, L["CTEAM_TRANSFER_BTN"] or "Transfer Leadership…", 160, nil, "OpenTransfer")
	card.Transfer:SetPoint("LEFT", card.Rename, "RIGHT", W.GUT, 0)
	card.Dissolve = CardButton(card, L["CTEAM_DISSOLVE_BTN"] or "Dissolve Team…", 130, "caution", "OpenDissolve")
	card.Dissolve:SetPoint("LEFT", card.Transfer, "RIGHT", W.GUT, 0)
	if card.Transfer.SetMotionScriptsWhileDisabled then card.Transfer:SetMotionScriptsWhileDisabled(true) end
	card.Transfer:HookScript("OnEnter", function(self)
		if self:IsEnabled() or not GameTooltip then return end
		GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
		local tip = L["CTEAM_NEED_COLEADER"] or "Grant a Co-Leader first."
		if card.cdkpRO then
			tip = card.cdkpRO == "unknown" and (L["CTEAM_ARCH_UNKNOWN"] or "This team was saved by a newer version of CommunityDKP Forever, so it is read-only in this version. Update the addon to edit it.")
				or (L["CTEAM_ARCH_V2"] or "This team was upgraded by CommunityDKP Forever v2.0.0, so it is read-only in this version. Update to v2 to edit it.")
		end
		GameTooltip:SetText(tip, 1, 0.82, 0, 1, true)
		GameTooltip:Show()
	end)
	card.Transfer:HookScript("OnLeave", HideTip)

	card.Leave = CardButton(card, L["CTEAM_LEAVE_BTN"] or "Leave Team", 110, "caution", "OpenLeave")
	card.Leave:SetPoint("TOPLEFT", card.Body, "TOPLEFT", W.PAD, -6)
	card.Delete = CardButton(card, L["CTEAM_DELETE_BTN"] or "Delete Local Archive…", 170, "caution", "OpenDeleteArchive")
	card.Delete:SetPoint("TOPLEFT", card.Body, "TOPLEFT", W.PAD, -6)

	card.Note = W.CreateText(card.Body, "caption", nil, "LEFT", "textMuted")
	card.Note:SetPoint("TOPLEFT", card.Body, "TOPLEFT", W.PAD, -8 - LINE_H)
	card.Note:SetPoint("TOPRIGHT", card.Body, "TOPRIGHT", -W.PAD, -8 - LINE_H)
	return card
end

local function HasCoLeader(team)
	for _, role in pairs(type(team.roles.officers) == "table" and team.roles.officers or {}) do
		if role == "CO_LEADER" then return true end
	end
	return false
end

-- The Creator is offered Rename, Transfer and Dissolve instead of Leave; an archive offers only its local deletion.
local function FillLifecycle(card, teamId, team)
	local archived = PRM.Store:IsArchivedFor(PRM.Store:GetMyCharKey(), teamId)
	local leads = not archived and PRM.Roles.RoleOf(team, CommDKP:GetPlayerName()) == "CREATOR"
	local member = not archived and not leads
	card.teamId = teamId
	card.Rename:SetShown(leads)
	card.Transfer:SetShown(leads)
	card.Dissolve:SetShown(leads)
	local ro = PRM.Store:IsTeamReadOnly(teamId)                  -- AD-75 §4.4: upgraded / unknown schema, nothing may change
	card.cdkpRO = ro and (PRM.Store:TeamReadOnlyReason(team) == "unknown" and "unknown" or "upgraded") or nil
	card.Transfer:SetEnabled(leads and not ro and HasCoLeader(team))
	card.Leave:SetShown(member)
	card.Delete:SetShown(archived)
	for _, btn in ipairs({ card.Rename, card.Dissolve, card.Leave, card.Delete }) do btn:SetEnabled(not ro) end
	local note
	if ro then
		local why = PRM.Store:TeamReadOnlyReason(team)
		note = why == "unknown" and (L["CTEAM_ARCH_UNKNOWN"] or "This team was saved by a newer version of CommunityDKP Forever, so it is read-only in this version. Update the addon to edit it.")
			or (L["CTEAM_ARCH_V2"] or "This team was upgraded by CommunityDKP Forever v2.0.0, so it is read-only in this version. Update to v2 to edit it.")
	elseif archived then
		note = L["CTEAM_DELETE_NOTE"] or "Only this computer. Never touches other members."
	elseif member then
		note = L["CTEAM_LEADER_ONLY"] or "Rename, Transfer and Dissolve are Leader only."
	end
	card.Note:SetText(note or "")
	card.Note:SetShown(note ~= nil)
	card:SetHeight(CARD_CHROME_H + LINE_H + (ro and 36 or note and 20 or 0))   -- the read-only note wraps to 2 lines
end

------------------------------------------------
-- Pane
------------------------------------------------
local function Stack(pane, cards)
	local y = 0
	for _, card in ipairs(cards) do
		card:ClearAllPoints()
		card:SetPoint("TOPLEFT", pane, "TOPLEFT", 0, -y)
		card:Show()
		y = y + card:GetHeight() + W.GUT
	end
	return max(0, y - W.GUT)
end

-- Rebuilds the stack for the viewed team and my role in it. Reads with explicit contexts, so it may run anywhere.
local function FillPane(pane, teamId, team, ctx)
	local officer = CommDKP:CanManage("roster.edit", nil, ctx)     -- Creator or Co-Leader, active team and membership
	local cards = {}

	if officer and FillBand(pane.QuarantineBand, teamId, team) then cards[#cards + 1] = pane.QuarantineBand
	else pane.QuarantineBand:Hide() end

	if officer and FillStrip(pane.Strip, teamId, team) then cards[#cards + 1] = pane.Strip
	else pane.Strip:Hide() end

	local code = officer and PRM.Dialogs.CodeFor(teamId) or nil
	if code then
		local box = pane.CodeCard.Box
		if box.cdkpCode ~= code or box:GetText() ~= code then box:SetCode(code) end
		cards[#cards + 1] = pane.CodeCard
	else
		pane.CodeCard:Hide()
	end

	FillOfficers(pane.Officers, teamId, team, ctx)             -- every member sees who has authority
	cards[#cards + 1] = pane.Officers

	if CommDKP:CanManage("settings.edit", nil, ctx) then
		local settings = pane.Settings
		settings.teamId = teamId
		settings.AllowDkp:SetChecked(not (team.db and team.db.prm and team.db.prm.allowDkpOthers == false))
		cards[#cards + 1] = settings
	else
		pane.Settings:Hide()
	end

	FillLifecycle(pane.Lifecycle, teamId, team)
	cards[#cards + 1] = pane.Lifecycle

	local height = Stack(pane, cards)
	pane:SetHeight(max(1, height))
	return height
end

local function BuildPane(tab)
	local pane = CreateFrame("Frame", nil, tab)
	pane:SetPoint("TOPLEFT", tab, "TOPLEFT", 0, 0)
	pane:SetSize(PANE_W, 1)
	pane:Hide()
	pane.QuarantineBand = BuildBand(pane)
	pane.QuarantineBand:Hide()
	pane.Strip = BuildStrip(pane)
	pane.Strip:Hide()
	pane.CodeCard = BuildCodeCard(pane)
	pane.CodeCard:Hide()
	pane.Officers = BuildOfficersCard(pane)
	pane.Officers:Hide()
	pane.Settings = BuildSettingsCard(pane)
	pane.Settings:Hide()
	pane.Lifecycle = BuildLifecycleCard(pane)
	pane.Lifecycle:Hide()
	pane:HookScript("OnHide", function(self)
		self.CodeCard.Box:ClearFocus()
		self.Officers.Grant.Name:ClearFocus()
		Disarm()                                               -- a hidden pane keeps no confirmation armed
	end)
	return pane
end

------------------------------------------------
-- AD-41 §6.2, AD-44 §2.4
------------------------------------------------
-- The Manage DKP Roster tab (built by ManageEntries).
function TeamTab:Attach(tab)
	if not tab then return end
	self.rosterTab = tab
end

-- The Manage Team tab: the pane is built once.
function TeamTab:AttachTeam(tab)
	if not tab then return end
	tab.TeamPane = tab.TeamPane or BuildPane(tab)
	self.teamTab, self.TeamPane = tab, tab.TeamPane
end

-- Every roster card ever built on this tab is re-anchored, so a rebuilt tab leaves no card behind.
local function PlaceRoster(tab, y, shown)
	tab.cdkpRosterCards = tab.cdkpRosterCards or {}
	if tab.AddEntriesCard then tab.cdkpRosterCards[tab.AddEntriesCard] = true end
	for card in pairs(tab.cdkpRosterCards) do
		card:ClearAllPoints()
		card:SetPoint("TOPLEFT", tab, "TOPLEFT", 0, y)
		card:SetShown(shown)
	end
end

local function ApplyRoster(tab, inTeam)
	PlaceRoster(tab, 0, true)
	if inTeam then
		tab:SetHeight(PANE_MIN_H)
	elseif tab.LayoutWhitelistCard then
		tab.LayoutWhitelistCard()                                  -- the Guild pane has its own height
	end
	if tab.ApplyRosterTools then tab.ApplyRosterTools() end        -- AD-43 §4.1
end

local function ApplyTeam(tab, teamId, team, ctx)
	local pane = tab.TeamPane
	if not teamId then
		pane:Hide()
		return
	end
	pane:Show()
	local height = FillPane(pane, teamId, team, ctx)
	tab:SetHeight(max(PANE_MIN_H, height))
end

function TeamTab:Apply()
	local teamId, team, ctx = ActiveTeam()
	if self.rosterTab then ApplyRoster(self.rosterTab, teamId ~= nil) end
	if self.teamTab then ApplyTeam(self.teamTab, teamId, team, ctx) end
end

function TeamTab:Refresh()
	self:Apply()
end

------------------------------------------------
-- Redraw triggers
------------------------------------------------
local function Redraw()
	xpcall(function() TeamTab:Refresh() end, geterrorhandler())
end

local setMode = CommDKP.SetUIMode
function CommDKP:SetUIMode(mode, opts)
	local ok, why = setMode(self, mode, opts)
	if ok then
		-- On an open roster tab the Guild Leader controls must follow the mode too: their OnShow check runs again.
		local tab = TeamTab.rosterTab
		local onShow = tab and tab:IsVisible() and tab:GetScript("OnShow")
		if onShow then xpcall(function() onShow(tab) end, geterrorhandler()) end
		Redraw()
	end
	return ok, why
end

local refresh = PRM.RefreshTeamUI
function PRM:RefreshTeamUI(teamId)
	refresh(self, teamId)
	local ctx = PRM:GetActiveContext()
	if PRM:IsPRMContext(ctx) and ctx.teamId == teamId then Redraw() end
end

if PRM.Join and PRM.Join.listeners then
	PRM.Join.listeners[function(event, teamId)
		if event ~= "queue" then return end
		local ctx = PRM:GetActiveContext()
		if PRM:IsPRMContext(ctx) and ctx.teamId == teamId then Redraw() end
	end] = true
end
