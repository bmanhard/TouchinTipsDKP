if select(2, ...).AbortLoadForMigration then return end
--[[
	CDKP-042 (AD-47 §2.3, §2.5, §2.6): the Looting Mode strip widget and its Guild instance.
	Pure model/geometry/ladder live in Modules/LootMode.lua (CommDKP.LootMode / CommDKP.LootStrip); this file adds
	the frames, the single idempotent LS:Paint() entry point and the hover tooltip. Insecure frames only (combat-safe).
	The Guild instance is created lazily by LS:AttachGuild(f) from CreateMenu (never via GetMainWindow()).
	The Teams instance (CB.PaintPips wrapper, AD-47 §2.3) lives inside the Context Bar right side; Paint() iterates both.
--]]

local _, core = ...
local CommDKP = core.CommDKP
local W = CommDKP.Widgets

local PRM = CommDKP.PRM
local LS = CommDKP.LootStrip or {}
CommDKP.LootStrip = LS

local COIN = "Interface\\Icons\\INV_Misc_Coin_02"
local STRIP_H = 22
local STALE_ALPHA = 0.62

local function Hex(h, a)
	return { tonumber(h:sub(1, 2), 16) / 255, tonumber(h:sub(3, 4), 16) / 255, tonumber(h:sub(5, 6), 16) / 255, a or 1 }
end

local COL = {
	bg1 = Hex("1A140F"), bg3 = Hex("2F2519"), bg4 = Hex("3B2E1F"),
	rule = Hex("3D3024"), line = Hex("5A4731"), trim = Hex("D9AD33"),
	muted = Hex("B9A789"), gold = Hex("FFD100"),
	stale = Hex("F0A23B"), unknown = Hex("6E5A24"),
}

LS.instances = LS.instances or {}

local function WarnGlyph() return W.WARN_GLYPH or "Interface\\DialogFrame\\UI-Dialog-Icon-AlertNew" end

local function Describe(dctx)
	local LM = CommDKP.LootMode
	if not (LM and LM.Describe) then return nil end
	return LM:Describe(dctx)
end

local function MeasureWidth(strip, text)
	local m = strip.Measure
	m:SetText(text)
	local w = m.GetUnboundedStringWidth and m:GetUnboundedStringWidth() or m:GetStringWidth()
	return w or 0
end

------------------------------------------------
-- Open the Looting Modes window (officers; same settings.edit gate as the slash command)
------------------------------------------------
function LS.OpenModes()
	if core.ModesWindow and core.ModesWindow:IsShown() then
		CommDKP:FocusWindow(core.ModesWindow)
	else
		CommDKP:ToggleDKPModesWindow()
	end
end

------------------------------------------------
-- Visual state of one instance (fill / edges / chevron / label / glyph); no layout
------------------------------------------------
local function Render(inst)
	local strip, d = inst.strip, inst.d
	if not (strip and d) then return end
	local officer = inst.canEdit == true
	local hot = officer and inst.hover == true
	local pushed = hot and inst.pushed == true
	local tier = inst.tier or 1

	local rest = COL.bg1
	if inst.kind == "teams" and CommDKP.Theme and CommDKP.Theme.Kit then
		rest = CommDKP.Theme:Kit("prmBgCard", true) or COL.bg1
	end
	local fill = pushed and COL.bg4 or (hot and COL.bg3 or rest)
	strip.Fill:SetColorTexture(unpack(fill))
	CommDKP:SetPixelBorderColor(strip.Edges, hot and COL.trim or (officer and COL.line or COL.rule))
	strip.Content:SetAlpha(d.stale and STALE_ALPHA or 1)

	-- glyph (NOT dimmed: lives on GlyphHost)
	local g = strip.Glyph
	if d.stale then
		g:SetTexture(WarnGlyph()); g:SetTexCoord(0, 1, 0, 1); g:SetVertexColor(unpack(COL.stale))
	elseif not d.known then
		g:SetTexture(COIN); g:SetTexCoord(.08, .92, .08, .92); g:SetVertexColor(unpack(COL.unknown))
	else
		g:SetTexture(COIN); g:SetTexCoord(.08, .92, .08, .92); g:SetVertexColor(1, 1, 1, 1)
	end
	g:ClearAllPoints()
	if tier == 5 then g:SetPoint("CENTER", strip, "CENTER", 0, 0) else g:SetPoint("LEFT", strip, "LEFT", 8, 0) end

	if tier == 5 then
		strip.Label:Hide(); strip.Chev:Hide()
		return
	end

	local body = hot and "ffffff" or (d.known and "F2E6CF" or "7E6F59")
	local pre = hot and "E6D9BF" or "B9A789"
	local text
	if tier == 1 then
		text = "|cff" .. pre .. d.prefix .. "|r |cff" .. body .. d.full .. "|r"
	elseif tier == 2 then
		text = "|cff" .. body .. d.full .. "|r"
	else
		text = "|cff" .. body .. d.compact .. "|r"
	end
	strip.Label:SetText(text)
	strip.Label:Show()
	if tier <= 2 and officer then
		strip.Chev:Show()
		local c = hot and COL.gold or COL.muted
		strip.Chev:SetVertexColor(c[1], c[2], c[3], 1)
	else
		strip.Chev:Hide()
	end
end

------------------------------------------------
-- Tooltip (§2.6): all users
------------------------------------------------
local function ShowTooltip(inst)
	local strip, d = inst.strip, inst.d
	local L = core.L
	if not (strip and d) then return end
	GameTooltip:SetOwner(strip, "ANCHOR_BOTTOMRIGHT")
	GameTooltip:SetText(d.title, 1, 0.82, 0)
	if d.known and d.desc then GameTooltip:AddLine(d.desc, 0.725, 0.655, 0.537, true) end
	if d.wait then GameTooltip:AddLine(d.wait, 1, 1, 1, true) end
	for _, fact in ipairs(d.facts or {}) do GameTooltip:AddLine(fact, 1, 1, 1, true) end
	if d.stale then GameTooltip:AddLine(L.LOOTSTRIP_TT_STALE, 0.941, 0.635, 0.231, true) end
	if d.click then GameTooltip:AddLine(L.LOOTSTRIP_TT_CLICK, 1, 0.82, 0, true) end
	GameTooltip:Show()
end

------------------------------------------------
-- Widget construction (§2.3)
------------------------------------------------
local function CreateStrip(host, baseLevel)
	local strip = CreateFrame("Button", nil, host)
	strip:SetHeight(STRIP_H)
	strip:RegisterForClicks("LeftButtonUp")
	strip:SetFrameLevel(baseLevel)

	local content = CreateFrame("Frame", nil, strip)
	content:SetAllPoints(strip)
	strip.Content = content

	strip.Fill = content:CreateTexture(nil, "BACKGROUND")
	strip.Fill:SetAllPoints(content)
	strip.Edges = CommDKP:CreatePixelBorder(content, COL.rule)

	strip.Label = W.CreateText(content, "caption", nil, "LEFT")
	strip.Label:SetWordWrap(false)
	strip.Label:SetPoint("LEFT", strip, "LEFT", 28, 0)    -- Glyph RIGHT (8 + 14) + 6

	strip.Chev = content:CreateTexture(nil, "ARTWORK")
	strip.Chev:SetSize(12, 12)
	strip.Chev:SetPoint("RIGHT", strip, "RIGHT", -8, 0)
	W.SetGlyph(strip.Chev, "chevright")

	local gh = CreateFrame("Frame", nil, strip)
	gh:SetAllPoints(strip)
	gh:SetFrameLevel(baseLevel + 1)
	strip.GlyphHost = gh
	strip.Glyph = gh:CreateTexture(nil, "ARTWORK")
	strip.Glyph:SetSize(LS.GLYPH, LS.GLYPH)
	strip.Glyph:SetPoint("LEFT", strip, "LEFT", LS.PAD_L, 0)
	strip.Glyph:SetTexture(COIN)
	strip.Glyph:SetTexCoord(.08, .92, .08, .92)

	strip.Measure = W.CreateText(strip, "caption")
	strip.Measure:Hide()
	return strip
end

local function CreateInstance(kind, host)
	local level
	if kind == "teams" then
		level = host:GetFrameLevel() + 4
	else
		local a = host.NineSlice and host.NineSlice:GetFrameLevel() or 0
		local b = host.TitleContainer and host.TitleContainer:GetFrameLevel() or 0
		level = math.max(a, b, host:GetFrameLevel()) + 4
	end
	local inst = { kind = kind, host = host }
	local strip = CreateStrip(host, level)
	inst.strip = strip

	strip:SetScript("OnEnter", function()
		inst.hover = true
		Render(inst)
		ShowTooltip(inst)
	end)
	strip:SetScript("OnLeave", function()
		inst.hover, inst.pushed = false, false
		Render(inst)
		if GameTooltip:IsOwned(strip) then GameTooltip:Hide() end
		LS:Paint()                                   -- apply any tier change deferred while the tooltip was up
	end)
	strip:SetScript("OnMouseDown", function() if inst.canEdit then inst.pushed = true; Render(inst) end end)
	strip:SetScript("OnMouseUp", function() if inst.pushed then inst.pushed = false; Render(inst) end end)
	if kind == "teams" and W.Surface then
		-- Teams fill follows the Theme token prmBgCard (repainted on theme change)
		W.Surface(strip, function() if inst.d then Render(inst) end end)
	end
	return inst
end

------------------------------------------------
-- Paint one instance (§2.5)
------------------------------------------------
local function PaintInstance(inst, f, mode, geom, stale, waiting)
	local strip = inst.strip
	local modes = core.DB and core.DB.modes
	if waiting then modes = nil end                  -- O-65.4: no team settings yet: "waiting for settings"
	local canEdit = CommDKP:CanManage("settings.edit") == true
	stale = stale == true

	local d = Describe({ modes = modes, scope = mode == "team" and "team" or "guild", canEdit = canEdit, stale = stale })
	if not d then return end

	local stripRight, _, avail = geom(f)
	local officer = canEdit
	local w1 = LS.TierWidth(MeasureWidth(strip, d.prefix .. " " .. d.full), officer)
	local w2 = LS.TierWidth(MeasureWidth(strip, d.full), officer)
	local w3 = LS.TierWidth(MeasureWidth(strip, d.compact), false)
	local tier, width, labelW = LS.PickTier(w1, w2, w3, avail)

	-- keep the open tooltip's strip stable: skip a tier change while it is shown (UX §3.5)
	if inst.tier and tier ~= inst.tier and GameTooltip and GameTooltip:IsOwned(strip) then return end

	local key = table.concat({ tier, width, labelW or 0, d.title, d.compact, tostring(stale), tostring(canEdit), tostring(d.known) }, "\1")
	inst.d, inst.canEdit, inst.stripRight = d, canEdit, stripRight
	if key == inst.key then return end
	inst.key, inst.tier = key, tier

	if width <= 0 then
		strip:Hide()
		return
	end
	strip:SetWidth(width)
	strip.Label:SetWidth(tier == 4 and labelW or 0)
	strip:Show()
	Render(inst)

	if canEdit then
		strip:SetScript("OnClick", LS.OpenModes)
	else
		strip:SetScript("OnClick", nil)             -- members: no click action; OnEnter/OnLeave kept
	end
end

local function GuildStale()
	if not CommDKP.GetGuildSyncState then return false end
	local ok, st = pcall(CommDKP.GetGuildSyncState, CommDKP)
	return ok and st and LS.IsStale("guild", st.state) or false
end

-- Teams: the active team id while the Context Bar describes one (badge shown), else nil
local function TeamsTeamId(f, bar)
	if f.cdkpEmpty or not (bar and bar.Badge and bar.Badge:IsShown()) then return nil end
	local ok, ctx = pcall(PRM.GetActiveContext, PRM)
	if not (ok and ctx and PRM:IsPRMContext(ctx)) then return nil end
	return ctx.teamId
end

local function TeamsStale(teamId)
	local T = PRM.Trust
	if not (T and T.State) then return false end
	local ok, state = pcall(T.State, T, teamId)
	if not ok then return false end
	local peers = T.KnownPeerCount and select(2, pcall(T.KnownPeerCount, T, teamId)) or 0
	return LS.IsStale("team", state, peers)
end

local function TeamsWaiting(teamId)
	local T = PRM.Trust
	if not (T and T.IsWaiting) then return false end
	local ok, waiting = pcall(T.IsWaiting, T, teamId)
	return ok and waiting == true
end

local function PaintTeams(f)
	local CB = PRM.ContextBar
	local bar = f.ContextBar
	local t = LS.instances.teams
	if not (f.cdkpIsPRM == true and bar) then
		if t then t.strip:Hide(); t.key = nil end
		return
	end
	local teamId = TeamsTeamId(f, bar)
	if not teamId then
		if t then t.strip:Hide(); t.key = nil end
		return
	end
	if not t then
		t = CreateInstance("teams", bar)
		LS.instances.teams = t
	end
	local tray = CB and CB.TrayDot and CB.TrayDot:IsShown()
	t.strip:ClearAllPoints()
	t.strip:SetPoint("TOPRIGHT", bar, "TOPRIGHT", -12 - (tray and 18 or 0), -9)
	PaintInstance(t, f, "team", function(win)
		return LS.TeamsGeometry({
			winW = win:GetWidth(), pickerW = bar.Picker:GetWidth(), badgeW = bar.Badge:GetWidth(),
			pipShown = bar.Pip:IsShown(),
			pipLabelW = bar.PipLabel:IsShown() and CB.PIP_LABEL_W or nil,
			syncW = bar.SyncNow:IsShown() and bar.SyncNow:GetWidth() or nil,
			syncGap = bar.PipLabel:IsShown() and 10 or 6,
			trayDot = tray,
		})
	end, TeamsStale(teamId), TeamsWaiting(teamId))
	-- AD-70 §8.3: the result text gets only the room the strip left over
	if t.stripRight then CB:FitSyncResult(t.stripRight - (t.strip:IsShown() and t.strip:GetWidth() or 0)) end
end

function LS:Paint()
	local f = CommDKP.UIConfig
	if not f then return end
	local isPRM = f.cdkpIsPRM == true
	local g = LS.instances.guild
	if g then
		if isPRM then
			g.strip:Hide(); g.key = nil
		else
			PaintInstance(g, f, "guild", function(win)
				return LS.GuildGeometry(win:GetWidth())
			end, GuildStale())
		end
	end
	PaintTeams(f)
end

-- Teams: wrap ContextBar:PaintPips once (Layout, SetUIMode refresh, the 1 s ticker and StatusVerify_Update reach it)
local CB = PRM and PRM.ContextBar
if CB and CB.PaintPips and not CB.cdkpLootStripWrapped then
	CB.cdkpLootStripWrapped = true
	local orig = CB.PaintPips
	function CB:PaintPips(...)
		orig(self, ...)
		LS:Paint()
	end
end

------------------------------------------------
-- Guild attach: called from CreateMenu immediately before core.Initialized = true (§2.3, §5.5 edit 1)
------------------------------------------------
function LS:AttachGuild(f)
	if not f or LS.instances.guild then return LS.instances.guild end
	local inst = CreateInstance("guild", f)
	LS.instances.guild = inst
	inst.strip:SetPoint("TOPRIGHT", f, "TOPRIGHT", -16, -27)
	f:HookScript("OnSizeChanged", function() LS:Paint() end)
	-- staging commit seam (47G/47H): one stable listener, registered lazily once the function exists
	if CommDKP.RegisterSettingsCommitListener and not LS.listenerRegistered then
		LS.listenerRegistered = true
		LS.commitListener = LS.commitListener or function() LS:Paint() end
		CommDKP.RegisterSettingsCommitListener(LS.commitListener)
	end
	LS:Paint()
	return inst
end
