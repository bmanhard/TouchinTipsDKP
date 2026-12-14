if select(2, ...).AbortLoadForMigration then return end
-------------------------------------
-- CDKP-009 (AD-16.2 / AD-16.3 / AD-16.4): shared UI v2 widget kit.
-- The ONLY place the UI v2 looks are built (BR-9.3.7). Everything here is presentation: no DKP logic,
-- no comms, no SavedVariables (BR-9.5). Loaded directly after Core.lua (.toc); nothing builds UI before
-- ADDON_LOADED, so every function below only runs at window-construction time.
--
-- Behavioral rules (AD-16.2 (e)):
--   1. Hook, never replace: HookScript on every script the logic may already own. SetScript only on frames
--      the kit itself creates and has not handed to the logic.
--   2. Never reparent or rename a frame the logic created.
--   3. Idempotent: a second Style* call is a no-op (frame.cdkpStyled).
--   4. No writes into value fields: placeholders, notes and captions are separate FontStrings.
--   5. Palette by role name only (core.Palette[...]). Data colors pass through untouched (Q8).
-- Taint (AD-16.3 (c)): no Blizzard UIDropDownMenu / MenuUtil / secure templates / SetAttribute /
-- hooksecurefunc / SetPropagateKeyboardInput / UISpecialFrames insertion for lists. Insecure addon frames only.
-- (AD-19.2 012c exception: ONE instance hooksecurefunc(cb, "SetChecked", PaintCheck) on insecure addon CheckButtons.)
-- AD-27: the kit also owns a child plaque on the shared L_DropDownList frames for the 4 registered context menus. It never SetScripts or hooks the library's frames.
-------------------------------------
local _, core = ...
local CommDKP = core.CommDKP
local W = {}
CommDKP.Widgets = W
local floor = math.floor
local MEDIA = "Interface\\AddOns\\TouchinTipsDKP\\Media\\Textures\\"

-------------------------------------
-- Constants (AD-16.2 (b), Q10, Q13)
-------------------------------------
W.H, W.CARD_HDR, W.PAGE_HDR, W.PLAQUE_HDR = 22, 22, 28, 20
W.PAD, W.GUT = 12, 8
W.ROW = core.TableRowHeight or 18
W.LIST_ROW, W.LIST_MAX_ROWS = 20, 10
-- AD-32.1 (CDKP-024): list geometry. A row takes 2*LIST_INSET + LIST_GUTTER_L + LIST_GUTTER_R = 48 px of panel width
-- away from its label (NewRow). A scrolling list (> LIST_MAX_ROWS) adds a dedicated LIST_RAIL_COL column for the 6 px
-- rail (panel RIGHT - 3 .. RIGHT - 9). LIST_SAFETY absorbs pixel snapping of the 4 anchored edges at any UI scale.
W.LIST_INSET, W.LIST_GUTTER_L, W.LIST_GUTTER_R = 4, 24, 16
W.LIST_RAIL_COL, W.LIST_SAFETY = 10, 12
W.LIST_MIN_W, W.LIST_MIN_W1 = 72, 80                  -- sub-menu floor / level-1 floor (the button width wins when larger)
W.LIST_ROW_CHROME = 2 * W.LIST_INSET + W.LIST_GUTTER_L + W.LIST_GUTTER_R   -- 48
W.FOREVER_TEMPLATE = "PortraitFrameTemplate"
W.FOREVER_LAYOUT   = "ButtonFrameTemplateNoPortrait"
W.FOREVER_BORDER   = { 1, 0.84, 0.45, 1 }
W.FOREVER_BG_TINT  = { 0.55, 0.45, 0.33 }      -- Q10: today's shipped value; { 1, 1, 1 } = ForeverGold's untinted rock
W.LIST_STRATA      = "FULLSCREEN_DIALOG"       -- above focused floaters (FULLSCREEN, §10.1.3) and UIConfig (DIALOG)
-- AD-16.3 (e) R2: the Broadcast Status toast (Sync.lua:74) is also pinned to FULLSCREEN_DIALOG and its template
-- children climb past level 20, so the list stack sits well above it: catcher 90 < panel L1 110 < L2 120 < L3 130.
W.LIST_CATCHER_LEVEL, W.LIST_PANEL_LEVEL = 90, 100
W.CHECK_DISABLED_ALPHA = 0.45
-- AD-19.2 (012c) / UX §13.1.2 with ruling R3: the box stays 16x16, the glyph is 14x14 centred.
W.CHECK_SIZE = 16
W.CHECK_GLYPH_SIZE = 14
W.CHECK_FILL_ON       = { 0.278, 0.200, 0.102, 1 }   -- #47331A
W.CHECK_FILL_ON_HOVER = { 0.337, 0.251, 0.122, 1 }   -- #56401F
W.CHECK_GLYPH         = { 1.00, 0.922, 0.580, 1 }    -- #FFEB94

W.TEX = {
	check     = MEDIA .. "cdkp-check",
	chevron   = MEDIA .. "cdkp-chevron-down",
	close     = MEDIA .. "cdkp-close",
	pip       = MEDIA .. "cdkp-pip",
	medallion = MEDIA .. "cdkp-medallion",
	chevronDouble = MEDIA .. "cdkp-chevron-double",   -- AD-19.2 (012c) (f)
	changelog     = MEDIA .. "cdkp-changelog",
}
W.FONT = {
	title   = "GameFontNormalLarge",
	heading = "GameFontNormal",
	body    = "GameFontHighlight",
	caption = "GameFontHighlightSmall",
	label   = "GameFontNormalSmall",
	readout = "GameFontNormalHuge",
	bodyOutline = "GameFontHighlightSmallOutline",   -- AD-16.3 (e) R3: text drawn over the bid timer bar
}

local function Pal() return core.Palette or core.Palettes.Forever end
local function C(role) return Pal()[role] or core.Palettes.Forever[role] end

-- 12.1.5 Secret Value defense: every kit SetText routes through here.
function W.SafeText(s)
	if issecretvalue and s ~= nil and issecretvalue(s) then return "?" end
	return tostring(s == nil and "" or s)
end
local SafeText = W.SafeText

-- AD-40 §5.1 (CDKP-034): plain text for untrusted names (team, founder). Every escape sequence is removed, then any
-- pipe left over, then control bytes, so nothing in the result can be interpreted by a FontString.
function W.StripEscapes(s)
	s = SafeText(s)
	s = s:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):gsub("|T.-|t", ""):gsub("|A.-|a", "")
		:gsub("|H.-|h", ""):gsub("|h", ""):gsub("|K.-|k", ""):gsub("|n", ""):gsub("|", "")
	return (s:gsub("[%z\1-\31]", ""))
end

-- cdkp-prm-glyphs.tga: 8x8 grid of 16x16 cells (UX §15.4); value = cell index
W.GLYPH = { banner = 0, crest = 1, crown = 2, star = 3, gavel = 4, shield = 5, lock = 9, archive = 10, key = 14,
	traydot = 15, chevdown = 16, chevright = 17, plus = 18 }

function W.SetGlyph(tex, name, flipV)
	local i = W.GLYPH[name]
	local x, y = (i % 8) / 8, floor(i / 8) / 8
	tex:SetTexture(MEDIA .. "cdkp-prm-glyphs")
	if flipV then tex:SetTexCoord(x, x + 0.125, y + 0.125, y)
	else tex:SetTexCoord(x, x + 0.125, y, y + 0.125) end
end

-- "RRGGBB" -> r,g,b,1; anything else is a theme token or palette role, read at call time (never cached).
function W.Colour(value)
	if value:match("^%x%x%x%x%x%x$") then
		return tonumber(value:sub(1, 2), 16) / 255, tonumber(value:sub(3, 4), 16) / 255, tonumber(value:sub(5, 6), 16) / 255, 1
	end
	return CommDKP.Theme:Color(value)
end

-- AD-40 §5.1: true when frame sits in a window that is currently in Community Teams. The top-level frame is cached
-- only once it is a mode window (cdkpIsPRM set), so a widget styled before its final reparent is not pinned wrongly.
function W.InPRMWindow(frame)
	if type(frame) ~= "table" then return false end
	local top = frame.cdkpTop
	if type(top) ~= "table" then
		top = frame
		for _ = 1, 40 do
			local host = rawget(top, "cdkpPaneHost")         -- D-38.11: a swapped-out tab pane may have no parent
			local up = (type(host) == "table" and host) or (top.GetParent and top:GetParent())
			if type(up) ~= "table" or up == UIParent then break end
			top = up
		end
		if type(top.cdkpIsPRM) == "boolean" then frame.cdkpTop = top end
	end
	return top.cdkpIsPRM == true
end

-- D-38.11 (AD-38.11.1): kit surfaces repaint on every Theme:Refresh(), whether or not a tree walk reaches them.
-- fn(frame, isPRM). always = true for painters that state hooks also call; every other surface is left untouched
-- until it has been in Community Teams (R40-7).
function W.PaintSurface(f)
	local fn = rawget(f, "cdkpSurface"); if not fn then return end
	local prm = W.InPRMWindow(f)
	if not (prm or f.cdkpSurfPRM or f.cdkpSurfAlways) then return end
	fn(f, prm)
	f.cdkpSurfPRM = prm or nil
end

local function SurfaceRefresh(proxy) W.PaintSurface(proxy.frame) end

-- The painter owner is a per-surface proxy (call sites own Theme:Register(f)). Call after the textures exist.
function W.Surface(f, fn, always)
	f.cdkpSurface, f.cdkpSurfAlways = fn, always or nil
	if CommDKP.Theme and CommDKP.Theme.Register and not f.cdkpSurfProxy then
		f.cdkpSurfProxy = { frame = f }
		CommDKP.Theme:Register(f.cdkpSurfProxy, SurfaceRefresh)         -- paints now
	else
		W.PaintSurface(f)
	end
end

-- The Community Teams kit token for a role when isPRM, else the Guild palette role. Read at paint time.
local function Tone(role, isPRM)
	return (isPRM and CommDKP.Theme and CommDKP.Theme:Kit(role, true)) or C(role)
end

local function Role(f, role) return Tone(role, W.InPRMWindow(f)) end

local function PaintPartFill(part, role, isPRM)
	if part and part.Fill then part.Fill:SetColorTexture(unpack(Tone(role, isPRM))) end
end

function W.KitFill(f, tex, role)   -- static kit fill
	W.Surface(f, function(_, prm) tex:SetColorTexture(unpack(Tone(role, prm))) end)
end

-- Community Teams table fill behind `host`; hidden in Guild. A dedicated child owns the surface, so it never
-- collides with a surface `host` itself has. Returns the texture.
function W.CreateTableWell(host)
	local tex = host:CreateTexture(nil, "BACKGROUND")
	tex:SetAllPoints()
	tex:Hide()
	W.Surface(CreateFrame("Frame", nil, host), function(_, prm)
		if prm then tex:SetColorTexture(unpack(Tone("prmBgTable", true))) end
		tex:SetShown(prm)
	end)
	return tex
end

-- AD-16.4 (d): template probe (moved from Core.lua). Headless (no C_XMLUtil) -> false -> plaque path.
function W.HasTemplate(name)
	return (C_XMLUtil and C_XMLUtil.GetTemplateInfo and C_XMLUtil.GetTemplateInfo(name) ~= nil) and true or false
end

-- Every new FontString on a UI surface comes from here; call sites never SetFont (BR-9.3.7).
function W.CreateText(parent, role, text, justifyH, colorRole)
	local fs = parent:CreateFontString(nil, "OVERLAY")
	fs:SetFontObject(W.FONT[role or "body"] or role)
	if justifyH then fs:SetJustifyH(justifyH) end
	if colorRole then fs:SetTextColor(unpack(C(colorRole))) end
	if text ~= nil then fs:SetText(SafeText(text)) end
	return fs
end

-- Shared backdrop through the one allowlisted SetBackdrop (CommDKP:ApplyBackdrop, AD-5.4). Tolerates headless cores.
local function Backdrop(f, key, bg, border)
	if CommDKP.ApplyBackdrop and core.Backdrops and core.Backdrops[key] then
		CommDKP:ApplyBackdrop(f, key, bg, border)
	end
end

-- Hook, never replace (AD-16.2 (e) 1) also has to survive the logic's LATER SetScript calls: most call sites style a
-- widget (or get it pre-styled from CommDKP:CreateButton) and only then SetScript("OnEnter", tooltip), which would
-- silently drop the kit's paint hooks. KeepHooks re-attaches `fn` after any SetScript on one of `events`; the logic's
-- own script is installed first and runs unchanged. Instance-level method on an insecure addon frame only.
local function KeepHooks(frame, events, fn)
	if not (frame and frame.SetScript and frame.HookScript) then return end
	local set = {}
	for _, ev in ipairs(events) do set[ev] = true end
	local hooks = frame.cdkpKeptHooks
	if not hooks then
		hooks = {}
		frame.cdkpKeptHooks = hooks
		local rawSetScript = frame.SetScript
		frame.SetScript = function(self, event, handler, ...)
			rawSetScript(self, event, handler, ...)
			for _, h in ipairs(hooks) do
				if h.events[event] then self:HookScript(event, h.fn) end
			end
		end
	end
	hooks[#hooks + 1] = { events = set, fn = fn }
	for ev in pairs(set) do frame:HookScript(ev, fn) end
end
W.KeepHooks = KeepHooks

-------------------------------------
-- Pixel border + button fonts (moved from Core.lua §11.2.3, same public names)
-------------------------------------
-- AD-21.4.3 (BR-14.3, supersedes AD-19.2 (a)): every 1-px edge/rule is N whole physical pixels (N = max(1, round(px per
-- unit)) at the texture's CURRENT effective scale) and is not engine-snapped, so it can never round to 0 px at any UI
-- scale, window position or scroll offset. Re-applied on the owner's OnShow and on UI-scale / display-size changes.
local pixelEdges = setmetatable({}, { __mode = "k" })   -- texture -> true (horizontal: height) / false (vertical: width)

local function PxPerUnit(region)
	local es = region.GetEffectiveScale and region:GetEffectiveScale() or 1
	if not es or es <= 0 then es = 1 end
	local ph = 768
	if GetPhysicalScreenSize then
		local _, h = GetPhysicalScreenSize()
		if h and h > 0 then ph = h end
	end
	return es * ph / 768
end

local function ApplyOnePixel(t)
	local horizontal = pixelEdges[t]
	if horizontal == nil then return end
	local ppu = PxPerUnit(t)
	local units = math.max(1, math.floor(ppu + 0.5)) / ppu
	if horizontal then t:SetHeight(units) else t:SetWidth(units) end
end

local function RefreshOwnerEdges(owner)
	local list = owner and owner.cdkpPixelEdgeList
	if list then for i = 1, #list do ApplyOnePixel(list[i]) end end
end

function W.RefreshPixelEdges()
	for t in pairs(pixelEdges) do ApplyOnePixel(t) end
end

local function SetOnePixel(t, horizontal)
	pixelEdges[t] = horizontal and true or false
	if t.SetSnapToPixelGrid then t:SetSnapToPixelGrid(false) end
	if t.SetTexelSnappingBias then t:SetTexelSnappingBias(0) end
	local owner = t.GetParent and t:GetParent()
	if owner then
		owner.cdkpPixelEdgeList = owner.cdkpPixelEdgeList or {}
		table.insert(owner.cdkpPixelEdgeList, t)
		if not owner.cdkpPixelEdgeHook and owner.HookScript then
			owner.cdkpPixelEdgeHook = true
			KeepHooks(owner, { "OnShow" }, RefreshOwnerEdges)   -- survives a later SetScript("OnShow") (AD-16.2 (e) 1)
		end
	end
	ApplyOnePixel(t)
end

if CreateFrame then   -- headless-safe; one driver for scale/resolution changes
	local drv = CreateFrame("Frame")
	pcall(drv.RegisterEvent, drv, "UI_SCALE_CHANGED")
	pcall(drv.RegisterEvent, drv, "DISPLAY_SIZE_CHANGED")
	drv:SetScript("OnEvent", function() W.RefreshPixelEdges() end)
end

-- AD-19.2 (012c) (b): textures live on `frame`, anchored to `anchorTo or frame` (lets the checkbox paint on the
-- CheckButton itself around an invisible layout box). Every 2-argument caller is unchanged.
function CommDKP:CreatePixelBorder(frame, color, anchorTo)
	local e = {}
	local a = anchorTo or frame
	for _, side in ipairs({ "TOP", "BOTTOM", "LEFT", "RIGHT" }) do
		local t = frame:CreateTexture(nil, "BORDER")
		if side == "TOP" or side == "BOTTOM" then
			t:SetPoint(side .. "LEFT", a, side .. "LEFT"); t:SetPoint(side .. "RIGHT", a, side .. "RIGHT"); SetOnePixel(t, true)
		else
			t:SetPoint("TOP" .. side, a, "TOP" .. side); t:SetPoint("BOTTOM" .. side, a, "BOTTOM" .. side); SetOnePixel(t, false)
		end
		e[#e + 1] = t
	end
	CommDKP:SetPixelBorderColor(e, color)
	return e
end

function CommDKP:SetPixelBorderColor(e, c)
	for _, t in ipairs(e) do t:SetColorTexture(unpack(c)) end
end
W.CreatePixelBorder = function(frame, color, anchorTo) return CommDKP:CreatePixelBorder(frame, color, anchorTo) end
W.SetPixelBorderColor = function(e, c) return CommDKP:SetPixelBorderColor(e, c) end

-- §11.2.3 button font objects (parchment / dim tan). Guarded for headless test environments.
if CreateFont and not _G.CommDKPButtonFont then
	local f = CreateFont("CommDKPButtonFont")
	if GameFontHighlight then f:CopyFontObject(GameFontHighlight) end
	f:SetTextColor(0.949, 0.902, 0.812)
	local d = CreateFont("CommDKPButtonFontDisabled")
	if GameFontDisable then d:CopyFontObject(GameFontDisable) end
	d:SetTextColor(0.494, 0.435, 0.349)
end

-------------------------------------
-- Buttons (§12.2.4): flat bronze, 1 px rule, optional tone
-------------------------------------
local function PaintButton(self)
	local P = Pal()
	if not (self.cdkpFill and self.cdkpEdges) then return end
	local on = self:IsEnabled()
	local over = on and self:IsMouseOver()
	local down = on and self:GetButtonState() == "PUSHED"
	local prm = W.InPRMWindow(self)                       -- AD-40 §5.1: Community Teams tints; Guild colours unchanged
	local role = (down and "bg4") or (over and "bg3") or "bg2"
	self.cdkpFill:SetColorTexture(unpack((prm and CommDKP.Theme and CommDKP.Theme:Kit(role, true)) or P[role]))
	self.cdkpWasPRM = prm or nil
	local edge = (over or down) and P.trim or P.line
	local tone = self.cdkpTone
	if tone == "primary" and on then edge = P.trim
	elseif tone == "caution" and on then edge = P.warning or edge
	elseif tone == "pill" then edge = (over or down) and P.trim or P.trimQuiet end   -- AD-19.2 (012c) (f)
	CommDKP:SetPixelBorderColor(self.cdkpEdges, edge)
	if self.cdkpWash then
		self.cdkpWash:SetShown(tone == "primary" and on and true or false)
	end
	local fs = self.GetFontString and self:GetFontString()
	if fs and fs.SetTextColor and tone == "caution" then
		fs:SetTextColor(unpack(on and (P.warning or P.text) or P.textDisabled))
	end
end
W.PaintButton = PaintButton

-- Repaints a kit button on a mode or accent change. A button that is not, and was not, in Community Teams is left
-- untouched (R40-7). The painter owner is a per-button proxy, so a call site's own Theme:Register(button) survives.
local function RepaintForMode(proxy)
	local b = proxy.button
	if b.cdkpWasPRM or W.InPRMWindow(b) then PaintButton(b) end
end

-- Idempotent re-skin. Keeps the Button object, global name, SetText/GetText, Enable/Disable and OnClick
-- (HookScript only, never SetScript). tone: nil | "primary" | "caution".
function W.StyleButton(b, tone)
	if not b then return end
	local P = Pal()
	for _, k in ipairs({ "Left", "Middle", "Right" }) do if b[k] and b[k].Hide then b[k]:Hide() end end   -- UIPanelButton pieces
	if tone ~= nil then b.cdkpTone = tone end
	if not b.cdkpStyled then
		if b.ClearNormalTexture then
			b:ClearNormalTexture(); b:ClearPushedTexture(); b:ClearDisabledTexture(); b:ClearHighlightTexture()
		elseif b.SetNormalTexture then
			b:SetNormalTexture(""); b:SetPushedTexture(""); b:SetDisabledTexture(""); b:SetHighlightTexture("")
		end
		b.cdkpFill = b.cdkpFill or b:CreateTexture(nil, "BACKGROUND")
		b.cdkpFill:SetAllPoints()
		b.cdkpEdges = b.cdkpEdges or CommDKP:CreatePixelBorder(b, P.line)
		if _G.CommDKPButtonFont and b.SetNormalFontObject then
			b:SetNormalFontObject("CommDKPButtonFont")            -- GameFontHighlight + text #F2E6CF
			b:SetHighlightFontObject("CommDKPButtonFont")
			b:SetDisabledFontObject("CommDKPButtonFontDisabled")  -- GameFontDisable + textDisabled #7E6F59
		end
		if b.SetPushedTextOffset then b:SetPushedTextOffset(1, -1) end
		KeepHooks(b, { "OnEnter", "OnLeave", "OnMouseDown", "OnMouseUp", "OnEnable", "OnDisable", "OnShow" }, PaintButton)
		b.cdkpStyled = true
		if CommDKP.Theme and CommDKP.Theme.Register then
			b.cdkpModeProxy = { button = b }
			CommDKP.Theme:Register(b.cdkpModeProxy, RepaintForMode)
		end
	end
	if b.cdkpTone == "primary" and not b.cdkpWash then
		b.cdkpWash = b:CreateTexture(nil, "BACKGROUND", nil, 1)
		b.cdkpWash:SetAllPoints()
		b.cdkpWash:SetColorTexture(unpack(P.ruby))
	end
	PaintButton(b)
end
-- Forwarder kept for XMLFunctions.lua and CommDKP:CreateButton (AD-16.2 (c)).
function CommDKP:StyleButton(b, tone) return W.StyleButton(b, tone) end

function W.CreateButton(parent, text, onClick, opts)
	opts = opts or {}
	local b = CreateFrame("Button", opts.name, parent)
	b:SetHeight(W.H)
	local fs = b:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
	fs:SetPoint("CENTER")
	if b.SetFontString then b:SetFontString(fs) end
	b:SetText(SafeText(text))
	local tw = (fs.GetStringWidth and fs:GetStringWidth()) or 0
	b:SetWidth(opts.width or math.max(56, tw + 16))
	if onClick then b:SetScript("OnClick", onClick) end
	W.StyleButton(b, opts.tone)
	return b
end

-- 16x16 flat [X] (plaque close): cdkp-close glyph in textMuted, trim on hover.
function W.CreateCloseButton(parent, onClick)
	local b = CreateFrame("Button", nil, parent)
	b:SetSize(16, 16)
	b.Glyph = b:CreateTexture(nil, "ARTWORK")
	b.Glyph:SetAllPoints()
	b.Glyph:SetTexture(W.TEX.close)
	b.Glyph:SetVertexColor(unpack(C("textMuted")))
	b:SetScript("OnEnter", function(self) self.Glyph:SetVertexColor(unpack(C("trim"))) end)
	b:SetScript("OnLeave", function(self) self.Glyph:SetVertexColor(unpack(C("textMuted"))) end)
	if onClick then b:SetScript("OnClick", onClick) end
	return b
end

-- 22x21 icon button with a gold glyph (e.g. [«] collapse, [»] pop-out).
function W.CreateIconButton(parent, glyph, tooltip, onClick)
	local b = CreateFrame("Button", nil, parent)
	b:SetSize(22, 21)
	W.StyleButton(b)
	b.Glyph = b:CreateTexture(nil, "ARTWORK")
	b.Glyph:SetSize(14, 14)
	b.Glyph:SetPoint("CENTER")
	b.Glyph:SetTexture(glyph)
	b.Glyph:SetVertexColor(unpack(C("gold")))
	if tooltip then
		b:HookScript("OnEnter", function(self)
			if not GameTooltip then return end
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT"); GameTooltip:SetText(SafeText(tooltip), 1, 0.82, 0); GameTooltip:Show()
		end)
		b:HookScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
	end
	if onClick then b:SetScript("OnClick", onClick) end
	return b
end

-- AD-19.2 (012c) (f) / UX §13.4.2: labelled pill button (double chevron + word), 24 tall, single 1-unit edge.
-- side == "left": « glyph then label; side == "right": label then » glyph (mirrored).
local PILL_HOVER = { 1.00, 0.902, 0.502, 1 }   -- #FFE680
function W.CreatePillButton(parent, text, side, onClick)
	local b = CreateFrame("Button", nil, parent)
	W.StyleButton(b, "pill")
	b.Glyph = b:CreateTexture(nil, "ARTWORK")
	b.Glyph:SetSize(14, 14)
	b.Glyph:SetTexture(W.TEX.chevronDouble)
	b.Label = W.CreateText(b, "label", text, side == "right" and "RIGHT" or "LEFT")
	if b.Label.SetWordWrap then b.Label:SetWordWrap(false) end
	local function Layout(dx, dy)
		b.Glyph:ClearAllPoints(); b.Label:ClearAllPoints()
		if side == "right" then
			b.Glyph:SetPoint("RIGHT", b, "RIGHT", -7 + dx, dy)
			b.Label:SetPoint("RIGHT", b.Glyph, "LEFT", -5, 0)
		else
			b.Glyph:SetPoint("LEFT", b, "LEFT", 7 + dx, dy)
			b.Label:SetPoint("LEFT", b.Glyph, "RIGHT", 5, 0)
		end
	end
	if side == "right" then b.Glyph:SetTexCoord(1, 0, 0, 1) end
	Layout(0, 0)
	local tw = (b.Label.GetStringWidth and b.Label:GetStringWidth()) or 0
	b:SetSize(7 + 14 + 5 + tw + 9, 24)
	local function Paint(self)
		local over = self:IsEnabled() and self:IsMouseOver()
		local c = over and PILL_HOVER or C("gold")
		self.Glyph:SetVertexColor(unpack(c)); self.Label:SetTextColor(unpack(c))
		local down = self:IsEnabled() and self:GetButtonState() == "PUSHED"
		if down then Layout(1, -1) else Layout(0, 0) end
	end
	KeepHooks(b, { "OnEnter", "OnLeave", "OnMouseDown", "OnMouseUp", "OnEnable", "OnDisable", "OnShow" }, Paint)
	Paint(b)
	if onClick then b:SetScript("OnClick", onClick) end
	return b
end

-------------------------------------
-- Card / page header (§12.2.2)
-------------------------------------
local function AddDropShadow(f)
	local sc = C("edgeShadow")
	local r = f:CreateTexture(nil, "BACKGROUND", nil, -8)
	r:SetColorTexture(unpack(sc)); r:SetWidth(2)
	r:SetPoint("TOPLEFT", f, "TOPRIGHT", 0, -2); r:SetPoint("BOTTOMLEFT", f, "BOTTOMRIGHT", 0, -2)
	local b = f:CreateTexture(nil, "BACKGROUND", nil, -8)
	b:SetColorTexture(unpack(sc)); b:SetHeight(2)
	b:SetPoint("TOPLEFT", f, "BOTTOMLEFT", 2, 0); b:SetPoint("TOPRIGHT", f, "BOTTOMRIGHT", 0, 0)
	f.cdkpShadow = { r, b }
end

local function BuildHeaderBand(f, height, titleFont)
	local h = CreateFrame("Frame", nil, f)
	h:SetPoint("TOPLEFT", f, "TOPLEFT", 3, -3)
	h:SetPoint("TOPRIGHT", f, "TOPRIGHT", -3, -3)
	h:SetHeight(height)
	h.Fill = h:CreateTexture(nil, "BACKGROUND")
	h.Fill:SetAllPoints(); h.Fill:SetColorTexture(unpack(C("bg2")))
	h.Rule = h:CreateTexture(nil, "BORDER")
	h.Rule:SetPoint("BOTTOMLEFT"); h.Rule:SetPoint("BOTTOMRIGHT"); SetOnePixel(h.Rule, true)
	h.Rule:SetColorTexture(unpack(C("trim")))
	h.Title = W.CreateText(h, titleFont, nil, "LEFT")
	h.Title:SetPoint("LEFT", h, "LEFT", W.PAD, 0)
	if h.Title.SetWordWrap then h.Title:SetWordWrap(false) end
	h.Note = W.CreateText(h, "caption", nil, "RIGHT", "textMuted")
	h.Note:SetPoint("RIGHT", h, "RIGHT", -W.PAD, 0)
	h.Actions = CreateFrame("Frame", nil, h)
	h.Actions:SetPoint("TOPRIGHT", h, "TOPRIGHT", 0, 0)
	h.Actions:SetSize(1, height)
	return h
end

local function PaintCardSurface(card, isPRM)
	if card.SetBackdropColor then card:SetBackdropColor(unpack(Tone("bg1", isPRM))) end
	PaintPartFill(card.Header, "bg2", isPRM)
	PaintPartFill(card.Footer, "bg2", isPRM)
end

-- opts = { name?, icon?, note?, page = bool, footer = px?, noHeader = bool }
function W.CreateCard(parent, title, w, h, opts)
	opts = opts or {}
	local card = CreateFrame("Frame", opts.name, parent, "BackdropTemplate")
	if w and h then card:SetSize(w, h) end
	Backdrop(card, "Card", "bg1", "trimQuiet")
	AddDropShadow(card)
	local hdrH = opts.page and W.PAGE_HDR or W.CARD_HDR
	if not opts.noHeader then
		card.Header = BuildHeaderBand(card, hdrH, opts.page and "title" or "heading")
		if opts.icon then
			card.Header.Icon = card.Header:CreateTexture(nil, "ARTWORK")
			card.Header.Icon:SetSize(16, 16)
			card.Header.Icon:SetPoint("LEFT", card.Header, "LEFT", W.PAD, 0)
			card.Header.Icon:SetTexture(opts.icon)
			card.Header.Title:ClearAllPoints()
			card.Header.Title:SetPoint("LEFT", card.Header, "LEFT", W.PAD + 22, 0)
		end
		card.Header.Title:SetText(SafeText(title))
		if opts.note then card.Header.Note:SetText(SafeText(opts.note)) end
	else
		hdrH = 0
	end
	card.Body = CreateFrame("Frame", nil, card)
	card.Body:SetPoint("TOPLEFT", card, "TOPLEFT", 3, -3 - hdrH)
	if opts.footer then
		card.Footer = CreateFrame("Frame", nil, card)
		card.Footer:SetPoint("BOTTOMLEFT", card, "BOTTOMLEFT", 3, 3)
		card.Footer:SetPoint("BOTTOMRIGHT", card, "BOTTOMRIGHT", -3, 3)
		card.Footer:SetHeight(opts.footer)
		card.Footer.Fill = card.Footer:CreateTexture(nil, "BACKGROUND")
		card.Footer.Fill:SetAllPoints(); card.Footer.Fill:SetColorTexture(unpack(C("bg2")))
		card.Footer.Rule = card.Footer:CreateTexture(nil, "BORDER")
		card.Footer.Rule:SetPoint("TOPLEFT"); card.Footer.Rule:SetPoint("TOPRIGHT"); SetOnePixel(card.Footer.Rule, true)
		card.Footer.Rule:SetColorTexture(unpack(C("line")))
		card.Body:SetPoint("BOTTOMRIGHT", card.Footer, "TOPRIGHT", 0, 0)
	else
		card.Body:SetPoint("BOTTOMRIGHT", card, "BOTTOMRIGHT", -3, 3)
	end
	function card:SetTitle(s) if self.Header then self.Header.Title:SetText(SafeText(s)) end end
	function card:SetNote(s) if self.Header then self.Header.Note:SetText(SafeText(s)) end end
	function card:AddHeaderButton(btn)
		if not self.Header then return end
		local a = self.Header.Actions
		a.buttons = a.buttons or {}
		btn:SetParent(a); btn:ClearAllPoints()
		local prev = a.buttons[#a.buttons]
		if prev then btn:SetPoint("RIGHT", prev, "LEFT", -2, 0) else btn:SetPoint("TOPRIGHT", a, "TOPRIGHT", 0, 0) end
		a.buttons[#a.buttons + 1] = btn
		self.Header.Note:ClearAllPoints()
		self.Header.Note:SetPoint("RIGHT", btn, "LEFT", -W.PAD, 0)
	end
	W.Surface(card, PaintCardSurface)
	return card
end

local function PaintPageHeaderSurface(p, isPRM)
	if p.SetBackdropColor then p:SetBackdropColor(unpack(Tone("bg1", isPRM))) end
	PaintPartFill(p.Band, "bg2", isPRM)
end

-- Standalone page header panel (TabMenu.Header). .Title (alias .HeaderText kept by the caller), .CollapseBtn.
function W.CreatePageHeader(parent, title, onCollapse)
	local p = CreateFrame("Frame", nil, parent, "BackdropTemplate")
	Backdrop(p, "Card", "bg1", "trimQuiet")
	p.Band = BuildHeaderBand(p, W.PAGE_HDR, "title")
	p.Title = p.Band.Title
	p.Title:SetText(SafeText(title))
	if onCollapse then
		p.CollapseBtn = W.CreatePillButton(p.Band, COLLAPSE or "Collapse", "left", onCollapse)   -- AD-19.2 (012c) (f)
		p.CollapseBtn:SetPoint("RIGHT", p.Band, "RIGHT", -4, 0)
	end
	W.Surface(p, PaintPageHeaderSurface)
	return p
end

-------------------------------------
-- Plaque (§12.2.3)
-------------------------------------
-- bg0 fill + tooltip edge; trimQuiet at rest, trim while hovered.
function W.ApplyPlaqueEdge(frame)
	if not frame or frame.cdkpPlaqueEdge then return frame end
	Backdrop(frame, "Plaque", "bg0", "trimQuiet")
	frame.cdkpPlaqueEdge = true
	if frame.HookScript then
		frame:HookScript("OnEnter", function(self) if self.SetBackdropBorderColor then self:SetBackdropBorderColor(unpack(C("trim"))) end end)
		frame:HookScript("OnLeave", function(self)
			if self.SetBackdropBorderColor and not (self.IsMouseOver and self:IsMouseOver()) then
				self:SetBackdropBorderColor(unpack(C("trimQuiet")))
			end
		end)
	end
	return frame
end

local function PaintPlaqueSurface(p, isPRM)
	if p.SetBackdropColor then p:SetBackdropColor(unpack(Tone("bg0", isPRM))) end
	PaintPartFill(p.Header, "bg2", isPRM)
end

-- Registered here, never in ApplyPlaqueEdge: dropdown list and picker panels stay Guild-styled (AC-38.69).
local function NewPlaque(parent, frameType, name)
	local p = CreateFrame(frameType or "Frame", name, parent or UIParent, "BackdropTemplate")
	W.ApplyPlaqueEdge(p)
	W.Surface(p, PaintPlaqueSurface)
	return p
end

-- AD-16.2 signature: W.CreatePlaque(parent, frameType?, name?).
-- Convenience form: W.CreatePlaque(parent, name, w, h, title, opts) (detected by a numeric 3rd argument).
function W.CreatePlaque(parent, a2, a3, a4, a5, a6)
	if type(a3) == "number" then
		local p = NewPlaque(parent, "Frame", a2)
		p:SetSize(a3, a4 or a3)
		if a5 ~= nil then W.AddPlaqueHeader(p, a5, a6) end
		if p.SetMovable then p:SetMovable(true) end
		if p.RegisterForDrag then p:RegisterForDrag("LeftButton") end
		return p
	end
	return NewPlaque(parent, a2, a3)
end

-- 20 px bg2 band + 1 px trim rule, 14 px medallion emblem, gold title. Sets p.Header, p.TitleLabel, p.Emblem.
function W.AddPlaqueHeader(p, title, opts)
	local band = CreateFrame("Frame", nil, p)
	band:SetPoint("TOPLEFT", p, "TOPLEFT", 3, -3)
	band:SetPoint("TOPRIGHT", p, "TOPRIGHT", -3, -3)
	band:SetHeight(W.PLAQUE_HDR)
	band.Fill = band:CreateTexture(nil, "BACKGROUND")
	band.Fill:SetAllPoints(); band.Fill:SetColorTexture(unpack(C("bg2")))
	band.Rule = band:CreateTexture(nil, "BORDER")
	band.Rule:SetPoint("BOTTOMLEFT"); band.Rule:SetPoint("BOTTOMRIGHT"); SetOnePixel(band.Rule, true)
	band.Rule:SetColorTexture(unpack(C("trim")))
	p.Emblem = band:CreateTexture(nil, "ARTWORK")
	p.Emblem:SetSize(14, 14)
	p.Emblem:SetPoint("LEFT", band, "LEFT", 4, 0)
	p.Emblem:SetTexture(W.TEX.medallion)
	p.TitleLabel = W.CreateText(band, "heading", title, "LEFT")
	p.TitleLabel:SetPoint("LEFT", p.Emblem, "RIGHT", 4, 0)
	p.TitleLabel:SetPoint("RIGHT", band, "RIGHT", -24, 0)
	if p.TitleLabel.SetWordWrap then p.TitleLabel:SetWordWrap(false) end
	band.Actions = CreateFrame("Frame", nil, band)
	band.Actions:SetPoint("RIGHT", band, "RIGHT", -4, 0)
	band.Actions:SetSize(1, W.PLAQUE_HDR)
	p.Header = band
	if p.RegisterForDrag then p:RegisterForDrag("LeftButton") end
	W.PaintSurface(p)                                                    -- the band is added after the plaque painted
	return band
end

-------------------------------------
-- Context-menu plaque (CDKP-019, AD-27): opaque bg0 + 1 px trimQuiet behind the 4 LibDD right-click menus.
-- The carrier is OUR child frame on each shared L_DropDownList<n>; the library's frames are never SetScript/
-- HookScript-ed (a newer library copy re-SetScripts them, AD-27.1.2 F3). Independent of the Blizzard
-- tooltip-backdrop globals and of which library copy won LibStub (RC-1/RC-2).
-------------------------------------
local contextMenus = setmetatable({}, { __mode = "k" })   -- menuFrame -> true

local function IsOurContextMenu(frame)
	if frame == nil then return false end
	if contextMenus[frame] then return true end
	return type(frame) == "table" and frame.cdkpContextMenu == true
end
W.IsOurContextMenu = IsOurContextMenu

local function LibBackdropRegions(list)
	-- Every region a library copy may use to draw the list background (Rev 78: Border/MenuBackdrop;
	-- newer revisions: the same names, or a NineSlice). Deduplicated; never our own plaque.
	local name, out, seen = list.GetName and list:GetName(), {}, {}
	local cands = { list.MenuBackdrop, list.Border, list.NineSlice,
		name and _G[name .. "MenuBackdrop"], name and _G[name .. "Border"] }
	for i = 1, 5 do
		local r = cands[i]
		if r and not seen[r] and r ~= list.cdkpPlaque and r.Hide and r.Show and r.IsShown then
			seen[r] = true; out[#out + 1] = r
		end
	end
	return out
end

local SyncContextMenuPlaque   -- forward

local function AttachContextMenuPlaque(list)
	if not list or list.cdkpPlaque or not CreateFrame then return list and list.cdkpPlaque end
	local p = CreateFrame("Frame", nil, list, "BackdropTemplate")   -- unnamed: no new global
	p:SetAllPoints(list)
	p:EnableMouse(false)
	p:SetFrameLevel(list:GetFrameLevel())
	p:SetScript("OnShow", function(self) SyncContextMenuPlaque(self:GetParent()) end)
	p:SetScript("OnHide", function(self) W._ReleaseContextMenuPlaque(self:GetParent()) end)
	Backdrop(p, "Fill")                                            -- AD-5.4 allowlisted SetBackdrop; no colours yet
	local bg = C("bg0")
	if p.SetBackdropColor then p:SetBackdropColor(bg[1], bg[2], bg[3], 1) end   -- BR-19.2: bg0 at FULL alpha
	p.cdkpEdges = CommDKP:CreatePixelBorder(p, C("trimQuiet"))   -- AD-21.4.3 whole-pixel 1 px edge
	p:SetAlpha(0)                                                  -- invisible until an owned menu shows
	list.cdkpPlaque = p
	-- p stays :Show()n for life (D-27.1): its OnShow/OnHide follow the list's visibility.
	return p
end

function W.EnsureContextMenuPlaques()
	local maxLevels = tonumber(_G.L_UIDROPDOWNMENU_MAXLEVELS) or 2
	for i = 1, maxLevels do
		local list = _G["L_DropDownList" .. i]
		if list and not list.cdkpPlaque then AttachContextMenuPlaque(list) end
	end
end

SyncContextMenuPlaque = function(list)
	local p = list and list.cdkpPlaque
	if not p then return end
	W.EnsureContextMenuPlaques()                       -- levels created since registration (F7)
	if IsOurContextMenu(_G.L_UIDROPDOWNMENU_OPEN_MENU) then
		p:SetFrameLevel(list:GetFrameLevel())          -- below the item buttons (level + 1), every show (F4)
		list.cdkpHidden = list.cdkpHidden or {}
		for _, r in ipairs(LibBackdropRegions(list)) do
			if list.cdkpHidden[r] == nil then list.cdkpHidden[r] = r:IsShown() and true or false end
			r:Hide()                                   -- no tooltip box under our plaque (AC-19.3: no double border)
		end
		p:SetAlpha(1)
		list.cdkpOwned = true
	else
		-- Another addon's menu: the owning library copy has JUST set its own Border/MenuBackdrop for this
		-- open (LibUIDropDownMenu.lua:1526-1532 runs before listFrame:Show()). Never override it (BR-19.3).
		p:SetAlpha(0)
		list.cdkpHidden = nil
		list.cdkpOwned = false
	end
end
W._SyncContextMenuPlaque = SyncContextMenuPlaque     -- headless entry point (H129), same pattern as W._Collect

function W._ReleaseContextMenuPlaque(list)
	if not list then return end
	if list.cdkpHidden then
		for r, wasShown in pairs(list.cdkpHidden) do
			if wasShown and r.Show then r:Show() end   -- restore exactly what WE hid, nothing else
		end
	end
	list.cdkpHidden = nil
	list.cdkpOwned = false
	if list.cdkpPlaque then list.cdkpPlaque:SetAlpha(0) end
end

-- One line at each of the 4 creation sites (AD-27.2.3). Returns the frame unchanged.
function W.RegisterContextMenu(menuFrame)
	if not menuFrame then return menuFrame end
	contextMenus[menuFrame] = true
	menuFrame.cdkpContextMenu = true
	W.EnsureContextMenuPlaques()
	return menuFrame
end

if CreateFrame then   -- a library copy loaded after us may have created/replaced list frames
	local drv = CreateFrame("Frame")
	pcall(drv.RegisterEvent, drv, "PLAYER_LOGIN")
	pcall(drv.RegisterEvent, drv, "ADDON_LOADED")
	drv:SetScript("OnEvent", function() W.EnsureContextMenuPlaques() end)
end

-------------------------------------
-- Window chrome (AD-16.4): PortraitFrameTemplate + NoPortrait NineSlice, gold tint, rock Bg, no Inset well
-------------------------------------
-- opts = { titleInset? }  (nil = main window: the title stays after the medallion in the template's TitleContainer)
function CommDKP:ApplyForeverChrome(f, opts)
	if not f then return end
	local ns = f.NineSlice
	if ns then
		local ok = NineSliceUtil and NineSliceUtil.ApplyLayoutByName
			and pcall(NineSliceUtil.ApplyLayoutByName, ns, W.FOREVER_LAYOUT)
		if not ok and ButtonFrameTemplate_HidePortrait then pcall(ButtonFrameTemplate_HidePortrait, f) end
		if ns.SetBorderColor then pcall(ns.SetBorderColor, ns, unpack(W.FOREVER_BORDER)) end   -- shipped path, verified in game
	end
	if f.PortraitContainer and f.PortraitContainer.Hide then f.PortraitContainer:Hide() end
	if f.portrait and f.portrait.Hide then f.portrait:Hide() end
	if f.Bg and f.Bg.SetVertexColor then f.Bg:SetVertexColor(unpack(W.FOREVER_BG_TINT)) end           -- Q10
	if f.TopTileStreaks and f.TopTileStreaks.Show then f.TopTileStreaks:Show() end
	if opts and opts.titleInset and f.TitleContainer then                                             -- popups: no medallion
		f.TitleContainer:ClearAllPoints()
		f.TitleContainer:SetPoint("TOPLEFT",  f, "TOPLEFT",  opts.titleInset, -1)
		f.TitleContainer:SetPoint("TOPRIGHT", f, "TOPRIGHT", -24, -1)                                    -- clear of CloseButton
	end
	local t = (f.GetTitleText and f:GetTitleText()) or (f.TitleContainer and f.TitleContainer.TitleText)
	if t then
		t:SetFontObject(W.FONT.title); t:SetJustifyH("LEFT"); if t.SetWordWrap then t:SetWordWrap(false) end
		if f.TitleContainer then
			t:ClearAllPoints()
			t:SetPoint("LEFT", f.TitleContainer, "LEFT", 0, 0); t:SetPoint("RIGHT", f.TitleContainer, "RIGHT", 0, 0)
		end
		f.TitleLabel = t
	end
	f.cdkpChrome = "window"
end

-- Works for both chrome styles: writes f.TitleLabel, falling back to f:SetTitle. leftInset (legacy §11.1.2 form)
-- re-anchors the title left-aligned after an inset on the title bar.
function CommDKP:SetForeverTitle(f, text, leftInset)
	text = SafeText(text)
	local t = f.TitleLabel or (f.GetTitleText and f:GetTitleText()) or f.TitleText
		or (f.TitleContainer and f.TitleContainer.TitleText)
	if not t and f.SetTitle then
		f:SetTitle(text)
		t = f.GetTitleText and f:GetTitleText()
		if t then f.TitleLabel = t end
		return t
	end
	if not t then
		t = f:CreateFontString(nil, "OVERLAY", W.FONT.heading)
		t:SetPoint("TOPLEFT", f, "TOPLEFT", 16, -6)
		t:SetJustifyH("LEFT")
	end
	if leftInset then
		local bar = f.TitleBg or f.TitleContainer or f
		t:ClearAllPoints()
		t:SetPoint("LEFT", bar, "LEFT", leftInset, 0)
		if f.CloseButton then t:SetPoint("RIGHT", f.CloseButton, "LEFT", -4, 0) end
		t:SetJustifyH("LEFT")
		if t.SetWordWrap then t:SetWordWrap(false) end
	end
	t:SetText(text); f.TitleLabel = t
	return t
end

-- Returns f with f.cdkpChrome = "window" | "plaque"; never errors on a missing template. Never BasicFrameTemplateWithInset.
function W.CreateChromeFrame(name, parent, style, title, chromeOpts)
	local f
	if style == "window" and W.HasTemplate(W.FOREVER_TEMPLATE) then
		local ok, fr = pcall(CreateFrame, "Frame", name, parent, W.FOREVER_TEMPLATE)
		if ok and fr then
			f = fr
			CommDKP:ApplyForeverChrome(f, chromeOpts)
			if f.SetTitle then f:SetTitle(SafeText(title)) end
			CommDKP:SetForeverTitle(f, title)
			f.closeBtn = f.CloseButton                                -- §11 alias
		end
	end
	if not f then                                                    -- "plaque", or the probe fallback (ForeverGold MainWindow.lua:539-547)
		f = W.CreatePlaque(parent, "Frame", name)                      -- BackdropTemplate -> SetBackdrop is legal
		W.AddPlaqueHeader(f, title or "", chromeOpts)                  -- sets f.TitleLabel
		if not (chromeOpts and chromeOpts.noClose) then
			f.CloseButton = W.CreateCloseButton(f, function() f:Hide() end)
			f.CloseButton:SetPoint("RIGHT", f.Header, "RIGHT", -4, 0)
			f.closeBtn = f.CloseButton
		end
		f.cdkpChrome = "plaque"
	end
	return f
end

-- AD-33.1 (CDKP-025, BR-25.2/25.4/25.5): the 58x58 top-left corner dice medallion (UX §11.1.2). The ONE code path for the
-- main window (CommDKPConfigMedallion) and the Change Log (CommDKP_ChangeLogMedallion), so the two can never drift.
-- Decorative: EnableMouse(false) lets clicks/drags fall through to f. Drawn above the NineSlice border.
-- Plaque fallback: hides the 14 px header emblem and re-anchors the title to clear the medallion.
-- Window path: the caller passes chromeOpts nil so the template's TitleContainer (after the medallion) holds the title.
-- The caller owns SetClampRectInsets (the medallion overhangs 10 px left and 12 px up). Idempotent per frame.
function W.AttachMedallion(f, globalName)
	if not f then return nil end
	if f.Medallion then return f.Medallion end
	local medallion = CreateFrame("Frame", globalName, f)
	medallion:SetSize(58, 58)
	medallion:SetPoint("TOPLEFT", f, "TOPLEFT", -10, 12)
	medallion:SetFrameLevel(((f.NineSlice and f.NineSlice:GetFrameLevel()) or f:GetFrameLevel()) + 5)
	medallion:EnableMouse(false)
	medallion.Icon = medallion:CreateTexture(nil, "ARTWORK")
	medallion.Icon:SetAllPoints()
	medallion.Icon:SetTexture(W.TEX.medallion)
	f.Medallion = medallion
	if f.cdkpChrome == "plaque" and f.Header and f.TitleLabel then   -- fallback: clear the medallion, no 14 px emblem
		if f.Emblem then f.Emblem:Hide() end
		f.TitleLabel:ClearAllPoints()
		f.TitleLabel:SetPoint("LEFT", f.Header, "LEFT", 52, 0)
		f.TitleLabel:SetPoint("RIGHT", f.Header, "RIGHT", -24, 0)
	end
	return medallion
end

-- THE CONTENT FRAME: every interior card anchors to f.Content, never to f (BR-9.4.4 1-line flip).
-- f.ContentInset is a legacy alias (B3).
function W.LayoutContent(f)
	local win = (f.cdkpChrome == "window")
	f.Content = f.Content or CreateFrame("Frame", nil, f)
	f.Content:ClearAllPoints()
	f.Content:SetPoint("TOPLEFT",     f, "TOPLEFT",     win and 12 or 8,  win and -30 or -26)
	f.Content:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", win and -12 or -8, win and 12 or 8)
	f.ContentInset = f.Content
	return f.Content
end

-- opts = { style = "window"|"plaque" (default "window"), group?, escape? = true, floater? = true, movable? = true, noClose? }
-- Created hidden: the first Show() fires OnShow -> floater registry focus (§10.1.3).
-- NOTE: callers must use HookScript (not SetScript) for OnShow/OnHide/OnMouseDown afterwards.
function CommDKP:CreateForeverWindow(name, w, h, title, opts)
	opts = opts or {}
	local f = W.CreateChromeFrame(name, UIParent, opts.style or "window", title,
		{ titleInset = 16, noClose = opts.noClose })
	f:SetSize(w, h)
	W.LayoutContent(f)
	f:SetClampedToScreen(true); f:SetToplevel(true)
	f:SetFrameStrata("MEDIUM")                           -- real strata assigned by FocusWindow
	f:EnableMouse(true)
	if opts.movable ~= false then
		f:SetMovable(true); f:RegisterForDrag("LeftButton")
		f:SetScript("OnDragStart", f.StartMoving)        -- OnMouseDown (registry hook) already focused it
		f:SetScript("OnDragStop",  f.StopMovingOrSizing)
	end
	if opts.escape ~= false and name then
		local present = false
		for _, n in ipairs(UISpecialFrames) do
			if n == name then present = true; break end
		end
		if not present then tinsert(UISpecialFrames, name) end
	end
	f:Hide()
	if opts.floater ~= false and CommDKP.RegisterFloater then CommDKP:RegisterFloater(f, opts.group) end
	return f, f.Content
end

-------------------------------------
-- Checkbox (§12.2.5, B6)
-------------------------------------
-- AD-19.2 (012c) (c) / UX §13.1.2 (c): two independent checked cues (amber fill + trim edge, bright glyph).
local function PaintCheck(cb)
	if not cb.cdkpBoxFill then return end
	local on = cb:IsEnabled()
	local over = on and cb.IsMouseOver and cb:IsMouseOver()
	local checked = cb.GetChecked and cb:GetChecked() and true or false
	local fill = checked and (over and W.CHECK_FILL_ON_HOVER or W.CHECK_FILL_ON) or Role(cb, over and "bg2" or "bg0")
	cb.cdkpBoxFill:SetColorTexture(unpack(fill))
	CommDKP:SetPixelBorderColor(cb.cdkpBoxEdges, (checked or over) and C("trim") or C("trimQuiet"))
	if cb.cdkpCheck then cb.cdkpCheck:SetVertexColor(unpack(W.CHECK_GLYPH)) end
	if cb.cdkpCheckDisabled then cb.cdkpCheckDisabled:SetVertexColor(unpack(W.CHECK_GLYPH)) end
	if cb.SetAlpha then cb:SetAlpha(on and 1 or W.CHECK_DISABLED_ALPHA) end
end

local function UpdateCheckHit(cb)
	local lbl = cb.text or cb.Text
	local lw = (lbl and lbl.GetStringWidth and lbl:GetStringWidth()) or 0
	if cb.SetHitRectInsets then cb:SetHitRectInsets(0, -(lw + 6), -3, -3) end
end

-- Idempotent re-skin of an existing CheckButton (XML / template-built / kit-built).
function W.StyleCheckButton(cb, label)
	if not cb then return end
	if not cb.cdkpStyled then
		if cb.SetNormalTexture then
			if cb.ClearNormalTexture then cb:ClearNormalTexture() else cb:SetNormalTexture("") end
			if cb.ClearPushedTexture then cb:ClearPushedTexture() else cb:SetPushedTexture("") end
			if cb.ClearHighlightTexture then cb:ClearHighlightTexture() else cb:SetHighlightTexture("") end
			if cb.ClearDisabledCheckedTexture then cb:ClearDisabledCheckedTexture()
			elseif cb.SetDisabledCheckedTexture then cb:SetDisabledCheckedTexture("") end
		end
		-- AD-19.2 (012c) (c): `box` is an invisible layout anchor only. Fill, edges and glyphs are textures on the
		-- CheckButton itself, so no child frame can draw over the checked glyph (UX §13.1.1 (1)).
		local box = CreateFrame("Frame", nil, cb)
		box:SetSize(W.CHECK_SIZE, W.CHECK_SIZE)
		box:SetPoint("LEFT", cb, "LEFT", 0, 0)
		if box.EnableMouse then box:EnableMouse(false) end
		cb.cdkpBox = box
		cb.cdkpBoxFill = cb:CreateTexture(nil, "BACKGROUND")
		cb.cdkpBoxFill:SetAllPoints(box)
		if cb.cdkpBoxFill.SetSnapToPixelGrid then cb.cdkpBoxFill:SetSnapToPixelGrid(false); cb.cdkpBoxFill:SetTexelSnappingBias(0) end
		cb.cdkpBoxEdges = CommDKP:CreatePixelBorder(cb, C("trimQuiet"), box)
		box.Fill, box.Edges = cb.cdkpBoxFill, cb.cdkpBoxEdges   -- compat aliases
		local chk = cb:CreateTexture(nil, "OVERLAY")
		chk:SetSize(W.CHECK_GLYPH_SIZE, W.CHECK_GLYPH_SIZE)
		chk:SetPoint("CENTER", box, "CENTER", 0, 0)
		chk:SetTexture(W.TEX.check)
		cb.cdkpCheck = chk
		cb:SetCheckedTexture(chk)
		local dchk = cb:CreateTexture(nil, "OVERLAY")
		dchk:SetSize(W.CHECK_GLYPH_SIZE, W.CHECK_GLYPH_SIZE)
		dchk:SetPoint("CENTER", box, "CENTER", 0, 0)
		dchk:SetTexture(W.TEX.check)
		cb.cdkpCheckDisabled = dchk
		if cb.SetDisabledCheckedTexture then cb:SetDisabledCheckedTexture(dchk) end   -- BR-12.1.3: disabled+checked keeps its glyph
		local lbl = cb.text or cb.Text
		if not lbl then
			local n = cb.GetName and cb:GetName()
			lbl = cb:CreateFontString(n and (n .. "Text") or nil, "OVERLAY", W.FONT.body)
		end
		lbl:ClearAllPoints()
		lbl:SetPoint("LEFT", box, "RIGHT", 6, 0)
		lbl:SetFontObject(W.FONT.body)
		lbl:SetJustifyH("LEFT")
		lbl:SetTextColor(unpack(C("text")))
		cb.text, cb.Text = lbl, lbl
		KeepHooks(cb, { "OnEnter", "OnLeave", "OnEnable", "OnDisable", "OnShow", "OnClick" }, PaintCheck)
		KeepHooks(cb, { "OnShow" }, UpdateCheckHit)
		if hooksecurefunc then hooksecurefunc(cb, "SetChecked", PaintCheck) end   -- programmatic toggles repaint (AD-19.2 (c))
		cb.cdkpStyled = true
		W.Surface(cb, PaintCheck, true)
	end
	if label ~= nil then cb.text:SetText(SafeText(label)) end
	UpdateCheckHit(cb)
	PaintCheck(cb)
	return cb
end
W.StyleCheckbox = W.StyleCheckButton

-- Template-free CheckButton (no UICheckButtonTemplate). cb.text == cb.Text; label named name.."Text" (template parity).
function W.CreateCheckbox(parent, name, labelText, onClick)
	local cb = CreateFrame("CheckButton", name, parent)
	cb:SetSize(16, 16)
	local lbl = cb:CreateFontString(name and (name .. "Text") or nil, "OVERLAY", W.FONT.body)   -- global name..'Text' (template parity)
	cb.text, cb.Text = lbl, lbl
	W.StyleCheckButton(cb, labelText or "")
	if onClick then cb:SetScript("OnClick", onClick) end
	return cb
end

-------------------------------------
-- Edit box (§12.2.6, B5, B11)
-------------------------------------
local function PaintEdit(eb)
	if not eb.cdkpEdges then return end
	local focused = eb.HasFocus and eb:HasFocus()
	local over = (not focused) and eb.cdkpHover
	eb.cdkpFill:SetColorTexture(unpack(Role(eb, over and "bg3" or "bg1")))
	CommDKP:SetPixelBorderColor(eb.cdkpEdges, focused and C("trim") or (over and C("trimQuiet")) or C("line"))
	local ph = eb.cdkpPlaceholder
	if ph then
		local empty = (eb:GetText() or "") == ""
		ph:SetShown(empty and not focused and true or false)
	end
end

-- opts = { placeholder?, align = "LEFT"|"RIGHT"|"CENTER", numeric? (alignment only, B11), keepSize? }
-- Keeps the same EditBox: GetText/SetText/GetNumber/SetNumber, SetNumeric state (never changed), every script
-- (HookScript only). Call AFTER the call site's own SetScript calls so the hooks chain onto them.
function W.StyleEditBox(eb, opts)
	if not eb then return end
	opts = opts or {}
	if not eb.cdkpStyled then
		if eb.ClearBackdrop then eb:ClearBackdrop() end           -- retire the BackdropTemplate box (no SetBackdrop)
		eb.cdkpFill = eb:CreateTexture(nil, "BACKGROUND")
		eb.cdkpFill:SetAllPoints()
		eb.cdkpEdges = CommDKP:CreatePixelBorder(eb, C("line"))
		if eb.SetTextInsets then eb:SetTextInsets(5, 5, 0, 0) end
		if eb.SetFontObject then eb:SetFontObject(W.FONT.body) end
		if eb.SetTextColor then eb:SetTextColor(unpack(C("text"))) end
		if not opts.keepSize and eb.SetHeight then eb:SetHeight(W.H) end
		KeepHooks(eb, { "OnEditFocusGained", "OnEditFocusLost", "OnTextChanged", "OnShow" }, PaintEdit)
		KeepHooks(eb, { "OnEnter" }, function(self) self.cdkpHover = true; PaintEdit(self) end)
		KeepHooks(eb, { "OnLeave" }, function(self) self.cdkpHover = false; PaintEdit(self) end)
		eb.cdkpStyled = true
		W.Surface(eb, PaintEdit, true)
	end
	if opts.placeholder ~= nil then
		if not eb.cdkpPlaceholder then
			eb.cdkpPlaceholder = W.CreateText(eb, "caption", nil, "LEFT", "textDisabled")
			eb.cdkpPlaceholder:SetPoint("LEFT", eb, "LEFT", 5, 0)
			eb.cdkpPlaceholder:SetPoint("RIGHT", eb, "RIGHT", -5, 0)
		end
		eb.cdkpPlaceholder:SetText(SafeText(opts.placeholder))
	end
	local align = opts.align or (opts.numeric and "RIGHT") or nil
	if align and eb.SetJustifyH then eb:SetJustifyH(align) end
	PaintEdit(eb)
	return eb
end

-- Multi-line read-only output (Export). box.EditBox, box:SetText(s), box:HighlightText().
function W.CreateReadOnlyTextBox(parent, w, h)
	local box = CreateFrame("Frame", nil, parent)
	box:SetSize(w, h)
	box.Fill = box:CreateTexture(nil, "BACKGROUND")
	box.Fill:SetAllPoints(); box.Fill:SetColorTexture(unpack(C("bg0")))
	box.Edges = CommDKP:CreatePixelBorder(box, C("line"))
	W.KitFill(box, box.Fill, "bg0")
	local sf = W.CreateScrollRegion(box, { step = 40 })
	sf:SetPoint("TOPLEFT", box, "TOPLEFT", 4, -4)
	sf:SetPoint("BOTTOMRIGHT", box, "BOTTOMRIGHT", -14, 4)
	local eb = CreateFrame("EditBox", nil, sf.ScrollChild)
	eb:SetMultiLine(true)
	eb:SetAutoFocus(false)
	eb:SetFontObject(W.FONT.caption)
	eb:SetWidth(w - 22)
	eb:SetPoint("TOPLEFT", sf.ScrollChild, "TOPLEFT", 0, 0)
	eb:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
	eb:SetScript("OnTextChanged", function(self, userInput)
		if userInput and box.cdkpText then self:SetText(box.cdkpText); self:HighlightText() end   -- read-only
		if sf.UpdateRail then sf:UpdateRail() end
	end)
	box.EditBox, box.ScrollFrame = eb, sf
	function box:SetText(s) self.cdkpText = SafeText(s); self.EditBox:SetText(self.cdkpText) end
	function box:GetText() return self.EditBox:GetText() end
	function box:HighlightText(...) self.EditBox:HighlightText(...) end
	return box
end

-------------------------------------
-- Sliders (§12.2.9)
-------------------------------------
local function PaintSliderSurface(s, isPRM)
	PaintPartFill(s.cdkpTrack, "bg3", isPRM)
	if s.cdkpThumbInner then s.cdkpThumbInner:SetColorTexture(unpack(Tone("bg4", isPRM))) end
end

-- Re-skins TouchinTipsDKPOptionsSliderTemplate instances. Keeps GetValue/SetValue, OnValueChanged (hooks only),
-- and the .Text / .Low / .High FontStrings (Low/High are hidden, not removed).
function W.StyleSlider(s)
	if not s or s.cdkpStyled then return s end
	if s.ClearBackdrop then s:ClearBackdrop() end
	local track = CreateFrame("Frame", nil, s)
	track:SetPoint("LEFT", s, "LEFT", 0, 0)
	track:SetPoint("RIGHT", s, "RIGHT", 0, 0)
	track:SetHeight(4)
	track.Fill = track:CreateTexture(nil, "BACKGROUND")
	track.Fill:SetAllPoints(); track.Fill:SetColorTexture(unpack(C("bg3")))
	track.Edges = CommDKP:CreatePixelBorder(track, C("line"))
	if track.SetFrameLevel and s.GetFrameLevel then track:SetFrameLevel(math.max(0, (s:GetFrameLevel() or 1) - 1)) end
	s.cdkpTrack = track
	local thumb = s.GetThumbTexture and s:GetThumbTexture()
	if not thumb then thumb = s:CreateTexture(nil, "OVERLAY"); s:SetThumbTexture(thumb) end
	thumb:SetTexture(nil)
	thumb:SetColorTexture(unpack(C("trim")))
	thumb:SetSize(10, 14)
	local inner = s:CreateTexture(nil, "OVERLAY", nil, 1)
	inner:SetPoint("TOPLEFT", thumb, "TOPLEFT", 1, -1)
	inner:SetPoint("BOTTOMRIGHT", thumb, "BOTTOMRIGHT", -1, 1)
	inner:SetColorTexture(unpack(C("bg4")))
	local fill = s:CreateTexture(nil, "ARTWORK")
	fill:SetPoint("TOPLEFT", track, "TOPLEFT", 1, -1)
	fill:SetPoint("BOTTOMLEFT", track, "BOTTOMLEFT", 1, 1)
	fill:SetPoint("RIGHT", thumb, "CENTER", 0, 0)
	fill:SetColorTexture(unpack(C("trimQuiet")))
	s.cdkpThumb, s.cdkpThumbInner, s.cdkpFillBar = thumb, inner, fill
	local n = s.GetName and s:GetName()
	s.Text = s.Text or (n and _G[n .. "Text"]) or nil
	s.Low  = s.Low  or (n and _G[n .. "Low"]) or nil
	s.High = s.High or (n and _G[n .. "High"]) or nil
	if s.Low and s.Low.Hide then s.Low:Hide() end
	if s.High and s.High.Hide then s.High:Hide() end
	if s.Text and s.Text.SetFontObject then s.Text:SetFontObject(W.FONT.label) end
	s.cdkpStyled = true
	W.Surface(s, PaintSliderSurface)
	return s
end

function W.CreateSlider(parent, name, minV, maxV, step, width)
	local tmpl = W.HasTemplate("TouchinTipsDKPOptionsSliderTemplate") and "TouchinTipsDKPOptionsSliderTemplate" or nil
	local s = CreateFrame("Slider", name, parent, tmpl)
	s:SetOrientation("HORIZONTAL")
	s:SetSize(width or 144, 14)
	s:SetMinMaxValues(minV or 0, maxV or 100)
	if s.SetValueStep then s:SetValueStep(step or 1) end
	if s.SetObeyStepOnDrag then s:SetObeyStepOnDrag(true) end
	if not s.Text then s.Text = W.CreateText(s, "label"); s.Text:SetPoint("BOTTOM", s, "TOP", 0, 2) end
	if not s.Low then s.Low = W.CreateText(s, "caption"); s.Low:SetPoint("TOPLEFT", s, "BOTTOMLEFT", 0, -2) end
	if not s.High then s.High = W.CreateText(s, "caption"); s.High:SetPoint("TOPRIGHT", s, "BOTTOMRIGHT", 0, -2) end
	s.Low:SetText(SafeText(minV)); s.High:SetText(SafeText(maxV))
	return W.StyleSlider(s)
end

-------------------------------------
-- Thin scroll rail (§12.2.8, AD-16.2 (f))
-------------------------------------
-- 6 px track (bg0 + 1 px rule) with a 4 px trimQuiet thumb (trim on hover/drag). Placed right of `anchorTo`.
function W.CreateRail(parent, anchorTo)
	local rail = CreateFrame("Slider", nil, parent)
	rail:SetOrientation("VERTICAL")
	rail:SetWidth(6)
	if anchorTo then
		rail:SetPoint("TOPLEFT", anchorTo, "TOPRIGHT", 4, 0)
		rail:SetPoint("BOTTOMLEFT", anchorTo, "BOTTOMRIGHT", 4, 0)
	end
	rail.Track = rail:CreateTexture(nil, "BACKGROUND")
	rail.Track:SetAllPoints(); rail.Track:SetColorTexture(unpack(C("bg0")))
	rail.Edges = CommDKP:CreatePixelBorder(rail, C("rule"))
	W.KitFill(rail, rail.Track, "bg0")
	local thumb = rail:CreateTexture(nil, "OVERLAY")
	thumb:SetColorTexture(unpack(C("trimQuiet")))
	thumb:SetSize(4, 18)
	rail:SetThumbTexture(thumb)
	rail.Thumb = thumb
	rail:SetMinMaxValues(0, 0)
	rail:SetValue(0)
	rail:SetScript("OnEnter", function(self) self.Thumb:SetColorTexture(unpack(C("trim"))) end)
	rail:SetScript("OnLeave", function(self)
		if not self.cdkpDragging then self.Thumb:SetColorTexture(unpack(C("trimQuiet"))) end
	end)
	rail:SetScript("OnMouseDown", function(self) self.cdkpDragging = true; self.Thumb:SetColorTexture(unpack(C("trim"))) end)
	rail:SetScript("OnMouseUp", function(self) self.cdkpDragging = false; self.Thumb:SetColorTexture(unpack(C("trimQuiet"))) end)
	-- thumb length = viewport / (viewport + range), min 18
	function rail:SetViewport(view, range)
		local h = (self.GetHeight and self:GetHeight()) or 0
		if h > 0 and view and view > 0 then
			self.Thumb:SetHeight(math.max(18, math.floor(h * view / (view + math.max(0, range or 0)))))
		end
	end
	rail:Hide()
	return rail
end

-- Rail on a FauxScrollFrameTemplate frame. Zero change to row recycling: the template bar stays SHOWN and
-- functional (alpha 0, mouse off); FauxScrollFrame_Update / OnVerticalScroll / the wheel keep driving it.
function W.AttachFauxRail(sf, host)
	if not sf or sf.cdkpRail then return sf and sf.cdkpRail end
	local n = sf.GetName and sf:GetName()
	local sb = sf.ScrollBar or (n and _G[n .. "ScrollBar"])
	if not sb then return nil end
	sb:SetAlpha(0); sb:EnableMouse(false)
	for _, k in ipairs({ "ScrollUpButton", "ScrollDownButton" }) do
		local bn = sb.GetName and sb:GetName()
		local b = sb[k] or (bn and _G[bn .. k])
		if b then b:SetAlpha(0); b:EnableMouse(false) end
	end
	local rail = W.CreateRail(host or sf:GetParent(), sf)
	local syncing
	local function sync()
		local lo, hi = sb:GetMinMaxValues()
		lo, hi = lo or 0, hi or 0
		rail:SetShown(hi > lo)                              -- hidden when nothing overflows
		syncing = true
		rail:SetMinMaxValues(lo, hi)
		if sb.GetValueStep and rail.SetValueStep then rail:SetValueStep(sb:GetValueStep() or 1) end
		rail:SetValue(sb:GetValue() or 0)
		syncing = false
		rail:SetViewport(sf.GetHeight and sf:GetHeight(), hi - lo)
	end
	sb:HookScript("OnMinMaxChanged", sync)               -- fired by FauxScrollFrame_Update
	sb:HookScript("OnValueChanged", sync)                -- wheel / programmatic scroll
	if rail.SetObeyStepOnDrag then rail:SetObeyStepOnDrag(true) end   -- row-quantized offsets
	rail:SetScript("OnValueChanged", function(_, v)       -- user drag -> the template bar -> the existing pipeline
		if not syncing then sb:SetValue(v) end
	end)
	rail:EnableMouseWheel(true)
	rail:SetScript("OnMouseWheel", function(_, delta)
		local h = sf.GetScript and sf:GetScript("OnMouseWheel")
		if h then h(sf, delta) end
	end)
	sf.cdkpRail = rail
	sf.cdkpRailSync = sync
	sync()
	return rail
end
W.AttachScrollRail = W.AttachFauxRail   -- (scrollFrame, hostCard?) convenience name

-- Rail on an existing template-free ScrollFrame (officer CommDKP_BidWindowTable). Its offset logic is untouched.
function W.AttachRegionRail(sf, host)
	if not sf or sf.cdkpRail then return sf and sf.cdkpRail end
	local rail = W.CreateRail(host or sf:GetParent(), sf)
	local syncing
	local function sync()
		local range = (sf.GetVerticalScrollRange and sf:GetVerticalScrollRange()) or 0
		rail:SetShown(range > 0)
		syncing = true
		rail:SetMinMaxValues(0, range)
		rail:SetValue((sf.GetVerticalScroll and sf:GetVerticalScroll()) or 0)
		syncing = false
		rail:SetViewport(sf.GetHeight and sf:GetHeight(), range)
	end
	sf:HookScript("OnScrollRangeChanged", sync)
	sf:HookScript("OnVerticalScroll", sync)
	rail:SetScript("OnValueChanged", function(_, v) if not syncing then sf:SetVerticalScroll(v) end end)
	rail:EnableMouseWheel(true)
	rail:SetScript("OnMouseWheel", function(_, delta)
		local h = sf.GetScript and sf:GetScript("OnMouseWheel")
		if h then h(sf, delta) end
	end)
	sf.cdkpRail, sf.cdkpRailSync = rail, sync
	sync()
	return rail
end

-- Template-free ScrollFrame (replaces UIPanelScrollFrameTemplate). sf.ScrollChild, sf.ScrollBar (= the rail Slider),
-- sf:UpdateRail(). opts = { name?, step = 40, fades = true }
function W.CreateScrollRegion(parent, opts)
	opts = opts or {}
	local step = opts.step or 40
	local sf = CreateFrame("ScrollFrame", opts.name, parent)
	local child = CreateFrame("Frame", nil, sf)
	child:SetSize(1, 1)
	sf:SetScrollChild(child)
	sf.ScrollChild = child
	sf:EnableMouseWheel(true)
	local rail = W.CreateRail(parent, sf)
	sf.ScrollBar = rail
	local syncing
	function sf:UpdateRail()
		local range = (self.GetVerticalScrollRange and self:GetVerticalScrollRange()) or 0
		local scrolls = range > 1                                   -- AD-19 R2 / BR-12.11.3: <= 1 unit is "fits" -> rail hidden
		rail:SetShown(scrolls)
		if not scrolls and (self:GetVerticalScroll() or 0) ~= 0 then self:SetVerticalScroll(0) end   -- re-enters once, then stable
		syncing = true
		rail:SetMinMaxValues(0, range)
		rail:SetValue(self:GetVerticalScroll() or 0)
		syncing = false
		rail:SetViewport(self:GetHeight(), range)
		if self.cdkpFadeTop then
			local cur = self:GetVerticalScroll() or 0
			self.cdkpFadeTop:SetShown(scrolls and cur > 0)
			self.cdkpFadeBottom:SetShown(scrolls and cur < range)
		end
	end
	sf:SetScript("OnScrollRangeChanged", function(self) self:UpdateRail() end)
	sf:SetScript("OnVerticalScroll", function(self) self:UpdateRail() end)
	sf:SetScript("OnMouseWheel", function(self, delta)
		local range = (self.GetVerticalScrollRange and self:GetVerticalScrollRange()) or 0
		local v = math.max(0, math.min(range, (self:GetVerticalScroll() or 0) - delta * step))
		self:SetVerticalScroll(v)
		self:UpdateRail()
	end)
	sf:SetScript("OnSizeChanged", function(self, w)
		local sc = (self.GetScrollChild and self:GetScrollChild()) or child   -- tab panes swap the child (ShowTabPane)
		if w and w > 0 and sc then sc:SetWidth(w) end
		self:UpdateRail()
	end)
	rail:SetScript("OnValueChanged", function(_, v) if not syncing then sf:SetVerticalScroll(v); sf:UpdateRail() end end)
	rail:EnableMouseWheel(true)
	rail:SetScript("OnMouseWheel", function(_, delta) sf:GetScript("OnMouseWheel")(sf, delta) end)
	if opts.fades ~= false then
		local sc = C("edgeShadow")
		local top = sf:CreateTexture(nil, "OVERLAY")
		top:SetPoint("TOPLEFT"); top:SetPoint("TOPRIGHT"); top:SetHeight(10)
		top:SetColorTexture(1, 1, 1, 1)
		if top.SetGradient and CreateColor then
			pcall(top.SetGradient, top, "VERTICAL", CreateColor(sc[1], sc[2], sc[3], 0), CreateColor(sc[1], sc[2], sc[3], sc[4]))
		else
			top:SetColorTexture(sc[1], sc[2], sc[3], sc[4] / 2)
		end
		local bot = sf:CreateTexture(nil, "OVERLAY")
		bot:SetPoint("BOTTOMLEFT"); bot:SetPoint("BOTTOMRIGHT"); bot:SetHeight(10)
		bot:SetColorTexture(1, 1, 1, 1)
		if bot.SetGradient and CreateColor then
			pcall(bot.SetGradient, bot, "VERTICAL", CreateColor(sc[1], sc[2], sc[3], sc[4]), CreateColor(sc[1], sc[2], sc[3], 0))
		else
			bot:SetColorTexture(sc[1], sc[2], sc[3], sc[4] / 2)
		end
		top:Hide(); bot:Hide()
		sf.cdkpFadeTop, sf.cdkpFadeBottom = top, bot
	end
	return sf
end

-- Grows a scroll child so its range covers `last` (the bottom-most entry) plus `pad`. Layout-only; call after the
-- entries are anchored. No-op until both rects resolve (window hidden).
function W.FitScrollChild(child, last, pad)
	if not (child and last and child.GetTop and last.GetBottom) then return end
	local top, bottom = child:GetTop(), last:GetBottom()
	if top and bottom then child:SetHeight(math.max(1, top - bottom + (pad or 0))) end
end

-------------------------------------
-- Table rows, column strip (§12.2.10)
-------------------------------------
local function PaintColumnStripSurface(s, isPRM)
	if isPRM then s.Fill:SetColorTexture(unpack(Tone("prmBgRowAlt", true)))
	else s.Fill:SetColorTexture(0, 0, 0, 0.18) end
end

-- name? keeps a legacy global header-frame name (so "$parent..." sort-button names still resolve).
function W.CreateColumnStrip(parent, h, name)
	local s = CreateFrame("Frame", name, parent)
	s:SetHeight(h or 24)
	s.Fill = s:CreateTexture(nil, "BACKGROUND")
	s.Fill:SetAllPoints(); s.Fill:SetColorTexture(0, 0, 0, 0.18)
	s.Rule = s:CreateTexture(nil, "BORDER")
	s.Rule:SetPoint("BOTTOMLEFT"); s.Rule:SetPoint("BOTTOMRIGHT"); SetOnePixel(s.Rule, true)
	s.Rule:SetColorTexture(unpack(C("line")))
	W.Surface(s, PaintColumnStripSurface)
	return s
end

-- Stripe (odd rows) + hover fill; idempotent. Existing row frames and their scripts are kept (HookScript).
-- Same tokens as TableFunctions' PaintRowKit. The hover texture is also the selected fill.
local function PaintRowSurface(row, isPRM)
	row.cdkpStripe:SetColorTexture(unpack(Tone(isPRM and "prmBgRowAlt" or "stripe", isPRM)))
	row.cdkpHover:SetColorTexture(unpack(Tone(isPRM and "prmBgRowHover" or "bg3", isPRM)))
end
local function RowHoverOn(self)
	W.PaintSurface(self)
	if self.cdkpHover then self.cdkpHover:Show() end
end
local function RowHoverOff(self)
	W.PaintSurface(self)
	if self.cdkpHover and not self.cdkpSelected then self.cdkpHover:Hide() end
end
function W.StyleRow(row, index)
	if not row then return end
	if not row.cdkpRowStyled then
		row.cdkpStripe = row:CreateTexture(nil, "BACKGROUND", nil, 1)
		row.cdkpStripe:SetAllPoints(); row.cdkpStripe:SetColorTexture(unpack(C("stripe")))
		row.cdkpHover = row:CreateTexture(nil, "BACKGROUND", nil, 2)
		row.cdkpHover:SetAllPoints(); row.cdkpHover:SetColorTexture(unpack(C("bg3"))); row.cdkpHover:Hide()
		-- Faux-table rows get their OnEnter/OnLeave (tooltips) re-SetScript on every refresh: KeepHooks re-attaches.
		KeepHooks(row, { "OnEnter" }, RowHoverOn)
		KeepHooks(row, { "OnLeave" }, RowHoverOff)
		row.cdkpRowStyled = true
		W.Surface(row, PaintRowSurface)
	end
	row.cdkpStripe:SetShown(index ~= nil and (index % 2 == 1) or false)
	return row
end

-- isAlt convenience form: W.StyleTableRow(row, true) == stripe.
function W.StyleTableRow(row, isAlt)
	return W.StyleRow(row, isAlt and 1 or 0)
end

-- Selected row: bg3 fill + 1 px trim pixel border (replaces ListBox-Highlight).
function W.SetRowSelected(row, selected)
	if not row then return end
	if not row.cdkpRowStyled then W.StyleRow(row, nil) end
	if not row.cdkpSelEdges then
		row.cdkpSelEdges = CommDKP:CreatePixelBorder(row, C("trim"))
	end
	row.cdkpSelected = selected and true or false
	W.PaintSurface(row)
	for _, t in ipairs(row.cdkpSelEdges) do t:SetShown(row.cdkpSelected) end
	row.cdkpHover:SetShown(row.cdkpSelected or (row.IsMouseOver and row:IsMouseOver()) or false)
end

-------------------------------------
-- Sync status pip (§12.2.11)
-------------------------------------
-- Keeps the SeedVerify frame and its OnEnter/OnLeave; only adds art. iconTex is the existing SeedVerifyIcon.
function W.StyleStatusPip(frame, icon)
	if not frame or frame.cdkpPip then return icon end
	local ring = frame:CreateTexture(nil, "BACKGROUND")
	ring:SetSize(16, 16); ring:SetPoint("CENTER")
	ring:SetTexture(W.TEX.pip); ring:SetVertexColor(unpack(C("trimQuiet")))
	if icon then
		icon:ClearAllPoints()
		icon:SetSize(10, 10); icon:SetPoint("CENTER", frame, "CENTER", 0, 0)
		icon:SetTexture(W.TEX.pip)
		if icon.SetDrawLayer then icon:SetDrawLayer("ARTWORK") end
	end
	local hl = frame:CreateTexture(nil, "OVERLAY")
	hl:SetSize(4, 4); hl:SetPoint("CENTER", frame, "CENTER", -1.5, 1.5)
	hl:SetTexture(W.TEX.pip); hl:SetVertexColor(1, 1, 1, 0.45)
	frame.cdkpPip = { ring = ring, fill = icon, highlight = hl }
	return icon
end

-- ood == true -> negative (out of date); false -> positive (in sync).
function W.SetPipState(icon, ood)
	if not icon then return end
	icon:SetVertexColor(unpack(ood and C("negative") or C("positive")))
end

-------------------------------------
-- Notes, captions, progress (§12.2.12)
-------------------------------------
function W.CreateWarnNote(parent, text)
	local n = CreateFrame("Frame", nil, parent)
	local wc = C("warning")
	n.Fill = n:CreateTexture(nil, "BACKGROUND")
	n.Fill:SetAllPoints(); n.Fill:SetColorTexture(wc[1], wc[2], wc[3], 0.07)
	n.Edges = CommDKP:CreatePixelBorder(n, { wc[1], wc[2], wc[3], 0.45 })
	n.Bar = n:CreateTexture(nil, "BORDER", nil, 1)
	n.Bar:SetPoint("TOPLEFT"); n.Bar:SetPoint("BOTTOMLEFT"); n.Bar:SetWidth(2)
	n.Bar:SetColorTexture(unpack(wc))
	local glyph = "Interface\\DialogFrame\\UI-Dialog-Icon-AlertNew"
	local textLeft = 8
	if not GetFileIDFromPath or GetFileIDFromPath(glyph) then
		n.Icon = n:CreateTexture(nil, "ARTWORK")
		n.Icon:SetSize(14, 14); n.Icon:SetPoint("TOPLEFT", n, "TOPLEFT", 8, -8)
		n.Icon:SetTexture(glyph)
		textLeft = 28
	end
	n.Text = W.CreateText(n, "caption", text, "LEFT", "warning")
	n.Text:SetPoint("TOPLEFT", n, "TOPLEFT", textLeft, -8)
	n.Text:SetPoint("RIGHT", n, "RIGHT", -8, 0)
	if n.Text.SetWordWrap then n.Text:SetWordWrap(true) end
	if n.Text.SetSpacing then n.Text:SetSpacing(2) end
	function n:Fit()
		local lines = (self.Text.GetNumLines and self.Text:GetNumLines()) or 1
		self:SetHeight(math.max(1, lines) * 13 + 16)
	end
	n:Fit()
	return n
end

-- AD-19.2 (012c) (d) / BR-12.3: captions are never truncated. maxLines is a sizing hint only (kept for callers).
function W.CreateCaption(parent, text, maxLines)
	local fs = W.CreateText(parent, "caption", text, "LEFT", "textMuted")
	if fs.SetWordWrap then fs:SetWordWrap(true) end
	return fs
end

function W.CreateProgressBar(parent, w, h)
	local holder = CreateFrame("Frame", nil, parent)
	holder:SetSize(w, h)
	holder.Fill = holder:CreateTexture(nil, "BACKGROUND")
	holder.Fill:SetAllPoints(); holder.Fill:SetColorTexture(unpack(C("bg3")))
	holder.Edges = CommDKP:CreatePixelBorder(holder, C("line"))
	local bar = CreateFrame("StatusBar", nil, holder)
	bar:SetPoint("TOPLEFT", holder, "TOPLEFT", 1, -1)
	bar:SetPoint("BOTTOMRIGHT", holder, "BOTTOMRIGHT", -1, 1)
	bar:SetStatusBarTexture("Interface\\Buttons\\WHITE8X8")
	bar:SetStatusBarColor(unpack(C("trimQuiet")))
	bar:SetMinMaxValues(0, 100); bar:SetValue(0)
	bar.Text = W.CreateText(bar, "caption", "", "CENTER")
	bar.Text:SetPoint("CENTER", holder, "CENTER", 0, 0)
	bar.Holder = holder
	return bar
end

-------------------------------------
-- Selector dropdown (§12.2.7, AD-16.3) + the CommDKP.DD LibDD-protocol adapter
-------------------------------------
-- Rows are collected by running the call site's own initializer (byte-for-byte unchanged) while a collect
-- context is active; DD:UIDropDownMenu_AddButton appends to it instead of LibDD's shared L_DropDownList frames.
-- Row fields honored (AD-16.3 (b)3): text, value, arg1, arg2, func, checked, isTitle, notCheckable, notClickable,
-- disabled, hasArrow, menuList, keepShownOnClick, isNotRadio, colorCode, tooltipTitle/Text/OnButton, icon, justifyH.
-- AD-16.3 (e) R1: `fontObject` is ACCEPTED AND IGNORED (never read here); every row renders in W.FONT.body and
-- isTitle rows in gold W.FONT.label. Call sites delete their `X.fontObject = ...` line when they move to DD:.
local collecting = nil           -- { rows = {} } while an initializer runs in collect mode
local panels = {}                -- one pooled list panel per level
local catcher                    -- full-screen insecure click-catcher behind the panels
local openOwner                  -- the Forever dropdown whose list is open
local pickerPanel                -- AD-40 §5.1: the team picker popup (shares the catcher and CloseLevels)

local function Lib()
	if W._lib == nil and LibStub then
		local ok, lib = pcall(LibStub.GetLibrary, LibStub, "LibUIDropDownMenu-4.0", true)
		W._lib = (ok and lib) or false
	end
	return W._lib or nil
end

local function Collect(dd, level, menuList, value)
	local rows = {}
	if not dd.cdkpInit then return rows end
	local prev = collecting
	local savedValue, savedLevel = L_UIDROPDOWNMENU_MENU_VALUE, L_UIDROPDOWNMENU_MENU_LEVEL
	L_UIDROPDOWNMENU_MENU_VALUE, L_UIDROPDOWNMENU_MENU_LEVEL = value, level
	collecting = { rows = rows, level = level }
	local ok, err = pcall(dd.cdkpInit, dd, level, menuList)
	collecting = prev
	L_UIDROPDOWNMENU_MENU_VALUE, L_UIDROPDOWNMENU_MENU_LEVEL = savedValue, savedLevel
	if not ok then
		local h = geterrorhandler and geterrorhandler()
		if h then h(err) end
	end
	return rows
end
W._Collect = Collect

local function PaintDropdown(dd)
	if not dd.cdkpEdges then return end
	local on = dd:IsEnabled()
	local open = (openOwner == dd)
	local over = on and (open or (dd.IsMouseOver and dd:IsMouseOver()))
	dd.cdkpFill:SetColorTexture(unpack(Role(dd, over and "bg3" or "bg2")))
	CommDKP:SetPixelBorderColor(dd.cdkpEdges, over and C("trim") or C("line"))
	dd.Text:SetTextColor(unpack(on and C("text") or C("textDisabled")))
	dd.Caret:SetVertexColor(unpack(on and C("gold") or C("textDisabled")))
	if open then dd.Caret:SetTexCoord(0, 1, 1, 0) else dd.Caret:SetTexCoord(0, 1, 0, 1) end
end

local CloseLevels   -- forward

local function EnsureCatcher()
	if catcher then return catcher end
	catcher = CreateFrame("Button", nil, UIParent)
	catcher:SetAllPoints(UIParent)
	catcher:SetFrameStrata(W.LIST_STRATA)
	catcher:SetFrameLevel(W.LIST_CATCHER_LEVEL)
	catcher:EnableMouse(true)
	if catcher.RegisterForClicks then catcher:RegisterForClicks("AnyUp", "AnyDown") end
	catcher:SetScript("OnMouseDown", function() CloseLevels(1) end)
	catcher:Hide()
	return catcher
end

-- AD-32.1: the exact string RenderPanel draws (colour codes have no width), the font the row draws it in, and its
-- natural (unconstrained) width. GetUnboundedStringWidth is the 12.x API (it ignores any width/anchor constraint);
-- GetStringWidth is the fallback. On an unanchored, hidden probe the two return the same value.
local function RowText(info)
	local txt = SafeText(info.text)
	if info.colorCode then txt = info.colorCode .. txt .. "|r" end
	return txt
end
local function RowFont(info) return info.isTitle and W.FONT.label or W.FONT.body end
local function NaturalWidth(fs)
	local w = (fs.GetUnboundedStringWidth and fs:GetUnboundedStringWidth())
		or (fs.GetStringWidth and fs:GetStringWidth()) or 0
	return tonumber(w) or 0
end
W.NaturalWidth = NaturalWidth   -- exported for H134 / AD-32.2

-- AD-32.1.3 (BR-24.2): rows end LIST_INSET from the panel's right edge, plus the rail column when the list scrolls.
-- Re-applied whenever panel.scrolls changes (panels and rows are pooled per level and reused across dropdowns).
local function AnchorRow(row, panel, i)
	local y = -W.LIST_INSET - (i - 1) * W.LIST_ROW
	local right = W.LIST_INSET + (panel.scrolls and W.LIST_RAIL_COL or 0)
	row:ClearAllPoints()
	row:SetPoint("TOPLEFT", panel, "TOPLEFT", W.LIST_INSET, y)
	row:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -right, y)
	row.cdkpRight = right
end

local function RowChecked(row)
	local info, dd = row.info, row.owner
	local c = info.checked
	if type(c) == "function" then c = c(row) end
	if c == nil and dd and dd.cdkpSelected ~= nil and info.value ~= nil and not info.notCheckable then
		c = (info.value == dd.cdkpSelected)
	end
	return c and true or false
end

local function PaintRow(row)
	local info = row.info
	if not info then return end
	local P = Pal()
	local checked = (not info.notCheckable and not info.isTitle) and RowChecked(row) or false
	row.checked = checked
	local multi = info.isNotRadio and info.keepShownOnClick and not info.notCheckable
	row.Box:SetShown(multi and true or false)
	if multi and row.Box.Fill and row.Box.Edges then
		row.Box.Fill:SetColorTexture(unpack(checked and W.CHECK_FILL_ON or C("bg0")))
		CommDKP:SetPixelBorderColor(row.Box.Edges, checked and C("trim") or C("trimQuiet"))
	end
	if row.Check then
		row.Check:SetVertexColor(unpack(multi and W.CHECK_GLYPH or C("gold")))
	end
	row.Check:SetShown(checked)
	if info.isTitle then
		row.Label:SetFontObject(W.FONT.label)
		row.Label:SetTextColor(unpack(P.gold))
	else
		row.Label:SetFontObject(W.FONT.body)
		local dis = info.disabled
		row.Label:SetTextColor(unpack(dis and P.textDisabled or (checked and P.gold) or P.text))
	end
	row.Arrow:SetShown(info.hasArrow and true or false)
end

local OpenLevel   -- forward

local function Row_OnEnter(row)
	local info = row.info
	if not info then return end
	if not (info.isTitle or info.disabled or info.notClickable) then row.Hover:Show() end
	local lvl = row.level
	if info.hasArrow and not info.disabled then
		OpenLevel(row.owner, lvl + 1, row, info)
	else
		CloseLevels(lvl + 1)
	end
	if (info.tooltipTitle or info.tooltipText) and info.tooltipOnButton and GameTooltip then
		GameTooltip:SetOwner(row, "ANCHOR_RIGHT")
		GameTooltip:SetText(SafeText(info.tooltipTitle or ""), 1, 0.82, 0)
		if info.tooltipText then GameTooltip:AddLine(SafeText(info.tooltipText), 1, 1, 1, true) end
		GameTooltip:Show()
	end
end

local function Row_OnLeave(row)
	row.Hover:Hide()
	if GameTooltip and GameTooltip.GetOwner and GameTooltip:GetOwner() == row then GameTooltip:Hide() end
end

-- Blizzard UIDropDownMenuButton_OnClick order (AD-16.3 (b) 4).
local function Row_OnClick(row)
	local info = row.info
	if not info or info.isTitle or info.disabled or info.notClickable then return end
	if info.hasArrow and not info.func then
		OpenLevel(row.owner, row.level + 1, row, info)
		return
	end
	local c = info.checked
	if type(c) == "function" then c = c(row) end
	if info.keepShownOnClick and not info.notCheckable then
		c = not c
	else
		CloseLevels(1)
	end
	if type(info.checked) ~= "function" then info.checked = c end
	-- Blizzard's list button also carries .menuList (LootHistory's FilterSetValue reads self.menuList).
	row.value, row.arg1, row.arg2, row.checked, row.menuList = info.value, info.arg1, info.arg2, c, info.menuList
	if info.func then info.func(row, info.arg1, info.arg2, c) end
	if info.keepShownOnClick and row:IsShown() then PaintRow(row) end
end

local function NewRow(panel, i)
	local row = CreateFrame("Button", nil, panel)
	row:SetHeight(W.LIST_ROW)
	AnchorRow(row, panel, i)
	row.Hover = row:CreateTexture(nil, "BACKGROUND")
	row.Hover:SetAllPoints(); row.Hover:SetColorTexture(unpack(C("bg3"))); row.Hover:Hide()
	row.Box = CreateFrame("Frame", nil, row)
	row.Box:SetSize(W.CHECK_SIZE, W.CHECK_SIZE); row.Box:SetPoint("LEFT", row, "LEFT", 4, 0)
	if row.Box.EnableMouse then row.Box:EnableMouse(false) end
	row.Box.Fill = row:CreateTexture(nil, "BACKGROUND", nil, 1)   -- AD-34.7 (F-34.1): above Hover (BG 0), below Edges (BORDER)
	row.Box.Fill:SetAllPoints(row.Box); row.Box.Fill:SetColorTexture(unpack(C("bg0")))
	if row.Box.Fill.SetSnapToPixelGrid then row.Box.Fill:SetSnapToPixelGrid(false); row.Box.Fill:SetTexelSnappingBias(0) end
	row.Box.Edges = CommDKP:CreatePixelBorder(row, C("trimQuiet"), row.Box)
	local rawBoxSetShown = row.Box.SetShown
	function row.Box:SetShown(v)
		local s = v and true or false
		if rawBoxSetShown then rawBoxSetShown(self, s) elseif s then self:Show() else self:Hide() end
		if self.Fill then self.Fill:SetShown(s) end
		if self.Edges then for _, t in ipairs(self.Edges) do t:SetShown(s) end end
	end
	row.Box:SetShown(false)
	row.Check = row:CreateTexture(nil, "OVERLAY")
	row.Check:SetSize(W.CHECK_GLYPH_SIZE, W.CHECK_GLYPH_SIZE); row.Check:SetPoint("CENTER", row.Box, "CENTER", 0, 0)
	row.Check:SetTexture(W.TEX.check); row.Check:SetVertexColor(unpack(C("gold")))
	row.Label = W.CreateText(row, "body", nil, "LEFT")
	row.Label:SetPoint("LEFT", row, "LEFT", W.LIST_GUTTER_L, 0)
	row.Label:SetPoint("RIGHT", row, "RIGHT", -W.LIST_GUTTER_R, 0)
	if row.Label.SetWordWrap then row.Label:SetWordWrap(false) end
	row.Icon = row:CreateTexture(nil, "ARTWORK")
	row.Icon:SetSize(14, 14); row.Icon:SetPoint("RIGHT", row.Label, "LEFT", -2, 0); row.Icon:Hide()
	row.Arrow = row:CreateTexture(nil, "OVERLAY")
	row.Arrow:SetSize(10, 10); row.Arrow:SetPoint("RIGHT", row, "RIGHT", -4, 0)
	row.Arrow:SetTexture(W.TEX.chevron); row.Arrow:SetVertexColor(unpack(C("gold")))
	if row.Arrow.SetRotation then row.Arrow:SetRotation(math.pi / 2) end
	row:SetScript("OnEnter", Row_OnEnter)
	row:SetScript("OnLeave", Row_OnLeave)
	row:SetScript("OnClick", Row_OnClick)
	return row
end

local function RenderPanel(panel)
	local data, offset = panel.data or {}, panel.offset or 0
	local right = W.LIST_INSET + (panel.scrolls and W.LIST_RAIL_COL or 0)
	local visible = math.min(#data, W.LIST_MAX_ROWS)
	for i = 1, W.LIST_MAX_ROWS do
		local row = panel.rows[i]
		local info = data[i + offset]
		if i <= visible and info then
			if not row then row = NewRow(panel, i); panel.rows[i] = row end
			if row.cdkpRight ~= right then AnchorRow(row, panel, i) end
			row.info, row.owner, row.level = info, panel.owner, panel.level
			row.value, row.arg1, row.arg2, row.menuList = info.value, info.arg1, info.arg2, info.menuList
			row.Label:SetText(RowText(info))
			row.Label:SetJustifyH(info.justifyH or "LEFT")
			if info.icon then row.Icon:SetTexture(info.icon); row.Icon:Show() else row.Icon:Hide() end
			row.Hover:Hide()
			PaintRow(row)
			row:Show()
		elseif row then
			row.info = nil
			row:Hide()
		end
	end
	if panel.rail then
		local range = math.max(0, #data - W.LIST_MAX_ROWS)
		panel.rail:SetShown(range > 0)
		panel.cdkpSyncing = true
		panel.rail:SetMinMaxValues(0, range)
		panel.rail:SetValue(offset)
		panel.cdkpSyncing = false
	end
end

local function GetPanel(level)
	local panel = panels[level]
	if panel then return panel end
	panel = CreateFrame("Frame", nil, UIParent, "BackdropTemplate")
	W.ApplyPlaqueEdge(panel)
	panel:SetFrameStrata(W.LIST_STRATA)
	panel:SetFrameLevel(W.LIST_PANEL_LEVEL + level * 10)
	panel:SetClampedToScreen(true)
	panel:EnableMouse(true)
	panel:EnableMouseWheel(true)
	panel.level, panel.rows, panel.offset = level, {}, 0
	panel:SetScript("OnMouseWheel", function(self, delta)
		local range = math.max(0, #(self.data or {}) - W.LIST_MAX_ROWS)
		self.offset = math.max(0, math.min(range, (self.offset or 0) - delta))
		RenderPanel(self)
	end)
	panel.rail = W.CreateRail(panel)
	panel.rail:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -3, -4)
	panel.rail:SetPoint("BOTTOMRIGHT", panel, "BOTTOMRIGHT", -3, 4)
	if panel.rail.SetValueStep then panel.rail:SetValueStep(1) end
	panel.rail:SetScript("OnValueChanged", function(_, v)
		if panel.cdkpSyncing then return end
		panel.offset = math.floor((v or 0) + 0.5)
		RenderPanel(panel)
	end)
	panel:Hide()
	panels[level] = panel
	return panel
end

-- Closes Forever list levels >= level (1 = all).
CloseLevels = function(level)
	level = level or 1
	for lvl, panel in pairs(panels) do
		if lvl >= level and panel:IsShown() then panel:Hide() end
	end
	if level <= 1 and pickerPanel and pickerPanel:IsShown() then
		pickerPanel:Hide()
		if pickerPanel.cdkpOwner then pickerPanel.cdkpOwner:Repaint() end
	end
	if level <= 1 then
		local owner = openOwner
		openOwner = nil
		if catcher then catcher:Hide() end
		if owner then PaintDropdown(owner) end
	end
end
W.CloseLists = function(level) CloseLevels(level) end

OpenLevel = function(dd, level, anchorRow, parentInfo)
	if not dd then return end
	CloseLevels(level + 1)
	local menuList = parentInfo and parentInfo.menuList or dd.menuList
	local value = parentInfo and parentInfo.value or nil
	local data = Collect(dd, level, menuList, value)
	local panel = GetPanel(level)
	panel.owner, panel.data, panel.offset, panel.dropdown = dd, data, 0, dd
	local scrolls = #data > W.LIST_MAX_ROWS
	panel.scrolls = scrolls                                                -- read by RenderPanel/AnchorRow (BR-24.2)
	-- AD-32.1 (BR-24.1): measure every row in the font it is drawn with, rounded up to whole UI units.
	local probe = panel.Probe or W.CreateText(panel, "body")               -- parented to the panel: same effective scale as the rows
	panel.Probe = probe; probe:Hide()
	local widest = 0
	for _, d in ipairs(data) do
		probe:SetFontObject(RowFont(d))
		probe:SetText(RowText(d))
		widest = math.max(widest, math.ceil(NaturalWidth(probe)))
	end
	local rowChrome = W.LIST_ROW_CHROME + (scrolls and W.LIST_RAIL_COL or 0) + W.LIST_SAFETY   -- 60, or 70 with the rail
	local minW = (level == 1) and math.max((dd.GetWidth and dd:GetWidth()) or W.LIST_MIN_W1, W.LIST_MIN_W1) or W.LIST_MIN_W
	local width = math.max(minW, widest + rowChrome)
	local screenW = (UIParent and UIParent.GetWidth and UIParent:GetWidth()) or 0
	if screenW > 0 and width > screenW then width = screenW end           -- the only cap: the screen (BR-24.1)
	panel:SetWidth(width)
	panel:SetHeight(math.min(#data, W.LIST_MAX_ROWS) * W.LIST_ROW + 8)
	panel:ClearAllPoints()
	if level == 1 or not anchorRow then
		panel:SetPoint("TOPLEFT", dd, "BOTTOMLEFT", 0, -2)
	else
		panel:SetPoint("TOPLEFT", anchorRow, "TOPRIGHT", 2, 0)
	end
	RenderPanel(panel)
	EnsureCatcher():Show()
	panel:Show()
	return panel
end

function W.OpenList(dd, level) return OpenLevel(dd, level or 1) end
function W.GetListPanel(level) return panels[level or 1] end

-------------------------------------
-- Team picker (CDKP-034, AD-40 §5.1; UX §15.3). Community Teams only. Presentation: rows and actions come from opts:
--   getRows()      -> ordered { id, name, suffix, glyph, glyphHex, dotHex, archived, selected }
--   onSelect(id), onCreate(), onJoin(), createBlocked() -> nil | reason string, row suffix
-- Insecure frames only; no UISpecialFrames, no keyboard handling.
-------------------------------------
local PICKER_W, PICKER_H, CHEV_BOX = 200, 22, 23
local PANEL_W, PANEL_ROW, PANEL_ROWS, PANEL_PAD, FOOT_GAP = 280, 22, 8, 4, 5

local function Str(key, fallback)
	local L = core.L
	return (L and L[key]) or fallback
end

local function PickerLocked()
	local PRM = CommDKP.PRM
	return PRM ~= nil and PRM.IsContextLocked ~= nil and PRM:IsContextLocked() == true
end

-- Locked, or nothing to choose from. With no team selected but rows to list (archived only) it stays usable (AD-40 C1).
local function PickerDisabled(b)
	return PickerLocked() or (b.cdkpEmpty == true and b.cdkpHasRows ~= true)
end

local function PickerOpen(b)
	return pickerPanel ~= nil and pickerPanel.cdkpOwner == b and pickerPanel:IsShown() == true
end

local function Solid(t, value, alpha)
	local r, g, b = W.Colour(value)
	t:SetColorTexture(r, g, b, alpha or 1)
end

local function PaintPicker(b)
	if not W.InPRMWindow(b) then return end
	local disabled = PickerDisabled(b)
	local open = not disabled and PickerOpen(b)
	local down = not disabled and not open and b.cdkpDown == true
	local over = not disabled and b.cdkpOver == true
	local archived = not disabled and b.cdkpArchived == true

	local fill, border, box, chev, name
	if disabled then fill, border, name = "1B1714", "5A5046", "9A8F7F"
	elseif archived then
		fill, border, box, chev, name = "2A2621", (over or open or down) and "C4B59A" or "7E6F59", "3A342C", "C4B59A", "C4B59A"
	elseif down then fill, border, box, chev, name = "prmBgWindow", "prmHi", "prmBgTable", "FFFFFF", "FFFFFF"
	elseif open then fill, border, box, chev, name = "prmBgPressed", "prmHi", "prm", "0B0907", "FFFFFF"
	elseif over then fill, border, box, chev, name = "prmBgHover", "prmHi", "prmBgPressed", "FFFFFF", "FFFFFF"
	else fill, border, box, chev, name = "prmBgBand", "prm", "prmBgHover", "FFF1C4", "text" end

	Solid(b.Fill, fill)
	local r, g, bl = W.Colour(border)
	local k = (border == "prm") and 0.82 or 1
	CommDKP:SetPixelBorderColor(b.Edges, { r * k, g * k, bl * k, 1 })

	local boxed = box ~= nil
	b.Box:SetShown(boxed); b.DivDark:SetShown(boxed); b.DivLight:SetShown(boxed); b.Chevron:SetShown(boxed)
	if boxed then
		Solid(b.Box, box)
		W.SetGlyph(b.Chevron, "chevdown", open)
		b.Chevron:SetVertexColor(W.Colour(chev))
	end

	local raised = not disabled and not down
	b.Sheen:SetShown(raised); b.Highlight:SetShown(raised); b.Shade:SetShown(raised)
	b.Shadow:SetShown(raised and not over and not open)
	for _, t in ipairs(b.Ring) do
		Solid(t, "prmHi", 0.45)
		t:SetShown(over or open)
	end
	b.PressTop:SetShown(down); b.PressLeft:SetShown(down); b.PressLight:SetShown(down)

	W.SetGlyph(b.Glyph, (disabled or archived) and "lock" or "banner")
	b.Glyph:SetVertexColor(W.Colour(disabled and "textDisabled" or name))
	b.Label:SetTextColor(W.Colour(name))
	local push = down and 1 or 0
	b.Glyph:ClearAllPoints()
	b.Glyph:SetPoint("LEFT", b, "LEFT", 7 + push, -push)
	b.Label:ClearAllPoints()
	b.Label:SetPoint("LEFT", b.Glyph, "RIGHT", 6, 0)
	b.Label:SetPoint("RIGHT", b, "RIGHT", -(boxed and CHEV_BOX + 4 or 6) + push, -push)
	b.Chevron:ClearAllPoints()
	b.Chevron:SetPoint("CENTER", b, "RIGHT", -12 + push, -push)
end

local RenderPicker   -- forward

local function PaintPickerRow(row)
	local item, over = row.item, row.cdkpOver == true
	local blocked = row.cdkpBlocked ~= nil
	local selected = item ~= nil and item.selected == true
	row.Wash:SetShown(selected)
	for _, t in ipairs(row.Edges) do t:SetShown(selected) end
	if selected then
		row.Wash:SetColorTexture(CommDKP.Theme:Color("prmWash"))
		CommDKP:SetPixelBorderColor(row.Edges, C("trim"))
	end
	Solid(row.Hover, "prmBgRowHover")
	row.Hover:SetShown(over and not selected and not blocked)
	local textColour, glyphColour = "text", row.glyphHex or "gold"
	if blocked then textColour, glyphColour = "textDisabled", "textDisabled"
	elseif item and item.archived then textColour, glyphColour = "7E6F59", "7E6F59"
	elseif row.cdkpHeader then textColour, glyphColour = "textMuted", "textMuted" end
	row.Name:SetTextColor(W.Colour(textColour))
	row.Glyph:SetVertexColor(W.Colour(glyphColour))
	row.Suffix:SetTextColor(W.Colour(blocked and "textDisabled" or "textMuted"))
end

-- glyph, name, optional suffix and dot; the name is cut (ellipsis) to what the other two leave free
local function FillPickerRow(row, glyph, name, suffix, dotHex, rowWidth)
	W.SetGlyph(row.Glyph, glyph)
	row.Suffix:SetText(SafeText(suffix))
	row.Name:SetWidth(0)
	row.Name:SetText(SafeText(name))
	local suffixWidth = suffix and (math.ceil(NaturalWidth(row.Suffix)) + 4) or 0
	local room = rowWidth - 28 - suffixWidth - 22
	if math.ceil(NaturalWidth(row.Name)) > room then row.Name:SetWidth(math.max(20, room)) end
	row.Dot:SetShown(dotHex ~= nil)
	if dotHex then row.Dot:SetVertexColor(W.Colour(dotHex)) end
	PaintPickerRow(row)
end

local function NewPickerRow(panel, onClick)
	local row = CreateFrame("Button", nil, panel)
	row:SetHeight(PANEL_ROW)
	row.Wash = row:CreateTexture(nil, "BACKGROUND", nil, 0); row.Wash:SetAllPoints(); row.Wash:Hide()
	row.Hover = row:CreateTexture(nil, "BACKGROUND", nil, 1); row.Hover:SetAllPoints(); row.Hover:Hide()
	row.Edges = CommDKP:CreatePixelBorder(row, C("trim"))
	row.Glyph = row:CreateTexture(nil, "ARTWORK")
	row.Glyph:SetSize(14, 14); row.Glyph:SetPoint("LEFT", row, "LEFT", 8, 0)
	row.Name = W.CreateText(row, "body", nil, "LEFT")
	row.Name:SetPoint("LEFT", row.Glyph, "RIGHT", 6, 0)
	if row.Name.SetWordWrap then row.Name:SetWordWrap(false) end
	row.Suffix = W.CreateText(row, "caption", nil, "LEFT")
	row.Suffix:SetPoint("LEFT", row.Name, "RIGHT", 4, 0)
	row.Dot = row:CreateTexture(nil, "OVERLAY")
	row.Dot:SetSize(8, 8); row.Dot:SetPoint("RIGHT", row, "RIGHT", -8, 0); row.Dot:SetTexture(W.TEX.pip); row.Dot:Hide()
	row:SetScript("OnClick", onClick)
	row:SetScript("OnEnter", function(self)
		self.cdkpOver = true
		PaintPickerRow(self)
		local tip = self.cdkpBlocked or (self.item and self.item.tip)   -- AD-75 §4.4.2: read-only team rows carry a tip
		if tip and GameTooltip then
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
			GameTooltip:SetText(SafeText(tip), 1, 0.82, 0, 1, true)
			if not self.cdkpBlocked then
				GameTooltip:AddLine(SafeText(Str("CTEAM_TIP_V2_HISTORY", "Balances and roster are shown here. Full history and loot are shown in v2.")), 1, 1, 1, true)
			end
			GameTooltip:Show()
		end
	end)
	row:SetScript("OnLeave", function(self)
		self.cdkpOver = nil
		PaintPickerRow(self)
		if GameTooltip and GameTooltip:IsOwned(self) then GameTooltip:Hide() end
	end)
	return row
end

local function TeamRow_Click(row)
	local panel, item = row:GetParent(), row.item
	local owner = panel.cdkpOwner
	if row.cdkpHeader then
		owner.cdkpArchivedOpen = not owner.cdkpArchivedOpen      -- collapsed by default each session
		RenderPicker(panel)
		return
	end
	if not item then return end
	CloseLevels(1)
	if PickerLocked() or item.selected then return end           -- current team: silent no-op
	if owner.cdkpOpts.onSelect then owner.cdkpOpts.onSelect(item.id) end
end

local function FooterRow_Click(row)
	if row.cdkpBlocked then return end
	local fn = row:GetParent().cdkpOwner.cdkpOpts[row.cdkpAction]
	CloseLevels(1)
	if fn then fn() end
end

RenderPicker = function(panel)
	local owner = panel.cdkpOwner
	if not owner then return end
	local opts = owner.cdkpOpts
	local items, archived = {}, {}
	for _, d in ipairs((opts.getRows and opts.getRows()) or {}) do
		if d.archived then archived[#archived + 1] = d else items[#items + 1] = { team = d } end
	end
	if #archived > 0 then
		items[#items + 1] = { header = #archived }
		if owner.cdkpArchivedOpen then
			for _, d in ipairs(archived) do items[#items + 1] = { team = d } end
		end
	end

	local visible, range = math.min(#items, PANEL_ROWS), math.max(0, #items - PANEL_ROWS)
	panel.offset, panel.range = math.max(0, math.min(range, panel.offset or 0)), range
	local right = PANEL_PAD + (range > 0 and W.LIST_RAIL_COL or 0)
	local rowWidth = PANEL_W - PANEL_PAD - right
	for i = 1, PANEL_ROWS do
		local row = panel.rows[i]
		local item = i <= visible and items[i + panel.offset] or nil
		if item then
			if not row then
				row = NewPickerRow(panel, TeamRow_Click)
				panel.rows[i] = row
			end
			local y = -PANEL_PAD - (i - 1) * PANEL_ROW
			row:ClearAllPoints()
			row:SetPoint("TOPLEFT", panel, "TOPLEFT", PANEL_PAD, y)
			row:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -right, y)
			local d = item.team
			row.item, row.cdkpHeader, row.glyphHex = d, item.header ~= nil, d and d.glyphHex
			row:Show()
			if d then
				FillPickerRow(row, d.archived and "archive" or d.glyph, d.name, d.suffix, (not d.archived) and d.dotHex or nil, rowWidth)
			else
				FillPickerRow(row, owner.cdkpArchivedOpen and "chevdown" or "chevright",
					string.format(Str("PICKERARCHIVED", "Archived (%d)"), item.header), nil, nil, rowWidth)
			end
		elseif row then
			row.item, row.cdkpHeader = nil, nil
			row:Hide()
		end
	end

	local listBottom = PANEL_PAD + visible * PANEL_ROW
	panel.Hairline:ClearAllPoints()
	panel.Hairline:SetPoint("TOPLEFT", panel, "TOPLEFT", PANEL_PAD, -listBottom - 2)
	panel.Hairline:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -PANEL_PAD, -listBottom - 2)
	panel.Hairline:SetColorTexture(unpack(C("line")))
	for i, row in ipairs(panel.Footers) do
		local y = -listBottom - FOOT_GAP - (i - 1) * PANEL_ROW
		row:ClearAllPoints()
		row:SetPoint("TOPLEFT", panel, "TOPLEFT", PANEL_PAD, y)
		row:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -PANEL_PAD, y)
		local why, suffix
		if row.cdkpAction == "onCreate" and opts.createBlocked then why, suffix = opts.createBlocked() end
		row.cdkpBlocked = why
		FillPickerRow(row, row.cdkpGlyph, row.cdkpText, suffix, nil, PANEL_W - 2 * PANEL_PAD)
	end
	panel:SetHeight(listBottom + FOOT_GAP + 2 * PANEL_ROW + PANEL_PAD)

	panel.rail:ClearAllPoints()
	panel.rail:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -3, -PANEL_PAD)
	panel.rail:SetPoint("BOTTOMRIGHT", panel, "TOPRIGHT", -3, -listBottom)
	panel.rail:SetShown(range > 0)
	panel.cdkpSyncing = true
	panel.rail:SetMinMaxValues(0, range)
	panel.rail:SetValue(panel.offset)
	panel.rail:SetViewport(PANEL_ROWS, range)
	panel.cdkpSyncing = false
end

local function PaintPickerPanel(panel)
	if panel.SetBackdropColor then panel:SetBackdropColor(W.Colour("prmBgWindow")) end
	if panel:IsShown() then RenderPicker(panel) end
end

local function EnsurePickerPanel()
	if pickerPanel then return pickerPanel end
	local panel = CreateFrame("Frame", nil, UIParent, "BackdropTemplate")
	W.ApplyPlaqueEdge(panel)
	panel:SetFrameStrata(W.LIST_STRATA)
	panel:SetFrameLevel(W.LIST_PANEL_LEVEL + 10)
	panel:SetClampedToScreen(true)
	panel:SetWidth(PANEL_W)
	panel:EnableMouse(true)
	panel:EnableMouseWheel(true)
	panel.rows, panel.offset, panel.range = {}, 0, 0
	panel:SetScript("OnMouseWheel", function(self, delta)
		self.offset = math.max(0, math.min(self.range, self.offset - delta))
		RenderPicker(self)
	end)
	panel.rail = W.CreateRail(panel)
	if panel.rail.SetValueStep then panel.rail:SetValueStep(1) end
	panel.rail:SetScript("OnValueChanged", function(_, v)
		if panel.cdkpSyncing then return end
		panel.offset = floor((v or 0) + 0.5)
		RenderPicker(panel)
	end)
	panel.Hairline = panel:CreateTexture(nil, "ARTWORK")
	panel.Hairline:SetHeight(1)
	panel.Footers = {}
	for i, def in ipairs({
		{ "onCreate", "plus", Str("PICKERCREATE", "Create New Team\226\128\166") },
		{ "onJoin", "key", Str("PICKERJOIN", "Join via Team Code\226\128\166") },
	}) do
		local row = NewPickerRow(panel, FooterRow_Click)
		row.cdkpAction, row.cdkpGlyph, row.cdkpText = def[1], def[2], def[3]
		panel.Footers[i] = row
	end
	panel:Hide()
	pickerPanel = panel
	CommDKP.Theme:Register(panel, PaintPickerPanel)
	return panel
end

local function OpenPicker(b)
	if PickerDisabled(b) then return end
	CloseLevels(1)
	local lib = Lib()
	if lib and lib.CloseDropDownMenus then lib:CloseDropDownMenus() end
	local panel = EnsurePickerPanel()
	panel.cdkpOwner, panel.offset = b, 0
	panel:ClearAllPoints()
	panel:SetPoint("TOPLEFT", b, "BOTTOMLEFT", 0, -2)
	EnsureCatcher():Show()
	panel:Show()
	PaintPickerPanel(panel)
	b:Repaint()
end

function W.CreateTeamPicker(parent, opts)
	local b = CreateFrame("Button", nil, parent)
	b:SetSize(PICKER_W, PICKER_H)
	b.cdkpOpts, b.cdkpEmpty = opts or {}, true

	local function Tex(layer, sub) return b:CreateTexture(nil, layer, nil, sub) end
	-- a strip spanning two corners of the button
	local function Strip(t, p1, x1, y1, p2, x2, y2)
		t:SetPoint(p1, b, p1, x1, y1); t:SetPoint(p2, b, p2, x2, y2)
		return t
	end
	local function Bevel(layer, sub, hex, alpha, p1, x1, y1, p2, x2, y2)
		local t = Strip(Tex(layer, sub), p1, x1, y1, p2, x2, y2)
		Solid(t, hex, alpha)
		return t
	end
	b.Shadow = Tex("BACKGROUND", -1)
	b.Shadow:SetPoint("TOPLEFT", b, "BOTTOMLEFT", 0, 0); b.Shadow:SetPoint("TOPRIGHT", b, "BOTTOMRIGHT", 0, 0)
	b.Shadow:SetHeight(2); Solid(b.Shadow, "000000", 0.65)
	b.Fill = Tex("BACKGROUND", 0); b.Fill:SetAllPoints()
	b.Box = Strip(Tex("BACKGROUND", 1), "TOPRIGHT", -1, -1, "BOTTOMRIGHT", -1, 1)
	b.Box:SetWidth(CHEV_BOX - 1)
	b.DivDark = Bevel("BACKGROUND", 2, "000000", 0.55, "TOPRIGHT", -CHEV_BOX, -1, "BOTTOMRIGHT", -CHEV_BOX, 1)
	b.DivDark:SetWidth(1)
	b.DivLight = Bevel("BACKGROUND", 3, "FFFFFF", 0.14, "TOPRIGHT", -CHEV_BOX + 1, -1, "BOTTOMRIGHT", -CHEV_BOX + 1, 1)
	b.DivLight:SetWidth(1)
	b.Edges = CommDKP:CreatePixelBorder(b, { W.Colour("5A5046") })   -- starts as the flat disabled border
	-- shared bevel (UX §15.3)
	b.Sheen = Bevel("ARTWORK", 0, "FFFFFF", 0.09, "TOPLEFT", 1, -1, "TOPRIGHT", -1, -1)
	b.Sheen:SetHeight(floor(PICKER_H * 0.45))
	b.Highlight = Bevel("ARTWORK", 1, "FFFFFF", 0.42, "TOPLEFT", 1, -1, "TOPRIGHT", -1, -1)
	b.Highlight:SetHeight(1)
	b.Shade = Bevel("ARTWORK", 1, "000000", 0.40, "BOTTOMLEFT", 1, 1, "BOTTOMRIGHT", -1, 1)
	b.Shade:SetHeight(2)
	b.PressTop = Bevel("ARTWORK", 1, "000000", 0.70, "TOPLEFT", 1, -1, "TOPRIGHT", -1, -1)
	b.PressTop:SetHeight(3)
	b.PressLeft = Bevel("ARTWORK", 1, "000000", 0.45, "TOPLEFT", 1, -1, "BOTTOMLEFT", 1, 1)
	b.PressLeft:SetWidth(2)
	b.PressLight = Bevel("ARTWORK", 1, "FFFFFF", 0.22, "BOTTOMLEFT", 1, 1, "BOTTOMRIGHT", -1, 1)
	b.PressLight:SetHeight(1)
	-- outer 1 px ring (hover / open)
	b.Ring = {
		Strip(Tex("BORDER"), "TOPLEFT", -1, 1, "TOPRIGHT", 1, 1),
		Strip(Tex("BORDER"), "BOTTOMLEFT", -1, -1, "BOTTOMRIGHT", 1, -1),
		Strip(Tex("BORDER"), "TOPLEFT", -1, 0, "BOTTOMLEFT", -1, 0),
		Strip(Tex("BORDER"), "TOPRIGHT", 1, 0, "BOTTOMRIGHT", 1, 0),
	}
	b.Ring[1]:SetHeight(1); b.Ring[2]:SetHeight(1); b.Ring[3]:SetWidth(1); b.Ring[4]:SetWidth(1)
	for _, t in ipairs({ b.PressTop, b.PressLeft, b.PressLight, b.Ring[1], b.Ring[2], b.Ring[3], b.Ring[4] }) do t:Hide() end

	b.Glyph = Tex("OVERLAY", 0); b.Glyph:SetSize(14, 14); b.Glyph:SetPoint("LEFT", b, "LEFT", 7, 0)
	b.Chevron = Tex("OVERLAY", 0); b.Chevron:SetSize(14, 14); b.Chevron:SetPoint("CENTER", b, "RIGHT", -12, 0)
	b.Label = W.CreateText(b, "body", nil, "LEFT")
	if b.Label.SetWordWrap then b.Label:SetWordWrap(false) end
	b.Label:SetPoint("LEFT", b.Glyph, "RIGHT", 6, 0)
	b.Label:SetPoint("RIGHT", b, "RIGHT", -(CHEV_BOX + 4), 0)

	function b:Repaint() PaintPicker(self) end
	function b:Close() if PickerOpen(self) then CloseLevels(1) end end
	-- state = { name = string, archived = bool, empty = bool, hasRows = bool }; also re-reads the context lock
	function b:SetTeamState(state)
		self.cdkpEmpty, self.cdkpArchived = state.empty == true, state.archived == true
		self.cdkpHasRows = state.hasRows == true
		self.Label:SetText(self.cdkpEmpty and Str("PICKERNOTEAM", "No team selected") or W.StripEscapes(state.name))
		if PickerDisabled(self) then self:Close() end
		self:Repaint()
	end

	-- The button stays enabled while locked so the tooltip still works; clicks are refused here.
	b:SetScript("OnClick", function(self)
		if PickerOpen(self) then CloseLevels(1) else OpenPicker(self) end
	end)
	b:SetScript("OnEnter", function(self)
		self.cdkpOver = true
		self:Repaint()
		if PickerLocked() and GameTooltip then
			GameTooltip:SetOwner(self, "ANCHOR_TOP")
			GameTooltip:SetText(Str("PICKERLOCKED", "Finish the running auction/timer before switching teams."), 1, 0.82, 0, 1, true)
			GameTooltip:Show()
		end
	end)
	b:SetScript("OnLeave", function(self)
		self.cdkpOver, self.cdkpDown = nil, nil
		self:Repaint()
		if GameTooltip and GameTooltip:IsOwned(self) then GameTooltip:Hide() end
	end)
	b:SetScript("OnMouseDown", function(self) self.cdkpDown = true; self:Repaint() end)
	b:SetScript("OnMouseUp", function(self) self.cdkpDown = nil; self:Repaint() end)
	b:SetScript("OnHide", function(self) self.cdkpOver, self.cdkpDown = nil, nil; self:Close() end)
	if parent and parent.HookScript then parent:HookScript("OnHide", function() b:Close() end) end
	CommDKP.Theme:Register(b, PaintPicker)
	return b
end

-- AD-32.2.3 (BR-24.3b): a closed button whose value is cut shows the full value on hover. It is appended to a
-- call-site tooltip when one is already up (owner == dd), otherwise it is the whole tooltip. Text from dd.Text is
-- addon-set (never a secret value); GameTooltip on an insecure addon button is combat-safe.
local function ClosedTextCut(dd)
	local fs = dd.Text
	local s = fs and fs:GetText()
	if s == nil or s == "" then return false end
	if fs.IsTruncated and fs:IsTruncated() then return true, s end
	local avail = (fs.GetWidth and fs:GetWidth()) or 0
	if avail <= 0 then avail = ((dd.GetWidth and dd:GetWidth()) or 0) - 25 end   -- RC-6: LEFT+6 .. Caret(10 @ -5) - 4
	return NaturalWidth(fs) > avail + 0.5, s
end
local function TruncTip_OnEnter(dd)
	if not GameTooltip then return end
	local cut, s = ClosedTextCut(dd)
	if not cut then return end
	if GameTooltip.GetOwner and GameTooltip:GetOwner() == dd and GameTooltip:IsShown() then
		GameTooltip:AddLine(s, 1, 1, 1, true)                 -- after the call-site's own title/lines
	else
		GameTooltip:SetOwner(dd, "ANCHOR_RIGHT")
		GameTooltip:SetText(s, 1, 1, 1, 1, true)
	end
	GameTooltip:Show()
	dd.cdkpTruncTip = true
end
local function TruncTip_OnLeave(dd)
	if dd.cdkpTruncTip and GameTooltip and GameTooltip.GetOwner and GameTooltip:GetOwner() == dd then GameTooltip:Hide() end
	dd.cdkpTruncTip = nil
end

-- opts = { name?, width?, height? = W.H }
function W.CreateDropdown(parent, opts)
	opts = opts or {}
	local dd = CreateFrame("Button", opts.name, parent)
	dd.cdkpForever = true
	dd:SetSize(opts.width or 150, opts.height or W.H)
	dd.cdkpFill = dd:CreateTexture(nil, "BACKGROUND")
	dd.cdkpFill:SetAllPoints()
	dd.cdkpEdges = CommDKP:CreatePixelBorder(dd, C("line"))
	dd.Caret = dd:CreateTexture(nil, "OVERLAY")
	dd.Caret:SetSize(10, 10); dd.Caret:SetPoint("RIGHT", dd, "RIGHT", -5, 0)
	dd.Caret:SetTexture(W.TEX.chevron)
	dd.Text = W.CreateText(dd, "body", nil, "LEFT")
	dd.Text:SetPoint("LEFT", dd, "LEFT", 6, 0)
	dd.Text:SetPoint("RIGHT", dd.Caret, "LEFT", -4, 0)
	if dd.Text.SetWordWrap then dd.Text:SetWordWrap(false) end
	-- Kit methods. No SetValue/GetValue (B2): those names belong to the call sites.
	function dd:SetText(s) self.Text:SetText(SafeText(s)) end
	function dd:GetText() return self.Text:GetText() end
	function dd:SetSelection(value, label)
		self.cdkpSelected = value
		if label ~= nil then self:SetText(label) end
	end
	function dd:GetSelection() return self.cdkpSelected end
	function dd:SetEnabled(on)
		if on then self:Enable() else self:Disable(); if openOwner == self then CloseLevels(1) end end
		PaintDropdown(self)
	end
	function dd:Open(level)
		if level == nil or level == 1 then
			local lib = Lib()
			if lib and lib.CloseDropDownMenus then lib:CloseDropDownMenus() end   -- never a context menu + a selector
			CloseLevels(1)
			openOwner = self
			OpenLevel(self, 1)
			PaintDropdown(self)
		end
	end
	function dd:Close() if openOwner == self then CloseLevels(1) end end
	function dd:IsOpen() return openOwner == self end
	dd:SetScript("OnClick", function(self)
		if not self:IsEnabled() then return end
		if openOwner == self then self:Close() else self:Open(1) end
	end)
	KeepHooks(dd, { "OnEnter", "OnLeave" }, PaintDropdown)   -- call sites SetScript tooltips afterwards
	KeepHooks(dd, { "OnEnter" }, TruncTip_OnEnter)   -- AD-32.2.3: KeepHooks re-hooks after any later call-site SetScript,
	KeepHooks(dd, { "OnLeave" }, TruncTip_OnLeave)   -- so this always runs AFTER the call-site tooltip handler
	KeepHooks(dd, { "OnHide" }, function(self) if openOwner == self then CloseLevels(1) end end)
	W.Surface(dd, PaintDropdown, true)
	return dd
end

-- CommDKP.DD: drop-in for the LibDD call protocol. Forever dropdowns (dd.cdkpForever) are served by the kit;
-- every other frame, and every method not listed here, passes through to LibUIDropDownMenu-4.0 unchanged.
local DD = {}
CommDKP.DD, W.DD = DD, DD
setmetatable(DD, { __index = function(_, k)
	local lib = Lib()
	local v = lib and lib[k]
	if type(v) == "function" then return function(_, ...) return v(lib, ...) end end
	return v
end })

local function isForever(dd) return type(dd) == "table" and dd.cdkpForever == true end
local function pass(method, ...)
	local lib = Lib()
	if lib and lib[method] then return lib[method](lib, ...) end
end

function DD:Create_UIDropDownMenu(name, parent)
	return W.CreateDropdown(parent, { name = name })
end

function DD:UIDropDownMenu_Initialize(dd, fn, displayMode, level, menuList)
	if not isForever(dd) then return pass("UIDropDownMenu_Initialize", dd, fn, displayMode, level, menuList) end
	dd.cdkpInit, dd.menuList, dd.displayMode = fn, menuList, displayMode
	Collect(dd, 1, menuList, nil)                    -- LibDD calls the initializer once on Initialize; keep its side effects
end

function DD:UIDropDownMenu_CreateInfo() return {} end

function DD:UIDropDownMenu_AddButton(info, level)
	if collecting then
		local copy = {}
		for k, v in pairs(info or {}) do copy[k] = v end
		collecting.rows[#collecting.rows + 1] = copy
		return
	end
	return pass("UIDropDownMenu_AddButton", info, level)
end

function DD:UIDropDownMenu_SetText(dd, s)
	if isForever(dd) then return dd:SetText(s) end
	return pass("UIDropDownMenu_SetText", dd, s)
end

function DD:UIDropDownMenu_GetText(dd)
	if isForever(dd) then return dd:GetText() end
	return pass("UIDropDownMenu_GetText", dd)
end

function DD:UIDropDownMenu_JustifyText(dd, j, ...)
	if isForever(dd) then return dd.Text:SetJustifyH(j) end
	return pass("UIDropDownMenu_JustifyText", dd, j, ...)
end

function DD:UIDropDownMenu_SetWidth(dd, w, pad, ...)
	if isForever(dd) then return dd:SetWidth(w) end
	return pass("UIDropDownMenu_SetWidth", dd, w, pad, ...)
end

function DD:UIDropDownMenu_SetSelectedValue(dd, value, ...)
	if isForever(dd) then return dd:SetSelection(value) end
	return pass("UIDropDownMenu_SetSelectedValue", dd, value, ...)
end

function DD:UIDropDownMenu_GetSelectedValue(dd)
	if isForever(dd) then return dd:GetSelection() end
	return pass("UIDropDownMenu_GetSelectedValue", dd)
end

function DD:UIDropDownMenu_EnableDropDown(dd)
	if isForever(dd) then return dd:SetEnabled(true) end
	return pass("UIDropDownMenu_EnableDropDown", dd)
end

function DD:UIDropDownMenu_DisableDropDown(dd)
	if isForever(dd) then return dd:SetEnabled(false) end
	return pass("UIDropDownMenu_DisableDropDown", dd)
end

function DD:ToggleDropDownMenu(level, value, dd, ...)
	if isForever(dd) then
		if dd:IsOpen() then dd:Close() else dd:Open(level or 1) end
		return
	end
	return pass("ToggleDropDownMenu", level, value, dd, ...)
end

function DD:CloseDropDownMenus(level)
	CloseLevels(level or 1)
	return pass("CloseDropDownMenus", level)
end

-------------------------------------
-- CDKP-036 36F (AD-42 §6): context pill, window team binding and tint, mismatch band, held-offer footer.
-- Presentation only; every PRM module read here loads after the kit and is resolved at call time.
-------------------------------------
do
local PILL_H, PILL_MAX, PILL_NO_PREFIX, PILL_MIN = 20, 200, 130, 40
local PILL_ROW_MAX, PILL_ROW_GROW = 174, 24
local ARCHIVED_BG, ARCHIVED_HEX = "1C1916", "7E6F59"            -- UX §15.2 "locked": never follows the accent
local STRIP_H, STRIP_GROW = 22, 26
local WARN_GLYPH = "Interface\\DialogFrame\\UI-Dialog-Icon-AlertNew"
W.WARN_GLYPH = WARN_GLYPH

-- RC-2: true iff this character has any Community Team membership, in any state.
function W.HasCommunityTeams()
	local S = CommDKP.PRM and CommDKP.PRM.Store
	local key = S and S.GetMyCharKey and S:GetMyCharKey()
	local entry = key and S:GetCharEntry(key)
	return (entry and type(entry.member) == "table" and next(entry.member) ~= nil) and true or false
end

local function CommunityName(team)
	local name = team and team.meta and team.meta.name
	name = name and W.StripEscapes(name)
	if not name or name == "" then return Str("PRMTEAMFALLBACK", "Community Team") end
	return name
end

local function GuildName()
	local function Read() return CommDKP:GetTeamName(CommDKP:GetCurrentTeamIndex()) end
	local PRM = CommDKP.PRM
	local ok, name = pcall(function()
		if PRM and PRM.RunGM then return PRM:RunGM(Read) end
		return Read()
	end)
	if not ok or type(name) ~= "string" or name == "" then return Str("GUILD", "Guild") end
	return W.StripEscapes(name)
end

-- "community" | "archived" | "guild", the label format, the team name, the team record (Community Teams only).
local function PillState(ctx)
	local PRM = CommDKP.PRM
	if not (PRM and PRM:IsPRMContext(ctx)) then return "guild", Str("PILL_GUILD", "Guild: %s"), GuildName() end
	local team = PRM:ResolveTeam(ctx.teamId)
	local archived = false
	if team and team.meta then
		local key = PRM.Store:GetMyCharKey()
		local entry = key and PRM.Store:GetCharEntry(key)
		local member = entry and entry.member and entry.member[ctx.teamId]
		archived = not (type(member) == "table" and member.state == "active" and team.meta.state == "active")
	end
	if archived then return "archived", Str("PILL_ARCHIVED", "Archived: %s"), CommunityName(team), team end
	return "community", Str("PILL_COMMUNITY", "Community: %s"), CommunityName(team), team
end

local function PillRoleWord(team)
	local role = CommDKP.PRM.Roles.RoleOf(team, CommDKP:GetPlayerName())
	if role == "CREATOR" then return Str("CTEAM_ROLE_LEADER", "Leader") end
	if role == "CO_LEADER" then return Str("CTEAM_ROLE_COLEADER", "Co-Leader") end
	if role == "MASTER_LOOTER" then return Str("CTEAM_ROLE_ML", "Master Looter") end
	return Str("ROLERAIDER", "Raider")
end

local function PaintPill(pill)
	local kind = pill.cdkpKind
	if not kind then return end
	local fill, edge, text
	if kind == "community" then
		fill, edge, text = { W.Colour("prmDeep") }, { W.Colour("prm") }, { W.Colour("prmHi") }
	elseif kind == "archived" then
		fill, edge, text = { W.Colour(ARCHIVED_BG) }, { W.Colour(ARCHIVED_HEX) }, { W.Colour(ARCHIVED_HEX) }
	else
		fill, edge, text = C("bg2"), C("trimQuiet"), C("gold")
	end
	pill.Fill:SetColorTexture(unpack(fill))
	CommDKP:SetPixelBorderColor(pill.Edges, edge)
	pill.Text:SetTextColor(unpack(text))
	pill.Glyph:SetVertexColor(unpack(text))
end

-- s without its last UTF-8 character
local function Utf8Chop(s)
	local i = #s
	while i > 1 do
		local b = s:byte(i)
		if b < 128 or b >= 192 then break end
		i = i - 1
	end
	return s:sub(1, i - 1)
end

local function Measure(fs, s)
	fs:SetWidth(0)                                              -- natural width
	fs:SetText(SafeText(s))
	return (fs.GetStringWidth and fs:GetStringWidth()) or 0
end

-- Room between the window's title text and its close button (AD-42 §6.2).
local function TitleRoom(win)
	local title, close = win.TitleLabel, win.CloseButton
	local titleW = (title and title.GetStringWidth and title:GetStringWidth()) or 0
	local left = title and title.GetLeft and title:GetLeft()
	local edge
	if close then
		local l = close.GetLeft and close:GetLeft()
		edge = l and (l - 6)
	else
		local r = win.GetRight and win:GetRight()
		edge = r and (r - 8)
	end
	if left and edge then return edge - (left + titleW + 8) end
	return ((win.GetWidth and win:GetWidth()) or 0) - 16 - titleW - 8 - 30
end

local function PillTooltip(pill)
	if not (GameTooltip and pill.cdkpKind) then return end
	GameTooltip:SetOwner(pill, "ANCHOR_BOTTOM")
	GameTooltip:SetText(SafeText(pill.cdkpFull), 1, 0.82, 0, 1, true)
	local team, ctx = pill.cdkpTeam, pill.cdkpCtx
	if pill.cdkpKind ~= "guild" and team then
		local creator = (team.roles and team.roles.creator) or (team.meta and team.meta.founder)
		GameTooltip:AddLine(Str("PILL_TT_CREATOR", "Creator: %s · Your role: %s"):format(
			W.StripEscapes(creator or "?"), PillRoleWord(team)), 1, 1, 1, true)
		GameTooltip:AddLine(Str("PILL_TT_ID", "Team ID: %s"):format(W.StripEscapes(ctx.teamId)), 1, 1, 1, true)
	end
	GameTooltip:Show()
end

-- A pill on a title bar must not stop the window being dragged by it.
local function PillDrag(pill, script)
	local win = pill.cdkpWin
	local handler = win and win.GetScript and win:GetScript(script)
	if handler then handler(win) end
end

-- opts = { maxW = 200 }. A read-only label (AD-42 §15). No global name. Hidden until SetTeam gets a context.
function W.CreateContextPill(parent, opts)
	opts = opts or {}
	local pill = CreateFrame("Button", nil, parent)
	pill:SetHeight(PILL_H)
	pill.cdkpNoTint = true
	pill.cdkpWin = parent
	pill.cdkpMaxW = opts.maxW or PILL_MAX
	pill.Fill = pill:CreateTexture(nil, "BACKGROUND")
	pill.Fill:SetAllPoints()
	pill.Edges = CommDKP:CreatePixelBorder(pill, C("trimQuiet"))
	pill.Glyph = pill:CreateTexture(nil, "ARTWORK")
	pill.Glyph:SetSize(14, 14)
	pill.Glyph:SetPoint("LEFT", pill, "LEFT", 6, 0)
	pill.Text = W.CreateText(pill, "label", nil, "LEFT")
	pill.Text:SetPoint("LEFT", pill.Glyph, "RIGHT", 5, 0)
	if pill.Text.SetWordWrap then pill.Text:SetWordWrap(false) end

	-- nil hides the pill
	function pill:SetTeam(ctx)
		self.cdkpCtx = ctx
		if not ctx then
			self.cdkpKind, self.cdkpTeam, self.cdkpFull = nil, nil, nil
			self:Hide()
			return
		end
		local kind, fmt, name, team = PillState(ctx)
		self.cdkpKind, self.cdkpFormat, self.cdkpName, self.cdkpTeam = kind, fmt, name, team
		self.cdkpFull = fmt:format(name)
		W.SetGlyph(self.Glyph, (kind == "guild" and "crest") or (kind == "archived" and "lock") or "banner")
		PaintPill(self)
		self:Show()
		self:Fit(self.cdkpWin)
	end

	-- width = min(natural, maxW, room); the team name is ellipsised, never the window title
	function pill:Fit(win)
		if not self.cdkpKind then return end
		win = win or self.cdkpWin
		self.cdkpWin = win
		local room
		if self.cdkpRow then room = ((win.GetWidth and win:GetWidth()) or 0) - 16
		else room = TitleRoom(win) end
		if room < PILL_MIN then
			self.cdkpTruncated = true
			self:Hide()
			return
		end
		if win.GetFrameLevel and self.SetFrameLevel then
			local level = (win:GetFrameLevel() or 0) + 3
			local art = win.NineSlice and win.NineSlice.GetFrameLevel and win.NineSlice:GetFrameLevel()
			if art and art >= level then level = art + 1 end        -- above the template art
			self:SetFrameLevel(level)
		end
		local limit = math.min(self.cdkpMaxW, room)
		local chrome = 6 + 14 + 5 + 8
		local prefix = room >= PILL_NO_PREFIX
		local name = self.cdkpName
		local tw = Measure(self.Text, prefix and self.cdkpFull or name)
		local cut = name
		while tw + chrome > limit and cut ~= "" do
			cut = Utf8Chop(cut)
			tw = Measure(self.Text, prefix and self.cdkpFormat:format(cut .. "…") or (cut .. "…"))
		end
		if tw + chrome > limit then self.Text:SetWidth(math.max(1, limit - chrome)) end
		self.cdkpTruncated = (not prefix) or cut ~= name
		self:SetWidth(math.min(tw + chrome, limit))
		self:Show()
	end

	pill:SetScript("OnEnter", PillTooltip)
	pill:SetScript("OnLeave", function(self)
		if GameTooltip and GameTooltip.IsOwned and GameTooltip:IsOwned(self) then GameTooltip:Hide() end
	end)
	if pill.RegisterForDrag then
		pill:RegisterForDrag("LeftButton")
		pill:SetScript("OnDragStart", function(self) PillDrag(self, "OnDragStart") end)
		pill:SetScript("OnDragStop", function(self) PillDrag(self, "OnDragStop") end)
	end
	pill:Hide()
	if CommDKP.Theme then CommDKP.Theme:Register(pill, PaintPill) end   -- accent changes repaint PRM pills
	return pill
end

-- AD-42 §6.5 "Grow": TOP-pinned; f.Content keeps its size and moves down by the top extra (up by the bottom extra).
-- key names the strip that asks for the room. A window that never asks is never touched.
function W.GrowWindow(win, key, top, bottom)
	top, bottom = top or 0, bottom or 0
	local slots = win.cdkpGrow
	local old = slots and slots[key]
	if (old and old.top or 0) == top and (old and old.bottom or 0) == bottom then return end
	slots = slots or {}
	win.cdkpGrow = slots
	slots[key] = { top = top, bottom = bottom }
	local t, b = 0, 0
	for _, s in pairs(slots) do t, b = t + s.top, b + s.bottom end
	local delta = t + b - (win.cdkpGrowH or 0)
	win.cdkpGrowH = t + b
	if delta ~= 0 then
		local left, high = win.GetLeft and win:GetLeft(), win.GetTop and win:GetTop()
		if left and high then                                    -- frame-scale coords, as SetPoint offsets are
			win:ClearAllPoints()
			win:SetPoint("TOPLEFT", UIParent, "BOTTOMLEFT", left, high)
		end
		win:SetHeight(win:GetHeight() + delta)
	end
	if win.Content then
		local chrome = win.cdkpChrome == "window"
		win.Content:SetPoint("TOPLEFT", win, "TOPLEFT", chrome and 12 or 8, (chrome and -30 or -26) - t)
		win.Content:SetPoint("BOTTOMRIGHT", win, "BOTTOMRIGHT", chrome and -12 or -8, (chrome and 12 or 8) + b)
	end
end

-- Height added by the strips currently shown, for code that sets a window's height outright.
function W.GrownHeight(win)
	return (win and win.cdkpGrowH) or 0
end

-- Kit buttons read their window's mode when painted, so a window that flips mode repaints them.
local function RepaintKitButtons(frame)
	if not frame.GetChildren then return end
	for _, child in ipairs({ frame:GetChildren() }) do
		if child.cdkpModeProxy and (child.cdkpWasPRM or W.InPRMWindow(child)) then PaintButton(child) end
		RepaintKitButtons(child)
	end
end

local function PaintBoundWindow(win)
	local bound, PRM = win.cdkpBinding, CommDKP.PRM
	if not (bound and PRM) then return end
	local ctx = bound.resolver(win) or PRM:GetActiveContext()
	local old = win.cdkpTeamCtx
	local isPRM = PRM:IsPRMContext(ctx) and true or false
	local flipped = (win.cdkpIsPRM == true) ~= isPRM
	win.cdkpIsPRM, win.cdkpTeamCtx = isPRM, ctx
	local pill = win.ContextPill
	if pill then
		if isPRM or (W.HasCommunityTeams() and IsInGuild()) then pill:SetTeam(ctx)   -- RC-2: a Guild pill needs a guild
		else pill:SetTeam(nil) end
		if bound.opts.pillRow then W.GrowWindow(win, "pillRow", pill:IsShown() and PILL_ROW_GROW or 0, 0) end
	end
	if CommDKP.PaintMainWindow then CommDKP.PaintMainWindow(win, CommDKP.Theme) end
	if flipped then RepaintKitButtons(win) end
	if bound.opts.onPaint then bound.opts.onPaint(win, ctx) end
	if old and bound.opts.onCtxChange and not PRM:SameContext(old, ctx) then bound.opts.onCtxChange(win, old, ctx) end
end

function W.RepaintWindowTeam(win)
	if win and win.cdkpBinding then PaintBoundWindow(win) end
end

-- Raid claim changes, held offers and a 1 s poll while the window is shown (AD-42 §6.4). A full repaint only when the
-- window's team changed; otherwise just the host's strips.
local function WatchBoundWindow(win)
	local PRM = CommDKP.PRM
	local function Changed()
		if not (PRM and win:IsShown()) then return end
		local ctx = win.cdkpBinding.resolver(win) or PRM:GetActiveContext()
		if not PRM:SameContext(ctx, win.cdkpTeamCtx) then return PaintBoundWindow(win) end
		win.cdkpBinding.opts.onPaint(win, ctx)
	end
	if PRM and PRM.Raid and PRM.Raid.listeners then PRM.Raid.listeners[Changed] = true end
	if PRM and PRM.Toasts and PRM.Toasts.listeners then PRM.Toasts.listeners[Changed] = true end
	local poll, waited = CreateFrame("Frame", nil, win), 0
	poll.cdkpNoTint = true
	poll:SetScript("OnUpdate", function(_, elapsed)
		waited = waited + (elapsed or 0)
		if waited < 1 then return end
		waited = 0
		Changed()
	end)
end

-- AD-42 §6.3: the window names and is tinted by its OWN team, whatever mode the main window is in.
-- opts = { pill = bool (true), pillRow = bool (§6.6), maxW?, onPaint(win, ctx)?, onCtxChange(win, old, new)? }
function W.BindWindowTeam(win, resolver, opts)
	if not win or win.cdkpBinding then return end
	opts = opts or {}
	win.cdkpBinding = { resolver = resolver, opts = opts }
	win.PRMBg = win:CreateTexture(nil, "BACKGROUND", nil, 1)
	if win.Bg then win.PRMBg:SetAllPoints(win.Bg)
	else win.PRMBg:SetPoint("TOPLEFT", 4, -4); win.PRMBg:SetPoint("BOTTOMRIGHT", -4, 4) end
	win.PRMTitle = win:CreateTexture(nil, "BACKGROUND", nil, 2)
	win.PRMTitle:SetPoint("TOPLEFT", win, "TOPLEFT", 4, -1)
	win.PRMTitle:SetPoint("TOPRIGHT", win, "TOPRIGHT", -4, -1)
	win.PRMTitle:SetHeight(22)
	win.PRMBg:Hide(); win.PRMTitle:Hide()
	if opts.pill ~= false then
		local row = opts.pillRow
		local pill = W.CreateContextPill(win, { maxW = opts.maxW or (row and PILL_ROW_MAX) or PILL_MAX })
		pill.cdkpRow = row and true or nil
		if row then
			pill:SetPoint("TOPLEFT", win, "TOPLEFT", 8, -28)
		elseif win.CloseButton then
			pill:SetPoint("RIGHT", win.CloseButton, "LEFT", -6, 0)
		else
			pill:SetPoint("RIGHT", win, "TOPRIGHT", -8, win.cdkpChrome == "window" and -11 or -13)
		end
		win.ContextPill = pill
		win:HookScript("OnSizeChanged", function(self) pill:Fit(self) end)
	end
	win:HookScript("OnShow", PaintBoundWindow)
	if opts.onPaint then WatchBoundWindow(win) end
	if CommDKP.Theme then CommDKP.Theme:Register(win, PaintBoundWindow) end
end

-- Shared strip chrome: bg2 fill that follows the window's tint, one line of text and a [Switch] button that is
-- disabled (with the reason on hover) while an auction, award or raid timer locks the context.
local function PaintStrip(strip)
	strip.Fill:SetColorTexture(unpack((CommDKP.Theme and CommDKP.Theme:Kit("bg2", W.InPRMWindow(strip))) or C("bg2")))
end

local function NewStrip(parent, tone, onSwitch)
	local strip = CreateFrame("Frame", nil, parent)
	strip:SetHeight(STRIP_H)
	local base = parent.Content or parent
	if strip.SetFrameLevel and base.GetFrameLevel then strip:SetFrameLevel((base:GetFrameLevel() or 0) + 8) end
	strip.cdkpNoTint = true
	strip.Fill = strip:CreateTexture(nil, "BACKGROUND")
	strip.Fill:SetAllPoints()
	strip.Switch = W.CreateButton(strip, Str("BAND_SWITCH", "Switch"), function()
		onSwitch(strip)
		W.RepaintWindowTeam(parent)
	end, { tone = tone, width = 60 })
	strip.Switch:SetHeight(18)
	strip.Switch:SetPoint("RIGHT", strip, "RIGHT", -4, 0)
	if strip.Switch.SetMotionScriptsWhileDisabled then strip.Switch:SetMotionScriptsWhileDisabled(true) end
	strip.Switch:HookScript("OnEnter", function(self)
		if self:IsEnabled() or not GameTooltip then return end
		GameTooltip:SetOwner(self, "ANCHOR_TOP")
		GameTooltip:SetText(Str("MODELOCKED", "Finish the running auction/timer before switching modes."), 1, 0.82, 0, 1, true)
		GameTooltip:Show()
	end)
	strip.Switch:HookScript("OnLeave", function(self)
		if GameTooltip and GameTooltip.IsOwned and GameTooltip:IsOwned(self) then GameTooltip:Hide() end
	end)
	strip.Text = W.CreateText(strip, "caption", nil, "LEFT")
	strip.Text:SetTextColor(unpack(C("text")))
	if strip.Text.SetWordWrap then strip.Text:SetWordWrap(true) end
	if strip.Text.SetMaxLines then strip.Text:SetMaxLines(2) end
	function strip:SyncLock()
		if CommDKP.PRM:IsContextLocked() then self.Switch:Disable() else self.Switch:Enable() end
	end
	function strip:Toggle(shown)
		local was = self.cdkpShown == true
		self.cdkpShown = shown
		self:SetShown(shown)
		if was ~= shown and self.onToggle then self.onToggle(shown) end
	end
	strip:Hide()
	if CommDKP.Theme then CommDKP.Theme:Register(strip, PaintStrip) end
	return strip
end

-- True iff this character may be moved to a claimed context: its guild, or a Community Team it is an active member of.
-- Anything else would land in an empty Community Teams mode and save entry.mode = "PRM".
local function CanSwitchTo(ctx)
	local PRM = CommDKP.PRM
	if not PRM:IsPRMContext(ctx) then return IsInGuild() and true or false end
	local S = PRM.Store
	local key = S and S.GetMyCharKey and S:GetMyCharKey()
	local entry = key and S:GetCharEntry(key)
	local member = entry and type(entry.member) == "table" and entry.member[ctx.teamId]
	return type(member) == "table" and member.state == "active"
end

local function SwitchToClaim(band)
	local ctx = band.cdkpTarget
	if not (ctx and CanSwitchTo(ctx)) then return end
	if CommDKP.PRM:IsPRMContext(ctx) then CommDKP:SetUIMode("PRM", { teamId = ctx.teamId, persist = true })
	else CommDKP:SetUIMode("GM", { persist = true }) end
end

-- AD-42 §6.4 (U-19, AC-36.8). The host positions it and may set band.onToggle(shown). It never blocks an action.
function W.CreateMismatchBand(parent)
	local band = NewStrip(parent, "caution", SwitchToClaim)
	band.Rail = band:CreateTexture(nil, "BORDER")
	band.Rail:SetPoint("TOPLEFT"); band.Rail:SetPoint("BOTTOMLEFT"); band.Rail:SetWidth(3)
	band.Rail:SetColorTexture(unpack(C("warning")))
	band.Glyph = band:CreateTexture(nil, "ARTWORK")
	band.Glyph:SetSize(12, 12)
	band.Glyph:SetPoint("LEFT", band, "LEFT", 8, 0)
	band.Glyph:SetTexture(WARN_GLYPH)
	band.Text:SetPoint("LEFT", band.Glyph, "RIGHT", 5, 0)

	function band:Update(windowCtx)
		local PRM = CommDKP.PRM
		local Raid = PRM and PRM.Raid
		if not Raid then return self:Toggle(false) end
		windowCtx = windowCtx or PRM:GetActiveContext()
		local m = Raid:Mismatch(windowCtx)
		if not m then
			self.cdkpTarget = nil
			return self:Toggle(false)
		end
		local mine = Raid:Label(PRM:IsPRMContext(windowCtx) and windowCtx.teamId or "gm")
		local claim = m.kind == "claim"
		local canSwitch = claim and CanSwitchTo(m.ctx)
		self.cdkpTarget = canSwitch and m.ctx or nil
		if claim then
			self.Text:SetText(SafeText(Str("BAND_MISMATCH", "This raid is run as %s. You are editing %s."):format(m.label, mine)))
		else
			self.Text:SetText(SafeText(Str("BAND_CONTESTED", "Teams contest this raid. You are editing %s."):format(mine)))
		end
		self.Switch:SetShown(canSwitch)
		if canSwitch then self.Text:SetPoint("RIGHT", self.Switch, "LEFT", -6, 0)
		else self.Text:SetPoint("RIGHT", self, "RIGHT", -6, 0) end
		PaintStrip(self)
		self:SyncLock()
		self:Toggle(true)
	end
	return band
end

-- AD-42 §3.6 / §6.5 (AC-36.3): the held switch offer as a footer line of a bidding window. Positions itself at the
-- bottom of win and grows the window while shown.
function W.CreateFooterOffer(win)
	local foot = NewStrip(win, "primary", function() CommDKP.PRM.Toasts:AcceptHeld() end)
	local inset = win.cdkpChrome == "window" and 12 or 8
	foot:SetPoint("BOTTOMLEFT", win, "BOTTOMLEFT", inset, inset)
	foot:SetPoint("BOTTOMRIGHT", win, "BOTTOMRIGHT", -inset, inset)
	foot.Text:SetPoint("LEFT", foot, "LEFT", 8, 0)
	foot.Text:SetPoint("RIGHT", foot.Switch, "LEFT", -6, 0)
	foot.onToggle = function(shown) W.GrowWindow(win, "footer", 0, shown and STRIP_GROW or 0) end

	function foot:Update()
		local Toasts = CommDKP.PRM and CommDKP.PRM.Toasts
		local offer = Toasts and Toasts:HeldOffer()
		if not offer then return self:Toggle(false) end
		local contested = offer.kind == "contested"                 -- its label is a whole sentence, not a team name
		self.Text:SetText(SafeText(contested and offer.label or Str("FOOTER_SWITCH", "Raid is %s"):format(offer.label)))
		self.Switch:SetText(SafeText(contested and Str("TRAY_CHOOSE", "Choose") or Str("BAND_SWITCH", "Switch")))
		PaintStrip(self)
		self:SyncLock()
		self:Toggle(true)
	end
	return foot
end
end
