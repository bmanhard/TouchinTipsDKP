if select(2, ...).AbortLoadForMigration then return end
-- LootDrop/Window.lua: the Loot Drops window (AD-48 §7, UX issue18 §2, CDKP-044 chunk 48F).
-- Display-only: reads LD.session and writes ONLY LD.session (Skip) and core.DB.defaults.lootwinpos (personal position).
-- Kit floater (CommDKP:CreateForeverWindow -> RegisterFloater), focused through CommDKP:FocusWindow (binding #2).
-- The only path to bidding authority is CommDKP:ToggleBidWindow behind core.IsOfficer (INV-48.2).
-- Load order: after Modules/LootDrop/Tracker.lua (Model/Announce/Tracker are resolved at call time through CommDKP.LootDrop).
local _, core = ...
local CommDKP = core.CommDKP
local L = core.L or {}

local LD = CommDKP.LootDrop or {}
CommDKP.LootDrop = LD
local Model = LD.Model
local Win = LD.Window or {}
LD.Window = Win

local pcall, type, ipairs, tonumber, tostring, unpack = pcall, type, ipairs, tonumber, tostring, unpack
local floor, ceil, max, min = math.floor, math.ceil, math.max, math.min

------------------------------------------------
-- Geometry (AD-48 §7.3 / §7.4, amendment 2: 450 / 434)
------------------------------------------------
local ROW_H, ROW_PITCH, SEC_H, SEC_PITCH = 44, 46, 20, 22
local SEC_GAP = 4
local TITLE_BAND, SUB_H = 30, 18
local HEADER_H, FOOTER_H, SIDE = TITLE_BAND + SUB_H + 4, 36, 8   -- 52
local MAX_VISIBLE_ROWS = 8
local MAX_BODY_H = MAX_VISIBLE_ROWS * ROW_PITCH + 2 * (SEC_PITCH + SEC_GAP)
local BTN_RIGHT, OPEN_W, SKIP_W, BTN_H, BTN_GAP = 8, 96, 48, 22, 6
local BID_W, BID_H = 62, 24
local TEXT_LEFT = 47
local ACK_MIN_W = 40                                         -- AD-54: narrowest accepted-bid text that is still worth showing

local function IsSecret(v) return issecretvalue ~= nil and v ~= nil and issecretvalue(v) end
local function Now() return (GetTime and GetTime()) or 0 end
local function Str(key, fallback) local v = L[key]; if type(v) == "string" then return v end return fallback or key end

------------------------------------------------
-- Colours (warm Treasurer's Ledger palette, O-9; fixed accents from the UX sheet)
------------------------------------------------
local AMBER, GREEN, PURPLE, SLATE = { 0.941, 0.635, 0.231, 1 }, { 0.424, 0.796, 0.373, 1 }, { 0.784, 0.635, 0.941, 1 }, { 0.549, 0.592, 0.651, 1 }
local FALLBACK_PAL = {
	bg0 = { 0.08, 0.06, 0.05, 0.96 }, bg1 = { 0.13, 0.10, 0.08, 0.95 }, bg2 = { 0.18, 0.14, 0.11, 1 }, bg3 = { 0.24, 0.18, 0.13, 1 },
	bg4 = { 0.30, 0.22, 0.15, 1 }, trim = { 0.85, 0.68, 0.20, 1 }, trimQuiet = { 0.45, 0.36, 0.20, 1 }, line = { 0.35, 0.28, 0.20, 1 },
	rule = { 0.30, 0.24, 0.18, 1 }, textMuted = { 0.75, 0.68, 0.55, 1 }, textDisabled = { 0.49, 0.44, 0.35, 1 }, gold = { 1, 0.82, 0, 1 },
	text = { 0.95, 0.90, 0.81, 1 },
}
local f                       -- CommDKPLootWindow
-- G2-8: Community Teams surfaces (Guild path unchanged); state colours and item qualities never change.
local TEAM_TOKEN = {
	bg0 = "prmBgWindow", bg1 = "prmBgCard", bg2 = "prmBgBand", bg3 = "prmBgHover", bg4 = "prmBgPressed",
	trim = "prmHi", trimQuiet = "prm", line = "prmActive", rule = "prmActive", gold = "prmHi",
}
local function P(role)
	local tok = TEAM_TOKEN[role]
	local Theme = CommDKP.Theme
	if tok and f ~= nil and f.cdkpIsPRM == true and Theme and Theme.Color then
		local r, g, b, a = Theme:Color(tok)
		if r then return { r, g, b, a or 1 } end
	end
	local pal = core.Palette
	return (pal and pal[role]) or FALLBACK_PAL[role] or { 1, 1, 1, 1 }
end
local function Hex(c) return ("%02x%02x%02x"):format(floor((c[1] or 1) * 255 + 0.5), floor((c[2] or 1) * 255 + 0.5), floor((c[3] or 1) * 255 + 0.5)) end
local function Tint(c, text) return "|cff" .. Hex(c) .. tostring(text) .. "|r" end

local QUALITY = { [0] = { 0.62, 0.62, 0.62 }, [1] = { 1, 1, 1 }, [2] = { 0.12, 1, 0 }, [3] = { 0, 0.44, 0.87 }, [4] = { 0.64, 0.21, 0.93 }, [5] = { 1, 0.5, 0 } }
local function QualityColor(q)
	local c = ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[q]
	if c and c.r then return { c.r, c.g, c.b, 1 } end
	local f = QUALITY[q] or QUALITY[1]
	return { f[1], f[2], f[3], 1 }
end

------------------------------------------------
-- Busy / role helpers
------------------------------------------------
-- F-2 / A-3: any ACTIVE row (open OR closed grace) or a bid in progress on this client or announced to it.
function LD.Busy()
	local s = LD.session
	return (s ~= nil and Model.HasActive(s)) or core.BidInProgress == true or core.BiddingInProgress == true
end

local function IsOfficer() return core.IsOfficer == true end

-- R-48.9 c.5: officer rights are per section (the section's attached context), fail closed on an unusable team.
local function SecOfficer(sec)
	if sec and sec.retired then return false end                -- R-48.10.5: read-only history, never any officer button
	local C = LD.Ctx
	if not (C and sec) then return IsOfficer() end
	local ctx, usable = C.Resolve(sec)
	if not usable then return false end
	local PRM = CommDKP.PRM
	if not (PRM and ctx) or PRM:SameContext(ctx, PRM:GetExecContext()) then return IsOfficer() end
	return CommDKP:CanManage("any.officer", nil, ctx) == true
end

------------------------------------------------
-- R-48.10.6: the window renders ONE per-context bucket (Win.viewedCid); everything painted derives from it.
------------------------------------------------
local function ActiveKey() local C = LD.Ctx; return C and C.Key(C.Active()) or (LD.LEGACY_CID or "~") end

function Win:ViewKey()
	local s = LD.session
	local v = Win.viewedCid
	if s and v and Model.CountFor(s, v) > 0 then return v end
	local newest = s and s.sections[#s.sections]
	if newest then return Model.SecKey(newest) end
	return ActiveKey()
end

-- Theme / pill context of the view: the newest section of the viewed bucket, else the active context.
function Win:ViewCtx()
	local C = LD.Ctx
	if not C then local PRM = CommDKP.PRM; return PRM and PRM:GetActiveContext() or nil end
	local s = LD.session
	if s then
		local secs = Model.View(s, Win:ViewKey()).sections
		local sec = secs[#secs]
		if sec then return (C.Resolve(sec)) end
	end
	return C.Active()
end

local function View()
	local s = LD.session
	if not s then return { sections = {} } end
	return Model.View(s, Win:ViewKey())
end

local function ItemName(row)
	if type(row.name) == "string" and row.name ~= "" then return row.name end
	if type(row.link) == "string" and not IsSecret(row.link) then return row.link:match("|h%[(.-)%]|h") or "" end
	return ""
end

------------------------------------------------
-- Frame build (lazy)
------------------------------------------------
local fills = {}              -- static Fill textures, repainted by Win:ApplyTheme
local secPool, rowPool = {}, {}
local secUsed, rowUsed = 0, 0
local rowW = LD.ROW_W or 434

local function Fill(parent, layer, role)
	local t = parent:CreateTexture(nil, layer or "BACKGROUND")
	t:SetColorTexture(unpack(P(role)))
	t.cdkpRole = role
	fills[#fills + 1] = t
	return t
end

local function ShowTip(owner, title, body)
	if not GameTooltip then return end
	GameTooltip:SetOwner(owner, "ANCHOR_RIGHT")
	GameTooltip:SetText(title, 1, 0.82, 0)
	if body then GameTooltip:AddLine(body, 0.75, 0.68, 0.55, true) end
	GameTooltip:Show()
end
local function HideTip() if GameTooltip then GameTooltip:Hide() end end

local function SetLook(btn, enabled, role)
	btn:SetEnabled(enabled)
	local fs = btn.GetFontString and btn:GetFontString()
	if fs and fs.SetTextColor then fs:SetTextColor(unpack(enabled and P(role) or P("textDisabled"))) end
end

-- Binding #1 / #2: open BidInterface only when hidden, then raise it through the floater registry.
function Win.OnBid(sec)
	local bi = core.BidInterface
	if not (bi and bi:IsShown()) then CommDKP:BidInterface_Toggle() end
	bi = core.BidInterface
	if bi and bi:IsShown() then CommDKP:FocusWindow(bi) end
	-- R-48.9: pre-auction only; a running auction's own cdkpCtx is never overwritten.
	local C = LD.Ctx
	if bi and sec and sec.cid ~= nil and C and core.BiddingInProgress ~= true and core.BidInProgress ~= true then
		local ctx, usable = C.Resolve(sec)
		if ctx and usable then
			bi.cdkpCtx = ctx
			local W = CommDKP.Widgets
			if W and W.RepaintWindowTeam then W.RepaintWindowTeam(bi) end
		end
	end
end

-- BR-44.19: the ONLY call is ToggleBidWindow; it never starts an auction (the officer presses Start in that window).
-- R-48.6: Open Bidding is local-only (also on /dkp loottest rows); it starts nothing and sends nothing.
function Win.OnOpenBidding(row, sec)
	local C = LD.Ctx
	if C then
		local ctx, usable = C.Resolve(sec)
		if not usable or not SecOfficer(sec) or LD.Busy() then return end
		local ok, why = true, nil
		if ctx then ok, why = C.SwitchTo(ctx) end                -- same entry point as the mismatch band's Switch
		if not ok then
			CommDKP:Print(why == "locked" and Str("MODELOCKED", "Finish the running auction/timer before switching modes.")
				or Str("NOPERMISSION", "No permission."))
			return
		end
	elseif not IsOfficer() or LD.Busy() then return end
	local T, s = LD.Tracker, LD.session                      -- R-48.11 D-1: stamp the DE baseline before the Bidding window opens
	if T and T.DEBase and s then pcall(Model.MarkOpened, s, row, T.DEBase(sec, row.itemKey)) end
	if sec and not sec.localTest then                        -- AD-51: label the auction with this row's source (context already switched)
		local n = sec.src or sec.name
		if type(n) == "string" and n ~= "" then CommDKP:SetLootSource(n) end
	end
	CommDKP:ToggleBidWindow(row.link, row.icon or LD.FALLBACK_ICON, ItemName(row))
end

-- BR-44.20: display-only Skip.
function Win.OnSkip(row)
	if LD.Busy() then return end
	local s = LD.session
	local sec, idx = Model.Locate(s, row)
	if not SecOfficer(sec) then return end
	if sec and Model.OnSkip(s, sec.key, idx, row.itemKey) then
		if not sec.localTest and LD.Announce and LD.Announce.SendSkip then pcall(LD.Announce.SendSkip, sec, idx, row) end
		Win:Refresh()
	end
end

local function BuildRow(n)
	local W = CommDKP.Widgets
	local rf = CreateFrame("Frame", "CommDKPLootRow" .. n, f.Child)
	rf:SetSize(rowW, ROW_H)
	rf.Fill = Fill(rf, "BACKGROUND", "bg1")
	rf.Fill:SetAllPoints()
	rf.Edges = CommDKP:CreatePixelBorder(rf, P("rule"))
	rf.Rail = Fill(rf, "ARTWORK", "trim")
	rf.Rail:SetPoint("TOPLEFT"); rf.Rail:SetPoint("BOTTOMLEFT"); rf.Rail:SetWidth(3)
	rf.Icon = rf:CreateTexture(nil, "ARTWORK")
	rf.Icon:SetSize(30, 30); rf.Icon:SetPoint("TOPLEFT", rf, "TOPLEFT", 9, -7)
	rf.Icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
	rf.IconEdges = CommDKP:CreatePixelBorder(rf, P("trimQuiet"), rf.Icon)
	rf.Name = rf:CreateFontString(nil, "OVERLAY", "GameFontNormal")
	rf.Name:SetPoint("TOPLEFT", rf, "TOPLEFT", TEXT_LEFT, -7)
	rf.Name:SetJustifyH("LEFT"); rf.Name:SetWordWrap(false)
	rf.State = rf:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	rf.State:SetPoint("TOPLEFT", rf, "TOPLEFT", TEXT_LEFT, -25)
	rf.State:SetJustifyH("LEFT"); rf.State:SetWordWrap(false)
	-- AD-54 U-49.2: inline accepted-bid indicator after the state text (separator rule + check + text); hidden by default
	rf.AckSep = rf:CreateTexture(nil, "OVERLAY")
	rf.AckSep:SetSize(1, 9); rf.AckSep:Hide()
	rf.AckCheck = rf:CreateTexture(nil, "OVERLAY")
	rf.AckCheck:SetSize(10, 10); rf.AckCheck:SetTexture("Interface\\Buttons\\UI-CheckBox-Check"); rf.AckCheck:SetVertexColor(unpack(GREEN)); rf.AckCheck:Hide()
	rf.Ack = rf:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	rf.Ack:SetJustifyH("LEFT"); rf.Ack:SetWordWrap(false); rf.Ack:Hide()
	rf.Timer = rf:CreateFontString(nil, "OVERLAY", "GameFontNormal")
	rf.Timer:SetJustifyH("RIGHT")
	rf.ProgressBack = Fill(rf, "ARTWORK", "rule")
	rf.ProgressBack:SetPoint("BOTTOMLEFT", rf, "BOTTOMLEFT", 0, 0); rf.ProgressBack:SetPoint("BOTTOMRIGHT", rf, "BOTTOMRIGHT", 0, 0); rf.ProgressBack:SetHeight(2)
	rf.ProgressRule = Fill(rf, "OVERLAY", "gold")
	rf.ProgressRule:SetPoint("BOTTOMLEFT", rf, "BOTTOMLEFT", 0, 0); rf.ProgressRule:SetHeight(2); rf.ProgressRule:SetWidth(1)
	rf.Check = rf:CreateTexture(nil, "OVERLAY")
	rf.Check:SetSize(12, 12); rf.Check:SetPoint("RIGHT", rf, "RIGHT", -12, 0)
	rf.Check:SetTexture("Interface\\Buttons\\UI-CheckBox-Check"); rf.Check:SetVertexColor(unpack(GREEN))
	rf.Diamond = rf:CreateTexture(nil, "OVERLAY")
	rf.Diamond:SetSize(10, 10); rf.Diamond:SetPoint("RIGHT", rf, "RIGHT", -13, 0)
	rf.Diamond:SetColorTexture(unpack(PURPLE))
	if rf.Diamond.SetRotation then rf.Diamond:SetRotation(math.pi / 4) end
	rf.Dash = rf:CreateTexture(nil, "OVERLAY")
	rf.Dash:SetSize(13, 2); rf.Dash:SetPoint("RIGHT", rf, "RIGHT", -12, 0)
	rf.Dash:SetColorTexture(unpack(SLATE))
	-- hover / click on icon + name (tooltip via SetHyperlink, shift-click inserts the link)
	rf.Hit = CreateFrame("Button", nil, rf)
	rf.Hit:SetPoint("TOPLEFT", rf, "TOPLEFT", 9, -5); rf.Hit:SetSize(260, 36)
	rf.Hit:SetScript("OnEnter", function()
		local link = rf.data and rf.data.link
		if GameTooltip and type(link) == "string" and not IsSecret(link) and link:find("|Hitem:", 1, true) then
			GameTooltip:SetOwner(rf, "ANCHOR_RIGHT"); GameTooltip:SetHyperlink(link); GameTooltip:Show()
		end
	end)
	rf.Hit:SetScript("OnLeave", HideTip)
	rf.Hit:SetScript("OnClick", function()
		local link = rf.data and rf.data.link
		if type(link) == "string" and not IsSecret(link) and HandleModifiedItemClick then pcall(HandleModifiedItemClick, link) end
	end)
	-- Bid (always enabled on ACTIVE rows, G1-a)
	rf.BidButton = W.CreateButton(rf, Str("BID", "Bid"), function() Win.OnBid(rf.sec) end, { tone = "primary", width = BID_W })
	rf.BidButton:SetHeight(BID_H); rf.BidButton:SetPoint("RIGHT", rf, "RIGHT", -BTN_RIGHT, 0)
	rf.BidButton:HookScript("OnEnter", function(self) ShowTip(self, Str("BID", "Bid"), Str("LOOTWIN_BID_TT")) end)
	rf.BidButton:HookScript("OnLeave", HideTip)
	rf.Timer:SetPoint("RIGHT", rf.BidButton, "LEFT", -8, 0)
	return rf
end

-- Lazily created on the first officer paint (F-1); visibility is re-evaluated on every paint.
local function EnsureOfficerButtons(rf, wantOpen)
	local W = CommDKP.Widgets
	if not rf.SkipButton then
		rf.SkipButton = W.CreateButton(rf, Str("LOOTWIN_SKIP", "Skip"), function() if rf.data then Win.OnSkip(rf.data) end end, { width = SKIP_W })
		rf.SkipButton:SetHeight(BTN_H); rf.SkipButton:SetPoint("RIGHT", rf, "RIGHT", -BTN_RIGHT, 0)
		rf.SkipButton:HookScript("OnEnter", function(self)
			if not self:IsEnabled() then ShowTip(self, Str("LOOTWIN_SKIP", "Skip"), Str("LOOTWIN_BIDDING_BUSY")) end
		end)
		rf.SkipButton:HookScript("OnLeave", HideTip)
	end
	if wantOpen and not rf.OpenBiddingButton then
		rf.OpenBiddingButton = W.CreateButton(rf, Str("LOOTWIN_OPEN_BIDDING", "Open Bidding"),
			function() if rf.data then Win.OnOpenBidding(rf.data, rf.sec) end end, { width = OPEN_W })
		rf.OpenBiddingButton:SetHeight(BTN_H); rf.OpenBiddingButton:SetPoint("RIGHT", rf.SkipButton, "LEFT", -BTN_GAP, 0)
		rf.OpenBiddingButton:HookScript("OnEnter", function(self)
			if not self:IsEnabled() then ShowTip(self, Str("LOOTWIN_OPEN_BIDDING", "Open Bidding"), Str("LOOTWIN_BIDDING_BUSY")) end
		end)
		rf.OpenBiddingButton:HookScript("OnLeave", HideTip)
	end
end

local function BuildSection(n)
	local sf = CreateFrame("Frame", "CommDKPLootSection" .. n, f.Child)
	sf:SetSize(rowW, SEC_H)
	sf.Fill = Fill(sf, "BACKGROUND", "bg2"); sf.Fill:SetAllPoints()
	sf.Rail = Fill(sf, "ARTWORK", "trimQuiet")
	sf.Rail:SetPoint("TOPLEFT"); sf.Rail:SetPoint("BOTTOMLEFT"); sf.Rail:SetWidth(3)
	sf.Count = sf:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	sf.Count:SetPoint("RIGHT", sf, "RIGHT", -8, 0); sf.Count:SetJustifyH("RIGHT")
	sf.Count:SetTextColor(unpack(P("textMuted")))
	sf.Name = sf:CreateFontString(nil, "OVERLAY", "GameFontNormal")
	sf.Name:SetPoint("LEFT", sf, "LEFT", 10, 0); sf.Name:SetJustifyH("LEFT"); sf.Name:SetWordWrap(false)
	sf.Name:SetTextColor(unpack(P("gold")))
	return sf
end

local function Build()
	if f then return f end
	local W = CommDKP.Widgets
	local frame = CommDKP:CreateForeverWindow("CommDKPLootWindow", LD.WINDOW_W or 450, 200, Str("LOOTWIN_TITLE", "Loot Drops"))
	f = frame
	Win.frame = frame
	local pos = core.DB and core.DB.defaults and core.DB.defaults.lootwinpos
	CommDKP:PlaceSaved(frame, pos, { "TOPRIGHT", UIParent, "TOPRIGHT", -260, -180 })
	frame:SetScript("OnDragStart", function(self) self.isDragging = true; self:StartMoving() end)
	frame:SetScript("OnDragStop", function(self)
		self:StopMovingOrSizing()
		self.isDragging = false
		local point, _, relativePoint, x, y = self:GetPoint(1)
		if core.DB and type(core.DB.defaults) == "table" then
			core.DB.defaults.lootwinpos = { point = point, relativePoint = relativePoint, x = x, y = y }   -- personal UI convenience, never synced
		end
		Win:Tick()                                                  -- an auto-close that waited for the drag fires now
	end)
	if W.BindWindowTeam then                                -- G2-8 / G2-9: team tint + context pill (before hooks; CloseButton is the kit X)
		W.BindWindowTeam(frame, function() return Win:ViewCtx() end,
			{ onPaint = function() Win:ApplyTheme() end })
	end

	local sub = CreateFrame("Frame", nil, frame)             -- G2-9: Master Looter bar below the title bar
	sub:SetPoint("TOPLEFT", frame, "TOPLEFT", SIDE, -TITLE_BAND)
	sub:SetPoint("TOPRIGHT", frame, "TOPRIGHT", -SIDE, -TITLE_BAND)
	sub:SetHeight(SUB_H); sub:EnableMouse(false)
	local lvl = frame:GetFrameLevel()
	for _, r in ipairs({ frame.NineSlice, frame.TitleContainer }) do if r and r.GetFrameLevel then lvl = math.max(lvl, r:GetFrameLevel()) end end
	sub:SetFrameLevel(lvl + 2)
	sub.Fill = Fill(sub, "BACKGROUND", "bg2"); sub.Fill:SetAllPoints()
	sub.Rule = Fill(sub, "BORDER", "line"); sub.Rule:SetPoint("BOTTOMLEFT"); sub.Rule:SetPoint("BOTTOMRIGHT"); sub.Rule:SetHeight(1)
	frame.SubHeader = sub
	frame.Subtitle = sub:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	frame.Subtitle:SetPoint("LEFT", sub, "LEFT", 8, 0); frame.Subtitle:SetPoint("RIGHT", sub, "RIGHT", -8, 0)
	frame.Subtitle:SetJustifyH("LEFT"); frame.Subtitle:SetWordWrap(false); frame.Subtitle:SetMaxLines(1)
	frame.Subtitle:SetTextColor(unpack(P("textMuted")))

	frame.Body = W.CreateScrollRegion(frame, { step = ROW_PITCH })
	frame.Body:SetPoint("TOPLEFT", frame, "TOPLEFT", SIDE, -HEADER_H)
	frame.Body:SetSize(LD.ROW_W or 434, 100)
	local rail = frame.Body.ScrollBar
	if rail then                                                    -- rail lives inside the body (rows shrink by 10, UX §2.1)
		rail:ClearAllPoints()
		rail:SetPoint("TOPRIGHT", frame.Body, "TOPRIGHT", 0, 0); rail:SetPoint("BOTTOMRIGHT", frame.Body, "BOTTOMRIGHT", 0, 0)
	end
	frame.Child = frame.Body.ScrollChild
	frame.Child:SetWidth(LD.ROW_W or 434)

	local foot = CreateFrame("Frame", nil, frame)
	frame.Footer = foot
	foot:SetPoint("BOTTOMLEFT", frame, "BOTTOMLEFT", SIDE, SIDE); foot:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -SIDE, SIDE); foot:SetHeight(FOOTER_H)
	foot.Fill = Fill(foot, "BACKGROUND", "bg2"); foot.Fill:SetAllPoints()
	foot.Rule = Fill(foot, "BORDER", "line")
	foot.Rule:SetPoint("TOPLEFT"); foot.Rule:SetPoint("TOPRIGHT"); foot.Rule:SetHeight(1)
	foot.Caption = foot:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	foot.Caption:SetPoint("LEFT", foot, "LEFT", 12, 0); foot.Caption:SetJustifyH("LEFT")
	frame.FooterClose = W.CreateButton(foot, Str("CLOSE", "Close"), function() Win:Hide() end, { tone = "normal", width = 74 })
	frame.FooterClose:SetHeight(BTN_H); frame.FooterClose:SetPoint("RIGHT", foot, "RIGHT", -12, 0)
	frame.AutoBar = Fill(foot, "OVERLAY", "trim")
	frame.AutoBar:SetPoint("TOPLEFT", foot, "TOPLEFT", 0, 0); frame.AutoBar:SetHeight(2); frame.AutoBar:SetWidth(1); frame.AutoBar:Hide()

	frame:HookScript("OnShow", function(self) if self.dirty then Win:Refresh() end end)
	frame:HookScript("OnHide", function(self)                       -- single choke point: Close / X / Esc / auto-close (G2-10)
		self.closeAt = nil
		self.isDragging = false
		self:SetScript("OnUpdate", nil)
		-- R-48.10.3: closing only hides; the last boss's loot stays reviewable until the next drop of its context.
	end)

	local info = CreateFrame("Frame")                               -- GET_ITEM_INFO_RECEIVED: one repaint while any row lacks data
	Win.infoFrame = info
	info:SetScript("OnEvent", function()
		info:UnregisterEvent("GET_ITEM_INFO_RECEIVED"); Win.waitingInfo = false
		local s = LD.session
		if s then
			for _, sec in ipairs(s.sections) do
				for _, row in ipairs(sec.rows) do
					local id = tonumber(row.itemKey)
					if id and row.icon == LD.FALLBACK_ICON and C_Item and C_Item.GetItemIconByID then
						local ok, icon = pcall(C_Item.GetItemIconByID, id)
						if ok and icon then row.icon = icon end
					end
				end
			end
		end
		Win:Refresh()
	end)
	return frame
end

------------------------------------------------
-- Paint
------------------------------------------------
local function StateLine(row, isOfficer)
	local st = row.state
	local muted = P("textMuted")
	if st == "WAITING" then return Tint(muted, Str("LOOTWIN_WAITING")), muted end
	if st == "ACTIVE" then
		if row.phase == "closed" then return Tint(AMBER, Str("LOOTWIN_CLOSED")), AMBER end
		return Tint(P("gold"), Str("LOOTWIN_BIDDING")), P("gold")
	end
	if st == "WINNER" then
		local name = CommDKP.Widgets.StripEscapes(row.winner or "?")
		local rc = row.winnerClass and RAID_CLASS_COLORS and RAID_CLASS_COLORS[row.winnerClass]
		local ncol = rc and { rc.r, rc.g, rc.b } or { 1, 1, 1 }
		return Tint(muted, Str("LOOTWIN_WINNER") .. " ") .. Tint(ncol, name) .. Tint(muted, " " .. Str("LOOTWIN_COST"):format(tostring(row.cost or 0)))
	end
	if st == "DISENCHANTED" then return Tint(PURPLE, Str("LOOTWIN_DE")), PURPLE end
	if st == "NOBIDS" then
		local t = Tint(AMBER, Str("LOOTWIN_NOBIDS"))
		if not isOfficer then t = t .. " " .. Tint(P("textDisabled"), Str("LOOTWIN_REBID_HINT")) end   -- hint for non-officers only
		return t, AMBER
	end
	if st == "SKIPPED" then return Tint(SLATE, Str("LOOTWIN_SKIPPED")), SLATE end
	return "", muted
end

local function SetShown(w, shown) if w then if shown then w:Show() else w:Hide() end end end

local function PaintRow(rf, row, sec, isOfficer, busy)
	rf.data, rf.sec = row, sec
	rf:SetSize(rowW, ROW_H)
	local st = row.state
	local active = (st == "ACTIVE")
	local open = active and row.phase ~= "closed"
	local qc = QualityColor(row.quality)
	rf.Icon:SetTexture(row.icon or LD.FALLBACK_ICON)
	rf.Icon:SetAlpha(st == "WAITING" and 0.78 or 1)
	CommDKP:SetPixelBorderColor(rf.IconEdges, qc)
	local rowRole = active and "bg3" or "bg1"
	rf.Fill:SetColorTexture(unpack(P(rowRole)))
	CommDKP:SetPixelBorderColor(rf.Edges, active and P("trim") or P("rule"))
	SetShown(rf.Rail, active)
	rf.Name:SetText(CommDKP.Widgets.SafeText(ItemName(row)))
	rf.Name:SetTextColor(unpack(qc))
	local text = StateLine(row, isOfficer)
	rf.State:SetText(text)

	local showOpenBtn = isOfficer and (st == "WAITING" or st == "NOBIDS")
	local showSkipBtn = isOfficer and (st == "WAITING" or st == "NOBIDS")
	if showSkipBtn then EnsureOfficerButtons(rf, showOpenBtn) end
	if rf.SkipButton then
		SetShown(rf.SkipButton, showSkipBtn)
		if showSkipBtn then SetLook(rf.SkipButton, not busy, "text") end
	end
	if rf.OpenBiddingButton then
		SetShown(rf.OpenBiddingButton, showOpenBtn)
		if showOpenBtn then SetLook(rf.OpenBiddingButton, not busy, "gold") end
	end
	SetShown(rf.BidButton, open)
	SetShown(rf.Timer, open)
	SetShown(rf.ProgressBack, open)
	SetShown(rf.ProgressRule, open)
	SetShown(rf.Check, st == "WINNER")
	SetShown(rf.Diamond, st == "DISENCHANTED")
	SetShown(rf.Dash, st == "SKIPPED")
	-- name/state budget: 221 px on button rows (211 with the scrollbar), wider elsewhere (zero overlap)
	local budget
	if showSkipBtn then budget = rowW - TEXT_LEFT - 8 - OPEN_W - BTN_GAP - SKIP_W - BTN_RIGHT
	elseif open then budget = rowW - TEXT_LEFT - 8 - BID_W - 8 - 44 - BTN_RIGHT
	else budget = rowW - TEXT_LEFT - 8 - 30 end
	rf.Name:SetWidth(budget); rf.State:SetWidth(budget)
	-- AD-54 5.5.3 (S-4): accepted-bid indicator, only on the open ACTIVE row; State is narrowed AFTER the budget call
	local shownAck = false
	local ack, BA = open and row.ack or nil, CommDKP.BidAck
	if ack and BA and BA.Text then
		local stateW = ceil(rf.State:GetStringWidth() or 0)
		local ackW = budget - stateW - 26                         -- 12 gap + 10 check + 4
		if stateW > 0 and ackW >= ACK_MIN_W then
			rf.State:SetWidth(stateW)
			local x = TEXT_LEFT + stateW
			rf.AckSep:ClearAllPoints(); rf.AckSep:SetPoint("TOPLEFT", rf, "TOPLEFT", x + 5, -27)
			rf.AckSep:SetColorTexture(unpack(P("line")))
			rf.AckCheck:ClearAllPoints(); rf.AckCheck:SetPoint("TOPLEFT", rf, "TOPLEFT", x + 12, -26)
			rf.Ack:ClearAllPoints(); rf.Ack:SetPoint("TOPLEFT", rf, "TOPLEFT", x + 26, -25)
			rf.Ack:SetWidth(ackW)
			local lead, value = BA.Text(ack)
			rf.Ack:SetText(Tint(GREEN, lead) .. " " .. Tint(P("gold"), value))
			shownAck = true
		end
	end
	SetShown(rf.AckSep, shownAck); SetShown(rf.AckCheck, shownAck); SetShown(rf.Ack, shownAck)
	rf.Hit:SetWidth(min(260, budget + 30))
	if open then Win:UpdateTimer(Win.lastRemaining, rf) end
	rf:Show()
end

local function PaintSection(sf, sec)
	sf:SetSize(rowW, SEC_H)
	local name = CommDKP.Widgets.StripEscapes(sec.name or "")
	sf.Name:SetText(name)
	sf.Name:SetWidth(max(40, rowW - 110))
	sf.Name:SetTextColor(unpack(P("gold")))                       -- G2-8: follows the Guild/Team palette on every paint
	local done, total = Model.Counts(sec)
	sf.Count:SetText(Str("LOOTWIN_RESOLVED_N"):format(done, total))
	sf:Show()
end

local function SubtitleText(v)
	local sec = v.sections[#v.sections]
	if not sec then return "" end
	local who = CommDKP:StripRealm(sec.announcer) or sec.announcer or "?"
	return Str("LOOTWIN_ML"):format(CommDKP.Widgets.StripEscapes(who))
end

local function AcquireRow()
	rowUsed = rowUsed + 1
	local rf = rowPool[rowUsed]
	if not rf then rf = BuildRow(rowUsed); rowPool[rowUsed] = rf end
	return rf
end
local function AcquireSection()
	secUsed = secUsed + 1
	local sf = secPool[secUsed]
	if not sf then sf = BuildSection(secUsed); secPool[secUsed] = sf end
	return sf
end

local function NeedsInfo(s)
	for _, sec in ipairs(s.sections) do
		for _, row in ipairs(sec.rows) do
			if row.icon == LD.FALLBACK_ICON and row.itemKey then return true end
		end
	end
	return false
end

------------------------------------------------
-- Footer & auto-close (D-44.2, U-4, §7.6)
------------------------------------------------
local function PaintFooter(v)
	local done, total = Model.Counts(v)
	local foot = f.Footer
	local armed = f.closeAt ~= nil
	if armed then
		local left = max(0, f.closeAt - Now())
		foot.Caption:SetText(Str("LOOTWIN_AUTOCLOSE"):format(max(1, ceil(left))))
		foot.Caption:SetTextColor(unpack(P("gold")))
		f.AutoBar:SetWidth(max(1, ((LD.WINDOW_W or 450) - 2) * min(1, left / LD.AUTO_CLOSE_SECONDS)))
		f.AutoBar:Show()
	else
		foot.Caption:SetText(total > 0 and Str("LOOTWIN_FOOTER_N"):format(done, total) or "")
		foot.Caption:SetTextColor(unpack(P("textMuted")))
		f.AutoBar:Hide()
	end
	if f.closeTone ~= (armed and "primary" or "normal") then
		f.closeTone = armed and "primary" or "normal"
		CommDKP.Widgets.StyleButton(f.FooterClose, f.closeTone)
	end
end

-- Arms only when every row of every corpse section is WINNER/DISENCHANTED/SKIPPED (so no Open Bidding / Skip can be on screen).
local function UpdateAutoClose(v)
	if Model.AllResolved(v) then
		if f.closeAt == nil and v.resolvedRev ~= f.armedRev then
			f.closeAt = Now() + LD.AUTO_CLOSE_SECONDS
			f.armedRev = v.resolvedRev
		end
	else
		f.closeAt = nil                                             -- re-bid, new corpse, any unresolved row
	end
	if f.closeAt and f:IsShown() then
		f:SetScript("OnUpdate", function(self, elapsed)
			self.acc = (self.acc or 0) + (elapsed or 0)
			if self.acc >= 0.1 then self.acc = 0; Win:Tick() end
		end)
	else
		f:SetScript("OnUpdate", nil)
	end
end

function Win:Tick()
	if not f or not f.closeAt then return end
	local left = f.closeAt - Now()
	if left <= 0 then
		if not Model.AllResolved(View()) then f.closeAt = nil; PaintFooter(View()); return end
		if f.isDragging then left = 0 else Win:Hide(); return end    -- waits for OnDragStop while dragging
	end
	PaintFooter(View())
end

------------------------------------------------
-- Public API
------------------------------------------------
function Win:Refresh()
	local s = LD.session
	if not f or not s then return end
	if not f:IsShown() then f.dirty = true; return end
	f.dirty = false
	local key = Win:ViewKey()
	local v = Model.View(s, key)
	if f.viewKey ~= key then                                        -- R-48.10.6: bucket change
		f.viewKey = key
		f.lastSections = #v.sections
		f.Body:SetVerticalScroll(0)
		if Model.AllResolved(v) then f.armedRev = s.resolvedRev; f.closeAt = nil end   -- switching to a finished bucket never auto-closes
	end
	local C = LD.Ctx                                                -- R-48.9: theme/pill follow the view's context
	local sig = C and C.Key(Win:ViewCtx()) or "~"
	if sig ~= f.ctxSig then
		f.ctxSig = sig
		if CommDKP.Widgets and CommDKP.Widgets.RepaintWindowTeam then CommDKP.Widgets.RepaintWindowTeam(f) end
	end
	local busy = LD.Busy()
	local nSec, contentH = #v.sections, 0
	for _, sec in ipairs(v.sections) do contentH = contentH + SEC_PITCH + #sec.rows * ROW_PITCH + SEC_GAP end
	local bodyH = min(contentH, MAX_BODY_H)
	local scrolls = contentH > MAX_BODY_H
	rowW = (LD.ROW_W or 434) - (scrolls and 10 or 0)
	local prevTop = f.Body:GetVerticalScroll() or 0
	local range = (f.Body.GetVerticalScrollRange and f.Body:GetVerticalScrollRange()) or 0
	local nearBottom = (range - prevTop) <= 20
	local grew = nSec > (f.lastSections or 0)
	f.lastSections = nSec

	secUsed, rowUsed = 0, 0
	local y, activeY = 0, nil
	for _, sec in ipairs(v.sections) do
		local sf = AcquireSection()
		local secOfficer = SecOfficer(sec)                          -- re-read on every paint (F-1), per section
		sf:ClearAllPoints(); sf:SetPoint("TOPLEFT", f.Child, "TOPLEFT", 0, -y)
		PaintSection(sf, sec)
		y = y + SEC_PITCH
		for _, row in ipairs(sec.rows) do
			local rf = AcquireRow()
			rf:ClearAllPoints(); rf:SetPoint("TOPLEFT", f.Child, "TOPLEFT", 0, -y)
			PaintRow(rf, row, sec, secOfficer, busy)
			if row.state == "ACTIVE" and row.phase ~= "closed" then activeY = y end
			y = y + ROW_PITCH
		end
		y = y + SEC_GAP
	end
	for i = secUsed + 1, #secPool do secPool[i]:Hide() end
	for i = rowUsed + 1, #rowPool do rowPool[i]:Hide(); rowPool[i].data = nil end
	f.Child:SetWidth(rowW); f.Child:SetHeight(max(1, y))
	f.Body:SetHeight(max(1, bodyH))
	f:SetHeight(HEADER_H + bodyH + 4 + FOOTER_H + SIDE + 6)
	f.Body:SetWidth(LD.ROW_W or 434)
	f.Subtitle:SetText(SubtitleText(v))
	local first = v.sections[1] and v.sections[1].id
	if first ~= f.firstSecId then f.firstSecId = first; f.Body:SetVerticalScroll(0) end
	if f.Body.UpdateRail then f.Body:UpdateRail() end

	-- auto-scroll: a new corpse only when the user was within 20 px of the bottom; the active row when it is off-screen (§2.6)
	if scrolls then
		if grew and nearBottom then f.Body:SetVerticalScroll(max(0, contentH - bodyH))
		elseif activeY and (activeY < prevTop or activeY + ROW_H > prevTop + bodyH) then f.Body:SetVerticalScroll(max(0, min(activeY, contentH - bodyH))) end
	end

	if NeedsInfo(s) and not Win.waitingInfo and Win.infoFrame then
		Win.waitingInfo = true
		pcall(Win.infoFrame.RegisterEvent, Win.infoFrame, "GET_ITEM_INFO_RECEIVED")
	end
	UpdateAutoClose(v)
	PaintFooter(v)
end

-- Timer text + progress rule for the ACTIVE open row (Tracker calls this every 0.2 s; also from the paint).
function Win:UpdateTimer(remaining, only)
	if not f then return end
	Win.lastRemaining = remaining
	for i = 1, rowUsed do
		local rf = rowPool[i]
		local d = rf and rf.data
		if d and d.state == "ACTIVE" and d.phase ~= "closed" and (only == nil or only == rf) then
			if type(remaining) == "number" then
				local txt, amber = Model.FormatTimer(remaining)
				rf.Timer:SetText(txt)
				rf.Timer:SetTextColor(unpack(amber and AMBER or P("gold")))
				local mx = 0
				local t = CommDKP.BidTimer
				if t and t.GetMinMaxValues then local ok, _, m = pcall(t.GetMinMaxValues, t); if ok and type(m) == "number" then mx = m end end
				local frac = (mx > 0) and max(0, min(1, 1 - remaining / mx)) or 0
				rf.ProgressRule:SetWidth(max(1, rowW * frac))
			else
				rf.Timer:SetText("")
			end
		end
	end
end

function Win:ApplyTheme()
	if not f then return end
	local Theme = CommDKP.Theme
	local sig = (f.cdkpIsPRM == true and "T" or "G") .. tostring(Theme and Theme.raw or "")
	if f.themeSig == sig then return end                          -- the 1 s poll calls onPaint every second: gate it
	f.themeSig = sig
	for _, t in ipairs(fills) do t:SetColorTexture(unpack(P(t.cdkpRole))) end
	f.dirty = true
	if f:IsShown() then Win:Refresh() end
end

function Win:Hide() if f then f:Hide() end end
function Win:IsShown() return f ~= nil and f:IsShown() == true end

-- §7.2 / F-8: show without stealing focus from the previously focused floater (BidInterface, Bidding window).
function Win:ShowPassive(cid)
	Build()
	local s = LD.session
	local newest = s and s.sections[#s.sections]
	Win.viewedCid = cid or (newest and Model.SecKey(newest)) or ActiveKey()   -- live path: the drop that triggered the show
	local prev = CommDKP.FocusedWindow
	f.dirty = true
	f:Show()
	if prev and prev ~= f and prev.IsShown and prev:IsShown() then CommDKP:FocusWindow(prev) end
end

-- Binding #3: Show() never runs inside the LOOT_OPENED event; hop one frame.
function Win:RequestShow()
	local After = C_Timer and C_Timer.After
	local function go() Win:ShowPassive(); Win:Refresh() end
	if After then After(0, go) else go() end
end

-- R-48.10.7: explicit reopen of the ACTIVE context's bucket (menu row / slash).
function Win:CountActive() local s = LD.session; return s and Model.CountFor(s, ActiveKey()) or 0 end

function Win:OpenActive()
	local s, key = LD.session, ActiveKey()
	if not s or Model.CountFor(s, key) == 0 then return false end
	Build()
	Win.viewedCid = key; f.closeAt = nil; f.armedRev = s.resolvedRev; f.dirty = true   -- reviewing a resolved bucket never re-arms the countdown
	f:Show(); Win:Refresh(); CommDKP:FocusWindow(f)
	return true
end

function Win:ToggleActive()
	local s, key = LD.session, ActiveKey()
	if not s or Model.CountFor(s, key) == 0 then return "empty" end
	if Win:IsShown() and Win:ViewKey() == key then Win:Hide(); return "closed" end
	Win:OpenActive(); return "opened"
end

function Win:SlashToggle()
	local r = Win:ToggleActive()
	if r == "empty" then CommDKP:Print(Str("LOOTDROPS_EMPTY", "No loot drops recorded yet.")) end
	return r
end
