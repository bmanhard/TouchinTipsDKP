if select(2, ...).AbortLoadForMigration then return end
--[[
	CDKP-033 (AD-39): Community Teams (PRM) accent colour.

	Resolves the saved accent into the `prm*` palette tokens, derives the accent-tinted dark surfaces,
	and repaints registered painters live (no /reload).

	Invariants:
	  * Only palette keys starting "prm" are ever written. Guild tokens (bg0..bg4, trim, status colours, ...)
	    are never mutated; a PRM painter maps them per lookup through Theme:Kit(role, true).
	  * The accent is account-wide (CommDKP_DB.__prm.prefs.prmAccent), never synced or exported.
	  * Loads before Modules/UI/Widgets.lua: CommDKP.Widgets must not be read at file scope.
--]]

local _, core = ...
local CommDKP = core.CommDKP
local Theme = {}
CommDKP.Theme = Theme

local floor, min, max = math.floor, math.min, math.max
local function clamp(v, lo, hi) if v < lo then return lo elseif v > hi then return hi end return v end  -- math.clamp does not exist

------------------------------------------------
-- Preset registry (AD-39 §1.4, ordered)
------------------------------------------------
Theme.DEFAULT = "teal"
Theme.PRESETS = {
	{ id = "teal",    labelKey = "PRMACCENT_TEAL",    label = "Teal",         short = "Teal",    hex = "4FB8B0" },
	{ id = "violet",  labelKey = "PRMACCENT_VIOLET",  label = "Violet",       short = "Violet",  hex = "9B7FE0" },
	{ id = "steel",   labelKey = "PRMACCENT_STEEL",   label = "Steel Blue",   short = "Steel",   hex = "5AA6E0" },
	{ id = "emerald", labelKey = "PRMACCENT_EMERALD", label = "Emerald",      short = "Emerald", hex = "4FC07A" },
	{ id = "crimson", labelKey = "PRMACCENT_CRIMSON", label = "Crimson",      short = "Crimson", hex = "E06464" },
	{ id = "copper",  labelKey = "PRMACCENT_COPPER",  label = "Amber Copper", short = "Copper",  hex = "D98C4A" },
}
Theme.BY_ID = {}   -- id -> entry; "custom" is valid as a preset value but is not in PRESETS
for _, entry in ipairs(Theme.PRESETS) do Theme.BY_ID[entry.id] = entry end

local BY_ID = Theme.BY_ID
local ALIAS = { steelblue = "steel", amber = "copper" }   -- read-only aliases (R-1), never written

local preview      -- raw "RRGGBB" while a colour is being previewed; never persisted
local session      -- { id, custom }: in-session choice when the DB cannot be written

------------------------------------------------
-- Colour math (AD-39 §1.6, 8-bit quantised to match prm_theme.py)
------------------------------------------------
local function hex2rgb(h) return tonumber(h:sub(1,2),16)/255, tonumber(h:sub(3,4),16)/255, tonumber(h:sub(5,6),16)/255 end
local function to8(v) return floor(clamp(v,0,1)*255 + 0.5) end                     -- round-half-up
local function rgb2hex(r,g,b) return string.format("%02X%02X%02X", to8(r), to8(g), to8(b)) end
function Theme.Luma(r,g,b) return 0.2126*r + 0.7152*g + 0.0722*b end              -- BR-33.6, gamma-encoded sRGB 0..1

-- Floor: blend toward white until luma >= f. Ceil-ish rounding so the floor holds after quantising.
function Theme.Floor(hex, f)
	local r,g,b = hex2rgb(hex); local y = Theme.Luma(r,g,b)
	if y >= f then return hex end
	local t = (f - y) / (1 - y)
	local function c(v) return min(255, floor((v + (1-v)*t)*255 + 0.999)) end
	return string.format("%02X%02X%02X", c(r), c(g), c(b))
end
local function mixWhite(hex, t) local r,g,b = hex2rgb(hex); return rgb2hex(r+(1-r)*t, g+(1-g)*t, b+(1-b)*t) end

-- Accent-tinted dark surfaces (UX §15.2, ruling 5): token, L, S, lumaCeil, spreadCeil (BR-33.9)
local SURF = {
	{"prmBgWindow",0.058,0.095,0.065,0.10}, {"prmBgCard",0.086,0.095,0.09,0.10},  {"prmBgTable",0.054,0.050,0.065,0.06},
	{"prmBgRowAlt",0.062,0.054,0.065,0.06}, {"prmBgRowHover",0.112,0.056,0.19,0.06},{"prmBgContextBar",0.074,0.095,0.12,0.10},
	{"prmBgBand",0.114,0.095,0.12,0.10},    {"prmBgHover",0.152,0.095,0.19,0.10},  {"prmBgPressed",0.180,0.095,0.19,0.10} }
Theme.SURFACES = SURF

function Theme.Surface(prmHex, L, S)
	local r,g,b = hex2rgb(prmHex)
	local y, span = Theme.Luma(r,g,b), max(r,g,b) - min(r,g,b)
	local n1,n2,n3 = 0,0,0
	if span > 1e-6 then n1,n2,n3 = (r-y)/span, (g-y)/span, (b-y)/span end   -- zero-luma hue direction
	local s = S * min(1, span/0.30)                                          -- near-grey accents stay near-neutral
	local lo = min(n1,n2,n3)
	if lo < 0 then s = min(s, (L-0.012)/-lo) end                             -- never crush a channel to black
	return string.format("%02X%02X%02X",
		floor(clamp(L+s*n1,0,1)*255+0.5), floor(clamp(L+s*n2,0,1)*255+0.5), floor(clamp(L+s*n3,0,1)*255+0.5))
end

-- "RRGGBB" uppercase, or nil. One leading "#" is accepted.
function Theme.NormalizeHex(s)
	if type(s) ~= "string" then return nil end
	if s:sub(1,1) == "#" then s = s:sub(2) end
	if not s:match("^%x%x%x%x%x%x$") then return nil end
	return s:upper()
end

-- Pure: raw "RRGGBB" -> { token = "RRGGBB" } for every prm* token. Two-tier luma floor (BR-33.6).
function Theme.Derive(rawHex)
	local raw = Theme.NormalizeHex(rawHex) or BY_ID[Theme.DEFAULT].hex
	local prm = Theme.Floor(raw, 0.40)
	local prmHi = Theme.Floor(mixWhite(prm, 0.38), 0.55)
	local r,g,b = hex2rgb(prm)
	local prmDeep = rgb2hex(r*0.17, g*0.17, b*0.17)
	if prm == "4FB8B0" then prmHi, prmDeep = "8BDBD2", "101F1D" end          -- teal: the exact §3.1 values
	local k = min(0.55, 0.32 / Theme.Luma(r,g,b))                            -- luma 0 is impossible after the floor
	local tok = {
		prm       = prm,
		prmHi     = prmHi,
		prmDeep   = prmDeep,
		prmWash   = prm,
		prmActive = rgb2hex(r*k, g*k, b*k),
	}
	for _, s in ipairs(SURF) do tok[s[1]] = Theme.Surface(prm, s[2], s[3]) end
	return tok
end

-- Warning only (BR-33.5): is the raw colour close to Guild gold? Never blocks or alters the colour.
function Theme.IsNearGold(hex)
	hex = Theme.NormalizeHex(hex)
	if not hex then return false end
	local r,g,b = hex2rgb(hex)
	local mx, mn = max(r,g,b), min(r,g,b)
	local d, v = mx - mn, mx
	local s = (mx > 0) and d/mx or 0
	if d == 0 then return false end
	local h
	if mx == r then h = 60 * (((g-b)/d) % 6)
	elseif mx == g then h = 60 * ((b-r)/d + 2)
	else h = 60 * ((r-g)/d + 4) end
	return h >= 36 and h <= 58 and s >= 0.45 and v >= 0.55
end

------------------------------------------------
-- Storage (AD-39 §1.5): CommDKP_DB.__prm.prefs.prmAccent = { preset, custom }
------------------------------------------------
local function Container()
	local p = type(CommDKP_DB) == "table" and rawget(CommDKP_DB, "__prm")
	return type(p) == "table" and p or nil
end

-- preset, custom. Nil-safe, validates what it reads, never writes.
function Theme:GetAccent()
	if session then return session.id, session.custom end
	local p = Container()
	local a = p and type(p.prefs) == "table" and p.prefs.prmAccent
	if type(a) ~= "table" then return Theme.DEFAULT, nil end
	local custom = Theme.NormalizeHex(a.custom)
	local id = ALIAS[a.preset] or a.preset
	if id == "custom" then
		if custom then return "custom", custom end
		return Theme.DEFAULT, nil
	end
	if BY_ID[id] then return id, custom end
	return Theme.DEFAULT, custom
end

-- Stores an already validated choice. Only prefs.prmAccent is replaced.
local function Persist(id, custom)
	local p = Container()
	local store = CommDKP.PRM and CommDKP.PRM.Store
	if p and not (store and store.readOnly) then
		if type(p.prefs) ~= "table" then p.prefs = {} end
		p.prefs.prmAccent = { preset = id, custom = custom }
		session = nil
	else
		session = { id = id, custom = custom }
	end
end

local function Commit(id, custom)
	preview = nil
	Persist(id, custom)
	Theme:Resolve()
	Theme:Refresh()
end

-- preset id or "custom" (needs hex). A nil hex keeps the stored custom. Returns false and changes nothing if invalid.
function Theme:SetAccent(preset, hex)
	if preset ~= "custom" and not BY_ID[preset] then return false end
	local custom
	if hex ~= nil then
		custom = Theme.NormalizeHex(hex)
		if not custom then return false end
	elseif preset == "custom" then
		return false
	else
		local _, stored = self:GetAccent()
		custom = stored
	end
	Commit(preset, custom)
	return true
end
Theme.ApplyAccent = Theme.SetAccent

-- Fresh-install state (R-3): default preset, stored custom cleared.
function Theme:Reset()
	Commit(Theme.DEFAULT, nil)
	return true
end

------------------------------------------------
-- Resolver (AD-39 §1.8): writes prm* keys only, in place, into every palette
------------------------------------------------
function Theme:Resolve()
	local id, raw
	if preview then
		id, raw = "custom", preview
	else
		local custom
		id, custom = self:GetAccent()
		raw = (id == "custom") and custom or BY_ID[id].hex
	end
	local tok = Theme.Derive(raw)
	for _, pal in pairs(core.Palettes) do
		for token, hex in pairs(tok) do                                      -- Derive keys only, all "prm"
			local t = pal[token]
			if type(t) ~= "table" then t = {}; pal[token] = t end
			t[1], t[2], t[3] = hex2rgb(hex)
			t[4] = (token == "prmWash") and 0.12 or 1
		end
	end
	Theme.raw = raw
	Theme.isNearGold = id == "custom" and Theme.IsNearGold(raw)
end

------------------------------------------------
-- Live repaint registry (AD-39 §1.9)
------------------------------------------------
-- owner -> fn(owner, Theme). Weak keys: a painter must use its owner argument rather than capture the owner,
-- because Lua 5.1 keeps a key alive while its own value references it.
local painters = setmetatable({}, { __mode = "k" })
local reported = setmetatable({}, { __mode = "k" })    -- owners whose error was already reported this session

-- Painters touch only insecure addon textures and fontstrings (combat-safe) and read colours at call time.
local function Paint(owner, fn)
	local ok, err = pcall(fn, owner, Theme)
	if not ok and not reported[owner] then
		reported[owner] = true
		geterrorhandler()(err)
	end
end

function Theme:Register(owner, fn)
	if type(owner) ~= "table" or type(fn) ~= "function" then return false end
	painters[owner] = fn
	Paint(owner, fn)
	return true
end

function Theme:Unregister(owner)
	if owner ~= nil then painters[owner] = nil end
end

function Theme:Refresh()
	local list = {}                                      -- snapshot: painters may Register/Unregister during the pass
	for owner, fn in pairs(painters) do list[#list + 1] = { owner, fn } end
	for i = 1, #list do Paint(list[i][1], list[i][2]) end
end
Theme.Notify = Theme.Refresh

------------------------------------------------
-- Read helpers (AD-39 §1.10). Call at paint time; do not cache the results.
------------------------------------------------
local function Token(token)
	return (core.Palette and core.Palette[token]) or core.Palettes.Forever[token]
end

function Theme:Color(token)
	local c = Token(token)
	if not c then return nil end
	return c[1], c[2], c[3], c[4]
end

function Theme:Hex(token)
	local c = Token(token)
	if not c then return nil end
	return "|cff" .. rgb2hex(c[1], c[2], c[3])
end

-- PRM surface for a Guild background role. Per-painter lookup, never a palette write (R-8).
local PRM_ROLE = { bg0 = "prmBgWindow", bg1 = "prmBgCard", bg2 = "prmBgBand", bg3 = "prmBgHover", bg4 = "prmBgPressed" }

function Theme:Kit(role, isPRM)
	if isPRM then role = PRM_ROLE[role] or role end
	return Token(role)
end

------------------------------------------------
-- Preview (AD-39 §1.11): never writes the DB
------------------------------------------------
function Theme:PreviewAccent(r, g, b)
	preview = rgb2hex(r, g, b)
	self:Resolve()
	self:Refresh()
end

function Theme:CancelPreview()
	if not preview then return end
	preview = nil
	self:Resolve()
	self:Refresh()
end

function Theme:IsPreviewing()
	return preview ~= nil
end

------------------------------------------------
-- Custom colour picker (AD-39 §2.4): the shared Blizzard ColorPickerFrame, raised only for our own opens
------------------------------------------------
local pick           -- state of our open picker session; nil for Blizzard / other-addon opens (every hook is then a no-op)
local hooked, okHooked
local opening        -- true only while OpenCustomPicker is inside SetupColorPickerAndShow

function Theme:CanPick()
	return (ColorPickerFrame and type(ColorPickerFrame.SetupColorPickerAndShow) == "function") and true or false
end

local function OnSwatch()
	if pick then Theme:PreviewAccent(ColorPickerFrame:GetColorRGB()) end
end

local function OnCancel()
	if not pick then return end
	pick.cancelled = true
	Theme:CancelPreview()
end

local function OnPickerHide(f)
	local s = pick
	if not s then return end
	pick = nil
	f:SetFrameStrata(s.strata); f:SetFrameLevel(s.level)                     -- restore ALWAYS, first (AC-33.13)
	if (s.ok or s.okUnknown) and not s.cancelled then
		local r, g, b = f:GetColorRGB()
		Theme:SetAccent("custom", rgb2hex(r, g, b))                            -- commits; clears the preview
	else
		Theme:CancelPreview()                                                  -- Cancel, Esc, any other hide
	end
end

-- FU-33.1: someone else re-opened the shared picker over our session (no hide in between). End ours and hand
-- the frame back at its saved strata/level; the new owner's picker stays open and its OK is never ours.
local function OnPickerSetup(f, info)
	local s = pick
	if not s then return end
	if opening and info and info.swatchFunc == OnSwatch then return end      -- our own open
	pick = nil
	f:SetFrameStrata(s.strata); f:SetFrameLevel(s.level)
	Theme:CancelPreview()
end

-- Post-hooks only (taint-safe); never replaces a script on a Blizzard frame.
local function InstallPickerHooks(f)
	if hooked then return end
	hooked = true
	local footer = f.Footer
	local okay = (footer and footer.OkayButton) or ColorPickerOkayButton
	local cancel = (footer and footer.CancelButton) or ColorPickerCancelButton
	-- OK must be seen in PreClick: the Blizzard OnClick hides the frame before an OnClick post-hook would run.
	if okay and okay.HookScript then
		okay:HookScript("PreClick", function() if pick then pick.ok = true end end)
		okHooked = true
	end
	if cancel and cancel.HookScript then
		cancel:HookScript("PreClick", function() if pick then pick.cancelled = true end end)
	end
	f:HookScript("OnHide", OnPickerHide)
	if type(hooksecurefunc) == "function" then
		hooksecurefunc(f, "SetupColorPickerAndShow", OnPickerSetup)
	end
end

local function CloseAddonLists()
	local W = CommDKP.Widgets
	if W and W.CloseLists then W.CloseLists(1) end
	if LibStub then
		local ok, lib = pcall(LibStub.GetLibrary, LibStub, "LibUIDropDownMenu-4.0", true)
		if ok and lib and lib.CloseDropDownMenus then lib:CloseDropDownMenus() end
	end
end

-- Live preview while open; OK commits {custom}, anything else restores the saved accent.
function Theme:OpenCustomPicker()
	if pick or not self:CanPick() then return false end
	CloseAddonLists()
	local f = ColorPickerFrame
	InstallPickerHooks(f)
	local id, custom = self:GetAccent()
	local r, g, b = hex2rgb(custom or BY_ID[id].hex)
	pick = { strata = f:GetFrameStrata(), level = f:GetFrameLevel(), ok = false, okUnknown = not okHooked }  -- saved before any change
	opening = true
	f:SetupColorPickerAndShow({ r = r, g = g, b = b, hasOpacity = false, swatchFunc = OnSwatch, cancelFunc = OnCancel })
	opening = false
	if not pick then return false end                                        -- taken over during our own open
	f:SetFrameStrata("FULLSCREEN_DIALOG")
	f:Raise()
	return true
end

Theme:Resolve()   -- teal until the DB loads; init.lua resolves again on ADDON_LOADED
