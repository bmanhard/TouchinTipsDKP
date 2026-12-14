if select(2, ...).AbortLoadForMigration then return end
local _, core = ...;
local _G = _G;
local CommDKP = core.CommDKP;
local L = core.L;
local W = CommDKP.Widgets
local SD = CommDKP.SettingsDialogs

-- AD-47 §5.1: handler reads/writes target the staged working copies; saved values change only on confirmed Save.
local S = CommDKP.SettingsStaging
local function M() return S:Working("modes") end
local function B() return S:Working("DKPBonus") end

-- UX §12.4.4 Misc pane: 4 cards (456 wide, the pane's right 10 px lane holds the rail), checkboxes in 2 columns.
local CARD_W, COL2_X = 456, 233
local function PlaceCheck(cb, card, col, row)
	cb:SetPoint("TOPLEFT", card.Body, "TOPLEFT", col == 2 and COL2_X or W.PAD, -12 - (row - 1) * 24)
end

local STANDBY_TT_TEAM = "After a boss is killed, announce to the raid that players on standby can opt in by whispering you !standby or !standby First Last. Opt in stays open for two minutes. The standby list is cleared after each boss kill, before the announcement."

-- D-38.15 (BR-38.90): read when a control is drawn; never writes stored values.
local function ViewingTeam()
	return CommDKP.PRM and CommDKP.PRM:IsPRMContext(CommDKP.PRM:GetActiveContext())
end

function CommDKP:DKPModes_Misc()
    local f = core.ModesWindow.DKPModesMisc;

    f.AutoAwardContainer = W.CreateCard(f, L["CARDAUTOAWARD"], CARD_W, 64)
    f.AutoAwardContainer:SetPoint("TOPLEFT", f, "TOPLEFT", 0, 0)

	    -- AutoAward DKP Checkbox
		f.AutoAwardContainer.AutoAward = W.CreateCheckbox(f.AutoAwardContainer.Body, nil, L["AUTOAWARD"]);
		f.AutoAwardContainer.AutoAward:SetChecked(core.DB.modes.AutoAward)
		PlaceCheck(f.AutoAwardContainer.AutoAward, f.AutoAwardContainer, 1, 1)
		f.AutoAwardContainer.AutoAward:SetScript("OnClick", function(self)
			M().AutoAward = self:GetChecked();
			if self:GetChecked() == false then
				f.AutoAwardContainer.IncStandby:SetChecked(false)
				B().AutoIncStandby = false;
			end
			PlaySound(808);
		end)
		f.AutoAwardContainer.AutoAward:SetScript("OnEnter", function(self)
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
			GameTooltip:SetText(L["AUTOAWARD"], 0.25, 0.75, 0.90, 1, true);
			GameTooltip:AddLine(L["AUTOAWARDTTDESC"], 1.0, 1.0, 1.0, true);
			GameTooltip:Show();
		end)
		f.AutoAwardContainer.AutoAward:SetScript("OnLeave", function(self)
			GameTooltip:Hide()
		end)

		-- Include Standby Checkbox
		f.AutoAwardContainer.IncStandby = W.CreateCheckbox(f.AutoAwardContainer.Body, nil, L["INCLUDESTANDBY"]);
		f.AutoAwardContainer.IncStandby:SetChecked(core.DB.DKPBonus.AutoIncStandby)
		PlaceCheck(f.AutoAwardContainer.IncStandby, f.AutoAwardContainer, 2, 1)
		f.AutoAwardContainer.IncStandby:SetScript("OnClick", function(self)
			B().AutoIncStandby = self:GetChecked();
			if self:GetChecked() == true then
				f.AutoAwardContainer.AutoAward:SetChecked(true)
				M().AutoAward = true;
			end
			PlaySound(808);
		end)
		f.AutoAwardContainer.IncStandby:SetScript("OnEnter", function(self)
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
			GameTooltip:SetText(L["INCLUDESTANDBY"], 0.25, 0.75, 0.90, 1, true);
			GameTooltip:AddLine(L["INCLUDESBYTTDESC"], 1.0, 1.0, 1.0, true);
			GameTooltip:AddLine(L["INCLUDESBYTTWARN"], 1.0, 0, 0, true);
			GameTooltip:Show();
		end)
		f.AutoAwardContainer.IncStandby:SetScript("OnLeave", function(self)
			GameTooltip:Hide()
		end)

	-- Announce Highest Bidder Container
	f.AnnounceBidContainer = W.CreateCard(f, L["CARDANNOUNCE"], CARD_W, 88)
    f.AnnounceBidContainer:SetPoint("TOPLEFT", f.AutoAwardContainer, "BOTTOMLEFT", 0, -8)

		-- Announce Highest Bid
		f.AnnounceBidContainer.AnnounceBid = W.CreateCheckbox(f.AnnounceBidContainer.Body, nil, L["ANNOUNCEBID"]);
		f.AnnounceBidContainer.AnnounceBid:SetChecked(core.DB.modes.AnnounceBid)
		PlaceCheck(f.AnnounceBidContainer.AnnounceBid, f.AnnounceBidContainer, 1, 1)
		f.AnnounceBidContainer.AnnounceBid:SetScript("OnClick", function(self)
			M().AnnounceBid = self:GetChecked();
			if self:GetChecked() == false then
				f.AnnounceBidContainer.AnnounceBidName:SetChecked(false)
				M().AnnounceBidName = false;
			end
			PlaySound(808);
		end)
		f.AnnounceBidContainer.AnnounceBid:SetScript("OnEnter", function(self)
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
			GameTooltip:SetText(L["ANNOUNCEBID"], 0.25, 0.75, 0.90, 1, true);
			GameTooltip:AddLine(L["ANNOUNCEBIDTTDESC"], 1.0, 1.0, 1.0, true);
			GameTooltip:Show();
		end)
		f.AnnounceBidContainer.AnnounceBid:SetScript("OnLeave", function(self)
			GameTooltip:Hide()
		end)

		-- Include Name Announce Highest Bid
		f.AnnounceBidContainer.AnnounceBidName = W.CreateCheckbox(f.AnnounceBidContainer.Body, nil, L["INCLUDENAME"]);
		f.AnnounceBidContainer.AnnounceBidName:SetChecked(core.DB.modes.AnnounceBidName)
		PlaceCheck(f.AnnounceBidContainer.AnnounceBidName, f.AnnounceBidContainer, 2, 1)
		f.AnnounceBidContainer.AnnounceBidName:SetScript("OnClick", function(self)
			M().AnnounceBidName = self:GetChecked();
			if self:GetChecked() == true then
				f.AnnounceBidContainer.AnnounceBid:SetChecked(true)
				M().AnnounceBid = true;
			end
			PlaySound(808);
		end)
		f.AnnounceBidContainer.AnnounceBidName:SetScript("OnEnter", function(self)
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
			GameTooltip:SetText(L["INCLUDENAME"], 0.25, 0.75, 0.90, 1, true);
			GameTooltip:AddLine(L["INCLUDENAMETTDESC"], 1.0, 1.0, 1.0, true);
			GameTooltip:Show();
		end)
		f.AnnounceBidContainer.AnnounceBidName:SetScript("OnLeave", function(self)
			GameTooltip:Hide()
		end)

		-- Use Raid Warning for Announcements
		f.AnnounceBidContainer.AnnounceRaidWarning = W.CreateCheckbox(f.AnnounceBidContainer.Body, nil, L["ANNOUNCEINRAIDWARNING"]);  -- Translate/Localize
		f.AnnounceBidContainer.AnnounceRaidWarning:SetChecked(core.DB.modes.AnnounceRaidWarning)
		PlaceCheck(f.AnnounceBidContainer.AnnounceRaidWarning, f.AnnounceBidContainer, 1, 2)
		f.AnnounceBidContainer.AnnounceRaidWarning:SetScript("OnClick", function(self)
			M().AnnounceRaidWarning = self:GetChecked();
			PlaySound(808);
		end)
		f.AnnounceBidContainer.AnnounceRaidWarning:SetScript("OnEnter", function(self)
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
			GameTooltip:SetText(L["ANNOUNCEINRAIDWARNING"], 0.25, 0.75, 0.90, 1, true);
			GameTooltip:AddLine(L["ANNOUNCEINRAIDWARNINGDESC"], 1.0, 1.0, 1.0, true);
			GameTooltip:Show();
		end)
		f.AnnounceBidContainer.AnnounceRaidWarning:SetScript("OnLeave", function(self)
			GameTooltip:Hide()
		end)

		-- Decline lower bids
		f.AnnounceBidContainer.DeclineLowerBids = W.CreateCheckbox(f.AnnounceBidContainer.Body, nil, L["DECLINELOWBIDS"]);
		f.AnnounceBidContainer.DeclineLowerBids:SetChecked(core.DB.modes.DeclineLowerBids)
		PlaceCheck(f.AnnounceBidContainer.DeclineLowerBids, f.AnnounceBidContainer, 2, 2)
		f.AnnounceBidContainer.DeclineLowerBids:SetScript("OnClick", function(self)
			M().DeclineLowerBids = self:GetChecked();
		end)
		f.AnnounceBidContainer.DeclineLowerBids:SetScript("OnEnter", function(self)
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
			GameTooltip:SetText(L["DECLINELOWBIDS"], 0.25, 0.75, 0.90, 1, true);
			GameTooltip:AddLine(L["DECLINELOWBIDSTTDESC"], 1.0, 1.0, 1.0, true);
			GameTooltip:Show();
		end)
		f.AnnounceBidContainer.DeclineLowerBids:SetScript("OnLeave", function(self)
			GameTooltip:Hide()
		end)

	--Misc Options Container
	f.MiscContainer = W.CreateCard(f, L["CARDMISC"], CARD_W, 88)
    f.MiscContainer:SetPoint("TOPLEFT", f.AnnounceBidContainer, "BOTTOMLEFT", 0, -8)

		-- Standby On Boss Kill Checkbox
		f.MiscContainer.Standby = W.CreateCheckbox(f.MiscContainer.Body, nil, L["STANDBYOPTIN"]);
		f.MiscContainer.Standby:SetChecked(core.DB.modes.StandbyOptIn)
		PlaceCheck(f.MiscContainer.Standby, f.MiscContainer, 1, 1)
		f.MiscContainer.Standby:SetScript("OnClick", function(self)
			M().StandbyOptIn = self:GetChecked();
			PlaySound(808);
		end)
		f.MiscContainer.Standby:SetScript("OnEnter", function(self)
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
			GameTooltip:SetText(L["STANDBYOPTIN"], 0.25, 0.75, 0.90, 1, true);
			local team = ViewingTeam()
			GameTooltip:AddLine(team and (L["STANDBYOPTINTTDESC_TEAM"] or STANDBY_TT_TEAM) or L["STANDBYOPTINTTDESC"], 1.0, 1.0, 1.0, true);
			GameTooltip:AddLine(L["STANDBYOPTINTTWARN"], 1.0, 0, 0, true);
			GameTooltip:Show();
		end)
		f.MiscContainer.Standby:SetScript("OnLeave", function(self)
			GameTooltip:Hide()
		end)

		-- Announce Award to Guild
		f.MiscContainer.AnnounceAward = W.CreateCheckbox(f.MiscContainer.Body, nil, L["ANNOUNCEAWARD"]);
		f.MiscContainer.AnnounceAward:SetChecked(core.DB.modes.AnnounceAward)
		PlaceCheck(f.MiscContainer.AnnounceAward, f.MiscContainer, 2, 1)
		f.MiscContainer.AnnounceAward:SetShown(not ViewingTeam())   -- hidden for a team; its grid cell stays empty (R-4)
		f.MiscContainer.AnnounceAward:SetScript("OnClick", function(self)
			M().AnnounceAward = self:GetChecked();
			PlaySound(808);
		end)
		f.MiscContainer.AnnounceAward:SetScript("OnEnter", function(self)
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
			GameTooltip:SetText(L["ANNOUNCEAWARD"], 0.25, 0.75, 0.90, 1, true);
			GameTooltip:AddLine(L["ANNOUNCEAWARDTTDESC"], 1.0, 1.0, 1.0, true);
			GameTooltip:Show();
		end)
		f.MiscContainer.AnnounceAward:SetScript("OnLeave", function(self)
			GameTooltip:Hide()
		end)

		-- Broadcast Bid Table to Raid
		f.MiscContainer.BroadcastBids = W.CreateCheckbox(f.MiscContainer.Body, nil, L["BROADCASTBIDS"]);
		f.MiscContainer.BroadcastBids:SetChecked(core.DB.modes.BroadcastBids)
		PlaceCheck(f.MiscContainer.BroadcastBids, f.MiscContainer, 1, 2)
		f.MiscContainer.BroadcastBids:SetScript("OnClick", function(self)
			M().BroadcastBids = self:GetChecked();
			PlaySound(808);
		end)
		f.MiscContainer.BroadcastBids:SetScript("OnEnter", function(self)
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
			GameTooltip:SetText(L["BROADCASTBIDS"], 0.25, 0.75, 0.90, 1, true);
			GameTooltip:AddLine(L["BROADCASTBIDSTTDESC"], 1.0, 1.0, 1.0, true);
			GameTooltip:Show();
		end)
		f.MiscContainer.BroadcastBids:SetScript("OnLeave", function(self)
			GameTooltip:Hide()
		end)

		-- Log Bids/Rolls
		f.MiscContainer.StoreBids = W.CreateCheckbox(f.MiscContainer.Body, nil, L["LOGBIDS"]);
		f.MiscContainer.StoreBids:SetChecked(core.DB.modes.StoreBids)
		PlaceCheck(f.MiscContainer.StoreBids, f.MiscContainer, 2, 2)
		f.MiscContainer.StoreBids:SetScript("OnClick", function(self)
			M().StoreBids = self:GetChecked();
			PlaySound(808);
		end)
		f.MiscContainer.StoreBids:SetScript("OnEnter", function(self)
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
			GameTooltip:SetText(L["LOGBIDS"], 0.25, 0.75, 0.90, 1, true);
			GameTooltip:AddLine(L["LOGBIDSTTDESC"], 1.0, 1.0, 1.0, true);
			GameTooltip:Show();
		end)
		f.MiscContainer.StoreBids:SetScript("OnLeave", function(self)
			GameTooltip:Hide()
		end)

	--DKP Award Options Container
	f.DKPAwardContainer = W.CreateCard(f, L["CARDAWARDELIG"], CARD_W, 64)
    f.DKPAwardContainer:SetPoint("TOPLEFT", f.MiscContainer, "BOTTOMLEFT", 0, -8)

    	-- Online Only Checkbox
	    if core.DB.modes.OnlineOnly == nil then core.DB.modes.OnlineOnly = false end -- AD-47 normalize
		f.DKPAwardContainer.OnlineOnly = W.CreateCheckbox(f.DKPAwardContainer.Body, nil, L["ONLINEONLY"]);
		f.DKPAwardContainer.OnlineOnly:SetChecked(core.DB.modes.OnlineOnly)
		PlaceCheck(f.DKPAwardContainer.OnlineOnly, f.DKPAwardContainer, 1, 1)
		f.DKPAwardContainer.OnlineOnly:SetScript("OnClick", function(self)
			M().OnlineOnly = self:GetChecked();
			PlaySound(808);
		end)
		f.DKPAwardContainer.OnlineOnly:SetScript("OnEnter", function(self)
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
			GameTooltip:SetText(L["ONLINEONLY"], 0.25, 0.75, 0.90, 1, true);
			GameTooltip:AddLine(L["ONLINEONLYTTDESC"], 1.0, 1.0, 1.0, true);
			GameTooltip:Show();
		end)
		f.DKPAwardContainer.OnlineOnly:SetScript("OnLeave", function(self)
			GameTooltip:Hide()
		end)

		-- Same Zone Only Checkbox
	    if core.DB.modes.SameZoneOnly == nil then core.DB.modes.SameZoneOnly = false end -- AD-47 normalize
		f.DKPAwardContainer.SameZoneOnly = W.CreateCheckbox(f.DKPAwardContainer.Body, nil, L["INZONEONLY"]);
		f.DKPAwardContainer.SameZoneOnly:SetChecked(core.DB.modes.SameZoneOnly)
		PlaceCheck(f.DKPAwardContainer.SameZoneOnly, f.DKPAwardContainer, 2, 1)
		f.DKPAwardContainer.SameZoneOnly:SetScript("OnClick", function(self)
			M().SameZoneOnly = self:GetChecked();
			PlaySound(808);
		end)
		f.DKPAwardContainer.SameZoneOnly:SetScript("OnEnter", function(self)
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
			GameTooltip:SetText(L["INZONEONLY"], 0.25, 0.75, 0.90, 1, true);
			GameTooltip:AddLine(L["INZONEONLYTTDESC"], 1.0, 1.0, 1.0, true);
			GameTooltip:Show();
		end)
		f.DKPAwardContainer.SameZoneOnly:SetScript("OnLeave", function(self)
			GameTooltip:Hide()
		end)

	-- CDKP-044 (AD-48 §6.3, UX §3, U-6): Loot Announcements card (Shared). nil keys read as OFF / EPIC (no migration).
	local DD = CommDKP.DD
	local QUALITY_ROWS = {
		{ value = "EPIC", key = "MODES_QUALITY_EPIC", color = "|cffC77BFF" },
		{ value = "RARE", key = "MODES_QUALITY_RARE", color = "|cff3D9BFF" },
		{ value = "ALL",  key = "MODES_QUALITY_ALL",  color = "|cffFFFFFF" },
	}
	local function QualityText(value, withDefault)
		for _, r in ipairs(QUALITY_ROWS) do
			if r.value == value then
				local t = r.color .. (L[r.key] or r.value) .. "|r"
				if withDefault and value == "EPIC" then t = t .. " " .. (L["MODES_DEFAULT_TAG"] or "(Default)") end
				return t
			end
		end
		return QualityText("EPIC", true)
	end

	f.LootAnnounceCard = W.CreateCard(f, L["MODES_ANNOUNCE_CARD"], CARD_W, 268, { name = "CommDKPLootAnnounceCard" })
	local ac = f.LootAnnounceCard
	ac:SetPoint("TOPLEFT", f.DKPAwardContainer, "BOTTOMLEFT", 0, -8)
	if SD and SD.CreateBadge then SD.CreateBadge(ac, "shared") end

	ac.Rail = ac:CreateTexture(nil, "OVERLAY")                        -- O-10: 3 px amber dirty rail
	ac.Rail:SetColorTexture(240 / 255, 162 / 255, 59 / 255, 1)
	ac.Rail:SetWidth(3)
	ac.Rail:SetPoint("TOPLEFT", ac, "TOPLEFT", 0, 0)
	ac.Rail:SetPoint("BOTTOMLEFT", ac, "BOTTOMLEFT", 0, 0)
	ac.Rail:Hide()

	if core.DB.modes.AnnounceLoot == nil then core.DB.modes.AnnounceLoot = false end            -- AD-47 normalize
	if core.DB.modes.AnnounceQuality == nil then core.DB.modes.AnnounceQuality = "EPIC" end     -- AD-47 normalize

	ac.AnnounceLoot = W.CreateCheckbox(ac.Body, nil, L["MODES_ANNOUNCE_CHECK"])
	ac.AnnounceLoot:SetChecked(core.DB.modes.AnnounceLoot == true)
	PlaceCheck(ac.AnnounceLoot, ac, 1, 1)
	ac.DefaultNote = W.CreateText(ac.Body, "caption", L["MODES_ANNOUNCE_DEFAULT"], "RIGHT", "textMuted")
	ac.DefaultNote:SetPoint("TOPRIGHT", ac.Body, "TOPRIGHT", -W.PAD, -16)
	ac.Micro = W.CreateText(ac.Body, "caption", L["MODES_ANNOUNCE_MICRO"], "LEFT", "textMuted")   -- multi-line caption
	if ac.Micro.SetWordWrap then ac.Micro:SetWordWrap(true) end
	ac.Micro:SetPoint("TOPLEFT", ac.Body, "TOPLEFT", 40, -36)
	ac.Micro:SetWidth(380)
	ac.QualityLabel = W.CreateText(ac.Body, "body", L["MODES_QUALITY_LABEL"], "LEFT", "text")
	ac.QualityLabel:SetPoint("TOPLEFT", ac.Body, "TOPLEFT", W.PAD, -124)

	ac.Quality = DD:Create_UIDropDownMenu("CommDKPLootAnnounceQuality", ac.Body)
	ac.Quality:SetPoint("TOPLEFT", ac.Body, "TOPLEFT", W.PAD, -144)
	DD:UIDropDownMenu_SetWidth(ac.Quality, 190)
	DD:UIDropDownMenu_Initialize(ac.Quality, function()
		for _, r in ipairs(QUALITY_ROWS) do
			local info = DD:UIDropDownMenu_CreateInfo()
			info.text = QualityText(r.value, true)
			info.value = r.value
			info.checked = ((M().AnnounceQuality or "EPIC") == r.value)
			info.isNotRadio = false
			info.func = function(b)
				M().AnnounceQuality = b and b.value or r.value
				DD:UIDropDownMenu_SetText(ac.Quality, QualityText(M().AnnounceQuality, true))
				S:Changed("looting")
			end
			DD:UIDropDownMenu_AddButton(info)
		end
	end)
	DD:UIDropDownMenu_SetText(ac.Quality, QualityText(core.DB.modes.AnnounceQuality, true))

	-- Read-only (S:View): never starts a staging session at build time (M() would).
	local function PaintAnnounce()
		local on = (S:View("modes") or {}).AnnounceLoot == true
		if ac.Quality.SetEnabled then ac.Quality:SetEnabled(on) end
		ac.QualityLabel:SetAlpha(on and 1 or 0.5)
	end
	local function PaintRail()
		local dirty = false
		for _, row in ipairs(S:Diff("looting") or {}) do
			local path = row.path or row[1]
			if path == "modes.AnnounceLoot" or path == "modes.AnnounceQuality" then dirty = true; break end
		end
		ac.Rail:SetShown(dirty)
	end
	ac.PaintAnnounce, ac.PaintRail = PaintAnnounce, PaintRail

	ac.AnnounceLoot:SetScript("OnClick", function(self)
		M().AnnounceLoot = self:GetChecked() == true
		PaintAnnounce()
		PlaySound(808)
	end)
	ac.AnnounceLoot:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
		GameTooltip:SetText(L["MODES_ANNOUNCE_CHECK"], 0.25, 0.75, 0.90, 1, true)
		GameTooltip:AddLine(L["MODES_ANNOUNCE_TT"], 1.0, 1.0, 1.0, true)
		GameTooltip:Show()
	end)
	ac.AnnounceLoot:SetScript("OnLeave", function() GameTooltip:Hide() end)
	ac.Quality:HookScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
		GameTooltip:SetText(L["MODES_QUALITY_LABEL"], 0.25, 0.75, 0.90, 1, true)
		GameTooltip:AddLine(L["MODES_QUALITY_TT"], 1.0, 1.0, 1.0, true)
		GameTooltip:Show()
	end)
	ac.Quality:HookScript("OnLeave", function() GameTooltip:Hide() end)
	PaintAnnounce()
	S:OnUIChange(function() PaintRail() end)

	-- AD-47 §5.1 WireStaging: every staged checkbox notifies the looting surface after its own OnClick.
	for _, cb in ipairs({
		f.AutoAwardContainer.AutoAward, f.AutoAwardContainer.IncStandby,
		f.AnnounceBidContainer.AnnounceBid, f.AnnounceBidContainer.AnnounceBidName,
		f.AnnounceBidContainer.AnnounceRaidWarning, f.AnnounceBidContainer.DeclineLowerBids,
		f.MiscContainer.Standby, f.MiscContainer.AnnounceAward, f.MiscContainer.BroadcastBids, f.MiscContainer.StoreBids,
		f.DKPAwardContainer.OnlineOnly, f.DKPAwardContainer.SameZoneOnly, f.LootAnnounceCard.AnnounceLoot,
	}) do
		cb:HookScript("OnClick", function() S:Changed("looting") end)
	end

	-- Pane height = the 4 cards + 3 gaps (328) + gap 8 + Loot Announcements card 268 + 90 px bottom padding so the
	-- quality dropdown can expand (AD-48 binding #5) = 694.
	f:SetHeight(328 + 8 + 268 + 90)

	-- AD-35.6 (BR-27.7, G-27.10): read-only refresh. SetChecked from stored values only: no OnClick, no core.DB write
	-- (the build-time OnlineOnly/SameZoneOnly nil -> false defaults are NOT repeated here; AC-27.11).
	function f.RefreshFromDB()
		local m, b = S:View("modes") or {}, S:View("DKPBonus") or {}
		local function chk(cb, v) if cb then cb:SetChecked(v == true) end end
		chk(f.AutoAwardContainer.AutoAward, m.AutoAward)
		chk(f.AutoAwardContainer.IncStandby, b.AutoIncStandby)
		chk(f.AnnounceBidContainer.AnnounceBid, m.AnnounceBid)
		chk(f.AnnounceBidContainer.AnnounceBidName, m.AnnounceBidName)
		chk(f.AnnounceBidContainer.AnnounceRaidWarning, m.AnnounceRaidWarning)
		chk(f.AnnounceBidContainer.DeclineLowerBids, m.DeclineLowerBids)
		chk(f.MiscContainer.Standby, m.StandbyOptIn)
		chk(f.MiscContainer.AnnounceAward, m.AnnounceAward)
		f.MiscContainer.AnnounceAward:SetShown(not ViewingTeam())
		chk(f.MiscContainer.BroadcastBids, m.BroadcastBids)
		chk(f.MiscContainer.StoreBids, m.StoreBids)
		chk(f.DKPAwardContainer.OnlineOnly, m.OnlineOnly)
		chk(f.DKPAwardContainer.SameZoneOnly, m.SameZoneOnly)
		local lac = f.LootAnnounceCard
		if lac.AnnounceLoot then lac.AnnounceLoot:SetChecked(m.AnnounceLoot == true) end
		DD:UIDropDownMenu_SetText(lac.Quality, QualityText(m.AnnounceQuality or "EPIC", true))
		lac.PaintAnnounce()
		lac.PaintRail()
	end
end
