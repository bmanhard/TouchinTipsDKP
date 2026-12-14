if select(2, ...).AbortLoadForMigration then return end
--[[
	CDKP-034 (AD-40 §3, §5): the Community Teams shell. Option 1 top-mounted folder tabs (UX §15.0), the 38 px Context
	Bar, the team picker wiring, the two-card empty state, CommDKP:SetUIMode and the one-time intro tooltip. Insecure
	frames only (combat-safe).
	Theme painters read their `owner` argument only (weak-key rule, Theme.lua).
--]]

local _, core = ...
local CommDKP = core.CommDKP
local PRM = CommDKP.PRM
local L = core.L
local W = CommDKP.Widgets

local CB = {}
PRM.ContextBar = CB

PRM.uiMode = "GM"        -- AD-40 R40-1: the UI mode, kept apart from the active data context

local max, min, floor, ceil = math.max, math.min, math.floor, math.ceil

local MEDIA = "Interface\\AddOns\\TouchinTipsDKP\\Media\\Textures\\"
local TEX_CORNER, TEX_PIPS = MEDIA .. "cdkp-tab-corner", MEDIA .. "cdkp-pip-states"
local SetGlyph = W.SetGlyph

-- cdkp-tab-corner.tga (UX §15.0): top-left cells; the top-right piece mirrors with left > right
local CORNER = {
	fill     = { { 0,   0.375, 0,   0.375 }, { 0.375, 0,   0,   0.375 } },
	border1  = { { 0.5, 0.875, 0,   0.375 }, { 0.875, 0.5, 0,   0.375 } },
	border2  = { { 0,   0.375, 0.5, 0.875 }, { 0.375, 0,   0.5, 0.875 } },
	keyline  = { { 0.5, 0.875, 0.5, 0.875 }, { 0.875, 0.5, 0.5, 0.875 } },
}

local TAB_GUILD_W, TAB_COMMUNITY_W, TAB_GAP, PAIR_MAX = 124, 176, 4, 446
local TAB_H_ACTIVE, TAB_H_INACTIVE = 30, 27
local TAB_BASELINE_Y = 3                       -- D-38.5: tab and trim bottoms, above f TOP (UX "TAB_SIT_Y")
local TRIM_H = 2
local TRIM_LEFT_X, TRIM_RIGHT_X = 30, -14      -- from f TOPLEFT (under the medallion) / TOPRIGHT (tucked under [X])
local CLOSE_NUDGE_Y = 2                        -- D-38.9: template [X] raised from its y 3; use 3 if Gate 2 shows any sliver of line above it
local RIM_W = 2
local RIM_L, RIM_R, RIM_B = 2, 0, -2           -- inset of each rim side from f's edge (positive = inward, negative = outward)
local RIM_LEFT_TOP_Y, RIM_RIGHT_TOP_Y = -30, -10                           -- under the medallion / under [X]
local PLAQUE_TRIM_RIGHT_X, PLAQUE_RIM_RIGHT_TOP_Y = 0, TAB_BASELINE_Y      -- UX §17.4: no template, nothing to tuck under
local TAB_CHROME = 53                          -- 16 + 14 glyph + 7 gap + 16
local BAR_H, PICKER_X, PIP_LABEL_MIN_W = 38, 52, 800
local PIP_LABEL_W = 124                        -- AD-70 §8.2: fixed label slot, so Sync Now never moves
CB.PIP_LABEL_W = PIP_LABEL_W
local SYNC_W, SYNC_W_SMALL, SYNC_H = 92, 24, 22
local PIP_TEXT_GAP, SYNC_GAP, RESULT_GAP = 6, 10, 10
local OUTCOME_SECONDS, RESULT_SECONDS, COOLDOWN_SECONDS = 5, 8, 30
local INTRO_SECONDS = 12

-- AD-40 §3.2: fill, border, text. A value starting "prm" is a Theme token read at paint time.
local ACTIVE = {
	GM  = { "765914", "FFDE7A", "FFF4C8" },
	PRM = { "prmActive", "prmHi", "FFFFFF" },
}
-- Inactive tabs follow the CURRENT mode: in Guild Mode no accent token is ever read.
local INACTIVE = {
	GM  = { rest = { "32271A", "9C875C", "E8DABD" }, hover = { "54422A", "FFE9A8", "FFFFFF" },
		pressed = { "0E0A07", "FFE9A8", "FFFFFF" } },
	PRM = { rest = { "prmBgBand", "9C875C", "E8DABD" }, hover = { "prmBgPressed", "FFE9A8", "FFFFFF" },
		pressed = { "prmBgWindow", "prmHi", "FFFFFF" } },
}
local LOCKED_ACTIVE   = { "3A342D", "9A8B74", "D2C4A8" }
local LOCKED_INACTIVE = { "1D1915", "6E6254", "9A8F7F" }
local TRIM_GUILD, TRIM_LOCKED = "C9A24A", "9A8B74"
local ARCHIVED_HEX = "7E6F59"                  -- UX §15.2 "locked"
local CARD_W, CARD_H, CARD_GAP, LED_CAP = 168, 128, 12, 5
-- AD-70 §8.1: one entry per Trust:DisplayState code. l, r = cdkp-pip-states.tga cell; hex tints the pip and the picker
-- state dot. These never follow the accent. tip1 / tip2 = { L key, English fallback } (UX §2).
local PIP = {
	CONFIRMED = { l = 0.000, r = 0.125, hex = "6CCB5F", key = "CTSYNC_UPTODATE", text = "Up to date",
		tip1 = { "CTSYNC_TT_UPTODATE_M1", "Your copy matches what an officer reported in the last 10 minutes." },
		tip2 = { "CTSYNC_TT_UPTODATE_M2", "Nothing to do." },
		officer = { key = "CTSYNC_UPTODATE", text = "Up to date",
			tip1 = { "CTSYNC_TT_UPTODATE_O1", "A teammate was heard in the last 10 minutes and you are not missing anything." },
			tip2 = { "CTSYNC_TT_UPTODATE_O2", "Nothing to do." },
		} },
	SYNCING = { l = 0.500, r = 0.625, hex = "D9AD33", key = "CTSYNC_SYNCING", text = "Syncing",
		tip1 = { "CTSYNC_TT_SYNCING1", "Team data is arriving now." },
		tip2 = { "CTSYNC_TT_SYNCING2", "This clears on its own. You can keep playing." } },
	BEHIND = { l = 0.375, r = 0.500, hex = "E8574A", key = "CTSYNC_BEHIND", text = "Behind",
		tip1 = { "CTSYNC_TT_BEHIND1", "An officer has %d updates you don't. Balances may be wrong." },
		tip2 = { "CTSYNC_TT_BEHIND2", "Press Sync Now, or group with an officer." },
		one = { "CTSYNC_TT_BEHIND1_ONE", "An officer has 1 update you don't. Balances may be wrong." } },
	WAITING = { l = 0.875, r = 1.000, hex = "F0A23B", key = "CTSYNC_WAITING", text = "Waiting for data",
		tip1 = { "CTSYNC_TT_WAITING1", "You joined this team, but its roster and history haven't arrived." },
		tip2 = { "CTSYNC_TT_WAITING2", "It arrives automatically when you're grouped with an officer, or one shows online in your guild or friends list. Press Sync Now to ask." } },
	OFFLINE = { l = 0.750, r = 0.875, hex = ARCHIVED_HEX, key = "CTSYNC_NOOFFICER", text = "No officer heard",
		tip1 = { "CTSYNC_TT_NOOFFICER1", "No team message from an officer in the last 10 minutes. This is not an online check." },
		tip2 = { "CTSYNC_TT_NOOFFICER2", "You see your saved data. Press Sync Now, or group with an officer." },
		officer = { key = "CTSYNC_NOTEAMMATES", text = "No teammates heard",
			tip1 = { "CTSYNC_TT_NOTEAMMATES1", "No team message from anyone in the last 10 minutes. This is not an online check." },
			tip2 = { "CTSYNC_TT_NOTEAMMATES2", "Members update automatically when grouped with you, or when you show online in their guild or friends list. Others can press Sync Now." },
		} },
}

-- AD-70 §8.3 (UX §3.2): Sync Now looks. fill / border are Theme tokens or hex; colour tints the icon and the text.
local ARROWS = "arrows"
local function Flat(icon, colour, key, text)
	return { fill = "1B1714", border = "5A5046", icon = icon, colour = colour, key = key, text = text, flat = true }
end
local SYNC_LOOK = {
	REST = { fill = "prmBgBand", border = "prm", dim = 0.82, icon = ARROWS, colour = "F2E6CF", key = "CTSYNC_BTN",
		text = "Sync Now" },
	HOVER = { fill = "prmBgHover", border = "prmHi", icon = ARROWS, colour = "FFFFFF", key = "CTSYNC_BTN",
		text = "Sync Now" },
	PRESSED = { fill = "prmBgWindow", border = "prmHi", icon = ARROWS, colour = "FFFFFF", key = "CTSYNC_BTN",
		text = "Sync Now", push = 1 },
	UPDATING = Flat(ARROWS, "textDisabled", "CTSYNC_BTN_SYNCING", "Syncing"),
	SYNCED = Flat("check", "6CCB5F", "CTSYNC_BTN_SYNCED", "Synced"),
	NO_OFFICER = Flat("warning", "F0A23B", "CTSYNC_BTN_NOOFFICER", "No officer"),
	CUT_OFF = Flat("warning", "F0A23B", "CTSYNC_BTN_CUTOFF", "Cut off"),
	QUEUED = Flat("clock", "D9AD33", "CTSYNC_BTN_QUEUED", "Queued"),
	ONLY_YOU = Flat("star", "B9A789", "CTSYNC_BTN_ONLYYOU", "Only you"),
	COOLDOWN = Flat(ARROWS, "textDisabled", "CTSYNC_BTN_WAIT", "Wait %ds"),
}
local OUTCOME_LOOK = { UP_TO_DATE = "SYNCED", NO_OFFICER = "NO_OFFICER", CUT_OFF = "CUT_OFF", QUEUED = "QUEUED",
	ONLY_YOU = "ONLY_YOU" }
-- Result text beside the button (UX §3.3): full, short ({ L key, fallback }), colour
local RESULT = {
	UPDATING = { { "CTSYNC_RES_UPDATING", "Updating from %s..." }, { "CTSYNC_RES_UPDATING_S", "Updating..." }, "D9AD33" },
	UP_TO_DATE = { { "CTSYNC_RES_UPTODATE", "Up to date" }, { "CTSYNC_RES_UPTODATE", "Up to date" }, "6CCB5F" },
	NO_OFFICER = { { "CTSYNC_RES_NOOFFICER", "No officer reachable" }, { "CTSYNC_RES_NOOFFICER_S", "No officer" }, "F0A23B" },
	CUT_OFF = { { "CTSYNC_RES_CUTOFF", "Interrupted, try again" }, { "CTSYNC_RES_CUTOFF_S", "Interrupted" }, "F0A23B" },
	QUEUED = { { "CTSYNC_RES_QUEUED", "Waits for encounter" }, { "CTSYNC_RES_QUEUED_S", "Queued" }, "D9AD33" },
	ONLY_YOU = { { "CTSYNC_RES_ONLYYOU", "No other officers" }, { "CTSYNC_RES_ONLYYOU_S", "Only you" }, "B9A789" },
}
-- Button tooltip line of a busy or result look. Result looks repeat that outcome's chat line (as Pull.lua prints it).
local LOOK_TIP = {
	UPDATING = { "CTSYNC_BTNTT_UPDATING", "Team data is arriving now." },
	QUEUED = { "CTSYNC_BTNTT_QUEUED", "Sync will run when the encounter ends." },
	SYNCED = { "CTSYNC_CHAT_UPTODATE", "Team data is up to date." },
	NO_OFFICER = { "CTSYNC_CHAT_NOOFFICER", "No officer reachable. Group with an officer, or try again when one is online. Your saved data is unchanged." },
	CUT_OFF = { "CTSYNC_CHAT_CUTOFF", "The update was interrupted. Press Sync Now to try again. Your saved data is unchanged." },
	ONLY_YOU = { "CTSYNC_CHAT_ONLYYOU", "There are no other officers to sync with. Members update automatically when grouped with you, or when you show online in their guild or friends list." },
}
local FULL_TURN = 2 * math.pi
local MINIMAP_GLYPH = "|T" .. MEDIA .. "cdkp-prm-glyphs:14:14:0:0:128:128:0:16:0:16|t "

local ROLE_BADGE = {
	CREATOR       = { glyph = "crown",  hex = "FFD100", key = "ROLELEADER",   text = "Leader" },
	CO_LEADER     = { glyph = "star",   hex = "E6D3A3", key = "ROLECOLEADER", text = "Co-Leader" },
	MASTER_LOOTER = { glyph = "gavel",  hex = "8FC9E8", key = "ROLEML",       text = "ML" },
	RAIDER        = { glyph = "shield", hex = "B9A789", key = "ROLERAIDER",   text = "Raider" },
}

local function Colour(value)
	if value:sub(1, 3) == "prm" or value == "line" then return CommDKP.Theme:Color(value) end
	return tonumber(value:sub(1, 2), 16) / 255, tonumber(value:sub(3, 4), 16) / 255, tonumber(value:sub(5, 6), 16) / 255, 1
end

local function Rect(tex, host, x, y, w, h)       -- x, y from the host's top-left, y down
	tex:ClearAllPoints()
	tex:SetPoint("TOPLEFT", host, "TOPLEFT", x, -y)
	tex:SetSize(w, h)
end

local function Str(pair)                         -- { L key, English fallback }
	return L[pair[1]] or pair[2]
end

local function TextWidth(fs)
	local w = fs.GetUnboundedStringWidth and fs:GetUnboundedStringWidth() or fs:GetStringWidth()
	return ceil(w or 0)
end

local function BaseLevel(f)
	local a = f.NineSlice and f.NineSlice:GetFrameLevel() or 0
	local b = f.TitleContainer and f.TitleContainer:GetFrameLevel() or 0
	local top = max(a, b)
	if top == 0 then top = f:GetFrameLevel() end   -- plaque fallback
	return top + 2
end

------------------------------------------------
-- State queries
------------------------------------------------
-- The saved per-character entry, or nil.
function CB:Entry()
	local S = PRM.Store
	local key = S and S:GetMyCharKey()
	return key and S:GetCharEntry(key) or nil
end

-- Active = membership and team both active; every other known team in the character entry is listed as archived.
local function IsArchived(team, member)
	return not (type(member) == "table" and member.state == "active" and team.meta.state == "active")
end

-- AD-75 §4.4.1: per-team fail-closed read-only reason ("upgraded" | "unknown"), nil when writable. The global case
-- has its own handling (PRM is not usable then).
local function TeamROReason(team)
	local S = PRM.Store
	if not (S and S.TeamReadOnlyReason) or S.readOnly or type(team) ~= "table" then return nil end
	return S:TeamReadOnlyReason(team)
end

local function ROText(why)
	if why == "upgraded" then return L["CTEAM_ARCH_V2"] or "This team was upgraded by CommunityDKP Forever v2.0.0, so it is read-only in this version. Update to v2 to edit it." end
	if why == "unknown" then return L["CTEAM_ARCH_UNKNOWN"] or "This team was saved by a newer version of CommunityDKP Forever, so it is read-only in this version. Update the addon to edit it." end
	return nil
end

local function IsTeamRO(team)
	return TeamROReason(team) ~= nil
end

local function RoleBadge(team)
	return ROLE_BADGE[PRM.Roles.RoleOf(team, CommDKP:GetPlayerName())] or ROLE_BADGE.RAIDER
end

-- This character's teams that have a record: { id, team, name (escape-free), archived }, active first, then by name.
local function ListTeams()
	local entry = CB:Entry()
	local list = {}
	if not entry or type(entry.member) ~= "table" then return list end
	for id, member in pairs(entry.member) do
		local team = PRM:ResolveTeam(id)
		if team and type(team.meta) == "table" then
			list[#list + 1] = { id = id, team = team, name = W.StripEscapes(team.meta.name), archived = IsArchived(team, member) }
		end
	end
	table.sort(list, function(a, b)
		if a.archived ~= b.archived then return b.archived end
		local x, y = a.name:lower(), b.name:lower()
		if x ~= y then return x < y end
		return a.id < b.id
	end)
	return list
end

-- AD-40 §5.1: picker rows. Teams sharing a name (case-insensitive) each carry the founder's short name (AC-34.3).
function CB.Rows()
	local list, count, rows = ListTeams(), {}, {}
	for _, t in ipairs(list) do
		local key = t.name:lower()
		count[key] = (count[key] or 0) + 1
	end
	local ctx = PRM:GetActiveContext()
	local activeId = PRM:IsPRMContext(ctx) and ctx.teamId or nil
	for i, t in ipairs(list) do
		local role = RoleBadge(t.team)
		local row = { id = t.id, name = t.name, archived = t.archived, selected = t.id == activeId,
			glyph = role.glyph, glyphHex = role.hex }
		local founder = t.team.meta.founder
		if count[t.name:lower()] > 1 and founder ~= nil then
			founder = W.SafeText(founder)
			if Ambiguate then founder = Ambiguate(founder, "short") end
			row.suffix = "(" .. W.StripEscapes(founder) .. ")"
		end
		if t.archived then                                           -- AD-41 §6.5: the reason, after any founder suffix
			local reason = t.team.meta.state == "dissolved" and (L["CTEAM_SUFFIX_DISSOLVED"] or "dissolved")
				or (L["CTEAM_SUFFIX_ARCHIVED"] or "archived")
			row.suffix = row.suffix and (row.suffix .. " " .. reason) or reason
		end
		local roText = (not t.archived) and ROText(TeamROReason(t.team)) or nil
		if roText then                                               -- AD-75 §4.4.1: read-only, still in the active section
			local reason = L["CTEAM_SUFFIX_READONLY"] or "read-only"
			row.suffix = row.suffix and (row.suffix .. " " .. reason) or reason
			row.glyph, row.glyphHex = "lock", ARCHIVED_HEX
			row.tip = roText
		elseif not t.archived and PRM.Trust then
			local pip = PIP[(PRM.Trust:DisplayState(t.id))]
			row.dotHex = pip and pip.hex
		end
		rows[i] = row
	end
	return rows
end

-- Q-11 soft cap: a character leads at most LED_CAP active teams. Returns nil, or the refusal text and the row suffix.
function CB.CreateBlocked()
	local led = 0
	for _, t in ipairs(ListTeams()) do
		if not t.archived and PRM.Roles.RoleOf(t.team, CommDKP:GetPlayerName()) == "CREATOR" then led = led + 1 end
	end
	if led < LED_CAP then return nil end
	return L["PICKERCREATECAP"] or "You already lead 5 teams (5/5). Dissolve or transfer one to create another.",
		string.format("(%d/%d)", LED_CAP, LED_CAP)
end

-- AD-40 §5.1 footer / §5.2 cards: kind = "create" | "join". CDKP-035 defines PRM.Dialogs.
function CB:OpenDialog(kind)
	if kind == "create" then
		local why = CB.CreateBlocked()
		if why then
			CommDKP:Print(why)
			return
		end
	end
	local dialogs = PRM.Dialogs
	local open = dialogs and dialogs[kind == "create" and "OpenCreate" or "OpenJoin"]
	if open then open(dialogs)
	else CommDKP:Print(L["PRMDIALOGSOON"] or "Creating and joining teams arrives in the next update.") end
end

-- Opens the team picker as a click would (the widget refuses while disabled). While an archived team is viewed, the
-- Archived section opens expanded so the selected row and its reason are in sight (AD-41 §6.5).
function CB:OpenPicker()
	local bar = self.f and self.f.ContextBar
	local picker = bar and bar.Picker
	local click = picker and picker:GetScript("OnClick")
	if not click then return end
	picker:Close()
	if bar.cdkpArchived then picker.cdkpArchivedOpen = true end
	click(picker)
end

function CB:ClosePicker()
	local bar = self.f and self.f.ContextBar
	if bar and bar.Picker then bar.Picker:Close() end
end

-- AD-40 §3.5: the saved team if it is still known, else the first active team in picker order, else nil.
function CB:DefaultTeam()
	local entry = self:Entry()
	if not entry or type(entry.member) ~= "table" then return nil end
	if entry.active and PRM:ResolveTeam(entry.active) and entry.member[entry.active] then return entry.active end
	local first = ListTeams()[1]
	return first and not first.archived and first.id or nil
end

local function GuildUnavailable()
	local GS = PRM.GuildState                       -- 34C-2
	if GS == nil then return core.GuildLossPending == true end
	return GS:IsGuildLocked()
end

-- AD-40 §3.3: lock tooltip per mode tab (nil = unlocked)
function CB:LockState()
	if PRM:IsContextLocked() then
		local tip = L["MODELOCKED"] or "Finish the running auction/timer before switching modes."
		return tip, tip
	end
	if GuildUnavailable() then return L["MODEUNGUILDED"] or "Join a guild to use Guild Mode", nil end
	return nil, nil
end

------------------------------------------------
-- Mode tabs
------------------------------------------------
local function BuildTabArt(tab)
	local function Tex(layer, sub) return tab:CreateTexture(nil, layer, nil, sub) end
	local function Corners(layer, sub)
		local pair = { Tex(layer, sub), Tex(layer, sub) }
		for i, t in ipairs(pair) do
			t:SetSize(12, 12)
			t:SetTexture(TEX_CORNER)
			if i == 1 then t:SetPoint("TOPLEFT", tab, "TOPLEFT", -3, 3)
			else t:SetPoint("TOPRIGHT", tab, "TOPRIGHT", 3, 3) end
		end
		return pair
	end
	-- draw order: keyline, fill, sheen, border, glyph and label
	local art = {
		keyline = { Tex("BACKGROUND", 1), Tex("BACKGROUND", 1), Tex("BACKGROUND", 1) },
		keyCorner = Corners("BACKGROUND", 1),
		fill = { Tex("BACKGROUND", 2), Tex("BACKGROUND", 2) },
		fillCorner = Corners("BACKGROUND", 2),
		sheen = Tex("BORDER", 0),
		border = { Tex("ARTWORK", 0), Tex("ARTWORK", 0), Tex("ARTWORK", 0) },
		borderCorner = Corners("ARTWORK", 0),
		glyph = Tex("OVERLAY", 0),
	}
	art.glyph:SetSize(14, 14)
	tab.cdkpArt = art
	return art
end

local function CornerCoords(pair, cell)
	for i, t in ipairs(pair) do t:SetTexCoord(unpack(CORNER[cell][i])) end
end

local function VisualState(tab)
	local active = PRM.uiMode == tab.mode
	if tab.cdkpLocked then return active and "lockedActive" or "lockedInactive" end
	if active then return "active" end
	if tab.cdkpDown then return "pressed" end
	if tab.cdkpOver then return "hover" end
	return "rest"
end

-- state: "active" | "rest" | "hover" | "pressed" | "lockedActive" | "lockedInactive"
function CB:PaintTab(tab, state)
	local art = tab.cdkpArt or BuildTabArt(tab)
	local active = state == "active" or state == "lockedActive"
	local locked = state == "lockedActive" or state == "lockedInactive"
	local looks
	if state == "active" then looks = ACTIVE[tab.mode]
	elseif state == "lockedActive" then looks = LOCKED_ACTIVE
	elseif state == "lockedInactive" then looks = LOCKED_INACTIVE
	else looks = INACTIVE[PRM.uiMode][state] end

	local width, h = tab:GetWidth(), active and TAB_H_ACTIVE or TAB_H_INACTIVE
	tab:SetHeight(h)
	local b = state == "active" and 2 or 1

	Rect(art.keyline[1], tab, 9, -2, width - 18, 2)
	local sideH = h - 9 - (active and TRIM_H or 0)   -- active: side keylines stop on the line's top edge
	Rect(art.keyline[2], tab, -2, 9, 2, sideH)
	Rect(art.keyline[3], tab, width, 9, 2, sideH)
	for _, t in ipairs(art.keyline) do t:SetColorTexture(0, 0, 0, 1) end
	CornerCoords(art.keyCorner, "keyline")
	for _, t in ipairs(art.keyCorner) do t:SetVertexColor(0, 0, 0, 1) end

	Rect(art.fill[1], tab, 9, 0, width - 18, 9)
	Rect(art.fill[2], tab, 0, 9, width, h - 9)
	for _, t in ipairs(art.fill) do t:SetColorTexture(Colour(looks[1])) end
	CornerCoords(art.fillCorner, "fill")
	for _, t in ipairs(art.fillCorner) do t:SetVertexColor(Colour(looks[1])) end

	Rect(art.sheen, tab, 7, 0, width - 14, floor(h * 0.45))
	art.sheen:SetColorTexture(1, 1, 1, 0.09)
	art.sheen:SetShown(not locked)

	Rect(art.border[1], tab, 9, 0, width - 18, b)
	Rect(art.border[2], tab, 0, 9, b, h - 9)
	Rect(art.border[3], tab, width - b, 9, b, h - 9)
	for _, t in ipairs(art.border) do t:SetColorTexture(Colour(looks[2])) end
	CornerCoords(art.borderCorner, b == 2 and "border2" or "border1")
	for _, t in ipairs(art.borderCorner) do t:SetVertexColor(Colour(looks[2])) end

	local label = tab.cdkpLabel
	label:SetFontObject(active and "GameFontNormal" or "GameFontNormalSmall")
	label:SetTextColor(Colour(looks[3]))
	label:SetWidth(0)
	local natural, room = TextWidth(label), width - TAB_CHROME
	tab.cdkpTruncated = natural > room
	if tab.cdkpTruncated then label:SetWidth(room) end
	SetGlyph(art.glyph, locked and "lock" or (tab.mode == "GM" and "crest" or "banner"))
	art.glyph:SetVertexColor(Colour(looks[3]))
	local push = state == "pressed" and 1 or 0
	art.glyph:ClearAllPoints()
	art.glyph:SetPoint("LEFT", tab, "CENTER", -floor((21 + min(natural, room)) / 2) + push, -push)
	label:ClearAllPoints()
	label:SetPoint("LEFT", art.glyph, "RIGHT", 7, 0)
end

function CB.PaintTabOwner(tab)
	CB:PaintTab(tab, VisualState(tab))
end

-- 2 px trim on the tabs' baseline, broken under the active tab, and the D-38.9 rim on the window's other three sides
function CB.PaintTrim(trim)
	local f, holder = trim.cdkpWindow, trim.cdkpHolder
	local active = holder.Tabs[PRM.uiMode]
	trim.Left:ClearAllPoints()
	trim.Left:SetPoint("BOTTOMLEFT", f, "TOPLEFT", TRIM_LEFT_X, TAB_BASELINE_Y)
	trim.Left:SetPoint("BOTTOMRIGHT", active, "BOTTOMLEFT", 0, 0)
	trim.Right:ClearAllPoints()
	trim.Right:SetPoint("BOTTOMLEFT", active, "BOTTOMRIGHT", 0, 0)
	local plaque = not f.NineSlice
	trim.Right:SetPoint("BOTTOMRIGHT", f, "TOPRIGHT", plaque and PLAQUE_TRIM_RIGHT_X or TRIM_RIGHT_X, TAB_BASELINE_Y)
	-- Insets are calibrated to the template bezel; the plaque rim stays flush. The side strips own the bottom corner
	-- squares and RimBottom spans exactly between them.
	local il, ir, ib = RIM_L, RIM_R, RIM_B
	if plaque then il, ir, ib = 0, 0, 0 end
	trim.RimLeft:ClearAllPoints()
	trim.RimLeft:SetPoint("TOPLEFT", f, "TOPLEFT", il, RIM_LEFT_TOP_Y)
	trim.RimLeft:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", il, ib)
	trim.RimRight:ClearAllPoints()
	trim.RimRight:SetPoint("TOPRIGHT", f, "TOPRIGHT", -ir, plaque and PLAQUE_RIM_RIGHT_TOP_Y or RIM_RIGHT_TOP_Y)
	trim.RimRight:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -ir, ib)
	trim.RimBottom:ClearAllPoints()
	trim.RimBottom:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", il + RIM_W, ib)
	trim.RimBottom:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -(ir + RIM_W), ib)
	local value = active.cdkpLocked and TRIM_LOCKED or (PRM.uiMode == "GM" and TRIM_GUILD or "prm")
	for _, t in ipairs({ trim.Left, trim.Right, trim.RimLeft, trim.RimRight, trim.RimBottom }) do
		t:SetColorTexture(Colour(value))
	end
end

local function ShowTabTooltip(tab)
	if not GameTooltip then return end
	local text = tab.cdkpLockTip or (tab.cdkpTruncated and tab.cdkpText)
	if not text then return end
	GameTooltip:SetOwner(tab, "ANCHOR_TOP")
	GameTooltip:SetText(text, 1, 0.82, 0)
	if tab.cdkpLockTip and tab.cdkpTruncated then GameTooltip:AddLine(tab.cdkpText, 1, 1, 1, true) end
	GameTooltip:Show()
end

local function CreateTab(f, holder, mode, text)
	local tab = CreateFrame("Button", nil, holder)
	tab.mode, tab.cdkpText, tab.cdkpLocked = mode, text, false
	tab.cdkpLabel = W.CreateText(tab, "heading", text, "LEFT")
	if tab.cdkpLabel.SetWordWrap then tab.cdkpLabel:SetWordWrap(false) end
	tab:SetHitRectInsets(0, 0, 0, 0)                             -- tabs sit wholly above the title bar
	tab:RegisterForClicks("LeftButtonUp")
	tab:RegisterForDrag("LeftButton")
	tab:SetScript("OnMouseDown", function(self)
		self.cdkpDragged = nil
		local focus = f:GetScript("OnMouseDown")
		if focus then focus(f) end
		self.cdkpDown = true
		CB.PaintTabOwner(self)
	end)
	tab:SetScript("OnMouseUp", function(self)
		self.cdkpDown = nil
		CB.PaintTabOwner(self)
	end)
	tab:SetScript("OnDragStart", function(self)
		self.cdkpDragged = true
		f:StartMoving()
	end)
	tab:SetScript("OnDragStop", function() f:StopMovingOrSizing() end)
	tab:SetScript("OnClick", function(self)                      -- locked tabs stay enabled so they still drag
		CB:HideIntro()
		if self.cdkpDragged or self.cdkpLocked then return end
		local before = PRM.uiMode
		CommDKP:SetUIMode(self.mode, { persist = true })
		if PRM.uiMode ~= before then PlaySound(808) end
	end)
	tab:SetScript("OnEnter", function(self)
		CB:HideIntro()
		self.cdkpOver = true
		CB.PaintTabOwner(self)
		ShowTabTooltip(self)
	end)
	tab:SetScript("OnLeave", function(self)
		self.cdkpOver, self.cdkpDown = nil, nil
		CB.PaintTabOwner(self)
		if GameTooltip and GameTooltip:IsOwned(self) then GameTooltip:Hide() end
	end)
	return tab
end

function CB:BuildTabs(f)
	local holder = CreateFrame("Frame", nil, f)
	f.ModeTabs = holder
	local guild = CreateTab(f, holder, "GM", L["MODETABGUILD"] or "Guild")
	local community = CreateTab(f, holder, "PRM", L["MODETABCOMMUNITY"] or "Community Teams")
	holder.Tabs = { GM = guild, PRM = community }

	-- UX §15.0: listed widths, grown for long locales, pair capped (the longer label truncates)
	local gw = max(TAB_GUILD_W, TextWidth(guild.cdkpLabel) + TAB_CHROME)
	local cw = max(TAB_COMMUNITY_W, TextWidth(community.cdkpLabel) + TAB_CHROME)
	local room = PAIR_MAX - TAB_GAP
	if gw + cw > room then
		if cw >= gw then cw = max(room - gw, room / 2); gw = room - cw
		else gw = max(room - cw, room / 2); cw = room - gw end
	end
	holder:SetSize(gw + TAB_GAP + cw, TAB_H_ACTIVE)
	holder:SetPoint("BOTTOM", f, "TOP", 0, TAB_BASELINE_Y)
	guild:SetSize(gw, TAB_H_ACTIVE)
	guild:SetPoint("BOTTOMLEFT", holder, "BOTTOMLEFT", 0, 0)
	community:SetSize(cw, TAB_H_INACTIVE)
	community:SetPoint("BOTTOMRIGHT", holder, "BOTTOMRIGHT", 0, 0)

	local trim = CreateFrame("Frame", nil, holder)
	trim:SetAllPoints(holder)
	trim.cdkpWindow, trim.cdkpHolder = f, holder
	trim.Left = trim:CreateTexture(nil, "ARTWORK")
	trim.Right = trim:CreateTexture(nil, "ARTWORK")
	trim.Left:SetHeight(TRIM_H)
	trim.Right:SetHeight(TRIM_H)
	trim.RimLeft = trim:CreateTexture(nil, "ARTWORK")
	trim.RimRight = trim:CreateTexture(nil, "ARTWORK")
	trim.RimBottom = trim:CreateTexture(nil, "ARTWORK")
	trim.RimLeft:SetWidth(RIM_W)
	trim.RimRight:SetWidth(RIM_W)
	trim.RimBottom:SetHeight(RIM_W)
	holder.Trim = trim

	self:LayerTabs()
	if f.Medallion and f.Medallion:GetFrameLevel() < BaseLevel(f) + 3 then f.Medallion:SetFrameLevel(BaseLevel(f) + 3) end
	CommDKP.Theme:Register(guild, CB.PaintTabOwner)
	CommDKP.Theme:Register(community, CB.PaintTabOwner)
	CommDKP.Theme:Register(trim, CB.PaintTrim)
end

-- D-38.9: template [X] only. The base point is read once, so the nudge never accumulates.
local function PlaceClose(f, level)
	local close = f.CloseButton
	if not f.NineSlice or not close then return end
	local base = f.cdkpCloseBasePoint
	if not base and close:GetNumPoints() == 1 then
		local point, rel, relPoint, x, y = close:GetPoint(1)
		if point then
			base = { point, rel or f, relPoint or point, x or 0, y or 0 }
			f.cdkpCloseBasePoint = base
		end
	end
	if base then
		close:ClearAllPoints()
		close:SetPoint(base[1], base[2], base[3], base[4], base[5] + CLOSE_NUDGE_Y)
		f.cdkpCloseNudge = CLOSE_NUDGE_Y         -- read by CreateMenu to hold the Change Log glyph still
	end
	if close:GetFrameLevel() < level then close:SetFrameLevel(level) end
	if f.ChangeLogBtn then f.ChangeLogBtn:SetFrameLevel(close:GetFrameLevel()) end
end

-- inactive tab L, trim and rim L+1, active tab L+2, [X] at least L+3
function CB:LayerTabs()
	local f = self.f
	local holder = f and f.ModeTabs
	if not holder or not holder.Tabs then return end
	local level = BaseLevel(f)
	holder:SetFrameLevel(level)
	if holder.Trim then holder.Trim:SetFrameLevel(level + 1) end
	for mode, tab in pairs(holder.Tabs) do tab:SetFrameLevel(PRM.uiMode == mode and level + 2 or level) end
	PlaceClose(f, level + 3)
end

------------------------------------------------
-- Context Bar
------------------------------------------------
-- R40-7: nothing is painted until the window is in Community Teams (Guild Mode never reads an accent token).
function CB.PaintBar(bar)
	if bar.cdkpWindow.cdkpIsPRM ~= true then return end
	local archived = bar.cdkpArchived
	bar.Fill:SetColorTexture(Colour(archived and "1C1916" or "prmBgContextBar"))
	if archived then bar.Rail:SetColorTexture(Colour(ARCHIVED_HEX))
	else bar.Rail:SetColorTexture(Colour("prm")) end
	bar.Hairline:SetColorTexture(Colour("line"))
end

function CB:BuildBar(f)
	local bar = CreateFrame("Frame", nil, f)
	f.ContextBar = bar
	bar.cdkpNoTint, bar.cdkpWindow = true, f
	bar:SetPoint("TOPLEFT", f, "TOPLEFT", 4, -24)
	bar:SetPoint("TOPRIGHT", f, "TOPRIGHT", -4, -24)
	bar:SetHeight(BAR_H)
	bar:SetFrameLevel(f:GetFrameLevel() + 2)                     -- below the medallion
	bar.Fill = bar:CreateTexture(nil, "BACKGROUND")
	bar.Fill:SetAllPoints()
	bar.Rail = bar:CreateTexture(nil, "BORDER")
	bar.Rail:SetPoint("TOPLEFT", 0, 0)
	bar.Rail:SetPoint("TOPRIGHT", 0, 0)
	bar.Rail:SetHeight(2)
	bar.Hairline = bar:CreateTexture(nil, "BORDER")
	bar.Hairline:SetPoint("BOTTOMLEFT", 0, 0)
	bar.Hairline:SetPoint("BOTTOMRIGHT", 0, 0)
	bar.Hairline:SetHeight(1)

	local picker = W.CreateTeamPicker(bar, {
		getRows = CB.Rows,
		onSelect = function(id) CommDKP:SetUIMode("PRM", { teamId = id, persist = true }) end,
		onCreate = function() CB:OpenDialog("create") end,
		onJoin = function() CB:OpenDialog("join") end,
		createBlocked = CB.CreateBlocked,
	})
	bar.Picker = picker
	picker:SetPoint("LEFT", bar, "TOPLEFT", PICKER_X, -20)       -- controls y 9..31 (2 rail + 7; 6 + 1 hairline below)

	local badge = CreateFrame("Frame", nil, bar)
	bar.Badge = badge
	badge:SetSize(14, 22)
	badge:SetPoint("LEFT", picker, "RIGHT", 14, 0)
	badge.Glyph = badge:CreateTexture(nil, "ARTWORK")
	badge.Glyph:SetSize(14, 14)
	badge.Glyph:SetPoint("LEFT", badge, "LEFT", 0, 0)
	badge.Text = W.CreateText(badge, "label", nil, "LEFT")
	badge.Text:SetPoint("LEFT", badge.Glyph, "RIGHT", 7, 0)

	-- Trust pip and label (painted by CB:PaintPips); PipSpin drives the SYNCING rotation
	bar.Pip = bar:CreateTexture(nil, "ARTWORK")
	bar.Pip:SetSize(16, 16)
	bar.Pip:SetPoint("LEFT", badge, "RIGHT", 14, 0)
	bar.Pip:SetTexture(TEX_PIPS)
	bar.Pip:Hide()
	bar.PipLabel = W.CreateText(bar, "caption", nil, "LEFT")
	bar.PipLabel:SetPoint("LEFT", bar.Pip, "RIGHT", 6, 0)
	bar.PipSpin = CreateFrame("Frame", nil, bar)
	bar.PipLabel:SetWidth(PIP_LABEL_W)
	if bar.PipLabel.SetWordWrap then bar.PipLabel:SetWordWrap(false) end
	CB.BuildSync(bar, badge)

	bar.Caption = W.CreateText(bar, "caption", L["CONTEXTBARHINT"] or "Create or join a team below.", "LEFT", "textMuted")
	bar.Caption:SetPoint("LEFT", picker, "RIGHT", 14, 0)

	local dot = bar:CreateTexture(nil, "OVERLAY")                -- CDKP-036 owns it; dormant here
	SetGlyph(dot, "traydot")
	dot:SetSize(10, 10)
	dot:SetPoint("RIGHT", bar, "RIGHT", -12, 0)
	dot:Hide()
	CB.TrayDot = dot

	bar:Hide()
	CommDKP.Theme:Register(bar, CB.PaintBar)
end

------------------------------------------------
-- AD-40 §5.2: two-card empty state (Community Teams with no team)
------------------------------------------------
function CB.PaintCard(card)
	if card.cdkpWindow.cdkpIsPRM ~= true then return end
	local Theme, over = CommDKP.Theme, card.cdkpOver == true
	card:SetBackdropColor(unpack(Theme:Kit(over and "prmBgHover" or "bg1", true)))
	card:SetBackdropBorderColor(Theme:Color(over and "trim" or "trimQuiet"))
	card.Glyph:SetVertexColor(Theme:Color("gold"))
end

local function CreateEmptyCard(f, holder, kind, glyph, title, caption)
	local card = CreateFrame("Button", nil, holder, "BackdropTemplate")
	card.cdkpWindow = f
	card:SetSize(CARD_W, CARD_H)
	CommDKP:ApplyBackdrop(card, "Card")
	card.Glyph = card:CreateTexture(nil, "ARTWORK")
	card.Glyph:SetSize(20, 20)
	card.Glyph:SetPoint("TOP", card, "TOP", 0, -18)
	SetGlyph(card.Glyph, glyph)
	card.Title = W.CreateText(card, "heading", title, "CENTER", "gold")
	card.Title:SetPoint("TOP", card.Glyph, "BOTTOM", 0, -10)
	card.Title:SetWidth(CARD_W - 16)
	card.Caption = W.CreateText(card, "caption", caption, "CENTER", "textMuted")
	card.Caption:SetPoint("TOP", card.Title, "BOTTOM", 0, -8)
	card.Caption:SetWidth(CARD_W - 24)
	card:SetScript("OnClick", function() CB:OpenDialog(kind) end)
	card:SetScript("OnEnter", function(self) self.cdkpOver = true; CB.PaintCard(self) end)
	card:SetScript("OnLeave", function(self) self.cdkpOver = nil; CB.PaintCard(self) end)
	CommDKP.Theme:Register(card, CB.PaintCard)
	return card
end

function CB:BuildEmpty(f)
	local holder = CreateFrame("Frame", nil, f)
	f.EmptyState = holder
	holder.cdkpNoTint = true                                     -- the cards paint themselves
	holder:SetPoint("TOPLEFT", f.Body, "TOPLEFT", 14, -52)
	holder:SetPoint("BOTTOMRIGHT", f.Body, "BOTTOMRIGHT", -14, 14)
	holder.Title = W.CreateText(holder, "title", L["EMPTYTITLE"] or "You're not on a Community Team yet", "CENTER", "gold")
	holder.Title:SetPoint("TOP", holder, "TOP", 0, -110)
	holder.Title:SetWidth(480)                                   -- AD-40 §11.4: fits the 550 px empty state
	if holder.Title.SetWordWrap then holder.Title:SetWordWrap(true) end
	holder.Caption = W.CreateText(holder, "caption",
		L["EMPTYCAPTION"] or "Create a team for your raid, or join one with a Team Code from its leader.", "CENTER", "textMuted")
	holder.Caption:SetPoint("TOP", holder.Title, "BOTTOM", 0, -10)
	holder.Caption:SetWidth(440)
	local create = CreateEmptyCard(f, holder, "create", "plus", L["EMPTYCREATE"] or "Create a Raid Team",
		L["EMPTYCREATEDESC"] or "Start your own team and invite your raiders.")
	local join = CreateEmptyCard(f, holder, "join", "key", L["EMPTYJOIN"] or "Join via Team Code",
		L["EMPTYJOINDESC"] or "Enter the code a raid leader shared with you.")
	create:SetPoint("TOPRIGHT", holder, "TOP", -CARD_GAP / 2, -180)   -- the pair stays centred at 1106 and 550
	join:SetPoint("TOPLEFT", holder, "TOP", CARD_GAP / 2, -180)
	holder:SetShown(f.cdkpEmpty == true)
end

-- The team the bar describes: only while the active data context is a team.
local function ActiveTeam()
	local ctx = PRM:GetActiveContext()
	if not PRM:IsPRMContext(ctx) then return nil end
	return PRM:ResolveTeam(ctx.teamId), ctx.teamId
end

local function IsTeamArchived(team, teamId)
	if not (team and team.meta) then return false end
	local entry = CB:Entry()
	return IsArchived(team, entry and type(entry.member) == "table" and entry.member[teamId])
end

------------------------------------------------
-- AD-41 §6.5 (CDKP-035): archive banner, in the band between the Context Bar and the roster
------------------------------------------------
local ARCH_H, ARCH_INSET, ARCH_Y = 26, 14, -25

function CB.PaintArchiveBanner(banner)
	if banner.cdkpWindow.cdkpIsPRM ~= true then return end
	banner.Fill:SetColorTexture(unpack(CommDKP.Theme:Kit("bg2", true)))
	banner.Rail:SetColorTexture(Colour(ARCHIVED_HEX))
	banner.Glyph:SetVertexColor(Colour(ARCHIVED_HEX))
end

-- Built on the first archived team shown, so Guild Mode never gains a frame.
local function BuildArchiveBanner(f)
	local banner = CreateFrame("Frame", nil, f.Body)
	f.ArchiveBanner = banner
	banner.cdkpNoTint, banner.cdkpWindow = true, f
	banner:SetPoint("TOPLEFT", f.Body, "TOPLEFT", ARCH_INSET, ARCH_Y)
	banner:SetPoint("TOPRIGHT", f.Body, "TOPRIGHT", -ARCH_INSET, ARCH_Y)
	banner:SetHeight(ARCH_H)
	banner.Fill = banner:CreateTexture(nil, "BACKGROUND")
	banner.Fill:SetAllPoints()
	banner.Rail = banner:CreateTexture(nil, "BORDER")
	banner.Rail:SetPoint("TOPLEFT", 0, 0)
	banner.Rail:SetPoint("BOTTOMLEFT", 0, 0)
	banner.Rail:SetWidth(2)
	banner.Glyph = banner:CreateTexture(nil, "ARTWORK")
	banner.Glyph:SetSize(14, 14)
	banner.Glyph:SetPoint("LEFT", banner, "LEFT", 10, 0)
	SetGlyph(banner.Glyph, "lock")
	banner.Text = W.CreateText(banner, "caption", nil, "LEFT", "text")
	banner.Text:SetPoint("LEFT", banner.Glyph, "RIGHT", 8, 0)
	banner.Text:SetPoint("RIGHT", banner, "RIGHT", -8, 0)
	CommDKP.Theme:Register(banner, CB.PaintArchiveBanner)
	return banner
end

local function ArchiveText(team, teamId)
	local roText = ROText(TeamROReason(team))
	if roText then return roText end                             -- AD-75: read-only reason outranks dissolved / removed / left
	if team.meta.state == "dissolved" then
		local roles = team.roles or {}
		local rop = roles.chain and roles.chain[team.meta.dissolvedRv]
		local ts = rop and rop.ts
		return (L["CTEAM_ARCH_DISSOLVED"] or "This team was dissolved by %s on %s. History is read-only."):format(
			W.SafeText(rop and rop.a or roles.creator), ts and (date("%b ", ts) .. tonumber(date("%d", ts))) or "?")
	end
	local entry = CB:Entry()
	local member = entry and type(entry.member) == "table" and entry.member[teamId]
	if type(member) == "table" and member.state == "removed" then
		return L["CTEAM_ARCH_REMOVED"] or "You were removed from this team. History is read-only."
	end
	return L["CTEAM_ARCH_LEFT"] or "You left this team. You can browse its history. Nothing can be changed."
end

-- team is nil without a team or in the empty state; archived is only true with a team record.
local function LayoutArchiveBanner(f, team, teamId, archived)
	local shown = archived and f.cdkpIsPRM == true and f.Body ~= nil
	local banner = f.ArchiveBanner
	if not shown then
		if banner then banner:Hide() end
		return
	end
	banner = banner or BuildArchiveBanner(f)
	banner.Text:SetText(ArchiveText(team, teamId))
	CB.PaintArchiveBanner(banner)
	banner:Show()
end

------------------------------------------------
-- AD-40 §6.2: four-state trust pip (Context Bar and roster footer)
------------------------------------------------
-- The team the pips describe: nil without a team, in the empty state or for an archived team.
local function PipTeam(f)
	if not f or f.cdkpEmpty then return nil end
	local team, teamId = ActiveTeam()
	if not (team and team.meta) or IsTeamArchived(team, teamId) or IsTeamRO(team) then return nil end
	return teamId
end

-- code, PIP entry, label, tooltip line 1, line 2 (officer variants applied). Falls back to OFFLINE.
local function PipState(teamId)
	local code, info
	if teamId and PRM.Trust then code, info = PRM.Trust:DisplayState(teamId) end
	if not PIP[code] then code = "OFFLINE" end
	local pip = PIP[code]
	local words = info and info.officer and pip.officer or pip
	local line1 = Str(words.tip1)
	if code == "BEHIND" then
		local missing = info and info.missing or 0
		line1 = missing == 1 and Str(pip.one) or line1:format(missing)
	end
	return code, pip, L[words.key] or words.text, line1, Str(words.tip2)
end

local function SpinPip(host, elapsed)                           -- one clockwise turn per second
	host.cdkpAngle = ((host.cdkpAngle or 0) - elapsed * FULL_TURN) % FULL_TURN
	host.cdkpTex:SetRotation(host.cdkpAngle)
end

-- host: the frame whose OnUpdate rotates tex; the script exists only while a SYNCING pip is wanted.
local function SetSpinning(host, tex, on)
	if on then
		if host.cdkpTex then return end
		host.cdkpTex = tex
		host:SetScript("OnUpdate", SpinPip)
		return
	end
	if host.cdkpTex then host:SetScript("OnUpdate", nil) end
	host.cdkpTex, host.cdkpAngle = nil, nil
	tex:SetRotation(0)
end

local function DrawPip(host, tex, state, pip)
	tex:SetTexCoord(pip.l, pip.r, 0, 1)
	tex:SetVertexColor(Colour(pip.hex))
	SetSpinning(host, tex, state == "SYNCING")
	if state == "SYNCING" then tex:SetRotation(host.cdkpAngle or 0) end
end

local function ShowPipTooltip(owner, anchor)
	if not GameTooltip then return end
	local _, pip, label, line1, line2 = PipState(PipTeam(CB.f))
	if type(anchor) ~= "string" then anchor = "ANCHOR_RIGHT" end    -- OnEnter passes its motion flag here
	GameTooltip:SetOwner(owner, anchor, 0, 0)
	GameTooltip:SetText(label, Colour(pip.hex))
	GameTooltip:AddLine(line1, 1, 1, 1, true)
	local r, g, b = Colour("B9A789")
	GameTooltip:AddLine(line2, r, g, b, true)
	GameTooltip:Show()
end

local function HideTooltip(owner)
	if GameTooltip and GameTooltip:IsOwned(owner) then GameTooltip:Hide() end
end

------------------------------------------------
-- AD-70 §8.2, §8.3: Sync Now button, result text, pip hit frame and the width rule
------------------------------------------------
local function UIState(teamId)
	local pull = PRM.Pull
	return teamId and pull and pull.UIState and pull:UIState(teamId) or {}
end

-- look code, seconds of cooldown left (rounded up)
local function SyncLook(ui)
	local left = ceil(ui.cooldownLeft or 0)
	if ui.manual == "queued" then return "QUEUED", left end
	if ui.manual or ui.auto then return "UPDATING", left end
	if ui.outcome and ui.outcomeAt and GetTime() - ui.outcomeAt < OUTCOME_SECONDS and OUTCOME_LOOK[ui.outcome] then
		return OUTCOME_LOOK[ui.outcome], left
	end
	if left > 0 then return "COOLDOWN", left end
	return "REST", left
end

local function PaintSyncNow(btn)
	if btn.cdkpBar.cdkpWindow.cdkpIsPRM ~= true or not btn:IsShown() then return end   -- R40-7
	local code = btn.cdkpLook or "REST"
	if code == "REST" then
		if btn.cdkpDown then code = "PRESSED" elseif btn.cdkpOver then code = "HOVER" end
	end
	local look = SYNC_LOOK[code]
	btn.Fill:SetColorTexture(W.Colour(look.fill))
	local r, g, b = W.Colour(look.border)
	local k = look.dim or 1
	CommDKP:SetPixelBorderColor(btn.Edges, { r * k, g * k, b * k, 1 })
	local raised = not look.flat and code ~= "PRESSED"
	btn.Sheen:SetShown(raised)
	btn.Highlight:SetShown(raised)
	btn.Shade:SetShown(raised)
	btn.PressTop:SetShown(code == "PRESSED")

	if look.icon == ARROWS then                                  -- the button icon never rotates
		btn.Icon:SetTexture(TEX_PIPS)
		btn.Icon:SetTexCoord(PIP.SYNCING.l, PIP.SYNCING.r, 0, 1)
	else
		SetGlyph(btn.Icon, look.icon)
	end
	btn.Icon:SetVertexColor(W.Colour(look.colour))
	local text = L[look.key] or look.text
	if code == "COOLDOWN" then text = text:format(btn.cdkpLeft or 0) end
	btn.Text:SetText(text)
	btn.Text:SetTextColor(W.Colour(look.colour))

	local small, push = btn.cdkpSmall == true, look.push or 0
	btn.Text:SetShown(not small)
	btn.Icon:ClearAllPoints()
	if small then btn.Icon:SetPoint("CENTER", btn, "CENTER", push, -push)
	else btn.Icon:SetPoint("LEFT", btn, "LEFT", 7 + push, -push) end
	btn.Text:ClearAllPoints()
	btn.Text:SetPoint("LEFT", btn.Icon, "RIGHT", 2, 0)
	btn.Text:SetPoint("RIGHT", btn, "RIGHT", -4 + push, -push)

	local drain = code == "COOLDOWN"
	btn.Drain:SetShown(drain)
	if drain then
		btn.Drain:SetColorTexture(W.Colour("prm"))
		btn.Drain:SetWidth(btn:GetWidth() * min(btn.cdkpLeft or 0, COOLDOWN_SECONDS) / COOLDOWN_SECONDS)
	end
end

local function ShowSyncTooltip(btn)
	if not GameTooltip then return end
	local code = btn.cdkpLook or "REST"
	GameTooltip:SetOwner(btn, "ANCHOR_BOTTOMRIGHT")
	GameTooltip:SetText(L["CTSYNC_BTN"] or "Sync Now", 1, 0.82, 0)
	local r, g, b = Colour("B9A789")
	if code == "REST" then
		GameTooltip:AddLine(L["CTSYNC_BTNTT_REST1"] or "Asks a reachable officer for anything you're missing.", 1, 1, 1, true)
		GameTooltip:AddLine(L["CTSYNC_BTNTT_REST2"]
			or "Syncing is also automatic when you're grouped with an officer, or one shows online in your guild or friends list.",
			r, g, b, true)
	elseif code == "COOLDOWN" then
		local line = L["CTSYNC_BTNTT_COOLDOWN1"] or "Available again in %d s."
		GameTooltip:AddLine(line:format(btn.cdkpLeft or 0), 1, 1, 1, true)
		local last = RESULT[UIState(PipTeam(CB.f)).lastResult or ""]
		if last then
			line = L["CTSYNC_BTNTT_COOLDOWN2"] or "Last result: %s"
			GameTooltip:AddLine(line:format(Str(last[2])), r, g, b, true)
		end
	elseif LOOK_TIP[code] then
		GameTooltip:AddLine(Str(LOOK_TIP[code]), 1, 1, 1, true)
	end
	GameTooltip:Show()
end

-- Result text strings and colour for this paint; CB:FitSyncResult decides which one (if any) is shown.
local function PrepareResult(fs, ui)
	local code
	if ui.manual == "queued" then code = "QUEUED"
	elseif ui.manual then code = "UPDATING"
	elseif ui.outcome and ui.outcomeAt and GetTime() - ui.outcomeAt < RESULT_SECONDS then code = ui.outcome end
	local entry = code and RESULT[code]
	if not entry then
		fs.cdkpFull, fs.cdkpShort = nil, nil
		fs:Hide()
		return
	end
	local full, short = Str(entry[1]), Str(entry[2])
	if code == "UPDATING" then full = ui.officer and full:format(W.SafeText(ui.officer)) or short end
	fs.cdkpFull, fs.cdkpShort = full, short
	fs:SetTextColor(Colour(entry[3]))
end

-- teamId nil: the button and its result are hidden, as the pip is
local function PaintSync(bar, teamId)
	local btn, fs = bar.SyncNow, bar.SyncResult
	if not teamId then
		HideTooltip(btn)
		btn.cdkpOver, btn.cdkpDown = nil, nil
		btn:Hide()
		fs.cdkpFull, fs.cdkpShort = nil, nil
		fs:Hide()
		return
	end
	local ui = UIState(teamId)
	btn.cdkpLook, btn.cdkpLeft = SyncLook(ui)
	local enabled = btn.cdkpLook == "REST"
	if not enabled then btn.cdkpDown = nil end
	btn:SetEnabled(enabled)
	btn:Show()
	PaintSyncNow(btn)
	if GameTooltip and GameTooltip:IsOwned(btn) then ShowSyncTooltip(btn) end
	PrepareResult(fs, ui)
end

-- AD-70 §8.3: full -> short -> hidden against the room left of the Looting strip; never ellipsized or wrapped.
function CB:FitSyncResult(stripLeftX)
	local f = self.f
	local bar = f and f.ContextBar
	local fs = bar and bar.SyncResult
	if not fs then return end
	if not (fs.cdkpFull and bar.SyncNow:IsShown() and f:GetWidth() >= PIP_LABEL_MIN_W) then
		fs:Hide()
		return
	end
	-- window x of the result text: bar inset, picker, badge, pip, label slot, button
	local x = 4 + PICKER_X + bar.Picker:GetWidth() + 14 + bar.Badge:GetWidth() + 14 + 16
		+ PIP_TEXT_GAP + PIP_LABEL_W + SYNC_GAP + bar.SyncNow:GetWidth() + RESULT_GAP
	local budget = stripLeftX - 12 - x
	for _, text in ipairs({ fs.cdkpFull, fs.cdkpShort }) do
		fs:SetText(text)
		if (fs:GetStringWidth() or 0) <= budget then
			fs:Show()
			return
		end
	end
	fs:Hide()
end

-- AD-70 §8.2: below 800 px the badge is glyph only, the label is hidden and the button is icon only. Idempotent.
function CB:ApplyWidthRule()
	local f = self.f
	local bar = f and f.ContextBar
	if not (bar and bar.SyncNow) then return end
	local wide = f:GetWidth() >= PIP_LABEL_MIN_W
	local badge = bar.Badge
	badge.Text:SetShown(wide)
	badge:SetWidth(wide and 21 + TextWidth(badge.Text) or 14)
	if wide then HideTooltip(badge) end
	bar.PipLabel:SetShown(bar.Pip:IsShown() and wide)
	local btn = bar.SyncNow
	btn.cdkpSmall = not wide
	btn:SetSize(wide and SYNC_W or SYNC_W_SMALL, SYNC_H)
	btn:ClearAllPoints()
	btn:SetPoint("LEFT", bar.Pip, "RIGHT", wide and (PIP_TEXT_GAP + PIP_LABEL_W + SYNC_GAP) or PIP_TEXT_GAP, 0)
	bar.PipHit:SetSize(wide and (2 + 16 + PIP_TEXT_GAP + PIP_LABEL_W) or (2 + 16 + 2), 22)
end

-- The collapsed badge tooltip, the pip hit frame, the Sync Now button and its result text (called once by BuildBar).
function CB.BuildSync(bar, badge)
	badge:EnableMouse(true)
	badge:SetScript("OnEnter", function(self)
		local role = self.cdkpRole
		if not (role and GameTooltip) or CB.f:GetWidth() >= PIP_LABEL_MIN_W then return end
		GameTooltip:SetOwner(self, "ANCHOR_BOTTOMRIGHT")
		GameTooltip:SetText(L[role.key] or role.text, Colour(role.hex))
		GameTooltip:Show()
	end)
	badge:SetScript("OnLeave", HideTooltip)

	local hit = CreateFrame("Frame", nil, bar)
	bar.PipHit = hit
	hit:SetPoint("TOPLEFT", bar.Pip, "TOPLEFT", -2, 3)
	hit:SetFrameLevel(bar:GetFrameLevel() + 3)
	hit:EnableMouse(true)
	hit:SetScript("OnEnter", function(self) ShowPipTooltip(self, "ANCHOR_BOTTOMRIGHT") end)
	hit:SetScript("OnLeave", HideTooltip)
	hit:Hide()

	local btn = CreateFrame("Button", nil, bar, "BackdropTemplate")
	bar.SyncNow, btn.cdkpBar = btn, bar
	btn:SetSize(SYNC_W, SYNC_H)
	btn:SetFrameLevel(bar:GetFrameLevel() + 3)
	btn:RegisterForClicks("LeftButtonUp")
	if btn.SetMotionScriptsWhileDisabled then btn:SetMotionScriptsWhileDisabled(true) end
	btn.Fill = btn:CreateTexture(nil, "BACKGROUND")
	btn.Fill:SetAllPoints()
	btn.Edges = CommDKP:CreatePixelBorder(btn, { W.Colour("5A5046") })
	local function Bevel(sub, grey, alpha, edge, height)         -- the Team Picker's sheen / highlight / shade
		local t = btn:CreateTexture(nil, "ARTWORK", nil, sub)
		local y = edge == "TOP" and -1 or 1
		t:SetPoint(edge .. "LEFT", btn, edge .. "LEFT", 1, y)
		t:SetPoint(edge .. "RIGHT", btn, edge .. "RIGHT", -1, y)
		t:SetHeight(height)
		t:SetColorTexture(grey, grey, grey, alpha)
		return t
	end
	btn.Sheen = Bevel(0, 1, 0.09, "TOP", floor(SYNC_H * 0.45))
	btn.Highlight = Bevel(1, 1, 0.42, "TOP", 1)
	btn.Shade = Bevel(1, 0, 0.40, "BOTTOM", 2)
	btn.PressTop = Bevel(1, 0, 0.70, "TOP", 3)
	btn.PressTop:Hide()
	btn.Icon = btn:CreateTexture(nil, "OVERLAY")
	btn.Icon:SetSize(14, 14)
	btn.Text = W.CreateText(btn, "caption", nil, "CENTER")
	if btn.Text.SetWordWrap then btn.Text:SetWordWrap(false) end
	btn.Drain = btn:CreateTexture(nil, "OVERLAY")
	btn.Drain:SetPoint("BOTTOMLEFT", btn, "BOTTOMLEFT", 0, 0)
	btn.Drain:SetHeight(2)
	btn.Drain:Hide()
	btn:SetScript("OnClick", function()
		local teamId = PipTeam(CB.f)
		if teamId and PRM.Pull then PRM.Pull:SyncNow(teamId) end
		CB:PaintPips()
	end)
	btn:SetScript("OnEnter", function(self)
		self.cdkpOver = true
		PaintSyncNow(self)
		ShowSyncTooltip(self)
	end)
	btn:SetScript("OnLeave", function(self)
		self.cdkpOver, self.cdkpDown = nil, nil
		PaintSyncNow(self)
		HideTooltip(self)
	end)
	btn:SetScript("OnMouseDown", function(self)
		if self.cdkpLook == "REST" then self.cdkpDown = true; PaintSyncNow(self) end
	end)
	btn:SetScript("OnMouseUp", function(self)
		if self.cdkpDown then self.cdkpDown = nil; PaintSyncNow(self) end
	end)
	btn:Hide()
	CommDKP.Theme:Register(btn, PaintSyncNow)

	bar.SyncResult = W.CreateText(bar, "caption", nil, "LEFT")
	if bar.SyncResult.SetWordWrap then bar.SyncResult:SetWordWrap(false) end
	bar.SyncResult:SetPoint("LEFT", btn, "RIGHT", RESULT_GAP, 0)
	bar.SyncResult:Hide()
end

local function IgnoreClick() end                                -- the Broadcast button does nothing in Community Teams

local function SetGuildPipShown(seed, shown)
	local icon, art = CommDKP.DKPTable.SeedVerifyIcon, seed.cdkpPip
	if icon then icon:SetShown(shown) end
	if art then
		art.ring:SetShown(shown)
		art.highlight:SetShown(shown)
	end
end

-- AD-46 §16.3 (CDKP-041 46K): art accessor for the Guild footer pip. Teams painting does not use it.
CB.PipArt = {
	DrawCell = function(host, tex, l, r, hex, spin)
		tex:SetTexCoord(l, r, 0, 1)
		tex:SetVertexColor(Colour(hex))
		SetSpinning(host, tex, spin == true)
		if spin then tex:SetRotation(host.cdkpAngle or 0) end
	end,
	SetSpinning = SetSpinning,
	SetGuildDiscShown = function(seed, shown) SetGuildPipShown(seed, shown) end,
}

-- Swaps the footer between the Guild pip (its art and scripts are only set aside) and the Community Teams pip.
local function PaintFooterPip(isPRM, teamId)
	local tbl = CommDKP.DKPTable
	local seed, tex = tbl and tbl.SeedVerify, tbl and tbl.SeedVerifyPRM
	if not (seed and tex) then return end
	if not isPRM then
		local saved = seed.cdkpGuildScripts
		if saved then                                            -- swapped back from Community Teams: restore
			seed.cdkpGuildScripts = nil
			SetSpinning(seed, tex, false)
			tex:Hide()
			SetGuildPipShown(seed, true)
			seed:SetScript("OnEnter", saved.enter)
			seed:SetScript("OnMouseDown", saved.down)
		end
		if CommDKP.PaintGuildPip then CommDKP:PaintGuildPip() end   -- AD-46 §16.3: Guild 5-state pip (Core.lua)
		return
	end
	if not seed.cdkpGuildScripts then
		seed.cdkpGuildScripts = { enter = seed:GetScript("OnEnter"), down = seed:GetScript("OnMouseDown") }
		seed:SetScript("OnMouseDown", IgnoreClick)
	end
	seed:SetScript("OnEnter", ShowPipTooltip)
	SetGuildPipShown(seed, false)
	local state, pip = PipState(teamId)
	tex:Show()
	DrawPip(seed, tex, state, pip)
end

-- Called by StatusVerify_Update (Community Teams) and by Layout, which SetUIMode and the 1 s ticker reach.
function CB:PaintPips()
	local f = self.f
	local isPRM = PRM.uiMode == "PRM"
	local teamId = isPRM and PipTeam(f) or nil
	local bar = f and f.ContextBar
	if bar and bar.Pip then
		local shown = teamId ~= nil
		bar.Pip:SetShown(shown)
		bar.PipSpin:SetShown(shown)
		bar.PipHit:SetShown(shown)
		if shown then
			local state, pip, label = PipState(teamId)
			DrawPip(bar.PipSpin, bar.Pip, state, pip)
			bar.PipLabel:SetText(label)
			if GameTooltip and GameTooltip:IsOwned(bar.PipHit) then ShowPipTooltip(bar.PipHit, "ANCHOR_BOTTOMRIGHT") end
		else
			HideTooltip(bar.PipHit)
			SetSpinning(bar.PipSpin, bar.Pip, false)
		end
		self:ApplyWidthRule()
		PaintSync(bar, teamId)
	end
	PaintFooterPip(isPRM, teamId)
	if CommDKP.PaintWaitPanel then CommDKP:PaintWaitPanel() end   -- AD-70 §8.5 (TableFunctions.lua)
end

------------------------------------------------
-- AD-40 §6.4: minimap tooltip line (hooked once; MinimapButton.lua is not edited)
------------------------------------------------
local function AddMinimapLine(button)
	if button.isDragging or PRM.uiMode ~= "PRM" or not GameTooltip then return end
	local team = ActiveTeam()
	if not (team and team.meta) then return end
	local r, g, b = CommDKP.Theme:Color("prmHi")
	GameTooltip:AddLine(MINIMAP_GLYPH .. (L["MINIMAPPRM"] or "Community Team: %s"):format(W.StripEscapes(team.meta.name)), r, g, b)
	GameTooltip:Show()
end

function CB:HookMinimap()
	local button = CommDKP.MinimapButton
	if self.minimapHooked or not button then return end
	self.minimapHooked = true
	button:HookScript("OnEnter", AddMinimapLine)
end

-- Shows or hides the bar for the window mode, fills it and applies the pip label width rule (R40-4).
function CB:Layout()
	local f = self.f
	local bar = f and f.ContextBar
	if not bar then return end
	local empty = f.cdkpEmpty == true
	local team, teamId
	if not empty then team, teamId = ActiveTeam() end
	bar:SetShown(f.cdkpIsPRM == true)

	local archived = IsTeamArchived(team, teamId) or (team ~= nil and IsTeamRO(team))
	bar.cdkpArchived = archived
	CB.PaintBar(bar)
	LayoutArchiveBanner(f, team, teamId, archived)

	local named = team ~= nil and team.meta ~= nil
	bar.Picker:SetTeamState({ name = named and team.meta.name or nil, archived = archived, empty = not named,
		hasRows = #ListTeams() > 0 })
	bar.Caption:SetShown(empty)
	if f.EmptyState then f.EmptyState:SetShown(empty) end

	local badge = bar.Badge
	badge:SetShown(team ~= nil)
	if team then
		local role = RoleBadge(team)
		SetGlyph(badge.Glyph, role.glyph)
		badge.Glyph:SetVertexColor(Colour(role.hex))
		badge.Text:SetText(L[role.key] or role.text)
		badge.Text:SetTextColor(Colour(role.hex))
		badge.cdkpRole = role                            -- width and word: CB:ApplyWidthRule
	end

	self:PaintPips()
end

-- Re-evaluates the tab locks and repaints the header. Safe before Build and from the 1 s ticker.
function CB:Refresh()
	local f = self.f
	local holder = f and f.ModeTabs
	if not holder then return end
	self:HookMinimap()
	local guildTip, communityTip = self:LockState()
	local tips = { GM = guildTip, PRM = communityTip }
	for mode, tab in pairs(holder.Tabs) do
		local tip = tips[mode]
		local changed = tab.cdkpLockTip ~= tip
		tab.cdkpLockTip, tab.cdkpLocked = tip, tip ~= nil
		if tip then tab.cdkpDown = nil end
		CB.PaintTabOwner(tab)
		if changed and GameTooltip and GameTooltip:IsOwned(tab) then
			GameTooltip:Hide()
			if tab.cdkpOver then ShowTabTooltip(tab) end
		end
	end
	self:LayerTabs()
	CB.PaintTrim(holder.Trim)
	self:Layout()
end

------------------------------------------------
-- BR-34.7: one-time first-open intro tooltip
------------------------------------------------
function CB:ShowIntro()
	local store = PRM.Store
	local data = type(CommDKP_DB) == "table" and rawget(CommDKP_DB, "__prm")
	if not GameTooltip or not store or store.readOnly or type(data) ~= "table" then return end
	if InCombatLockdown() then return end                        -- deferred to the next open
	if type(data.prefs) ~= "table" then data.prefs = {} end
	if data.prefs.seenModeIntro == true then return end
	data.prefs.seenModeIntro = true                              -- account-wide

	local tab = self.f.ModeTabs.Tabs.PRM
	GameTooltip:SetOwner(tab, "ANCHOR_TOP")
	GameTooltip:SetText(L["MODETABCOMMUNITY"] or "Community Teams", 1, 0.82, 0)
	GameTooltip:AddLine(L["MODEINTRO"] or "New: run your own raid team (Community Teams).", 1, 1, 1, true)
	GameTooltip:Show()

	self.introGen = (self.introGen or 0) + 1
	local gen = self.introGen
	self.intro = tab
	C_Timer.After(INTRO_SECONDS, function()
		if gen == CB.introGen then CB:HideIntro() end
	end)
end

function CB:HideIntro()
	local tab = self.intro
	if not tab then return end
	self.intro = nil
	if GameTooltip and GameTooltip:IsOwned(tab) then GameTooltip:Hide() end
end

------------------------------------------------
-- Build (called once by CreateMenu)
------------------------------------------------
local function OnWindowShow()
	CB:Refresh()
	if not CB.ticker then CB.ticker = C_Timer.NewTicker(1, function() CB:Refresh() end) end   -- the only polling path
	CB:ShowIntro()
end

local function OnWindowHide()
	if CB.ticker then
		CB.ticker:Cancel()
		CB.ticker = nil
	end
	CB:ClosePicker()
	CB:HideIntro()
end

function CB:Build(f)
	if not f or f.ModeTabs then return end
	self.f = f
	self:BuildTabs(f)
	self:BuildBar(f)
	self:BuildEmpty(f)
	f:HookScript("OnShow", OnWindowShow)
	f:HookScript("OnHide", OnWindowHide)
	self:Refresh()
end

------------------------------------------------
-- AD-40 §3.5: the single mode entry point
------------------------------------------------
-- mode "GM"|"PRM"; opts = { teamId = id|nil, persist = bool, force = bool }. Returns ok, reason.
function CommDKP:SetUIMode(mode, opts)
	opts = opts or {}
	if not core.Initialized then return false, "not_ready" end
	if not opts.force and PRM:IsContextLocked() then return false, "locked" end
	if mode == "GM" and PRM.GuildState and PRM.GuildState:IsGuildLocked() then return false, "unguilded" end
	local ctx = PRM.GM_CTX
	if mode == "PRM" then
		local id = opts.teamId or CB:DefaultTeam()               -- entry.active if the team record exists, else nil
		ctx = id and PRM:TeamContext(id) or nil
	end
	W.CloseLists(1); CB:ClosePicker()                            -- A-U4: mode switch closes the picker
	if ctx then
		local ok, why = PRM:SwitchContext(ctx, { persist = opts.persist ~= false })
		if not ok and why ~= "same" then return false, why end
	elseif PRM:IsPRMContext(PRM:GetActiveContext()) then        -- PRM -> empty state is not reachable in v1.1; defensive
		PRM:SwitchContext(PRM.GM_CTX, { persist = false })
	end
	PRM.uiMode = mode
	local entry = CB:Entry()
	if opts.persist ~= false and entry and not PRM.Store.readOnly then entry.mode = mode end   -- explicit choice
	CommDKP:SetModeChrome(mode == "PRM", { empty = (mode == "PRM" and ctx == nil) })
	CB:Refresh()
	CommDKP:StatusVerify_Update()
	return true
end
