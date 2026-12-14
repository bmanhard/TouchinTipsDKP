if select(2, ...).AbortLoadForMigration then return end
--[[
	CDKP-042 (AD-47 §4, chunks 47I/47J): modal dialogs and staged-state widgets for the Looting Modes window / DKP Options tab.
	SD.Pure (ButtonRow, Truncate), §4.1 SD:Confirm, §4.2 SD:Leave, §4.3 SD.CreatePill, §4.4 SD.StyleSave,
	§4.5 SD.GateBroadcast, §4.6 SD.CreateBadge, §4.7 SD.BroadcastDialog / SD.SaveAndBroadcast (AD-69 §4).

	- Plain frames only (no templates). Backdrops only through the kit (CreateForeverWindow / CreatePixelBorder).
	- Pure helpers sit on SD.Pure and touch no frame, so the headless suite can load this file with a stub core.
	- Load order: immediately after Modules/SettingsStaging.lua (AD-47 §8.1).
--]]

local _, core = ...
local CommDKP = core.CommDKP
local L = core.L or {}

local SD = CommDKP.SettingsDialogs or {}
CommDKP.SettingsDialogs = SD
SD.Pure = SD.Pure or {}
local P = SD.Pure

local type, ipairs, tostring = type, ipairs, tostring
local floor, max, min = math.floor, math.max, math.min

------------------------------------------------
-- §4 pure sizing helpers
------------------------------------------------
-- labels: { {textW=, minW=}, ... }; inner: available row width. Returns widths[], rowW, needW.
-- needW > inner means the caller should widen the dialog to min(maxW, needW + 2*pad).
function P.ButtonRow(labels, inner, gap)
	gap = gap or 6
	local n = #labels
	local widths, floors = {}, {}
	local sum = 0
	for i, l in ipairs(labels) do
		local tw, mw = l.textW or 0, l.minW or 0
		widths[i] = max(mw, tw + 24)
		floors[i] = tw + 12
		sum = sum + widths[i]
	end
	local gaps = gap * max(n - 1, 0)
	if sum + gaps <= inner then
		return widths, sum + gaps, sum + gaps
	end
	-- pass 2: shrink towards textW + 12, spreading the overflow over the shrinkable slack
	local over = sum + gaps - inner
	local slack = 0
	for i = 1, n do slack = slack + (widths[i] - floors[i]) end
	if slack >= over then
		local left = over
		for i = 1, n do
			local share = floor(over * (widths[i] - floors[i]) / slack + 0.5)
			share = min(share, widths[i] - floors[i], left)
			widths[i] = widths[i] - share
			left = left - share
		end
		-- rounding remainder: take it from whichever button can still give
		for i = 1, n do
			if left <= 0 then break end
			local give = min(left, widths[i] - floors[i])
			widths[i] = widths[i] - give
			left = left - give
		end
		sum = 0
		for i = 1, n do sum = sum + widths[i] end
		return widths, sum + gaps, sum + gaps
	end
	-- pass 3: still too wide at the floor widths
	sum = 0
	for i = 1, n do widths[i] = floors[i]; sum = sum + floors[i] end
	return widths, sum + gaps, sum + gaps
end

-- Truncates single-line text to maxW including the fixed suffix. UTF-8 safe (code-point boundaries only);
-- appends "..." before the suffix. measure(s) -> px. Returns text, truncated(bool).
function P.Truncate(s, suffix, maxW, measure)
	s = s == nil and "" or tostring(s)
	suffix = suffix or ""
	if measure(s .. suffix) <= maxW then return s .. suffix, false end
	local cps = {}
	for cp in s:gmatch("[%z\1-\127\194-\244][\128-\191]*") do cps[#cps + 1] = cp end
	for keep = #cps - 1, 1, -1 do
		local cand = table.concat(cps, "", 1, keep) .. "..." .. suffix
		if measure(cand) <= maxW then return cand, true end
	end
	return "..." .. suffix, true
end

------------------------------------------------
-- frame helpers
------------------------------------------------
local W = CommDKP.Widgets

local meas
local function Measure(s)
	if not meas then
		meas = UIParent:CreateFontString(nil, "OVERLAY")
		meas:SetFontObject(W.FONT.body)
		meas:Hide()
	end
	meas:SetText(s)
	return (meas.GetUnboundedStringWidth and meas:GetUnboundedStringWidth()) or meas:GetStringWidth() or 0
end

local function Col(token, alpha)
	local r, g, b, a = W.Colour(token)
	return r, g, b, alpha or a or 1
end

local function Opener()
	local o = core.ModesWindow
	if o and o.IsShown and o:IsShown() then return o end
	return CommDKP.UIConfig or UIParent
end

local ROW_H, MAX_ROWS = 18, 5
local confirm   -- built once, re-filled on each open

-- Strictly idempotent: a second call (Enter + button click, OnHide re-entry) is a no-op until the modal is re-opened.
local function Dismiss(s, which)
	if s.dismissed then return end
	s.dismissed = true
	local cb = s[which]
	s.onApply, s.onCancel, s.onSave, s.onDiscard, s.onKeep = nil, nil, nil, nil, nil
	s.f:Hide()
	if cb then cb() end
end

-- API-016: no OnKeyDown / EnableKeyboard. A hidden 1x1 EditBox owns keyboard focus while the modal is shown, so
-- Enter / Escape reach us as EditBox scripts and nothing leaks to the action bars or to a propagating handler.
local function AttachKeySink(s, blocker, onEnter, onEscape)
	local f = s.f
	local sink = CreateFrame("EditBox", nil, f)
	W.StyleEditBox(sink, { keepSize = true })   -- UI-005; invisible anyway (alpha 0)
	sink:SetSize(1, 1)
	sink:SetPoint("TOPLEFT", f, "TOPLEFT", 0, 0)
	sink:SetAutoFocus(false)
	sink:SetMaxLetters(1)
	sink:SetAlpha(0)
	sink:SetScript("OnTextChanged", function(self) if self:GetText() ~= "" then self:SetText("") end end)
	sink:SetScript("OnEnterPressed", function() onEnter() end)
	sink:SetScript("OnEscapePressed", function() onEscape() end)
	s.sink = sink
	f:HookScript("OnShow", function()
		sink:SetFocus()
		blocker:Show()
	end)
	f:HookScript("OnHide", function()
		sink:ClearFocus()
		blocker:Hide()
	end)
end

local function MakeBlocker(s)
	local blocker = CreateFrame("Frame", nil, UIParent)
	blocker:SetAllPoints(UIParent)
	blocker:SetFrameStrata("FULLSCREEN_DIALOG")
	blocker:EnableMouse(true)
	local bt = blocker:CreateTexture(nil, "BACKGROUND")
	bt:SetAllPoints()
	bt:SetColorTexture(0, 0, 0, 0.25)
	blocker:Hide()
	s.blocker = blocker
	return blocker
end

local function Build()
	local f = CommDKP:CreateForeverWindow("CommDKP_StageConfirm", 440, 200, L.STAGE_CONFIRM_TITLE_LOOT or "",
		{ style = "plaque", escape = false, floater = false, movable = false })
	f:SetFrameStrata("FULLSCREEN_DIALOG")
	f:SetToplevel(true)
	local s = { f = f }
	local blocker = MakeBlocker(s)

	s.scope1 = W.CreateText(f, "body", "", "LEFT")
	s.scope1:SetWordWrap(true)
	s.scopeName = W.CreateText(f, "body", "", "LEFT")
	s.scopeName:SetWordWrap(false)
	s.caption = W.CreateText(f, "body", "", "LEFT", "textMuted")
	s.caption:SetWordWrap(true)

	s.tip = CreateFrame("Frame", nil, f)
	s.tip:EnableMouse(true)
	s.tip:SetScript("OnEnter", function(self)
		if self.full and GameTooltip then
			GameTooltip:SetOwner(self, "ANCHOR_TOP")
			GameTooltip:SetText(self.full)
			GameTooltip:Show()
		end
	end)
	s.tip:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)

	s.box = CreateFrame("Frame", nil, f)
	s.boxFill = s.box:CreateTexture(nil, "BACKGROUND")
	s.boxFill:SetAllPoints()
	s.boxFill:SetColorTexture(Col("bg1"))
	s.boxEdges = CommDKP:CreatePixelBorder(s.box, { Col("line") })

	s.rows = {}
	for i = 1, MAX_ROWS do
		local r = CreateFrame("Frame", nil, s.box)
		r:SetHeight(ROW_H)
		r.stripe = r:CreateTexture(nil, "BACKGROUND")
		r.stripe:SetAllPoints()
		r.stripe:SetColorTexture(Col("bg2", 0.6))
		r.stripe:SetShown(i % 2 == 1)
		r.label = W.CreateText(r, "body", "", "LEFT", "textMuted")
		r.old = W.CreateText(r, "body", "", "LEFT", "textMuted")
		r.arrow = W.CreateText(r, "body", "\226\134\146", "LEFT", "gold")
		r.new = W.CreateText(r, "body", "", "LEFT", "text")
		for _, fs in ipairs({ r.label, r.old, r.arrow, r.new }) do fs:SetWordWrap(false) end
		r.label:SetWidth(120)
		r.old:SetWidth(96)
		r.label:SetPoint("LEFT", r, "LEFT", 20, 0)
		r.old:SetPoint("LEFT", r, "LEFT", 150, 0)
		r.arrow:SetPoint("LEFT", r, "LEFT", 250, 0)
		r.new:SetPoint("LEFT", r, "LEFT", 266, 0)
		s.rows[i] = r
	end
	s.more = W.CreateText(s.box, "body", "", "LEFT", "textMuted")
	s.more:SetWordWrap(false)

	s.apply = W.CreateButton(f, L.STAGE_APPLY or "Save & Apply", function() Dismiss(s, "onApply") end, { tone = "primary" })
	s.cancel = W.CreateButton(f, L.CANCEL or "Cancel", function() Dismiss(s, "onCancel") end)
	s.ring = CreateFrame("Frame", nil, f)
	s.ring:SetPoint("TOPLEFT", s.apply, "TOPLEFT", -2, 2)
	s.ring:SetPoint("BOTTOMRIGHT", s.apply, "BOTTOMRIGHT", 2, -2)
	s.ringEdges = CommDKP:CreatePixelBorder(s.ring, { Col("trim", 0.55) })

	if f.CloseButton then f.CloseButton:SetScript("OnClick", function() Dismiss(s, "onCancel") end) end

	AttachKeySink(s, blocker, function() Dismiss(s, "onApply") end, function() Dismiss(s, "onCancel") end)
	return s
end

-- Lays the modal out for column width colW / window width; returns the total height (§4.1 Height).
local function Layout(s, sum, colW, width)
	local f = s.f
	s.scope1:SetWidth(colW)
	s.scopeName:SetWidth(colW)
	s.caption:SetWidth(colW)
	s.scope1:ClearAllPoints()
	s.scope1:SetPoint("TOPLEFT", f, "TOPLEFT", 16, -(23 + 18))
	local h1 = s.scope1:GetStringHeight()
	s.scopeName:ClearAllPoints()
	s.scopeName:SetPoint("TOPLEFT", s.scope1, "BOTTOMLEFT", 0, 0)
	local h2 = s.scopeName:GetStringHeight()
	s.caption:ClearAllPoints()
	s.caption:SetPoint("TOPLEFT", s.scopeName, "BOTTOMLEFT", 0, -6)
	local hc = s.caption:GetStringHeight()

	s.tip:ClearAllPoints()
	s.tip:SetPoint("TOPLEFT", s.scope1, "TOPLEFT", 0, 0)
	s.tip:SetPoint("BOTTOMRIGHT", s.scopeName, "BOTTOMRIGHT", 0, 0)

	local nrows = #sum.rows
	local boxH = nrows * ROW_H + 8 + (sum.more > 0 and 20 or 0)
	s.box:ClearAllPoints()
	s.box:SetPoint("TOPLEFT", s.caption, "BOTTOMLEFT", -4, -8)
	s.box:SetSize(width - 24, boxH)
	local extra = (width - 24) - 416
	for i, r in ipairs(s.rows) do
		r:ClearAllPoints()
		if i <= nrows then
			r:SetPoint("TOPLEFT", s.box, "TOPLEFT", 0, -(4 + (i - 1) * ROW_H))
			r:SetPoint("TOPRIGHT", s.box, "TOPRIGHT", 0, -(4 + (i - 1) * ROW_H))
			r.new:SetWidth(150 + extra)
			r:Show()
		else
			r:Hide()
		end
	end
	s.more:ClearAllPoints()
	if sum.more > 0 then
		s.more:SetPoint("TOPLEFT", s.box, "TOPLEFT", 20, -(4 + nrows * ROW_H + 2))
		s.more:SetText(sum.more == 1 and (L.STAGE_MORE_ONE or "") or (L.STAGE_MORE or "%d"):format(sum.more))
		s.more:Show()
	else
		s.more:Hide()
	end

	return 23 + 18 + (h1 + h2) + 6 + hc + 8 + boxH + 14 + 22 + 14
end

-- surface: "looting" | "dkp". onApply / onCancel run after the modal is hidden. Edits stay pending on Cancel.
function SD:Confirm(surface, onApply, onCancel)
	local S = CommDKP.SettingsStaging
	if not (S and W and CreateFrame) then return end
	confirm = confirm or Build()
	local s, f = confirm, confirm.f
	local isLoot = surface ~= "dkp"

	local sum = S:Summary(surface)
	local scope = S:Scope()
	s.onApply, s.onCancel = onApply, onCancel
	s.dismissed = false

	local title = isLoot and L.STAGE_CONFIRM_TITLE_LOOT or L.STAGE_CONFIRM_TITLE_DKP
	if f.SetTitle then f:SetTitle(title) end
	if f.TitleLabel then f.TitleLabel:SetText(title) end
	s.scope1:SetText(isLoot and L.STAGE_CONFIRM_SCOPE_LOOT or L.STAGE_CONFIRM_SCOPE_DKP)

	local count = sum.count
	local changes = count == 1 and L.STAGE_CHANGES_ONE or (L.STAGE_CHANGES_N or "%d changes:"):format(count)
	local capFmt = scope.kind == "team" and L.STAGE_CONFIRM_CAPTION_TEAM or L.STAGE_CONFIRM_CAPTION_GUILD
	s.caption:SetText((capFmt or "%s"):format(changes))

	for i, r in ipairs(s.rows) do
		local row = sum.rows[i]
		if row then
			r.label:SetText(row.label or "")
			r.old:SetText(row.oldStr or "")
			r.new:SetText(row.newStr or "")
		end
	end

	-- Buttons first: an overflow widens the dialog (up to 520).
	local applyTxt, cancelTxt = L.STAGE_APPLY or "Save & Apply", L.CANCEL or "Cancel"
	s.apply:SetText(applyTxt)
	s.cancel:SetText(cancelTxt)
	local labels = {
		{ textW = Measure(applyTxt), minW = 132 },
		{ textW = Measure(cancelTxt), minW = 90 },
	}
	local widths, _, needW = P.ButtonRow(labels, 416, 6)
	local width = 440
	if needW > 416 then
		width = min(520, needW + 24)
		widths = P.ButtonRow(labels, width - 24, 6)
	end
	local colW = width - 32

	-- Scope name: gold, single line, full-name tooltip only when truncated.
	local shown, truncated = P.Truncate(scope.name, "?", colW, Measure)
	s.scopeName:SetText("|cffFFD100" .. shown .. "|r")
	s.tip.full = truncated and tostring(scope.name) or nil

	f:SetWidth(width)
	f:SetHeight(Layout(s, sum, colW, width))

	s.apply:SetSize(widths[1], 22)
	s.cancel:SetSize(widths[2], 22)
	s.cancel:ClearAllPoints()
	s.cancel:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -12, 14)
	s.apply:ClearAllPoints()
	s.apply:SetPoint("RIGHT", s.cancel, "LEFT", -6, 0)

	f:ClearAllPoints()
	f:SetPoint("CENTER", Opener(), "CENTER", 0, 0)
	f:SetFrameStrata("FULLSCREEN_DIALOG")
	s.blocker:SetFrameLevel(max(0, f:GetFrameLevel() - 1))
	f:Show()
	f:Raise()
end

------------------------------------------------
-- §4.2 Leave-with-pending-edits prompt
------------------------------------------------
local leave
local LEAVE_W = 400

local function BuildLeave()
	local f = CommDKP:CreateForeverWindow("CommDKP_StageLeave", LEAVE_W, 160, L.STAGE_LEAVE_TITLE or "",
		{ style = "plaque", escape = false, floater = false, movable = false })
	f:SetFrameStrata("FULLSCREEN_DIALOG")
	f:SetToplevel(true)
	local s = { f = f }
	local blocker = MakeBlocker(s)

	s.pre = W.CreateText(f, "body", "", "LEFT")
	s.pre:SetWordWrap(true)
	s.name = W.CreateText(f, "body", "", "LEFT")
	s.name:SetWordWrap(false)
	s.post = W.CreateText(f, "body", "", "LEFT")
	s.post:SetWordWrap(true)

	s.tip = CreateFrame("Frame", nil, f)
	s.tip:EnableMouse(true)
	s.tip:SetScript("OnEnter", function(self)
		if self.full and GameTooltip then
			GameTooltip:SetOwner(self, "ANCHOR_TOP")
			GameTooltip:SetText(self.full)
			GameTooltip:Show()
		end
	end)
	s.tip:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)

	s.save = W.CreateButton(f, L.STAGE_SAVE or "Save", function() Dismiss(s, "onSave") end, { tone = "primary" })
	s.discard = W.CreateButton(f, L.STAGE_DISCARD or "Discard", function() Dismiss(s, "onDiscard") end, { tone = "caution" })
	s.keep = W.CreateButton(f, L.STAGE_KEEP or "Keep Editing", function() Dismiss(s, "onKeep") end)
	s.ring = CreateFrame("Frame", nil, f)
	s.ring:SetPoint("TOPLEFT", s.keep, "TOPLEFT", -2, 2)
	s.ring:SetPoint("BOTTOMRIGHT", s.keep, "BOTTOMRIGHT", 2, -2)
	s.ringEdges = CommDKP:CreatePixelBorder(s.ring, { Col("trim", 0.55) })

	if f.CloseButton then f.CloseButton:SetScript("OnClick", function() Dismiss(s, "onKeep") end) end
	-- Enter and Escape both mean Keep Editing (the safe default).
	AttachKeySink(s, blocker, function() Dismiss(s, "onKeep") end, function() Dismiss(s, "onKeep") end)
	return s
end

-- surface: "looting" | "dkp". Callbacks run after the prompt is hidden.
function SD:Leave(surface, count, name, onSave, onDiscard, onKeep)
	if not (W and CreateFrame and CommDKP.SettingsStaging) then return end
	leave = leave or BuildLeave()
	local s, f = leave, leave.f
	local isLoot = surface ~= "dkp"
	s.onSave, s.onDiscard, s.onKeep = onSave, onDiscard, onKeep
	s.dismissed = false

	local one = count == 1
	local preFmt
	if isLoot then preFmt = one and L.STAGE_LEAVE_PRE_LOOT_ONE or L.STAGE_LEAVE_PRE_LOOT
	else preFmt = one and L.STAGE_LEAVE_PRE_DKP_ONE or L.STAGE_LEAVE_PRE_DKP end
	preFmt = preFmt or ""
	local title = L.STAGE_LEAVE_TITLE or ""
	if f.SetTitle then f:SetTitle(title) end
	if f.TitleLabel then f.TitleLabel:SetText(title) end

	-- Buttons first: overflow widens the dialog to min(480, needW + 32).
	local txt = { L.STAGE_SAVE or "Save", L.STAGE_DISCARD or "Discard", L.STAGE_KEEP or "Keep Editing" }
	s.save:SetText(txt[1]); s.discard:SetText(txt[2]); s.keep:SetText(txt[3])
	local labels = {
		{ textW = Measure(txt[1]), minW = 90 },
		{ textW = Measure(txt[2]), minW = 90 },
		{ textW = Measure(txt[3]), minW = 110 },
	}
	local widths, _, needW = P.ButtonRow(labels, 368, 6)
	local width = LEAVE_W
	if needW > 368 then
		width = min(480, needW + 32)
		widths = P.ButtonRow(labels, width - 32, 6)
	end
	local colW = width - 32

	s.pre:SetWidth(colW)
	s.pre:SetText(preFmt:find("%%d") and preFmt:format(count) or preFmt)
	s.post:SetWidth(colW)
	s.post:SetText((one and L.STAGE_LEAVE_POST_ONE or L.STAGE_LEAVE_POST) or "")
	local shown, truncated = P.Truncate(name, "", colW, Measure)
	s.name:SetWidth(colW)
	s.name:SetText("|cffFFD100" .. shown .. "|r")
	s.tip.full = truncated and tostring(name) or nil

	f:SetWidth(width)
	s.pre:ClearAllPoints()
	s.pre:SetPoint("TOPLEFT", f, "TOPLEFT", 16, -(23 + 20))
	s.name:ClearAllPoints()
	s.name:SetPoint("TOPLEFT", s.pre, "BOTTOMLEFT", 0, -2)
	s.post:ClearAllPoints()
	s.post:SetPoint("TOPLEFT", s.name, "BOTTOMLEFT", 0, -2)
	s.tip:ClearAllPoints()
	s.tip:SetPoint("TOPLEFT", s.name, "TOPLEFT", 0, 0)
	s.tip:SetPoint("BOTTOMRIGHT", s.name, "BOTTOMRIGHT", 0, 0)
	local bodyH = s.pre:GetStringHeight() + 2 + s.name:GetStringHeight() + 2 + s.post:GetStringHeight()
	local H = 23 + 20 + bodyH + 18 + 22 + 12
	f:SetHeight(H)

	local x = 16
	for i, b in ipairs({ s.save, s.discard, s.keep }) do
		b:SetSize(widths[i], 22)
		b:ClearAllPoints()
		b:SetPoint("TOPLEFT", f, "TOPLEFT", x, -(H - 34))
		x = x + widths[i] + 6
	end

	f:ClearAllPoints()
	f:SetPoint("CENTER", Opener(), "CENTER", 0, 0)
	f:SetFrameStrata("FULLSCREEN_DIALOG")
	s.blocker:SetFrameLevel(max(0, f:GetFrameLevel() - 1))
	f:Show()
	f:Raise()
end

------------------------------------------------
-- §4.3 Unsaved pill
------------------------------------------------
local AMBER = { 240 / 255, 162 / 255, 59 / 255 }

function SD.CreatePill(parent)
	local pill = CreateFrame("Frame", nil, parent)
	pill:SetHeight(18)
	pill.fill = pill:CreateTexture(nil, "BACKGROUND")
	pill.fill:SetAllPoints()
	pill.fill:SetColorTexture(AMBER[1], AMBER[2], AMBER[3], 0.14)
	pill.edges = CommDKP:CreatePixelBorder(pill, { AMBER[1], AMBER[2], AMBER[3], 1 })
	pill.glyph = pill:CreateTexture(nil, "ARTWORK")
	pill.glyph:SetSize(10, 10)
	pill.glyph:SetPoint("LEFT", pill, "LEFT", 6, 0)
	W.SetGlyph(pill.glyph, "traydot")
	pill.glyph:SetVertexColor(AMBER[1], AMBER[2], AMBER[3], 1)
	pill.text = W.CreateText(pill, "GameFontHighlightSmall", "", "LEFT")
	pill.text:SetPoint("LEFT", pill, "LEFT", 20, 0)
	pill.text:SetWordWrap(false)
	function pill:SetCount(n)
		n = tonumber(n) or 0
		if n <= 0 then self:Hide(); return end
		self.text:SetText("|cffFFE3B0" .. (L.STAGE_PILL or "Unsaved changes (%d)"):format(n) .. "|r")
		local tw = (self.text.GetUnboundedStringWidth and self.text:GetUnboundedStringWidth()) or self.text:GetStringWidth() or 0
		self:SetWidth(24 + tw + 8)
		self:Show()
	end
	pill:Hide()
	return pill
end

------------------------------------------------
-- §4.4 Save / Discard styling
------------------------------------------------
local function SetTip(btn, text)
	btn.cdkpStageTip = text
	if btn.cdkpStageTipHooked then return end
	btn.cdkpStageTipHooked = true
	btn:HookScript("OnEnter", function(self)
		if self.cdkpStageTip and GameTooltip then
			GameTooltip:SetOwner(self, "ANCHOR_TOP")
			GameTooltip:SetText(self.cdkpStageTip)
			GameTooltip:Show()
		end
	end)
	btn:HookScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
end

local function EnsureRing(btn)
	if not btn.cdkpStageRing then
		local ring = CreateFrame("Frame", nil, btn)
		ring:SetPoint("TOPLEFT", btn, "TOPLEFT", -2, 2)
		ring:SetPoint("BOTTOMRIGHT", btn, "BOTTOMRIGHT", 2, -2)
		ring.edges = CommDKP:CreatePixelBorder(ring, { Col("trim", 0.55) })
		btn.cdkpStageRing = ring
	end
	return btn.cdkpStageRing
end

-- btn is the Save button; btn.Discard (optional) is its sibling Discard button.
function SD.StyleSave(btn, dirty, scopeName, surface)
	if not btn then return end
	local discard = btn.Discard
	if btn.SetMotionScriptsWhileDisabled then btn:SetMotionScriptsWhileDisabled(true) end
	if discard and discard.SetMotionScriptsWhileDisabled then discard:SetMotionScriptsWhileDisabled(true) end
	local ring = EnsureRing(btn)
	if dirty then
		W.StyleButton(btn, "primary")
		btn:Enable()
		ring:Show()
		local fmt = surface == "dkp" and L.STAGE_SAVE_TT_DKP or L.STAGE_SAVE_TT_LOOT
		SetTip(btn, (fmt or "%s"):format(tostring(scopeName or "")))
		if discard then
			discard:Enable()
			SetTip(discard, L.STAGE_DISCARD_TT)
		end
	else
		btn:Disable()
		ring:Hide()
		SetTip(btn, L.STAGE_SAVE_TT_CLEAN)
		if discard then
			discard:Disable()
			SetTip(discard, nil)
		end
	end
end

------------------------------------------------
-- §4.5 Broadcast gate (O-6)
------------------------------------------------
-- AD-69: unused on 1.2.x (CDKP-064 Option 1)
function SD.GateBroadcast(btn, dirty)
	if not btn then return end
	if btn.SetMotionScriptsWhileDisabled then btn:SetMotionScriptsWhileDisabled(true) end
	if btn.cdkpBcastOrigTip == nil then
		btn.cdkpBcastOrigTip = btn.tooltipText or btn.cdkpStageTip or false
	end
	if dirty then
		btn:Disable()
		SetTip(btn, L.STAGE_BCAST_DIRTY_TT)
	else
		btn:Enable()
		SetTip(btn, btn.cdkpBcastOrigTip or nil)
	end
end

------------------------------------------------
-- §4.7 Broadcast prompt: Save and Broadcast / Cancel (AD-69 §4, CDKP-064)
------------------------------------------------
-- AD-69 §4.6: "Save and Broadcast" can exceed the stock button width. The shared StaticPopupN button is widened on
-- show and restored on hide, so the width never leaks into the next popup.
local function PopupButton1(self)
	return self and (self.button1 or (self.GetButton1 and self:GetButton1())) or nil
end

local function FitButton1(self)
	local b = PopupButton1(self)
	local fs = b and b.GetFontString and b:GetFontString()
	if not (fs and b.SetWidth and b.GetWidth) then return end
	b.cdkpBcastW = b.cdkpBcastW or b:GetWidth()
	local need = (fs:GetStringWidth() or 0) + 24
	if need > (b:GetWidth() or 0) then b:SetWidth(need) end
end

local function RestoreButton1(self)
	local b = PopupButton1(self)
	if b and b.cdkpBcastW and b.SetWidth then
		b:SetWidth(b.cdkpBcastW)
		b.cdkpBcastW = nil
	end
end

-- AD-69 §4.1 (CDKP-064 Option 1). Builds the StaticPopup for a Broadcast button, or returns nil when the click must stop
-- (publish gate refused, or a staged value is invalid: the reason is already shown). Never discards edits.
-- prefixes: the SendData prefixes send() covers, e.g. { CommDKPMinBid = true }. send(): the raw Broadcast body (no gate).
function SD.BroadcastDialog(surface, cleanText, prefixes, send)
	if not CommDKP:CanPublishGuildSettings("broadcast") then return nil end      -- AD-68 §4.5
	local S = CommDKP.SettingsStaging
	local n = S and S:Count(surface, { flush = true }) or 0                       -- AD-69 §3.1: typed-only text counts
	local d = { timeout = 0, whileDead = true, hideOnEscape = true, preferredIndex = 3 }
	if n == 0 then                                                                -- BR-8: today's prompt, Yes forces the Broadcast
		d.text, d.button1, d.button2 = cleanText, L.YES or "Yes", L.NO or "No"
		d.OnAccept = function()
			if CommDKP:CanPublishGuildSettings("broadcast") then send() end          -- state may change while the popup is open
		end
		return d
	end
	if not S:Validate(surface) then return nil end                                -- AC-2d fail fast: reason shown, nothing sent
	local fmt = n == 1 and L.STAGE_BCAST_UNSAVED_ONE or L.STAGE_BCAST_UNSAVED
	d.text = (fmt or "You have %d unsaved changes. Save them and broadcast?"):format(n)
	d.button1 = L.STAGE_BCAST_SAVE_SEND or "Save and Broadcast"
	d.button2 = L.CANCEL or "Cancel"
	d.OnShow, d.OnHide = FitButton1, RestoreButton1                               -- §4.6
	d.OnAccept = function() SD.SaveAndBroadcast(surface, prefixes, send) end
	-- No OnCancel: Cancel, Escape and the close button save nothing, send nothing and keep the edits staged (BR-6).
	return d
end

-- AD-69 §4.3. Returns true when it saved (or had nothing to save) and broadcast.
function SD.SaveAndBroadcast(surface, prefixes, send)
	local S = CommDKP.SettingsStaging
	if not (S and CommDKP:CanManage("settings.edit")) then return false end
	if not CommDKP:CanPublishGuildSettings("broadcast") then return false end    -- prints the reason; edits stay staged
	if not S:Validate(surface) then return false end                               -- re-check: the boxes may have changed
	local ok, n = S:Commit(surface, { broadcast = { prefixes = prefixes, send = send } })
	if not ok then return false end                                                -- refused / rolled back: nothing sent
	if (n or 0) == 0 then send() end                                               -- nothing left to save: plain Broadcast
	return true
end

------------------------------------------------
-- §4.6 Card badges
------------------------------------------------
SD._badges = SD._badges or setmetatable({}, { __mode = "k" })

-- The VIEWED context decides: nil = Guild Mode; GM_CTX = { mode = "GM" }.
function SD.IsTeamView()
	local PRM = CommDKP.PRM
	local ctx = PRM and PRM.GetActiveContext and PRM:GetActiveContext()
	return (ctx ~= nil and ctx.mode ~= "GM") and true or false
end

function SD.SharedLabels()   -- label, tooltip
	if SD.IsTeamView() then return L.STAGE_BADGE_SHARED_TEAM, L.STAGE_BADGE_SHARED_TT_TEAM end
	return L.STAGE_BADGE_SHARED_GUILD, L.STAGE_BADGE_SHARED_TT_GUILD
end

function SD.PaintBadge(badge)
	if not (badge and badge.text) then return end
	local shared = badge.cdkpKind == "shared"
	local label, tt
	if shared then label, tt = SD.SharedLabels() else label, tt = L.STAGE_BADGE_PERSONAL, L.STAGE_BADGE_PERSONAL_TT end
	badge.text:SetText((shared and "|cffFFD100" or "|cffB9A789") .. (label or "") .. "|r")
	local tw = (badge.text.GetUnboundedStringWidth and badge.text:GetUnboundedStringWidth()) or badge.text:GetStringWidth() or 0
	local w = 20 + tw + 6
	if (badge.cdkpMinW or 0) > w then w = badge.cdkpMinW end
	badge:SetWidth(w)
	badge.cdkpTT = tt
end

function SD.RefreshBadges()
	for b in pairs(SD._badges) do SD.PaintBadge(b) end
end

function SD.CreateBadge(card, kind, opts)
	local header = card and card.Header
	if not header then return end
	local shared = kind == "shared"
	local badge = CreateFrame("Frame", nil, header)
	badge:SetHeight(16)
	badge:SetPoint("RIGHT", header, "RIGHT", -10, 0)
	badge:EnableMouse(true)
	badge.fill = badge:CreateTexture(nil, "BACKGROUND")
	badge.fill:SetAllPoints()
	if shared then
		badge.fill:SetColorTexture(217 / 255, 173 / 255, 51 / 255, 0.14)
		badge.edges = CommDKP:CreatePixelBorder(badge, { 217 / 255, 173 / 255, 51 / 255, 1 })
	else
		badge.fill:SetColorTexture(Col("bg1"))
		badge.edges = CommDKP:CreatePixelBorder(badge, { Col("line") })
	end
	badge.glyph = badge:CreateTexture(nil, "ARTWORK")
	badge.glyph:SetSize(11, 11)
	badge.glyph:SetPoint("LEFT", badge, "LEFT", 5, 0)
	W.SetGlyph(badge.glyph, shared and "banner" or "shield")
	if shared then badge.glyph:SetVertexColor(217 / 255, 173 / 255, 51 / 255, 1)
	else badge.glyph:SetVertexColor(185 / 255, 167 / 255, 137 / 255, 1) end
	badge.text = W.CreateText(badge, "GameFontHighlightSmall", "", "LEFT")
	badge.text:SetPoint("LEFT", badge, "LEFT", 20, 0)
	badge.text:SetWordWrap(false)
	badge.cdkpKind = shared and "shared" or "personal"
	badge.cdkpMinW = opts and opts.minW or nil
	SD._badges[badge] = true
	SD.PaintBadge(badge)
	badge:SetScript("OnShow", SD.PaintBadge)
	badge:SetScript("OnEnter", function(self)
		local tt = self.cdkpTT
		if tt and GameTooltip then
			GameTooltip:SetOwner(self, "ANCHOR_TOP")
			GameTooltip:SetText(tt, nil, nil, nil, nil, true)
			GameTooltip:Show()
		end
	end)
	badge:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
	local note = header.Note
	if note then
		note:ClearAllPoints()
		note:SetPoint("RIGHT", badge, "LEFT", -8, 0)
	end
	return badge
end
