if select(2, ...).AbortLoadForMigration then return end
-- RollRules.lua: shared roll-mode helper (AD-45 §5). Pure Lua 5.1: no frames, no core.DB reads, no globals.
-- Callers pass `modes` / `rolls` tables. Load order: immediately before Modules/Bidding.lua.
local _, core = ...
local CommDKP = core.CommDKP
local R = {}
CommDKP.RollRules = R
local floor = math.floor

-- Mode predicates. m = a modes table (core.DB.modes or a received copy); nil-safe.
function R.IsZeroSumRoll(m)
	return type(m) == "table" and m.mode == "Zero Sum"
		and m.ZeroSumBidType == "Static" and m.ZeroSumRoll == true
end

function R.IsRollCapture(m)
	return type(m) == "table" and (m.mode == "Roll Based Bidding" or R.IsZeroSumRoll(m))
end

function R.BidStyle(m) -- "roll" | "min" | "static"
	if R.IsRollCapture(m) then return "roll" end
	if type(m) == "table" and (m.mode == "Minimum Bid Values"
		or (m.mode == "Zero Sum" and m.ZeroSumBidType == "Minimum Bid")) then
		return "min"
	end
	return "static"
end

-- Balance-based: the maximum depends on the balance.
function R.IsBalanceBased(rolls)
	return type(rolls) == "table" and (rolls.UsePerc == true or tonumber(rolls.max) == 0)
end

-- The one roll range. Integers, 1 <= lo <= hi.
function R.Range(rolls, dkp)
	rolls = type(rolls) == "table" and rolls or {}
	local d   = tonumber(dkp) or 0
	local mn  = tonumber(rolls.min) or 1
	local mx  = tonumber(rolls.max) or 100
	local add = tonumber(rolls.AddToMax) or 0
	local lo, hi
	if rolls.UsePerc then
		lo = (mn == 0 or mn == 1) and 1 or d * (mn / 100)
		hi = d * (mx / 100) + add
	else
		lo = mn
		hi = (mx == 0) and (d + add) or (mx + add)
	end
	lo, hi = floor(lo), floor(hi)
	if hi < 1 then hi = 1 end
	if lo < 1 then lo = 1 end
	if lo > hi then lo = hi end
	return lo, hi
end

-- A roll value as a number: 45, "45", "45 (1-100)" (Loot History) -> 45; else 0.
function R.RollValue(v)
	if type(v) == "number" then return v end
	return tonumber(v) or tonumber(tostring(v or ""):match("^%s*(%d+)")) or 0
end

-- Field-driven comparator for bid-list entries (independent of the local mode).
function R.CompareEntries(a, b)
	if a.roll ~= nil and b.roll ~= nil then return R.RollValue(a.roll) > R.RollValue(b.roll) end
	if a.bid ~= nil and b.bid ~= nil then return (tonumber(a.bid) or 0) > (tonumber(b.bid) or 0) end
	return (tonumber(a.dkp) or 0) > (tonumber(b.dkp) or 0)
end

-- Highest roll and how many entries share it (n >= 2 means a tie).
function R.TopTie(list)
	local top, n = nil, 0
	for _, e in ipairs(list or {}) do
		local v = e.roll ~= nil and R.RollValue(e.roll) or nil
		if v then
			if top == nil or v > top then top, n = v, 1 elseif v == top then n = n + 1 end
		end
	end
	return top, n
end
