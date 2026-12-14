if select(2, ...).AbortLoadForMigration then return end
-- LootMode.lua: pure Looting Mode describer + Loot Strip geometry/tier logic (AD-47 §2.1, §2.2, §2.4).
-- Pure Lua 5.1: no frames, no core.DB reads, no globals. Reads core.L and CommDKP.RollRules at CALL time only.
-- Load order: immediately after Modules/Bidding.lua (RollRules.lua stays immediately before Bidding.lua).
local _, core = ...
local CommDKP = core.CommDKP

local SEP = " \194\183 "          -- " · " (U+00B7)
local DASH = "\226\128\147"       -- "–" (U+2013)

local function L(key)
	local t = core.L
	local v = t and t[key]
	if v == nil then return key end
	return v
end

local LM = CommDKP.LootMode or {}
CommDKP.LootMode = LM

local COST_FULL  = { ["First Bidder"] = "FIRSTBIDDER", ["Second Bidder"] = "SECONDBIDDER", ["Second Bidder or Min"] = "SECONDBIDDERORMIN" }
local COST_COMP  = { ["First Bidder"] = "LOOTSTRIP_C_1ST", ["Second Bidder"] = "LOOTSTRIP_C_2ND", ["Second Bidder or Min"] = "LOOTSTRIP_C_2NDMIN" }
local COST_TT    = { ["First Bidder"] = "LOOTSTRIP_TT_COST_FIRST", ["Second Bidder"] = "LOOTSTRIP_TT_COST_SECOND", ["Second Bidder or Min"] = "LOOTSTRIP_TT_COST_SECONDMIN" }
local MAXB       = { ["Max DKP"] = "MAXBIDBEHAVIORMAXDKP", ["Max Item Value"] = "MAXBIDBEHAVIORMAXITEMVALUE", ["Min(Max DKP, Max Item Value)"] = "MAXBIDBEHAVIORMIN" }

local function costKey(m)
	local c = m.CostSelection
	if COST_FULL[c] == nil then c = "Second Bidder" end
	return c
end

local function minMax(rolls)
	rolls = type(rolls) == "table" and rolls or {}
	return tonumber(rolls.min) or 1, tonumber(rolls.max) or 100, rolls
end

-- Roll range text for the tooltip fact (Ni Karma uses min-max).
local function rangeText(m)
	local mn, mx, rolls = minMax(m.rolls)
	if m.RollMode ~= "Ni Karma" then
		if rolls.UsePerc then return L("LOOTSTRIP_PCTDKP") end
		if tonumber(rolls.max) == 0 then return L("LOOTSTRIP_RANGEDKP"):format(mn) end
	end
	return mn .. DASH .. mx
end

-- Roll text inside the full/compact body (mode 3).
local function rollText(m)
	if m.RollMode == "Ni Karma" then return "Ni Karma" end
	local mn, mx, rolls = minMax(m.rolls)
	if rolls.UsePerc then return L("LOOTSTRIP_PCTDKP") end
	if tonumber(rolls.max) == 0 then return "Default" .. SEP .. L("LOOTSTRIP_RANGEDKP"):format(mn) end
	return "Default" .. SEP .. mn .. DASH .. mx
end

-- dctx = { modes = <table|nil>, scope = "guild"|"team", canEdit = bool, stale = bool }
function LM:Describe(dctx)
	dctx = type(dctx) == "table" and dctx or {}
	local m = dctx.modes
	local RR = CommDKP.RollRules
	local out = {
		known = type(m) == "table" and type(m.mode) == "string",
		prefix = L("LOOTSTRIP_PREFIX"),
		facts = {},
		stale = dctx.stale == true,
		click = dctx.canEdit == true,
	}
	local full, compact, family
	if out.known then
		local mode = m.mode
		if mode == "Minimum Bid Values" then
			local ck = costKey(m)
			full = L("MINIMUMBID") .. SEP .. L(COST_FULL[ck])
			compact = L("LOOTSTRIP_C_MINBID") .. SEP .. L(COST_COMP[ck])
			family = "min"
		elseif mode == "Static Item Values" then
			full = L("STATICITEMVALUESHEAD")
			compact = L("LOOTSTRIP_C_STATIC")
			family = "static"
		elseif mode == "Roll Based Bidding" then
			local r = rollText(m)
			full = L("LOOTSTRIP_ROLLBASED") .. SEP .. r
			compact = L("ROLL") .. SEP .. r
			family = "roll"
		elseif RR.IsZeroSumRoll(m) then
			full = L("ZEROSUMHEAD") .. SEP .. L("ROLL") .. SEP .. (m.RollMode or "Default")
			compact = full
			family = "roll"
		elseif mode == "Zero Sum" and m.ZeroSumBidType == "Static" then
			full = L("ZEROSUMHEAD") .. SEP .. L("STATIC")
			compact = full
			family = "static"
		elseif mode == "Zero Sum" and m.ZeroSumBidType == "Minimum Bid" then
			local ck = costKey(m)
			full = L("ZEROSUMHEAD") .. SEP .. L("MINIMUMBID") .. SEP .. L(COST_FULL[ck])
			compact = L("ZEROSUMHEAD") .. SEP .. L("LOOTSTRIP_C_MINBID") .. SEP .. L(COST_COMP[ck])
			family = "min"
		else
			out.known = false
		end
	end

	if not out.known then
		out.full = L("LOOTSTRIP_WAITING")
		out.compact = L("LOOTSTRIP_C_WAITING")
		out.title = out.prefix .. " " .. out.full
		out.desc = nil
		out.wait = dctx.scope == "team" and L("LOOTSTRIP_TT_WAIT_TEAM") or L("LOOTSTRIP_TT_WAIT_GUILD")
		return out
	end

	out.full, out.compact = full, compact
	out.title = out.prefix .. " " .. full
	out.desc = L("LOOTSTRIP_TT_DESC")

	local f = out.facts
	if family == "min" then
		f[#f + 1] = L("LOOTSTRIP_TT_COST"):format(L(COST_TT[costKey(m)]))
	elseif family == "static" then
		f[#f + 1] = L("LOOTSTRIP_TT_COST"):format(L("LOOTSTRIP_TT_COST_FIXED"))
	else
		f[#f + 1] = L("LOOTSTRIP_TT_ROLL"):format(rangeText(m))
	end
	local mb = MAXB[m.MaxBehavior] or MAXB["Max DKP"]
	f[#f + 1] = L("LOOTSTRIP_TT_MAXBID"):format(L(mb))
	f[#f + 1] = L("LOOTSTRIP_TT_SUBZERO"):format(m.SubZeroBidding == true and L("LOOTSTRIP_ON") or L("LOOTSTRIP_OFF"))
	local n = tonumber(m.AntiSnipe) or 0
	if n > 0 then f[#f + 1] = L("LOOTSTRIP_TT_ANTISNIPE"):format(n) end
	return out
end

-- ===== Loot Strip geometry / ladder (window coordinates) =====
local LS = CommDKP.LootStrip or {}
CommDKP.LootStrip = LS
LS.GAP, LS.MIN_T4, LS.CHIP = 12, 56, 22
LS.PAD_L, LS.GLYPH, LS.GLYPH_GAP, LS.PAD_R, LS.CHEV = 8, 14, 6, 8, 16
LS.CHROME = LS.PAD_L + LS.GLYPH + LS.GLYPH_GAP + LS.PAD_R          -- 36

-- Full strip width of one tier from a measured text width.
function LS.TierWidth(textW, chevron) return LS.CHROME + math.ceil(textW) + (chevron and LS.CHEV or 0) end

-- Guild: right edge = window right - 16; nothing to the left except the medallion (x <= 48).
function LS.GuildGeometry(winW)
	local stripRight, leftLimit = winW - 16, 40                    -- 40 + GAP = 52
	return stripRight, leftLimit, stripRight - (leftLimit + LS.GAP)
end

-- Teams: o = { winW, pickerW, badgeW, pipShown, pipLabelW (nil = hidden), trayDot, syncW (nil = no Sync Now), syncGap }
function LS.TeamsGeometry(o)
	local stripRight = o.winW - 4 - 12 - (o.trayDot and 18 or 0)
	local x = 4 + 52 + o.pickerW                                   -- picker right
	x = x + 14 + o.badgeW                                          -- badge right
	if o.pipShown then
		x = x + 14 + 16                                            -- pip right
		if o.pipLabelW then x = x + 6 + math.ceil(o.pipLabelW) end -- label right
	end
	if o.syncW then x = x + (o.syncGap or 0) + o.syncW end         -- Sync Now right (AD-70 §8.4)
	local leftLimit = x                                            -- raw right edge of the left cluster (no gap)
	return stripRight, leftLimit, stripRight - (leftLimit + LS.GAP)
end

-- returns tier (1..5), width (0 = hidden), labelW (tier 4 only)
function LS.PickTier(w1, w2, w3, avail)
	w2 = math.min(w2, w1); w3 = math.min(w3, w2)
	if avail >= w1 then return 1, w1 end
	if avail >= w2 then return 2, w2 end
	if avail >= w3 then return 3, w3 end
	if avail >= LS.MIN_T4 then return 4, avail, avail - LS.CHROME end
	if avail >= LS.CHIP then return 5, LS.CHIP end
	return 5, 0
end

-- Stale coupling (AC-42.6): dim when settings may be out of date.
LS.GUILD_STALE = { behind = true, unverified = true, diverged = true }
function LS.IsStale(mode, state, peers)
	if mode == "guild" then return LS.GUILD_STALE[state] == true end
	return state == "BEHIND" or (state == "OFFLINE" and (tonumber(peers) or 0) >= 1)
end
