if select(2, ...).AbortLoadForMigration then return end
local _, core = ...;
local _G = _G;
local CommDKP = core.CommDKP;
local L = core.L;
local W = CommDKP.Widgets
local DD = CommDKP.DD

-- UX §12.3.5 geometry (548 px pane; 14 px lane on the right for the scroll rail)
local OPT_CARD_W = 534
local OPT_COL2 = 264
local OPT_SLIDER_W, OPT_SLIDER_X, OPT_SLIDER_GAP = 200, 34, 60
local OPT_BTN_W = math.floor((OPT_CARD_W - 6 - 2 * W.PAD - 2 * W.GUT) / 3)
local LibDD = LibStub:GetLibrary("LibUIDropDownMenu-4.0");
local moveTimerToggle = 0;

local function PlaceSlider(slider, body)
  W.StyleSlider(slider)
  slider:SetWidth(OPT_SLIDER_W)
  slider:SetParent(body)
end

local function ApplyPersonal()
  local ui = CommDKP:GetMainWindow(); if ui then ui:SetScale(core.DB.defaults.CommDKPScaleSize) end
  CommDKP:DKPTable_Update()
end

local function CreatePersonalSlider(tab4, body, globalSuffix, key, labelText, minV, maxV, step, lowText, highText, ttText, ttDesc, ttWarn, onChanged)
  local slider = CreateFrame("SLIDER", "$parent" .. globalSuffix, tab4, "TouchinTipsDKPOptionsSliderTemplate")
  PlaceSlider(slider, body)
  slider:SetMinMaxValues(minV, maxV)
  slider:SetValue(tonumber(core.DB.defaults[key]) or minV)
  slider:SetValueStep(step)
  slider:SetObeyStepOnDrag(true)
  slider.tooltipText = ttText
  slider.tooltipRequirement = ttDesc
  slider.tooltipWarning = ttWarn
  local low = getglobal(slider:GetName() .. "Low")
  local high = getglobal(slider:GetName() .. "High")
  if low then low:SetText(lowText) end
  if high then high:SetText(highText) end

  local header = W.CreateText(body, "label", nil, "CENTER")
  header:SetPoint("BOTTOM", slider, "TOP", 0, 3)
  header:SetText(labelText)

  local box = CreateFrame("EditBox", nil, body, "BackdropTemplate")
  box:SetAutoFocus(false)
  box:SetMultiLine(false)
  box:SetSize(54, W.H)
  box:SetMaxLetters(5)
  box:SetTextColor(1, 1, 1, 1)
  box:SetTextInsets(10, 10, 5, 5)
  box:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
  box:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
  box:SetScript("OnEditFocusLost", function(self)
    local v = tonumber(self:GetNumber())
    if v then slider:SetValue(v) end
    ApplyPersonal()
  end)
  box:SetPoint("TOP", slider, "BOTTOM", 0, -3)
  W.StyleEditBox(box, { numeric = true, align = "CENTER" })
  box:SetText(slider:GetValue())

  slider:SetScript("OnValueChanged", function(self, value)
    local v = self:GetValue()
    box:SetText(v)
    core.DB.defaults[key] = v
    if onChanged then onChanged(v) end
  end)
  slider:HookScript("OnMouseUp", function() ApplyPersonal() end)

  return slider, box, header
end

-- Safe context update: toggles officer sync buttons and re-stacks the two cards.
function CommDKP:ApplyOptionsContext()
  local tab4 = CommDKP.ConfigTab4
  if not (tab4 and tab4.cdkpRestack) then return end
  if core.UISuppressed then
    if CommDKP.PRM and CommDKP.PRM.MarkDirty then CommDKP.PRM:MarkDirty("RefreshOptionsUI") end
    return
  end

  local isOfficer = (core.IsOfficer == true) or (CommDKP.CanManage and CommDKP:CanManage("settings.edit") == true) or false
  if tab4.BroadcastTables then tab4.BroadcastTables:SetShown(isOfficer) end
  if tab4.ValidateTables then tab4.ValidateTables:SetShown(isOfficer) end

  tab4.cdkpRestack()

  local menu = CommDKP.UIConfig and CommDKP.UIConfig.TabMenu
  if menu and menu.ScrollFrame then
    menu.ScrollFrame:SetPoint("BOTTOMRIGHT", menu, "BOTTOMRIGHT", 0, 0)
    if menu.selectedTab == 4 and menu.ScrollFrame.UpdateRail then
      menu.ScrollFrame:UpdateRail()
    end
  end
end

-- Safe UI refresh called from comm/Sync/SettingsStaging/init; never indexes removed editable cards.
function CommDKP:RefreshOptionsUI()
  if CommDKP.ApplyOptionsContext then CommDKP:ApplyOptionsContext() end
  if CommDKP.RefreshPriceTable then CommDKP:RefreshPriceTable() end
  if CommDKP.ConfigTab2 and CommDKP.ConfigTab2.decayDKP then
    CommDKP.ConfigTab2.decayDKP:SetNumber(20)
  end
end

function CommDKP:Options()
  local tab4 = CommDKP.ConfigTab4
  tab4.default = {}
  CommDKP:CheckOfficer()

  local INNER_W = OPT_CARD_W - 6 - 2 * W.PAD

  ---------------------------------------
  -- Card 1: Touchin Tips Locked Rules (Forever-styled read-only card)
  ---------------------------------------
  local rulesCard = W.CreateCard(tab4, "Touchin Tips Locked Rules", OPT_CARD_W, 146)
  rulesCard:SetPoint("TOPLEFT", tab4, "TOPLEFT", 0, 0)
  tab4.RulesCard = rulesCard
  local rBody = rulesCard.Body

  local dkpHeading = W.CreateText(rBody, "label", "Main 20-Man DKP", "LEFT", "gold")
  dkpHeading:SetPoint("TOPLEFT", rBody, "TOPLEFT", W.PAD, -10)

  local dkpSummary = W.CreateText(rBody, "caption",
    "Main 20-Man DKP: Open Bid (/raid) · First Bidder · 30s Timer / 15s Anti-Snipe · +10 Boss Kill DKP · 100% Bench/Standby · 20% Weekly Decay · Slot Minimums: 2H 35 · 1H/Trinket 25 · Head/Chest/Legs 20 · Rest 15 · Misc 10.",
    "LEFT", "text")
  dkpSummary:SetWidth(INNER_W)
  if dkpSummary.SetWordWrap then dkpSummary:SetWordWrap(true) end
  if dkpSummary.SetSpacing then dkpSummary:SetSpacing(2) end
  dkpSummary:SetPoint("TOPLEFT", dkpHeading, "BOTTOMLEFT", 0, -4)

  local divider = rBody:CreateTexture(nil, "BORDER")
  divider:SetColorTexture(unpack((core.Palette or core.Palettes.Forever).rule))
  divider:SetHeight(1)
  divider:SetPoint("TOPLEFT", dkpSummary, "BOTTOMLEFT", 0, -8)
  divider:SetWidth(INNER_W)

  local rollHeading = W.CreateText(rBody, "label", "Non-DKP (/ttroll)", "LEFT", "gold")
  rollHeading:SetPoint("TOPLEFT", divider, "BOTTOMLEFT", 0, -8)

  local rollSummary = W.CreateText(rBody, "caption",
    "Non-DKP (/ttroll): JV 20-Man 2x SR + MS > OS (+1) · Onyxia MS > OS (+1) · 20s Roll Timer (SR & OS +0, open MS +1).",
    "LEFT", "text")
  rollSummary:SetWidth(INNER_W)
  if rollSummary.SetWordWrap then rollSummary:SetWordWrap(true) end
  if rollSummary.SetSpacing then rollSummary:SetSpacing(2) end
  rollSummary:SetPoint("TOPLEFT", rollHeading, "BOTTOMLEFT", 0, -4)

  rulesCard.DkpSummary = dkpSummary
  rulesCard.RollSummary = rollSummary

  ---------------------------------------
  -- Card 2: Personal Display & Sync
  ---------------------------------------
  local CARD2_H = 362
  local personalCard = W.CreateCard(tab4, "Personal Display & Sync", OPT_CARD_W, CARD2_H)
  personalCard:SetPoint("TOPLEFT", rulesCard, "BOTTOMLEFT", 0, -W.GUT)
  tab4.GeneralCard = personalCard
  tab4.PersonalCard = personalCard
  local pBody = personalCard.Body

  -- Row 1: UI Scale + Bid Timer Size
  tab4.CommDKPScaleSize, tab4.UIScaleSize, tab4.UIScaleHeader = CreatePersonalSlider(
    tab4, pBody, "CommDKPScaleSizeSlider", "CommDKPScaleSize", L["MAINGUISIZE"] or "Main GUI Size",
    0.5, 2.0, 0.05, "50%", "200%",
    L["CommDKPSCALESIZE"], L["CommDKPSCALESIZETTDESC"], L["CommDKPSCALESIZETTWARN"]
  )
  tab4.CommDKPScaleSize:SetPoint("TOPLEFT", pBody, "TOPLEFT", OPT_SLIDER_X, -24)

  tab4.TimerSizeSlider, tab4.TimerSize, tab4.TimerSizeHeader = CreatePersonalSlider(
    tab4, pBody, "BidTimerSizeSlider", "BidTimerSize", L["TIMERSIZE"] or "Timer Size",
    0.5, 2.0, 0.05, "50%", "200%",
    L["TIMERSIZE"], L["TIMERSIZETTDESC"], L["TIMERSIZETTWARN"],
    function(v)
      if CommDKP.BidTimer then CommDKP.BidTimer:SetScale(v) end
    end
  )
  tab4.TimerSizeSlider:SetPoint("LEFT", tab4.CommDKPScaleSize, "RIGHT", OPT_SLIDER_GAP, 0)

  -- Row 2: Tooltip History Count + Loot History Limit
  tab4.TooltipHistorySlider, tab4.TooltipHistory, tab4.TooltipHistoryHeader = CreatePersonalSlider(
    tab4, pBody, "TooltipHistorySlider", "TooltipHistoryCount", L["TTHISTORYCOUNT"] or "Tooltip History Count",
    5, 35, 1, "5", "35",
    L["TTHISTORYCOUNT"], L["TTHISTORYCOUNTTTDESC"], nil
  )
  tab4.TooltipHistorySlider:SetPoint("TOPLEFT", tab4.CommDKPScaleSize, "BOTTOMLEFT", 0, -52)

  tab4.historySlider, tab4.history, tab4.HistoryHeader = CreatePersonalSlider(
    tab4, pBody, "HistorySlider", "HistoryLimit", L["LOOTHISTORYLIMIT"] or "Loot History Limit",
    100, 2500, 25, "100", "2500",
    L["LOOTHISTORYLIMIT"], L["LOOTHISTLIMITTTDESC"], L["LOOTHISTLIMITTTWARN"]
  )
  tab4.historySlider:SetPoint("LEFT", tab4.TooltipHistorySlider, "RIGHT", OPT_SLIDER_GAP, 0)

  -- Row 3: DKP History Limit + ChatFrame Output Dropdown
  tab4.DKPHistorySlider, tab4.DKPHistory, tab4.DKPHistoryHeader = CreatePersonalSlider(
    tab4, pBody, "DKPHistorySlider", "DKPHistoryLimit", L["DKPHISTORYLIMIT"] or "DKP History Limit",
    100, 2500, 25, "100", "2500",
    L["DKPHISTORYLIMIT"], L["DKPHISTLIMITTTDESC"], L["DKPHISTLIMITTTWARN"]
  )
  tab4.DKPHistorySlider:SetPoint("TOPLEFT", tab4.TooltipHistorySlider, "BOTTOMLEFT", 0, -52)

  if not core.DB.defaults.ChatFrames then core.DB.defaults.ChatFrames = {} end
  tab4.ChatFrameLabel = W.CreateText(pBody, "label", "Output Chat Window", "LEFT")
  tab4.ChatFrameLabel:SetPoint("TOPLEFT", pBody, "TOPLEFT", OPT_COL2 + 12, -158)

  tab4.ChatFrame = DD:Create_UIDropDownMenu("CommDKPChatFrameSelectDropDown", pBody)
  DD:UIDropDownMenu_Initialize(tab4.ChatFrame, function(self)
    local SelectedFrame = DD:UIDropDownMenu_CreateInfo()
    SelectedFrame.func = self.SetValue
    SelectedFrame.keepShownOnClick = true
    SelectedFrame.isNotRadio = true

    for i = 1, NUM_CHAT_WINDOWS do
      local name = GetChatWindowInfo(i)
      if name and name ~= "" then
        SelectedFrame.text, SelectedFrame.arg1, SelectedFrame.checked = name, name, core.DB.defaults.ChatFrames[name]
        DD:UIDropDownMenu_AddButton(SelectedFrame)
      end
    end
  end)
  tab4.ChatFrame:SetPoint("TOPLEFT", pBody, "TOPLEFT", OPT_COL2, -172)
  DD:UIDropDownMenu_SetWidth(tab4.ChatFrame, 210)
  DD:UIDropDownMenu_SetText(tab4.ChatFrame, "Addon Notifications")
  function tab4.ChatFrame:SetValue(arg1)
    core.DB.defaults.ChatFrames[arg1] = not core.DB.defaults.ChatFrames[arg1]
    LibDD:CloseDropDownMenus()
  end

  -- Checkboxes (2 x 2 grid)
  if core.DB.defaults.AutoOpenBid == nil then
    core.DB.defaults.AutoOpenBid = true
  end

  tab4.AutoOpenCheckbox = W.CreateCheckbox(pBody, nil, L["AUTOOPEN"] or "Auto Open Bid Window")
  tab4.AutoOpenCheckbox:SetPoint("TOPLEFT", pBody, "TOPLEFT", W.PAD, -234)
  tab4.AutoOpenCheckbox:SetChecked(core.DB.defaults.AutoOpenBid)
  tab4.AutoOpenCheckbox:SetScript("OnClick", function(self)
    core.DB.defaults.AutoOpenBid = self:GetChecked() and true or false
    PlaySound(808)
  end)
  tab4.AutoOpenCheckbox:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:SetText(L["AUTOOPEN"] or "Auto Open Bid Window", 0.25, 0.75, 0.90, 1, true)
    if L["AUTOOPENTTDESC"] then GameTooltip:AddLine(L["AUTOOPENTTDESC"], 1.0, 1.0, 1.0, true) end
    GameTooltip:Show()
  end)
  tab4.AutoOpenCheckbox:SetScript("OnLeave", function() GameTooltip:Hide() end)

  tab4.SuppressNotifications = W.CreateCheckbox(pBody, nil, L["SUPPRESSNOTIFICATIONS"] or "Suppress Addon Notifications")
  tab4.SuppressNotifications:SetPoint("TOPLEFT", tab4.AutoOpenCheckbox, "BOTTOMLEFT", 0, -8)
  tab4.SuppressNotifications:SetChecked(core.DB.defaults.SuppressNotifications)
  tab4.SuppressNotifications:SetScript("OnClick", function(self)
    if self:GetChecked() then
      CommDKP:Print((L["NOTIFICATIONSLIKETHIS"] or "Notifications like this are now") .. " |cffff0000" .. (L["HIDDEN"] or "hidden") .. "|r.")
      core.DB.defaults.SuppressNotifications = true
    else
      core.DB.defaults.SuppressNotifications = false
      CommDKP:Print((L["NOTIFICATIONSLIKETHIS"] or "Notifications like this are now") .. " |cff00ff00" .. (L["VISIBLE"] or "visible") .. "|r.")
    end
    PlaySound(808)
  end)
  tab4.SuppressNotifications:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:SetText(L["SUPPRESSNOTIFICATIONS"] or "Suppress Notifications", 0.25, 0.75, 0.90, 1, true)
    if L["SUPPRESSNOTIFYTTDESC"] then GameTooltip:AddLine(L["SUPPRESSNOTIFYTTDESC"], 1.0, 1.0, 1.0, true) end
    if L["SUPPRESSNOTIFYTTWARN"] then GameTooltip:AddLine(L["SUPPRESSNOTIFYTTWARN"], 1.0, 0, 0, true) end
    GameTooltip:Show()
  end)
  tab4.SuppressNotifications:SetScript("OnLeave", function() GameTooltip:Hide() end)

  tab4.SuppressTells = W.CreateCheckbox(pBody, nil, L["SUPPRESSBIDWHISP"] or "Suppress Bid Whispers")
  tab4.SuppressTells:SetPoint("TOPLEFT", tab4.AutoOpenCheckbox, "TOPLEFT", OPT_COL2, 0)
  tab4.SuppressTells:SetChecked(core.DB.defaults.SuppressTells)
  tab4.SuppressTells:SetScript("OnClick", function(self)
    if self:GetChecked() then
      CommDKP:Print((L["BIDWHISPARENOW"] or "Bid whispers are now") .. " |cffff0000" .. (L["HIDDEN"] or "hidden") .. "|r.")
      core.DB.defaults.SuppressTells = true
    else
      core.DB.defaults.SuppressTells = false
      CommDKP:Print((L["BIDWHISPARENOW"] or "Bid whispers are now") .. " |cff00ff00" .. (L["VISIBLE"] or "visible") .. "|r.")
    end
    PlaySound(808)
  end)
  tab4.SuppressTells:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:SetText(L["SUPPRESSBIDWHISP"] or "Suppress Bid Whispers", 0.25, 0.75, 0.90, 1, true)
    if L["SuppressBIDWHISPTTDESC"] then GameTooltip:AddLine(L["SuppressBIDWHISPTTDESC"], 1.0, 1.0, 1.0, true) end
    if L["SuppressBIDWHISPTTWARN"] then GameTooltip:AddLine(L["SuppressBIDWHISPTTWARN"], 1.0, 0, 0, true) end
    GameTooltip:Show()
  end)
  tab4.SuppressTells:SetScript("OnLeave", function() GameTooltip:Hide() end)

  tab4.CombatLogging = W.CreateCheckbox(pBody, nil, L["AUTOCOMBATLOG"] or "Combat Logging")
  tab4.CombatLogging:SetPoint("TOPLEFT", tab4.SuppressNotifications, "TOPLEFT", OPT_COL2, 0)
  tab4.CombatLogging:SetChecked(core.DB.defaults.AutoLog)
  tab4.CombatLogging:SetScript("OnClick", function(self)
    core.DB.defaults.AutoLog = self:GetChecked() and true or false
    PlaySound(808)
  end)
  tab4.CombatLogging:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:SetText(L["AUTOCOMBATLOG"] or "Combat Logging", 0.25, 0.75, 0.90, 1, true)
    if L["AUTOCOMBATLOGTTDESC"] then GameTooltip:AddLine(L["AUTOCOMBATLOGTTDESC"], 1.0, 1.0, 1.0, true) end
    if L["AUTOCOMBATLOGTTWARN"] then GameTooltip:AddLine(L["AUTOCOMBATLOGTTWARN"], 1.0, 0, 0, true) end
    GameTooltip:Show()
  end)
  tab4.CombatLogging:SetScript("OnLeave", function() GameTooltip:Hide() end)

  -- Action buttons divider & row
  local btnRule = pBody:CreateTexture(nil, "BORDER")
  btnRule:SetColorTexture(unpack((core.Palette or core.Palettes.Forever).rule))
  btnRule:SetHeight(1)
  btnRule:SetPoint("TOPLEFT", pBody, "TOPLEFT", W.PAD, -288)
  btnRule:SetWidth(INNER_W)

  tab4.moveTimer = self:CreateButton("TOPLEFT", pBody, "TOPLEFT", W.PAD, -298, L["MOVEBIDTIMER"] or "Move Bid Timer")
  tab4.moveTimer:SetSize(OPT_BTN_W, W.H)
  W.StyleButton(tab4.moveTimer)
  tab4.moveTimer:SetScript("OnClick", function()
    if not CommDKP.BidTimer then return end
    if moveTimerToggle == 0 then
      CommDKP:StartTimer(120, L["MOVEME"])
      tab4.moveTimer:SetText(L["HIDEBIDTIMER"] or "Hide Bid Timer")
      moveTimerToggle = 1
    else
      CommDKP.BidTimer:SetScript("OnUpdate", nil)
      CommDKP.BidTimer:Hide()
      tab4.moveTimer:SetText(L["MOVEBIDTIMER"] or "Move Bid Timer")
      moveTimerToggle = 0
    end
  end)

  tab4.BroadcastTables = self:CreateButton("TOPLEFT", pBody, "TOPLEFT", W.PAD + OPT_BTN_W + W.GUT, -298, "Broadcast DKP Tables")
  tab4.BroadcastTables:SetSize(OPT_BTN_W, W.H)
  W.StyleButton(tab4.BroadcastTables, "primary")
  tab4.BroadcastTables:SetScript("OnClick", function()
    if not core.IsOfficer then CommDKP:Print(L["NOPERMISSION"]); return end
    if CommDKP.SendSeedData then CommDKP:SendSeedData() end
    if CommDKP_BroadcastFull_Init then CommDKP_BroadcastFull_Init() end
  end)
  tab4.BroadcastTables:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:SetText("Broadcast DKP Tables", 0.25, 0.75, 0.90, 1, true)
    GameTooltip:AddLine("Opens the full guild table broadcast window and sends current table seeds to guildmates.", 1.0, 1.0, 1.0, true)
    GameTooltip:Show()
  end)
  tab4.BroadcastTables:SetScript("OnLeave", function() GameTooltip:Hide() end)

  tab4.ValidateTables = self:CreateButton("TOPLEFT", pBody, "TOPLEFT", W.PAD + 2 * (OPT_BTN_W + W.GUT), -298, L["VALIDATETABLES"] or "Validate Tables")
  tab4.ValidateTables:SetSize(OPT_BTN_W, W.H)
  W.StyleButton(tab4.ValidateTables, "caution")
  tab4.ValidateTables:SetScript("OnClick", function()
    if not core.IsOfficer then CommDKP:Print(L["NOPERMISSION"]); return end
    StaticPopupDialogs["VALIDATE_WARN"] = {
      text = "|CFFFF0000" .. (L["WARNING"] or "Warning") .. "|r: " .. (L["VALIDATEWARN"] or "Recalculate all player DKP totals from complete history?"),
      button1 = L["YES"],
      button2 = L["NO"],
      OnAccept = function()
        if CommDKP.ValidateLootTable then CommDKP:ValidateLootTable() end
      end,
      timeout = 0,
      whileDead = true,
      hideOnEscape = true,
      preferredIndex = 3,
    }
    StaticPopup_Show("VALIDATE_WARN")
  end)
  tab4.ValidateTables:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:SetText(L["VALIDATETABLES"] or "Validate Tables", 0.25, 0.75, 0.90, 1, true)
    GameTooltip:AddLine("Recalculates DKP standings, lifetime gained, and lifetime spent from complete DKP and Loot history.", 1.0, 1.0, 1.0, true)
    GameTooltip:Show()
  end)
  tab4.ValidateTables:SetScript("OnLeave", function() GameTooltip:Hide() end)

  -- Dynamic vertical layout for Card 1 + Card 2
  local function Restack()
    local h1 = dkpSummary.GetStringHeight and dkpSummary:GetStringHeight() or 0
    local h2 = rollSummary.GetStringHeight and rollSummary:GetStringHeight() or 0
    local card1H = 146
    if h1 > 0 and h2 > 0 then
      card1H = math.max(132, 28 + 10 + 14 + 4 + math.ceil(h1) + 8 + 1 + 8 + 14 + 4 + math.ceil(h2) + 12)
    end
    rulesCard:SetHeight(card1H)
    personalCard:ClearAllPoints()
    personalCard:SetPoint("TOPLEFT", rulesCard, "BOTTOMLEFT", 0, -W.GUT)
    local totalH = card1H + W.GUT + CARD2_H
    if tab4.OptionsFooterFrame then
      tab4.OptionsFooterFrame:ClearAllPoints()
      tab4.OptionsFooterFrame:SetPoint("TOPLEFT", tab4, "TOPLEFT", 0, -totalH)
    end
    tab4:SetHeight(math.max(482, totalH))
  end

  tab4.OptionsFooterFrame = CreateFrame("Frame", nil, tab4)
  tab4.OptionsFooterFrame:SetSize(OPT_CARD_W, 1)
  tab4.cdkpRestack = Restack
  tab4:HookScript("OnShow", function()
    Restack()
    CommDKP:ApplyOptionsContext()
  end)

  CommDKP:ApplyOptionsContext()
end
