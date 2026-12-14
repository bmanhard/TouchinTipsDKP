if select(2, ...).AbortLoadForMigration then return end
local _, core = ...;
local _G = _G;
local CommDKP = core.CommDKP;
local L = core.L;
local W = CommDKP.Widgets

local function RollsInvalid(rolls)
	if rolls.UsePerc then
		return rolls.min < 0 or rolls.max > 100 or rolls.min > rolls.max
	end
	return rolls.min > rolls.max and rolls.max ~= 0
end
CommDKP.RollsInvalid = RollsInvalid

function CommDKP:ToggleDKPModesWindow()
	if CommDKP:CanManage("settings.edit") then
		if not core.ModesWindow then
			core.ModesWindow =  CommDKP:DKPModesFrame_Create();

			-- Populate Tabs
			CommDKP:DKPModes_Main()
			CommDKP:DKPModes_Misc()
		end
	 	core.ModesWindow:SetShown(not core.ModesWindow:IsShown())
		if core.ModesWindow:IsShown() then CommDKP:FocusWindow(core.ModesWindow) end   -- UX §9.1.4: floater strata
		if core.BiddingWindow then core.BiddingWindow:SetFrameLevel(6) end
		if CommDKP.UIConfig then CommDKP.UIConfig:SetFrameLevel(2) end
	else
		CommDKP:Print(L["NOPERMISSION"])
	end
end

-- UX §11.3.3: shows pane i and checks only its tab. Clicking the active tab is a no-op (single pane, no collapse).
function CommDKP:DKPModes_SelectTab(i)
	local f = core.ModesWindow or _G["CommDKP_DKPModesFrame"]
	if not f or not f.Tabs then return end
	if f.selectedTab == i and f.Tabs[i].content:IsShown() then return end
	CommDKP:ShowTabPane(f, i)
	if f.HeaderText and f.Tabs[i].cdkpTitle then f.HeaderText:SetText(f.Tabs[i].cdkpTitle) end   -- §12.2.2 page header
end

-- AD-35.6 (BR-27.7): re-reads core.DB into an ALREADY BUILT DKP Modes window, shown or hidden (a hidden window is not
-- rebuilt on open, and its Roll boxes are written back to core.DB by OnHide/Broadcast). Never creates it (AC-27.12);
-- never changes the selected tab.
function CommDKP:RefreshModesWindow()
	local f = core.ModesWindow
	if not f then return false end
	local S = CommDKP.SettingsStaging
	if S then S:Rebase() end   -- AD-47 §5.2: repaint from the rebased working copy
	if f.DKPModesMain and f.DKPModesMain.RefreshFromDB then f.DKPModesMain.RefreshFromDB() end
	if f.DKPModesMisc and f.DKPModesMisc.RefreshFromDB then f.DKPModesMisc.RefreshFromDB() end
	return true
end

-- CDKP-036 (AD-42 §6.5): plain-text name of a Community Team context, for window captions.
function CommDKP:ContextTeamName(ctx)
	local team = ctx and CommDKP.PRM:ResolveTeam(ctx.teamId)
	local name = team and team.meta and team.meta.name
	name = name and W.StripEscapes(name)
	if not name or name == "" then return L["PRMTEAMFALLBACK"] or "Community Team" end
	return name
end

-- The isolation note shared by DKP Modes and the Options tab.
function CommDKP:SettingsScopeNote(ctx)
	return (L["SETTINGS_SCOPE_NOTE"] or "Settings for %s. Not shared with other teams."):format(CommDKP:ContextTeamName(ctx))
end

-- AD-42 §6.5: Community Teams only, a caption under the page header; the scroll region makes room for it.
local function PaintScopeNote(f, ctx)
	local prm = CommDKP.PRM:IsPRMContext(ctx) and true or false
	if prm then f.ScopeNote:SetText(W.SafeText(CommDKP:SettingsScopeNote(ctx))) end
	f.ScopeNote:SetShown(prm)
	if (f.cdkpNoteShown == true) == prm then return end
	f.cdkpNoteShown = prm
	f.ScrollFrame:SetPoint("TOPLEFT", f.Content, "TOPLEFT", 0, prm and -60 or -42)
end

function CommDKP:DKPModesFrame_Create()

	local f;

	-- UX §12.4.4 / AD-16.4: "window" chrome (PortraitFrameTemplate, NoPortrait NineSlice, no Inset well) on the
	-- shared chrome path, plaque fallback. Interior: page header + scroll region on f.Content (BR-9.4.4); Q9 short title.
	f = CommDKP.Widgets.CreateChromeFrame("CommDKP_DKPModesFrame", UIParent, "window", L["DKPMODES"], { titleInset = 16 })
	CommDKP.Widgets.LayoutContent(f)            -- f.Content (= f.ContentInset)

	local ActiveMode = core.DB.modes.mode;
	local ActiveCostType = core.DB.modes.costvalue;

	if not CommDKP:CanManage("settings.edit") then
		CommDKP:Print(L["NOPERMISSION"])
		return
	end

	f:SetClampedToScreen(true)
	f:SetClampRectInsets(0, 42, 0, 0)           -- UX §11.3.3: side-tab column on the right; no bottom tabs any more
	f:SetPoint("TOPLEFT", UIParent, "TOPLEFT", 300, -120);
	f:SetSize(490, 636);
	f:SetToplevel(true)
	f:SetFrameStrata("MEDIUM")                  -- real strata is assigned by CommDKP:FocusWindow (§9.1.4)
	f:SetMovable(true);
	f:EnableMouse(true);
	f:RegisterForDrag("LeftButton");
	f:SetScript("OnDragStart", function(self) CommDKP:FocusWindow(self); self:StartMoving() end);
	f:SetScript("OnDragStop", f.StopMovingOrSizing);
	f:SetScript("OnMouseDown", function(self)
		CommDKP:FocusWindow(self)
		if core.BiddingWindow then core.BiddingWindow:SetFrameLevel(6) end
		if CommDKP.UIConfig then CommDKP.UIConfig:SetFrameLevel(2) end
	end)
	tinsert(UISpecialFrames, f:GetName()); -- Sets frame to close on "Escape" (registered once)

	-- §12.4.4 pane area (466 wide): a template-free scroll region from below the 34 px page header to 34 px above the
	-- content bottom (the BroadcastSettings footer). Its 6 px rail sits in the pane's right lane (x 460..466).
	local inset = f.Content
	f.ScrollFrame = W.CreateScrollRegion(inset, { step = 40 })
	f.ScrollFrame:SetPoint("TOPLEFT",     inset, "TOPLEFT",     0, -42);
	f.ScrollFrame:SetPoint("BOTTOMRIGHT", inset, "BOTTOMRIGHT", 0, 34);
	f.ScrollFrame.ScrollBar:ClearAllPoints()
	f.ScrollFrame.ScrollBar:SetPoint("TOPRIGHT", f.ScrollFrame, "TOPRIGHT", 0, 0)
	f.ScrollFrame.ScrollBar:SetPoint("BOTTOMRIGHT", f.ScrollFrame, "BOTTOMRIGHT", 0, 0)
	f.ScrollFrame.ScrollBar:SetFrameLevel(f.ScrollFrame:GetFrameLevel() + 20)   -- above the cards in the pane

	-- §12.2.2 page header (34 px): the active pane title (Modes / Options). f.HeaderText is the alias DKPModes_SelectTab writes.
	f.Header = W.CreatePageHeader(inset, "Modes")
	f.Header:SetPoint("TOPLEFT", inset, "TOPLEFT", 0, 0)
	f.Header:SetPoint("TOPRIGHT", inset, "TOPRIGHT", 0, 0)
	f.Header:SetHeight(W.PAGE_HDR + 6)
	f.HeaderText = f.Header.Title

	-- UX §11.3.3: 2 right-edge icon side-tabs (supersede the §9 bottom tabs). No collapse toggle here.
	f.sideTabIcons = {
		{ "Interface\\Icons\\INV_Misc_Coin_02" },                                       -- Modes
		{ "Interface\\Icons\\INV_Gizmo_02", "Interface\\Icons\\Trade_Engineering" },  -- Options
	}
	f.onSideTabClick = function(i) CommDKP:DKPModes_SelectTab(i) end
	f.DKPModesMain, f.DKPModesMisc = CommDKP:SetTabs(f, 2, 466, 533, "Modes", L["OPTIONS"]);
	f:HookScript("OnShow", function() if not f.cdkpReshow then CommDKP:DKPModes_SelectTab(1) end end)   -- Modes selected on every open
	f:Hide()

	-- AD-47 §3.8: closing with pending edits asks first; a cancelled leave re-shows without jumping tabs.
	f:SetScript("OnHide", function(self)
		if self:IsShown() then return end   -- parent-only hide
		if self.cdkpLeaveOK then self.cdkpLeaveOK = nil; return end
		local S = CommDKP.SettingsStaging
		if S and not S:GuardLeave({ "looting" }, function() self.cdkpLeaveOK = true; self:Hide() end) then
			self.cdkpReshow = true; self:Show(); self.cdkpReshow = nil
		end
	end)
	CommDKP:RegisterFloater(f)   -- UX §10.1.3: after SetScript("OnHide"/"OnMouseDown") so the registry hooks survive

	-- CDKP-036 (AD-42 §6.3 / §6.5): the window names and is tinted by the active team; its boxes follow a team change.
	f.ScopeNote = W.CreateText(inset, "caption", nil, "LEFT", "textMuted")
	f.ScopeNote:SetPoint("TOPLEFT", inset, "TOPLEFT", 4, -44)
	f.ScopeNote:SetPoint("TOPRIGHT", inset, "TOPRIGHT", -4, -44)
	if f.ScopeNote.SetWordWrap then f.ScopeNote:SetWordWrap(false) end
	f.ScopeNote:Hide()
	W.BindWindowTeam(f, function() return CommDKP.PRM:GetActiveContext() end, {
		onPaint = PaintScopeNote,
		onCtxChange = function(_, _, new)
			CommDKP:RefreshModesWindow()
		end,
	})
	-- AD-47 §5.2: Save / Discard footer (right), unsaved pill (header). Broadcast sits at BOTTOMLEFT (DKPModesMain).
	local S, SD = CommDKP.SettingsStaging, CommDKP.SettingsDialogs
	if not (S and SD and CommDKP.CreateButton) then return f end   -- staging modules absent (headless stubs)
	local function BtnWidth(btn, min)
		local fs = btn.GetFontString and btn:GetFontString()
		local tw = fs and fs:GetStringWidth() or 0
		return math.max(min, tw + 24)
	end
	f.SaveButton = CommDKP:CreateButton("BOTTOMRIGHT", inset, "BOTTOMRIGHT", 0, 0, L["STAGE_SAVE_LOOT"])
	f.SaveButton:SetSize(BtnWidth(f.SaveButton, 176), W.H)
	f.DiscardButton = CommDKP:CreateButton("RIGHT", f.SaveButton, "LEFT", -6, 0, L["STAGE_DISCARD"])
	f.DiscardButton:SetSize(BtnWidth(f.DiscardButton, 74), W.H)
	W.StyleButton(f.DiscardButton, "normal")
	f.SaveButton.Discard = f.DiscardButton   -- SD.StyleSave finds the sibling here
	f.UnsavedPill = SD.CreatePill(f.Header)
	f.UnsavedPill:SetPoint("RIGHT", f.Header, "RIGHT", -12, 0)
	f.SaveButton:SetScript("OnClick", function()
		if not S:Validate("looting") then return end
		SD:Confirm("looting", function() S:Commit("looting") end)
	end)
	f.DiscardButton:SetScript("OnClick", function() S:Discard("looting") end)
	S:RegisterFlusher("looting", function()
		if f.DKPModesMain and f.DKPModesMain.FlushBoxes then f.DKPModesMain.FlushBoxes() end
	end)
	S:OnUIChange(function()
		local n = S:Count("looting")
		f.UnsavedPill:SetCount(n)
		SD.StyleSave(f.SaveButton, n > 0, S:Scope().name, "looting")
	end)
	SD.StyleSave(f.SaveButton, false, "", "looting")

	return f;
end
