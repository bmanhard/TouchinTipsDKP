if select(2, ...).AbortLoadForMigration then return end
local _, core = ...;
local _G = _G;
local CommDKP = core.CommDKP;
local CommDKPApi = core.CommDKPApi;
local L = core.L;
local W = CommDKP.Widgets
local LibDD = LibStub:GetLibrary("LibUIDropDownMenu-4.0");
local DD = CommDKP.DD                     -- AD-19.2 (012b): kit selector protocol for the Boss dropdown

local Bids_Submitted = {};
local lastTie = nil   -- AD-45 §6.5: "top:n" of the tie last announced to the auctioneer; reset in ClearBidWindow
local upper = string.upper
local width, height, numrows = 352, 18, 13   -- §12.4.3 Bids card: 13 x 18 px rows (352 wide + the rail lane)
-- AD-22.8.3 (CDKP-015d, BR-084.3/084.4): Bids-table secondary text (rank, row number) = palette textMuted at
-- full alpha, read at call time so it follows core.Palette. File-local: no Widgets.lua / Core.lua change.
local MUTED_FALLBACK = { 0.725, 0.655, 0.537, 1 } -- #B9A789 = Core.lua TEXT_MUTED
local function MutedRGBA()
  local tm = (core.Palette and core.Palette.textMuted) or MUTED_FALLBACK
  return tm[1], tm[2], tm[3], 1 -- alpha forced to 1 (BR-084.4: never translucent)
end
local function ToByte(v)
  v = math.floor((tonumber(v) or 0) * 255 + 0.5)
  if v < 0 then return 0 elseif v > 255 then return 255 end
  return v
end
local function MutedHex() -- Forever/Legacy textMuted -> "|cffb9a789"
  local r, g, b = MutedRGBA()
  return string.format("|cff%02x%02x%02x", ToByte(r), ToByte(g), ToByte(b))
end
local CurrItemForBid;
local CurrItemIcon;
local SelectedBidder = {}
local CurZone;
local Timer = 0;
local timerToggle = 0;
local mode;
local events = CreateFrame("Frame", "BiddingEventsFrame");
local menuFrame = LibDD:Create_UIDropDownMenu("CommDKPBidWindowMenuFrame", UIParent)
CommDKP.Widgets.RegisterContextMenu(menuFrame) -- CDKP-019 (AD-27.2.3)
local hookedSlots = {}

function CommDKPApi:SetPriceListApi(api)
  if api.GetItemPrice ~= nil then
    CommDKPApi.pricelist = api
    return true
  end
  return false
end

local function UpdateBidWindow()
  core.BiddingWindow.item:SetText(CurrItemForBid)
  core.BiddingWindow.itemIcon:SetTexture(CurrItemIcon)
end

-- AD-19.2 (012b) / BR-12.10.2: open, new item and Clear Window all reset the Boss dropdown to the last kill.
-- Read-only: never writes bossargs / core.LastKilledBoss (PM-12.5).
-- AD-51: loot source first (session), then the boss cursor (bossargs persisted, core.* fallback); never writes either.
local function ResetBiddingBoss()
  local b = core.BiddingWindow and core.BiddingWindow.boss
  if not b then return end
  local args = core.DB and core.DB.bossargs or {}
  local boss = CommDKP:GetLootSourceName() or ((args.LastKilledBoss and args.LastKilledBoss ~= "") and args.LastKilledBoss) or core.LastKilledBoss
  local zone = (args.CurrentRaidZone and args.CurrentRaidZone ~= "") and args.CurrentRaidZone or core.CurrentRaidZone
  b.cdkpZone = zone or ""
  b:SetText(boss or "")
end

function CommDKP:BidsSubmitted_Get()
  return Bids_Submitted;
end

function CommDKP:BidsSubmitted_Clear()
  Bids_Submitted = {};
end

-- CDKP-036 (AD-42 §4): the PRM namespace while a Community Team context executes, else nil (Guild Mode).
local function PRMExec()
  local PRM = CommDKP.PRM
  if PRM and PRM:IsPRMContext(PRM:GetExecContext()) then return PRM end
end

-- AD-42 §4.2: bidder identity. PRM uses the canonical name and never scans the guild roster (B-21).
local function BidderName(name)
  local PRM = PRMExec()
  if PRM then return PRM.Store.CanonicalName(name) or name end
  name = CommDKP:StripRealm(name) or name           -- AD-9.6: removes server name from name if exists
  return CommDKP:ResolveRosterName(name) or name    -- AD-13.3: multi-word Forever names
end

-- AD-54 D-54.3: the bidder's own entry in this auction's list as an ack value (nil = none), and the stored name.
local function OwnAck(name)
  local BA = CommDKP.BidAck
  if not BA then return nil, nil end
  name = BidderName(name)                                   -- the same normalization the handler uses (AD-42 §4.2)
  for i = 1, #Bids_Submitted do
    local e = Bids_Submitted[i]
    if e and CommDKP:SamePlayer(e.player, name) then
      local cost = core.BiddingWindow and core.BiddingWindow.cost and core.BiddingWindow.cost:GetNumber() or nil
      return BA.EntryAck(e, core.DB.modes, cost), e.player
    end
  end
  return nil, nil
end

-- AD-42 §4.2 (E-7): bid list sharing. Guild: sent at once. PRM: at most one per second (trailing, latest state);
-- final = true drops the pending flush and sends at once.
local pendingShare = nil                 -- { ctx = team context the scheduled flush belongs to }

local function SendBidCopy()
  local copy = {}
  for i = 1, #Bids_Submitted do copy[i] = Bids_Submitted[i] end
  CommDKP.Sync:SendData("CommDKPBidShare", copy)
end

local function ShareBids(final)
  local PRM = PRMExec()
  if not PRM then
    CommDKP.Sync:SendData("CommDKPBidShare", Bids_Submitted)
    return
  end
  if final then
    pendingShare = nil
    SendBidCopy()
    return
  end
  local ctx = PRM:GetExecContext()
  if pendingShare and PRM:SameContext(pendingShare.ctx, ctx) then return end
  local token = { ctx = ctx }
  pendingShare = token
  C_Timer.After(1, function()
    if pendingShare ~= token then return end             -- cancelled by a final flush, or superseded
    pendingShare = nil
    PRM:WithContext(token.ctx, SendBidCopy)
  end)
end

-- AD-42 §4.1: the auction is over. Releases core.AuctionCtx and, for a Community Team, flushes the final bid list.
local function EndAuctionContext()
  local ctx = core.AuctionCtx
  core.AuctionCtx = nil
  local PRM = CommDKP.PRM
  if not (PRM and ctx and PRM:IsPRMContext(ctx)) then return end
  PRM:WithContext(ctx, function()
    -- an award has already emptied the list: with nothing pending, raiders keep what they see (as in Guild Mode)
    if core.DB.modes.BroadcastBids and (pendingShare or #Bids_Submitted > 0) then ShareBids(true) end
  end)
end

local function Roll_OnEvent(self, event, arg1, ...)
  if event == "CHAT_MSG_SYSTEM" and core.BidInProgress then
    -- CDKP-003: system text can be a Secret Value in restricted contexts; never pattern-match it.
    if issecretvalue and issecretvalue(arg1) then return end

    -- corrects roll pattern for german clients (local copy: never write to Blizzard's global string, it taints it)
    local rollResult = (GetLocale() == 'deDE') and "%s w\195\188rfelt. Ergebnis: %d (%d-%d)" or RANDOM_ROLL_RESULT
    local pattern = string.gsub(rollResult, "[%(%)-]", "%%%1")
    pattern = string.gsub(pattern, "%%s", "(.+)")
    pattern = string.gsub(pattern, "%%d", "%(%%d+%)")

    for name, roll, low, high in string.gmatch(arg1, pattern) do
      name = BidderName(name)                          -- AD-13.3 / AD-42 §4.2
      local tbl = CommDKP:GetTable(CommDKP_DKPTable, true)
      local search = CommDKP:Table_Search(tbl, name)
      if not search then
        -- D-39.B: a non-roster roller is refused BEFORE any range maths indexes the roster row
        CommDKP:SendChat(L["NAMENOTFOUND"], "WHISPER", nil, name)
        -- AD-45 §6.1 / Q-45.4: a team auction also asks the officers about the unlisted roller
        local prm = CommDKP.PRM
        if core.AuctionCtx and core.AuctionCtx.teamId and prm and prm.Raid and prm.Raid.NoteNotOnRoster then
          prm.Raid:NoteNotOnRoster(core.AuctionCtx.teamId, name)
        end
        return
      end
      local dkp = tbl[search[1][1]].dkp
      local lo, hi = CommDKP.RollRules.Range(core.DB.modes.rolls, dkp)      -- D-39.D: the one range
      if tonumber(low) > lo or tonumber(high) > hi then
        CommDKP:SendChat(L["ROLLDECLINED"].." "..lo.."-"..hi..".", "WHISPER", nil, name)
        return
      end

      if core.DB.modes.mode == "Roll Based Bidding" and core.BiddingWindow.cost:GetNumber() > dkp and not core.DB.modes.SubZeroBidding and core.DB.modes.costvalue ~= "Percent" then
        CommDKP:SendChat(L["ROLLNOTACCEPTED"].." "..dkp.." "..L["DKP"]..".", "WHISPER", nil, name)
        return
      end

      if not CommDKP:Table_Search(Bids_Submitted, name) then
        local r = tonumber(roll)                          -- D-39.A: store and compare numbers, never strings
        if core.DB.modes.AnnounceBid and (not Bids_Submitted[1] or r > CommDKP.RollRules.RollValue(Bids_Submitted[1].roll)) then
          local msgTarget = "RAID";
          if core.DB.modes.AnnounceRaidWarning then
            msgTarget = "RAID_WARNING";
          end

          if not core.DB.modes.AnnounceBidName then
            CommDKP:SendChat(L["NEWHIGHROLL"].." "..r.." ("..low.."-"..high..")", msgTarget)
          else
            CommDKP:SendChat(L["NEWHIGHROLLER"].." "..name..": "..r.." ("..low.."-"..high..")", msgTarget)
          end
        end
        local entry = {player=name, roll=r, range=" ("..low.."-"..high..")"}
        if CommDKP.RollRules.IsZeroSumRoll(core.DB.modes) then entry.dkp = dkp end   -- AD-45 §3.3.1
        table.insert(Bids_Submitted, entry)
        local BA = CommDKP.BidAck
        if BA then BA:Sync(name, nil, (OwnAck(name))) end           -- AD-54: roll accepted (Q-49.3)
        if core.DB.modes.BroadcastBids then
          ShareBids()
        end
      else
        CommDKP:SendChat(L["ONLYONEROLLWARN"], "WHISPER", nil, name)
      end
      CommDKP:BidScrollFrame_Update()
    end
  end
end

local function BidCmd(...)
  local _, cmd = string.split(" ", ..., 2)

  if tonumber(cmd) then
    cmd = tonumber(cmd) -- converts it to a number if it's a valid numeric string
  elseif cmd then
    cmd = cmd:trim()
  end

  return cmd;
end

function CommDKP_CHAT_MSG_WHISPER(text, ...)
  local name = ...;
  -- CDKP-003 (AC-3): refuse Secret Value text/sender before any string operation.
  if issecretvalue and (issecretvalue(text) or (name ~= nil and issecretvalue(name))) then
    if core.IsOfficer then CommDKP:Print(L["BIDDINGLOCKED"]) end
    return
  end
  local cmd;
  local dkp;
  local seconds;
  local response = L["ERRORPROCESSING"];
  
  mode = core.DB.modes.mode;

  -- AD-42 §4.2: a Community Team uses the canonical name and never scans the guild roster (B-21)
  local PRM = CommDKP.PRM
  local inTeam = PRM and PRM:IsPRMContext(PRM:GetExecContext())
  if inTeam then
    name = PRM.Store.CanonicalName(name) or name
  else
    name = CommDKP:StripRealm(name) or name   -- AD-9.6: removes server name from name if exists
    name = CommDKP:ResolveRosterName(name) or name   -- AD-13.3: multi-word Forever names
  end

  if string.find(text, "!bid") == 1 and CommDKP:CanManage("bid.run") then
    if core.BidInProgress then
      -- AD-45 §6.2 (Q-45.6): in a roll auction !bid never inserts or charges; it replies with the roll range
      local R = CommDKP.RollRules
      if R.IsRollCapture(core.DB.modes) then
        local reply
        if BidCmd(text) == "cancel" then
          reply = L["ROLLNOCANCEL"]
        else
          local d = tonumber(CommDKP:GetPlayerDKP(name))
          if not d then
            reply = L["INVALIDPLAYER"]
          else
            local lo, hi = R.Range(core.DB.modes.rolls, d)
            reply = (L["ROLLUSERANDOM"]):format(lo, hi)
          end
        end
        CommDKP:SendChat(reply, "WHISPER", nil, name)
        return
      end
      cmd = BidCmd(text)
      if (mode == "Static Item Values" and cmd ~= "cancel") or (mode == "Zero Sum" and cmd ~= "cancel" and core.DB.modes.ZeroSumBidType == "Static") then
        cmd = nil;
      end
      if cmd == "cancel" and core.DB.modes.mode ~= "Roll Based Bidding" then
        local flagCanceled = false
        for i=1, #Bids_Submitted do           -- !bid cancel will cancel their bid
          if Bids_Submitted[i] and CommDKP:SamePlayer(Bids_Submitted[i].player, name) then
            table.remove(Bids_Submitted, i)
            if core.DB.modes.BroadcastBids then
              ShareBids()
            end
            CommDKP:BidScrollFrame_Update()
            response = L["BIDCANCELLED"]
            flagCanceled = true
            --CommDKP:SendChat(response, "WHISPER", nil, name)
            --return;
          end
        end
        if not flagCanceled then
          response = L["NOTSUBMITTEDBID"]
        end
      elseif cmd == "cancel" and core.DB.modes.mode == "Roll Based Bidding" then
        response = L["CANTCANCELROLL"]
      end
      dkp = tonumber(CommDKP:GetPlayerDKP(name))
      if not dkp then    -- exits function if player is not on the DKP list
        -- AD-43 §6.1 (BR-37.3): officers are asked about an unlisted group member; may send NOROSTER, never an op
        if inTeam and cmd ~= "cancel" and PRM.Raid and core.AuctionCtx and PRM:IsPRMContext(core.AuctionCtx) then
          PRM.Raid:NoteNotOnRoster(core.AuctionCtx.teamId, name)
        end
        CommDKP:SendChat(L["INVALIDPLAYER"], "WHISPER", nil, name)
        return
      end

      if (tonumber(cmd) and (core.BiddingWindow.maxBid == nil or tonumber(cmd) <= core.BiddingWindow.maxBid:GetNumber() or core.BiddingWindow.maxBid:GetNumber() == 0)) or ((mode == "Static Item Values" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Static")) and not cmd) then
        if dkp then
          if (cmd and cmd <= dkp) or (core.DB.modes.SubZeroBidding == true and dkp >= 0) or (core.DB.modes.SubZeroBidding == true and core.DB.modes.AllowNegativeBidders == true) or (mode == "Static Item Values" and dkp > 0 and (dkp > core.BiddingWindow.cost:GetNumber() or core.DB.modes.SubZeroBidding == true or core.DB.modes.costvalue == "Percent")) or ((mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Static") and not cmd) then
            if (cmd and core.BiddingWindow.minBid and tonumber(core.BiddingWindow.minBid:GetNumber()) <= cmd) or mode == "Static Item Values" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Static") or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Minimum Bid" and cmd >= core.BiddingWindow.minBid:GetNumber()) then
              for i=1, #Bids_Submitted do           -- checks if a bid was submitted, removes last bid if it was
                if (not (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Static")) and Bids_Submitted[i] and CommDKP:SamePlayer(Bids_Submitted[i].player, name) and Bids_Submitted[i].bid < cmd then
                  table.remove(Bids_Submitted, i)
                elseif (not (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Static")) and Bids_Submitted[i] and CommDKP:SamePlayer(Bids_Submitted[i].player, name) and Bids_Submitted[i].bid >= cmd then
                  CommDKP:SendChat(L["BIDEQUALORLESS"], "WHISPER", nil, name)
                  return
                end
              end
              if mode == "Minimum Bid Values" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Minimum Bid") then
                if core.DB.modes.AnnounceBid and ((Bids_Submitted[1] and Bids_Submitted[1].bid < cmd) or not Bids_Submitted[1]) then
                  local msgTarget = "RAID";
                  if core.DB.modes.AnnounceRaidWarning then
                    msgTarget = "RAID_WARNING";
                  end

                  if not core.DB.modes.AnnounceBidName then
                    CommDKP:SendChat(L["NEWHIGHBID"].." "..cmd.." DKP", msgTarget)
                  else
                    CommDKP:SendChat(L["NEWHIGHBIDDER"].." "..name.." ("..cmd.." DKP)", msgTarget)
                  end
                end
                if core.DB.modes.DeclineLowerBids and Bids_Submitted[1] and cmd <= Bids_Submitted[1].bid then   -- declines bids lower than highest bid
                  response = "Bid Declined! Current highest bid is "..Bids_Submitted[1].bid;
                else
                  table.insert(Bids_Submitted, {player=name, bid=cmd})
                  response = L["YOURBIDOF"].." "..cmd.." "..L["DKPWASACCEPTED"].."."
                end
                if core.DB.modes.BroadcastBids then
                  ShareBids()
                end
                if Timer ~= 0 and Timer > (core.BiddingWindow.bidTimer:GetText() - 10) and core.DB.modes.AntiSnipe > 0 then
                  seconds = core.BiddingWindow.bidTimer:GetText().."{"..core.DB.modes.AntiSnipe
                  if core.BiddingWindow.maxBid:GetNumber() ~= 0 then
                    CommDKP:BroadcastBidTimer(seconds, core.BiddingWindow.item:GetText().." Min Bid: "..core.BiddingWindow.minBid:GetText().." Max Bid: "..core.BiddingWindow.maxBid:GetText(), core.BiddingWindow.itemIcon:GetTexture());
                  else
                    CommDKP:BroadcastBidTimer(seconds, core.BiddingWindow.item:GetText().." Min Bid: "..core.BiddingWindow.minBid:GetText(), core.BiddingWindow.itemIcon:GetTexture());
                  end
                end
              elseif mode == "Static Item Values" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Static") then
                if core.DB.modes.AnnounceBid and ((Bids_Submitted[1] and Bids_Submitted[1].dkp < dkp) or not Bids_Submitted[1]) then
                  local msgTarget = "RAID";
                  if core.DB.modes.AnnounceRaidWarning then
                    msgTarget = "RAID_WARNING";
                  end

                  if not core.DB.modes.AnnounceBidName then
                    CommDKP:SendChat(L["NEWHIGHBID"].." "..dkp.." DKP", msgTarget)
                  else
                    CommDKP:SendChat(L["NEWHIGHBIDDER"].." "..name.." ("..dkp.." DKP)", msgTarget)
                  end
                end
                table.insert(Bids_Submitted, {player=name, dkp=dkp})
                if core.DB.modes.BroadcastBids then
                  ShareBids()
                end
                response = L["BIDWASACCEPTED"]

                if Timer ~= 0 and Timer > (core.BiddingWindow.bidTimer:GetText() - 10) and core.DB.modes.AntiSnipe > 0 then
                  seconds = core.BiddingWindow.bidTimer:GetText().."{"..core.DB.modes.AntiSnipe
                  CommDKP:BroadcastBidTimer(seconds, core.BiddingWindow.item:GetText().." Extended", core.BiddingWindow.itemIcon:GetTexture());
                end
              end
              CommDKP:BidScrollFrame_Update()
            else
              response = L["BIDDENIEDMINBID"].." "..core.BiddingWindow.minBid:GetNumber().."!"
            end
          elseif core.DB.modes.SubZeroBidding == true and dkp < 0 then
            response = L["BIDDENIEDNEGATIVE"].." ("..dkp.." "..L["DKP"]..")."
          else
            response = L["BIDDENIEDONLYHAVE"].." "..dkp.." "..L["DKP"]
          end
        end
      elseif not cmd and (mode == "Minimum Bid Values" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Minimum Bid")) then
        response = L["BIDDENIEDNOVALUE"]
      elseif cmd ~= "cancel" and (tonumber(cmd) and tonumber(cmd) > core.BiddingWindow.maxBid:GetNumber()) then
        response = L["BIDDENIEDEXCEEDMAX"].." "..core.BiddingWindow.maxBid:GetNumber().." "..L["DKP"].."."
      else
        if cmd ~= "cancel" then
          response = L["BIDDENIEDINVALID"]
        end
      end
      CommDKP:SendChat(response, "WHISPER", nil, name)
    else
      CommDKP:SendChat(L["NOBIDINPROGRESS"], "WHISPER", nil, name)
    end
  elseif string.find(text, "!dkp") == 1 and CommDKP:CanManage("any.officer") then
    cmd = tostring(BidCmd(text))

    if cmd and cmd:gsub("%d+", "") == "" then
      return CommDKP_CHAT_MSG_WHISPER("!bid "..cmd, name)
    elseif cmd and strtrim(cmd) ~= "nil" and strtrim(cmd) ~= "" then    -- allows command if it has content
      cmd = strtrim(cmd)                                  -- AD-15.4(b): keep the inner First/Last space
      if not inTeam then cmd = CommDKP:ResolveRosterName(cmd) or cmd end   -- a team resolves on its own roster
      CommDKP:WhisperAvailableDKP(name, cmd);
      return;
    else
      CommDKP:WhisperAvailableDKP(name);
      return;
    end

    CommDKP:SendChat(response, "WHISPER", nil, name)
  end


end

-- AD-54 §5.1.2: accepted-bid acknowledgement around the handler above (installed once). The body is unchanged.
do
  local body = CommDKP_CHAT_MSG_WHISPER
  local depth = 0                                           -- `!dkp <n>` re-enters the global: one ack, from the outer call
  local function WithStack(e) return (debugstack and (tostring(e) .. "\n" .. debugstack(2))) or e end
  CommDKP_CHAT_MSG_WHISPER = function(text, ...)
    local sender, BA = ..., CommDKP.BidAck
    if depth > 0 or not (BA and core.BidInProgress and BA:IsOpen()) or type(text) ~= "string" or type(sender) ~= "string"
        or (issecretvalue and (issecretvalue(text) or issecretvalue(sender))) then
      return body(text, ...)
    end
    local n, args = select("#", ...), { ... }
    local before, beforeName = OwnAck(sender)
    depth = depth + 1
    local ok, err = xpcall(function() body(text, unpack(args, 1, n)) end, WithStack)
    depth = depth - 1
    if not ok then error(err, 0) end                        -- identical failure behaviour (F-54.2)
    local after, afterName = OwnAck(sender)
    BA:Sync(afterName or beforeName or BidderName(sender), before, after)
  end
end

-- AD-42 §4.2: a !dkp argument on the executing team's roster: exact name, else case-insensitive full name, else a
-- unique first word (E-2). nil when nothing (or more than one first name) matches.
local function FindTeamRow(arg)
  local want, oneWord = arg:lower(), not arg:find(" ", 1, true)
  local full, first, hits = nil, nil, 0
  for _, row in ipairs(CommDKP:GetTable(CommDKP_DKPTable, true)) do
    local player = type(row) == "table" and row.player
    if type(player) == "string" then
      if player == arg then return row end
      local lp = player:lower()
      if lp == want then full = full or row
      elseif oneWord and lp:match("^(%S+)") == want then first, hits = row, hits + 1 end
    end
  end
  if full then return full end
  if hits == 1 then return first end
end

-- The v1.0.0 Roll Based Bidding range text for a balance, from the executing context's roll settings.
local function RollRangeText(dkp)
  local rolls = core.DB.modes.rolls
  local perc = ""
  if rolls.UsePerc then perc = " ("..rolls.min.."% - "..rolls.max.."%)" end
  local lo, hi = CommDKP.RollRules.Range(rolls, dkp)   -- D-39.D: the range the capture enforces
  return L["USE"].." /random "..lo.."-"..hi.." "..L["TOBID"].." "..perc.."."
end

local function TeamLabel(team)
  local name = team and team.meta and team.meta.name
  return name and W.StripEscapes(name) or L.PRMTEAMFALLBACK or "Community Team"
end

local function SharesOthers(team)
  return not (team and team.db and team.db.prm and team.db.prm.allowDkpOthers == false)
end

local MAX_OTHER_TEAMS = 2

-- Up to MAX_OTHER_TEAMS rows from my other active teams where I am an officer, sorted by team name.
local function OtherTeamBalances(PRM, activeId, target, own)
  local found = {}
  for _, teamId in ipairs(PRM.Store:ListTeamIds()) do
    local ctx = teamId ~= activeId and PRM:TeamContext(teamId)
    if ctx and CommDKP:CanManage("any.officer", nil, ctx) then          -- false unless active and I am an officer
      local team = PRM:ResolveTeam(teamId)
      if own or SharesOthers(team) then
        local dkp = PRM:WithContext(ctx, function()
          local row = FindTeamRow(target)
          if row and row.player:lower() == target:lower() then return CommDKP_round(row.dkp, core.DB.modes.rounding) end
        end)
        if dkp then found[#found + 1] = { name = TeamLabel(team), id = teamId, dkp = dkp } end
      end
    end
  end
  table.sort(found, function(a, b)
    local x, y = a.name:lower(), b.name:lower()
    if x ~= y then return x < y end
    return a.id < b.id
  end)
  for i = #found, MAX_OTHER_TEAMS + 1, -1 do found[i] = nil end
  return found
end

-- AD-42 §4.3 (BR-36.5, AC-36.7): !dkp answered from the active Community Team. Guild data is never appended.
local function WhisperTeamDKP(PRM, name, cmd)
  local ctx = PRM:GetExecContext()
  local team = PRM:ResolveTeam(ctx.teamId)
  if not team then return end
  local asker = PRM.Store.CanonicalName(name) or name
  local target = PRM.Store.CanonicalName(cmd or asker) or cmd or asker
  local row = FindTeamRow(target)
  if row then target = row.player end
  local own = target:lower() == asker:lower()
  local function reply(line) CommDKP:SendChat(line, "WHISPER", nil, name) end

  if not own and not SharesOthers(team) then            -- the same line whether or not the target exists
    reply((L.PRMDKP_PRIVATE or "TouchinTips DKP: %s does not share other players' DKP."):format(TeamLabel(team)))
    return
  end
  if not row then
    reply("TouchinTips DKP: "..L["PLAYERNOTFOUND"])
    return
  end
  reply((L.PRMDKP_HAS or "TouchinTips DKP: %s has %s DKP in %s."):format(
    W.StripEscapes(row.player), tostring(CommDKP_round(row.dkp, core.DB.modes.rounding)), TeamLabel(team)))
  if own and CommDKP.RollRules.IsRollCapture(core.DB.modes) then
    reply("TouchinTips DKP: "..RollRangeText(row.dkp))
  end
  for _, other in ipairs(OtherTeamBalances(PRM, ctx.teamId, target, own)) do
    reply((L.PRMDKP_OTHERTEAM or "TouchinTips DKP: [%s] %s DKP."):format(other.name, tostring(other.dkp)))
  end
end

function CommDKP:WhisperAvailableDKP(name, cmd)
  local PRM = CommDKP.PRM
  if PRM and PRM:IsPRMContext(PRM:GetExecContext()) then return WhisperTeamDKP(PRM, name, cmd) end
  local cmd = cmd or name;
  
  local teams = CommDKP:GetGuildTeamList(true);
  local response = "";
  local playerFound = false;
  local currentTeam = CommDKP:GetCurrentTeamIndex();

  for k, v in pairs(teams) do
    local teamIndex = tostring(v.index);
    local team = v
    local minimum;
    local maximum;
    local range = "";
    local perc = "";

    local search = CommDKP:Table_Search(CommDKP:GetTable(CommDKP_DKPTable, true, teamIndex), cmd, "player")

    if search and not playerFound then
      -- TouchinTips DKP: Kyliee
      local playerResponse = "TouchinTips DKP: "..CommDKP:GetTable(CommDKP_DKPTable, true, teamIndex)[search[1][1]].player;
      CommDKP:SendChat(playerResponse, "WHISPER", nil, name)
      playerFound = true;
    end

    if CommDKP.RollRules.IsRollCapture(core.DB.modes) and search then
      local rolls = core.DB.modes.rolls
      if rolls.UsePerc then perc = " ("..rolls.min.."% - "..rolls.max.."%)" end
      local lo, hi = CommDKP.RollRules.Range(rolls, CommDKP:GetTable(CommDKP_DKPTable, true, teamIndex)[search[1][1]].dkp)   -- D-39.D
      range = range.." "..L["USE"].." /random "..lo.."-"..hi.." "..L["TOBID"].." "..perc..".";
    end

    if search and playerFound then
      -- [Laughing Jester Tavern] 213 DKP Available
      -- [The Red Hand] 123 DKP Available
      response = "["..team.name.."] "..CommDKP:GetTable(CommDKP_DKPTable, true, teamIndex)[search[1][1]].dkp.." "..L["DKPAVAILABLE"];
      CommDKP:SendChat(response, "WHISPER", nil, name)
      if teamIndex == currentTeam then
        if CommDKP:SamePlayer(name, cmd) then      -- AD-45 §2.7
          CommDKP:SendChat(range, "WHISPER", nil, name)
        end
      end
    end
  end
  if not playerFound then
    response = "TouchinTips DKP: "..L["PLAYERNOTFOUND"]
    CommDKP:SendChat(response, "WHISPER", nil, name)
  end
  return;
end

function CommDKP:GetItemPrice(itemLink)
  if CommDKPApi.pricelist == nil then
    return nil
  end

  return CommDKPApi.pricelist:GetItemPrice(itemLink)
end

function CommDKP:GetItemLocBid(from, itemLink)
  local _,_,_,_,_,_,_,_,loc = C_Item.GetItemInfo(itemLink);

  if loc == "INVTYPE_HEAD" then
    return from.Head
  elseif loc == "INVTYPE_NECK" then
    return from.Neck
  elseif loc == "INVTYPE_SHOULDER" then
    return from.Shoulders
  elseif loc == "INVTYPE_CLOAK" then
    return from.Cloak
  elseif loc == "INVTYPE_CHEST" or loc == "INVTYPE_ROBE" then
    return from.Chest
  elseif loc == "INVTYPE_WRIST" then
    return from.Bracers
  elseif loc == "INVTYPE_HAND" then
    return from.Hands
  elseif loc == "INVTYPE_WAIST" then
    return from.Belt
  elseif loc == "INVTYPE_LEGS" then
    return from.Legs
  elseif loc == "INVTYPE_FEET" then
    return from.Boots
  elseif loc == "INVTYPE_FINGER" then
    return from.Ring
  elseif loc == "INVTYPE_TRINKET" then
    return from.Trinket
  elseif loc == "INVTYPE_WEAPON" or loc == "INVTYPE_WEAPONMAINHAND" or loc == "INVTYPE_WEAPONOFFHAND" then
    return from.OneHanded
  elseif loc == "INVTYPE_2HWEAPON" then
    return from.TwoHanded
  elseif loc == "INVTYPE_HOLDABLE" or loc == "INVTYPE_SHIELD" then
    return from.OffHand
  elseif loc == "INVTYPE_RANGED" or loc == "INVTYPE_THROWN" or loc == "INVTYPE_RANGEDRIGHT" or loc == "INVTYPE_RELIC" then
    return from.Range
  else
    return from.Other
  end
end

function CommDKP:GetMinBid(itemLink)
  local itemPrice = CommDKP:GetItemPrice(itemLink);
  if itemPrice then
    return itemPrice.minBid
  end

  return CommDKP:GetItemLocBid(core.DB.MinBidBySlot, itemLink)
end

function CommDKP:GetMaxBid(itemLink)
  local itemPrice = CommDKP:GetItemPrice(itemLink);
  if itemPrice then
    return itemPrice.maxBid
  end

  return CommDKP:GetItemLocBid(core.DB.MaxBidBySlot, itemLink)
end

-- AD-45 §6.6: header widths and labels follow the style of the current mode (roll / min / static). Re-run on every
-- window open so a switch between Static, Roll Based Bidding and Zero Sum Roll needs no reload.
local function ApplyBidHeaders(f)
  local hb = f and f.BidHeaderButtons
  if not hb then return end
  local style = CommDKP.RollRules.BidStyle(core.DB.modes)
  local wide = (style == "static")
  hb.player:SetSize(wide and ((width*0.75)-1) or ((width/2)-1), height)
  hb.bid:SetSize(wide and 0 or ((width/4)-1), height)   -- hidden but still the dkp header's anchor: no width
  hb.dkp:SetSize((width/4)-1, height)
  hb.bid:SetShown(not wide)
  if hb.bid.t then
    hb.bid.t:SetShown(not wide)
    if style == "min" then hb.bid.t:SetText(L["BID"])
    elseif style == "roll" then hb.bid.t:SetText(L["PLAYERROLL"]) end
  end
  if hb.dkp.t then
    if style == "min" then hb.dkp.t:SetText(L["TOTALDKP"])
    elseif style == "roll" then hb.dkp.t:SetText(L["EXPECTEDROLL"])
    else hb.dkp.t:SetText(L["DKP"]) end
  end
end

-- AD-45 §9.3.3 (D-39.1): idempotent show/hide/re-anchor of the mode-only controls. The widgets are always created
-- (CreateBidWindow); the live mode decides which are shown. Never touches OnClick, CustomMinBid's checked state, or
-- the text of minBid / maxBid / cost.
local function ApplyBidControls(f)
  if not (f and f.minBid and f.minBidHeader) then return end   -- non-officers get a bare frame (widgets are built under core.IsOfficer)
  mode = core.DB.modes.mode                                   -- refresh the module upvalue
  local isMin = CommDKP.RollRules.BidStyle(core.DB.modes) == "min"
  local ab, ft = f.cdkpAb, f.cdkpFt
  f.minBidHeader:SetText(isMin and L["MINIMUMBID"] or "")
  f.minBid:SetShown(isMin)
  f.maxBidHeader:SetShown(isMin)
  f.maxBid:SetShown(isMin)
  if not isMin then f.CustomMaxBid:Hide() end                 -- ToggleBidWindow shows it when an item is loaded
  f.CustomMinBid:ClearAllPoints()
  if isMin then
    f.CustomMinBid:SetParent(ab); f.CustomMinBid:SetPoint("LEFT", f.minBid, "RIGHT", 10, 0)
  else
    f.CustomMinBid:SetParent(ft); f.CustomMinBid:SetPoint("LEFT", f.cost, "RIGHT", 10, 0)
  end
  f.cost.perc:SetShown(core.DB.modes.costvalue == "Percent")
end

function CommDKP:ToggleBidWindow(loot, lootIcon, itemName)
  local minBid, maxBid, itemID;

  mode = core.DB.modes.mode;

  if core.IsOfficer then
    
    if not core.BiddingWindow then
      core.BiddingWindow = CommDKP:CreateBidWindow();
      ResetBiddingBoss()                         -- AD-19.2 (012b): creation seeds the Boss dropdown (BR-12.10.2)
    end

    CommDKP:PlaceSaved(core.BiddingWindow, core.DB.bidpos)   -- AD-42 §17 (D-38.16)

    core.BiddingWindow:SetShown(true)
    core.BiddingWindow:SetFrameLevel(10)
    ApplyBidHeaders(core.BiddingWindow)           -- AD-45 §6.6: both the fresh and the reused window
    ApplyBidControls(core.BiddingWindow)          -- AD-45 §9.3 (D-39.1)

    if core.DB.modes.mode == "Zero Sum" then
      core.ZeroSumBank = core.ZeroSumBank or CommDKP:ZeroSumBank_Create()
      if not core.ZeroSumBank.userMoved then     -- UX §10.5: dock beside the Bidding window
        core.ZeroSumBank:ClearAllPoints()
        core.ZeroSumBank:SetPoint("TOPLEFT", core.BiddingWindow, "TOPRIGHT", 4, 0)
      end
      core.ZeroSumBank:SetShown(true)            -- OnShow -> group focus: Bidding + ZeroSum both FULLSCREEN

      CommDKP:ZeroSumBank_Update();
    end

    if core.ModesWindow then core.ModesWindow:SetFrameLevel(6) end
    if CommDKP.UIConfig then CommDKP.UIConfig:SetFrameLevel(2) end
    if CommDKP.FocusWindow then CommDKP:FocusWindow(core.BiddingWindow) end   -- UX §9.1.4: floaters -> MEDIUM

    if loot then
      local _, _, _, _, key = CommDKP:ParseItemLink(loot); itemID = key   -- AD-12.3: string MinBids key
       Bids_Submitted = {}
      if core.DB.modes.BroadcastBids then
        ShareBids()
      end

      CurrItemForBid = loot;
      CurrItemIcon = lootIcon
      CurZone = GetRealZoneText()

      
      if mode == "Minimum Bid Values" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Minimum Bid") then
        
        -- Max bid values
        local search_max = CommDKP:Table_Search(CommDKP:GetTable(CommDKP_MaxBids, true), itemName)
        if search_max then
          maxBid = CommDKP:GetTable(CommDKP_MaxBids, true)[search_max[1][1]].maxbid
        else
          maxBid = CommDKP:GetMaxBid(CurrItemForBid)
        end
        
        -- search min bid value(item cost)
        local search_min = CommDKP:GetTable(CommDKP_MinBids, true)[itemID];
        if search_min then
          minBid = CommDKP:GetTable(CommDKP_MinBids, true)[itemID].minbid
        else
          minBid = CommDKP:GetMinBid(CurrItemForBid);
        end
      elseif mode == "Static Item Values" or mode == "Roll Based Bidding" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Static") then
        
        -- search min bid value(item cost)
        local search_min = CommDKP:GetTable(CommDKP_MinBids, true)[itemID];
        if search_min then
          minBid = CommDKP:GetTable(CommDKP_MinBids, true)[itemID].minbid
        else
          minBid = CommDKP:GetMinBid(CurrItemForBid);
        end
      else
        minBid = CommDKP:GetMinBid(CurrItemForBid);
        maxBid = CommDKP:GetMaxBid(CurrItemForBid);
      end
      
      if mode == "Minimum Bid Values" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Minimum Bid") then
        core.BiddingWindow.CustomMinBid:Show();
        core.BiddingWindow.CustomMinBid:SetChecked(core.DB.defaults.CustomMinBid)
        core.BiddingWindow.CustomMinBid:SetScript("OnClick", function(self)
          if self:GetChecked() == true then
            core.BiddingWindow.minBid:SetText(CommDKP_round(minBid, core.DB.modes.rounding))
          else
            core.BiddingWindow.minBid:SetText(CommDKP:GetMinBid(CurrItemForBid))
          end
          core.DB.defaults.CustomMinBid = self:GetChecked();
        end)

        core.BiddingWindow.CustomMaxBid:Show();
        core.BiddingWindow.CustomMaxBid:SetChecked(core.DB.defaults.CustomMaxBid)
        core.BiddingWindow.CustomMaxBid:SetScript("OnClick", function(self)
          if self:GetChecked() == true then
            core.BiddingWindow.maxBid:SetText(CommDKP_round(maxBid, core.DB.modes.rounding))
          else
            local behavior = core.DB.modes.MaxBehavior
            local dkpValue = 0;

            if behavior == "Max DKP" then
                dkpValue = "MAX";
            else
              dkpValue = CommDKP_round(CommDKP:GetMaxBid(CurrItemForBid), core.DB.modes.rounding);
            end
            core.BiddingWindow.maxBid:SetText(dkpValue);
          end
          core.DB.defaults.CustomMaxBid = self:GetChecked();
        end)
      elseif mode == "Static Item Values" or mode == "Roll Based Bidding" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Static") then
        core.BiddingWindow.CustomMinBid:Show();
        core.BiddingWindow.CustomMinBid:SetChecked(core.DB.defaults.CustomMinBid)
        core.BiddingWindow.CustomMinBid:SetScript("OnClick", function(self)
          if self:GetChecked() == true then
            core.BiddingWindow.cost:SetText(CommDKP_round(minBid, core.DB.modes.rounding))
          else
            core.BiddingWindow.cost:SetText(CommDKP:GetMinBid(CurrItemForBid))
          end
          core.DB.defaults.CustomMinBid = not core.DB.defaults.CustomMinBid;
        end)
      end

      if mode == "Minimum Bid Values" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Minimum Bid") then
        core.BiddingWindow.minBid:SetText(CommDKP_round(minBid, core.DB.modes.rounding))

        local behavior = core.DB.modes.MaxBehavior
        local dkpValue = 0;

        if not core.DB.defaults.CustomMaxBid then
          if behavior == "Max DKP" then
              dkpValue = "MAX";
          else
            dkpValue = CommDKP_round(maxBid, core.DB.modes.rounding);
          end
          core.BiddingWindow.maxBid:SetText(dkpValue);
        else
          core.BiddingWindow.maxBid:SetText(CommDKP_round(maxBid, core.DB.modes.rounding))
        end
      end

      core.BiddingWindow.cost:SetText(CommDKP_round(minBid, core.DB.modes.rounding))
      core.BiddingWindow.itemName:SetText(itemName)
      core.BiddingWindow.bidTimer:SetText(core.DB.DKPBonus.BidTimer)
      ResetBiddingBoss()
      UpdateBidWindow()
      core.BiddingWindow.ItemTooltipButton:SetSize(core.BiddingWindow.itemIcon:GetWidth() + core.BiddingWindow.item:GetStringWidth() + 10, core.BiddingWindow.item:GetHeight());
      core.BiddingWindow.ItemTooltipButton:SetScript("OnEnter", function(self)
        CommDKP:ShowButtonGlow(core.BiddingWindow.ItemIconButton)
        GameTooltip:SetOwner(self:GetParent(), "ANCHOR_BOTTOMRIGHT", 0, 500);
        GameTooltip:SetHyperlink(CurrItemForBid)
      end)
      core.BiddingWindow.ItemTooltipButton:SetScript("OnLeave", function(self)
        CommDKP:HideButtonGlow(core.BiddingWindow.ItemIconButton)
        GameTooltip:Hide()
      end)
    else
      UpdateBidWindow()
    end

    CommDKP:BidScrollFrame_Update()
  else
    CommDKP:Print(L["NOPERMISSION"])
  end
end

local function StartBidding()
  local perc;
  mode = core.DB.modes.mode;
  core.AuctionCtx = CommDKP.PRM and CommDKP.PRM:GetActiveContext() or nil    -- AD-42 §4.1
  core.BidInProgress = true;
  if CommDKP.BidAck then CommDKP.BidAck:StartOwn(core.AuctionCtx, CurrItemForBid) end   -- AD-54: my window's auction = my auction

  if mode == "Minimum Bid Values" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Minimum Bid") then
    core.BiddingWindow.cost:SetNumber(CommDKP_round(core.BiddingWindow.minBid:GetNumber(), core.DB.modes.rounding))
    if core.BiddingWindow.maxBid:GetNumber() ~= 0 then
      CommDKP:BroadcastBidTimer(core.BiddingWindow.bidTimer:GetText(), core.BiddingWindow.item:GetText().." Min Bid: "..core.BiddingWindow.minBid:GetText().." Max Bid: "..core.BiddingWindow.maxBid:GetText(), CurrItemIcon)
    else
      CommDKP:BroadcastBidTimer(core.BiddingWindow.bidTimer:GetText(), core.BiddingWindow.item:GetText().." Min Bid: "..core.BiddingWindow.minBid:GetText(), CurrItemIcon)
    end
    CommDKP.Sync:SendData("CommDKPCommand", "BidInfo#"..core.BiddingWindow.item:GetText().."#"..core.BiddingWindow.minBid:GetText().."#"..CurrItemIcon.."#"..core.BiddingWindow.maxBid:GetText())
    
    CommDKP:CurrItem_Set(core.BiddingWindow.item:GetText(), core.BiddingWindow.minBid:GetText(), CurrItemIcon, core.BiddingWindow.maxBid:GetText())

    if core.DB.defaults.AutoOpenBid then  -- toggles bid window if option is set to
      CommDKP:BidInterface_Toggle()
    end
    local _, _, _, _, itemID = CommDKP:ParseItemLink(CurrItemForBid)   -- AD-13.4: string itemKey, cold-cache safe

    local search_min = CommDKP:GetTable(CommDKP_MinBids, true)[itemID];
    local val_min = CommDKP:GetMinBid(CurrItemForBid);
    local search_max = CommDKP:Table_Search(CommDKP:GetTable(CommDKP_MaxBids, true), core.BiddingWindow.itemName:GetText(), "item")
    local val_max = CommDKP:GetMaxBid(CurrItemForBid);

    -- Min
    if not search_min and core.BiddingWindow.minBid:GetNumber() ~= tonumber(val_min) then
      CommDKP:GetTable(CommDKP_MinBids, true)[itemID] = {item=core.BiddingWindow.itemName:GetText(), minbid=core.BiddingWindow.minBid:GetNumber(), link=CurrItemForBid};
      core.BiddingWindow.CustomMinBid:SetShown(true);
      core.BiddingWindow.CustomMinBid:SetChecked(core.DB.defaults.CustomMinBid);
    elseif search_min and core.BiddingWindow.minBid:GetNumber() ~= tonumber(val_min) and core.BiddingWindow.CustomMinBid:GetChecked() == true then
      if CommDKP:GetTable(CommDKP_MinBids, true)[itemID].minbid ~= core.BiddingWindow.minBid:GetNumber() then
        CommDKP:GetTable(CommDKP_MinBids, true)[itemID].minbid = core.BiddingWindow.minBid:GetNumber();
        core.BiddingWindow.CustomMinBid:SetShown(true);
        core.BiddingWindow.CustomMinBid:SetChecked(core.DB.defaults.CustomMinBid);
      end
    end

    if search_min and core.BiddingWindow.CustomMinBid:GetChecked() == false then
      CommDKP:GetTable(CommDKP_MinBids, true)[itemID] = {}
      core.BiddingWindow.CustomMinBid:SetShown(false);
    end

    -- Max
    if not search_max and core.BiddingWindow.maxBid:GetNumber() ~= tonumber(val_max) then
      tinsert(CommDKP:GetTable(CommDKP_MaxBids, true), {item=core.BiddingWindow.itemName:GetText(), maxbid=core.BiddingWindow.maxBid:GetNumber()})
      core.BiddingWindow.CustomMaxBid:SetShown(true);
      core.BiddingWindow.CustomMaxBid:SetChecked(core.DB.defaults.CustomMaxBid);
    elseif search_max and core.BiddingWindow.maxBid:GetNumber() ~= tonumber(val_max) and core.BiddingWindow.CustomMaxBid:GetChecked() == true then
      if CommDKP:GetTable(CommDKP_MaxBids, true)[search_max[1][1]].maxbid ~= core.BiddingWindow.maxBid:GetNumber() then
        CommDKP:GetTable(CommDKP_MaxBids, true)[search_max[1][1]].maxbid = core.BiddingWindow.maxBid:GetNumber();
        core.BiddingWindow.CustomMaxBid:SetShown(true);
        core.BiddingWindow.CustomMaxBid:SetChecked(core.DB.defaults.CustomMaxBid);
      end
    end

    if search_max and core.BiddingWindow.CustomMaxBid:GetChecked() == false then
      table.remove(CommDKP:GetTable(CommDKP_MaxBids, true), search_max[1][1])
      core.BiddingWindow.CustomMaxBid:SetShown(false);
    end
  else
    if core.DB.modes.costvalue == "Percent" then perc = "%" else perc = " DKP" end;
    CommDKP:BroadcastBidTimer(core.BiddingWindow.bidTimer:GetText(), core.BiddingWindow.item:GetText().." Cost: "..core.BiddingWindow.cost:GetNumber()..perc, CurrItemIcon)
    local isRoll = CommDKP.RollRules.IsRollCapture(core.DB.modes)   -- AD-45 §3.3.4: "#R" marks a roll auction
    CommDKP.Sync:SendData("CommDKPCommand", "BidInfo#"..core.BiddingWindow.item:GetText().."#"..core.BiddingWindow.cost:GetText()..perc.."#"..CurrItemIcon.."#0"..(isRoll and "#R" or ""))
    CommDKP:BidInterface_Toggle()
    
    CommDKP:CurrItem_Set(core.BiddingWindow.item:GetText(), core.BiddingWindow.cost:GetText()..perc, CurrItemIcon, 0, isRoll and "R" or nil)
  end

  if core.BidInterface then                    -- AD-42 §4.1 (36F): my own Bid Interface shows this auction's team
    core.BidInterface.cdkpCtx = core.AuctionCtx
    W.RepaintWindowTeam(core.BidInterface)
  end

  if CommDKP.RollRules.IsRollCapture(core.DB.modes) then
    events:RegisterEvent("CHAT_MSG_SYSTEM")
    events:SetScript("OnEvent", Roll_OnEvent);
  end

  if CurrItemForBid then
    local channels = {};
    local channelText = "";
    -- D-38.15 (BR-38.87): a team auction never invites Guild-chat bids
    local teamAuction = CommDKP.PRM and core.AuctionCtx and CommDKP.PRM:IsPRMContext(core.AuctionCtx)

    if core.DB.modes.channels.raid then table.insert(channels, "/raid") end
    if core.DB.modes.channels.guild and not teamAuction then table.insert(channels, "/guild") end
    if core.DB.modes.channels.whisper then table.insert(channels, "/whisper") end

    for i=1, #channels do
      if #channels == 1 then
        channelText = channels[i]
      else
        if i == 1 then
          channelText = channels[i];
        elseif i == #channels then
          channelText = channelText.." "..L["OR"].." "..channels[i]
        else
          channelText = channelText..", "..channels[i]
        end
      end
    end
    if teamAuction and channelText == "" then channelText = L["BIDCHANNEL_ADDON"] or "the TouchinTips DKP bid window" end

    if CommDKP.RollRules.IsRollCapture(core.DB.modes) then
      CommDKP:SendChat(L["ROLLFOR"].." "..core.BiddingWindow.item:GetText().." ("..core.BiddingWindow.cost:GetText()..perc..")", "RAID_WARNING")
      CommDKP:SendChat(L["TOBIDROLLRANGE"].." "..channelText.." "..L["WITH"].." !dkp", "RAID_WARNING")
    elseif mode == "Minimum Bid Values" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Minimum Bid") then
      if core.BiddingWindow.maxBid:GetNumber() ~= 0 then
        CommDKP:SendChat(L["TAKINGBIDSON"].." "..core.BiddingWindow.item:GetText().." ("..core.BiddingWindow.minBid:GetText().." "..L["DKPMINBID"].." "..core.BiddingWindow.maxBid:GetText().." "..L["DKPMAXBID"]..")", "RAID_WARNING")
      else
        CommDKP:SendChat(L["TAKINGBIDSON"].." "..core.BiddingWindow.item:GetText().." ("..core.BiddingWindow.minBid:GetText().." "..L["DKPMINBID"]..")", "RAID_WARNING")
      end
      CommDKP:SendChat(L["TOBIDUSE"].." "..channelText.." "..L["TOSEND"].." !bid <"..L["VALUE"].."> (ex: !bid "..core.BiddingWindow.minBid:GetText().."). "..L["OR"].." !bid cancel "..L["TOWITHDRAWBID"], "RAID_WARNING")
    elseif mode == "Static Item Values" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Static") then
      CommDKP:SendChat(L["TAKINGBIDSON"].." "..core.BiddingWindow.item:GetText().." ("..core.BiddingWindow.cost:GetText()..perc..")", "RAID_WARNING")
      CommDKP:SendChat(L["TOBIDUSE"].." "..channelText.." "..L["TOSEND"].." !bid. "..L["OR"].." !bid cancel "..L["TOWITHDRAWBID"], "RAID_WARNING")
    end
  end
end

-- CDKP-034 (AD-40 §7.3): may an auction start? A Guild auction needs a guild. A Community Team is refused when the
-- gate blocks; a state that would need confirming only prints its hint (the award itself asks).
local function AuctionStartAllowed()
  local PRM = CommDKP.PRM
  local ctx = PRM:GetActiveContext()
  if not PRM:IsPRMContext(ctx) then
    if CommDKP:GuildCommitAllowed() then return true end
    CommDKP:Print(L.GUILDLEFTAUCTION or "You are no longer in a guild. The auction was not started.")
    return false
  end

  local g = PRM:AwardGate(ctx, "bid.run")
  if g.decision == "BLOCK" then
    local team = PRM:ResolveTeam(ctx.teamId)
    local name = team and team.meta and team.meta.name
    name = name and W.StripEscapes(name) or L.PRMTEAMFALLBACK or "Community Team"
    local why
    if g.reason == "role" then why = L.PRMGATEBLOCKROLE or "your role can't do this."
    else why = L.PRMGATEBLOCKRO or "this team is read-only." end
    local describe = "start the auction for "..tostring(core.BiddingWindow.item:GetText())
    CommDKP:Print((L.PRMGATEBLOCKLINE or "%s: %s Nothing was changed: %s."):format(name, why, describe))
    return false
  end

  if g.decision == "CONFIRM" then
    if g.reason == "offline" then
      CommDKP:Print(L.PRMGATEOFFLINEHINT or "No teammates heard. Award from your saved data?")
    elseif g.reason == "behind" then
      CommDKP:Print((L.PRMGATEBEHIND or "Missing %d ops. Balances may be wrong."):format(g.missing or 0))
    else
      CommDKP:Print(L.PRMGATESYNCING or "Still receiving updates.")
    end
  end
  return true
end

-- CDKP-006 (AD-5.3): lets Award.lua / LootPriceTab.lua reset the auction toggle after an award or
-- disenchant. Resets this file's local timerToggle (they used to write an unrelated global) and never
-- rebinds OnClick (their old closures called ToggleTimerBtn, which is nil outside this file).
function CommDKP:ResetBidToggle()
  timerToggle = 0
  local btn = _G["CommDKPBiddingStartBiddingButton"]
  if btn then btn:SetText(L["STARTBIDDING"]) end
end

local function ToggleTimerBtn(self)
  ApplyBidControls(core.BiddingWindow)             -- AD-45 §9.3.2 case 3 (D-39.1): validate against the live mode's controls
  mode = core.DB.modes.mode;

  -- CDKP-003 (AD-1/BR-6): opening or closing an auction is refused, never deferred, during lockdown.
  if CommDKP:IsMessagingRestricted() then
    CommDKP:Print(L["BIDDINGLOCKED"])
    return false
  end

  if timerToggle == 0 then
    --if not IsInRaid() then CommDKP:Print("You are not in a raid.") return false end
    if (mode == "Minimum Bid Values" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Minimum Bid")) and (not core.BiddingWindow.item:GetText() or core.BiddingWindow.minBid:GetText() == "" or core.BiddingWindow.maxBid:GetText() == "") then CommDKP:Print(L["NOMINBIDORITEM"]) return false end
    if (mode == "Minimum Bid Values" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Minimum Bid")) and ((core.BiddingWindow.maxBid:GetNumber() ~= 0) and (core.BiddingWindow.minBid:GetNumber() > core.BiddingWindow.maxBid:GetNumber())) then CommDKP:Print(L["MAXGTMIN"]) return false end
    if (mode == "Static Item Values" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Static")) and (not core.BiddingWindow.item:GetText() or core.BiddingWindow.cost:GetText() == "") then CommDKP:Print(L["NOITEMORITEMCOST"]) return false end
    if mode == "Roll Based Bidding" and (not core.BiddingWindow.item:GetText() or core.BiddingWindow.cost:GetText() == "") then CommDKP:Print(L["NOITEMORITEMCOST"]) return false end

    if not AuctionStartAllowed() then return false end

    timerToggle = 1;
    self:SetText(L["ENDBIDDING"])
    StartBidding()
    core.BidAuctioneer = true;
  else
    timerToggle = 0;
    core.BidInProgress = false;
    core.BidAuctioneer = false;
    self:SetText(L["STARTBIDDING"])
    CommDKP:SendChat(L["BIDDINGCLOSED"], "RAID_WARNING")
    events:UnregisterEvent("CHAT_MSG_SYSTEM")
    CommDKP:BroadcastStopBidTimer()
  end
end

function CommDKP:ClearBidWindow()
  if CommDKP.BidAck then CommDKP.BidAck:WithdrawOutstanding(); CommDKP.BidAck:OnOwnEnd("cleared") end   -- AD-54
  CurrItemForBid = "";
  CurrItemIcon = "";
  Bids_Submitted = {}
  SelectedBidder = {}
  lastTie = nil
  if core.DB.modes.BroadcastBids then
    ShareBids(true)
  end
  core.BiddingWindow.cost:SetText("")
  core.BiddingWindow.CustomMinBid:Hide();

  core.BiddingWindow.ItemTooltipButton:SetSize(0,0)
  CommDKP:BidScrollFrame_Update()
  UpdateBidWindow()
  core.BidInProgress = false;
  core.AuctionCtx = nil                        -- AD-42 §4.1 (the final bid share went out above)
  ResetBiddingBoss()                           -- BR-12.10.2: Clear Window resets to the last-killed boss
  _G["CommDKPBiddingStartBiddingButton"]:SetText(L["STARTBIDDING"])
  _G["CommDKPBiddingStartBiddingButton"]:SetScript("OnClick", function (self)
    local pass, err = pcall(ToggleTimerBtn, self)

    if core.BiddingWindow.bidTimer then core.BiddingWindow.bidTimer:ClearFocus(); end
    if core.BiddingWindow.minBid then core.BiddingWindow.minBid:ClearFocus(); end

    if core.BiddingWindow.minBid then core.BiddingWindow.minBid:ClearFocus(); end
    core.BiddingWindow.bidTimer:ClearFocus()
    core.BiddingWindow.cost:ClearFocus()
    if not pass then
      core.BiddingWindow:SetShown(false)
      StaticPopupDialogs["SUGGEST_RELOAD"] = {
        text = "|CFFFF0000"..L["WARNING"].."|r: "..L["MUSTRELOADUI"],
        button1 = L["YES"],
        button2 = L["NO"],
        OnAccept = function()
          ReloadUI();
        end,
        timeout = 0,
        whileDead = true,
        hideOnEscape = true,
        preferredIndex = 3,
      }
      CommDKP:ShowPopupOverFloaters("SUGGEST_RELOAD", core.BiddingWindow)
    end
  end)
  timerToggle = 0;
  if mode == "Minimum Bid Values" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Minimum Bid") then
    core.BiddingWindow.minBid:SetText("")
    core.BiddingWindow.CustomMaxBid:Hide();
    core.BiddingWindow.maxBid:ClearFocus();
    core.BiddingWindow.maxBid:SetText("")
  end
  for i=1, numrows do
    W.SetRowSelected(core.BiddingWindow.bidTable.Rows[i], false)
  end
end

function CommDKP:BroadcastBidTimer(seconds, title, itemIcon)       -- broadcasts timer and starts it natively
  local title = title;
  CommDKP.Sync:SendData("CommDKPCommand", "StartBidTimer#"..seconds.."#"..title.."#"..itemIcon)
  CommDKP:StartBidTimer(seconds, title, itemIcon)

  if strfind(seconds, "{") then
    CommDKP:Print("Bid timer extended by "..tonumber(strsub(seconds, strfind(seconds, "{")+1)).." seconds.")
  end
end

function CommDKP:BroadcastStopBidTimer()
  local timer = CommDKP.BidTimer
  if timer then                                               -- D-38.12 A1 (BR-38.73): no auction timer was ever created
    timer:SetScript("OnUpdate", nil)
    timer:Hide()
  end
  CommDKP.Sync:SendData("CommDKPCommand", "StopBidTimer")
  if CommDKP.BidAck then CommDKP.BidAck:OnOwnEnd("stopped") end   -- AD-54
  -- AD-42 §4.1: the End Bidding toggle, the award and the disenchant paths all end the auction through here
  if not core.BidInProgress then EndAuctionContext() end
end

function CommDKP:StartBidTimer(seconds, title, itemIcon)
  local duration, timer, timerText, modulo, timerMinute, expiring;
  local title = title;
  local alpha = 1;
  local messageSent = { false, false, false, false, false, false }
  local audioPlayed = false;
  local extend = false;

  if tonumber(seconds) then
    timer = 0
    duration = tonumber(seconds);
  else
    if seconds ~= "seconds" then
      timer = Timer - tonumber(strsub(seconds, strfind(seconds, "{")+1))
      duration = tonumber(strsub(seconds, 1, strfind(seconds, "{")-1))          --strsub("30{10", strfind("30{10", "{")+1)
      extend = true;
    end
  end
  
  CommDKP.BidTimer = CommDKP.BidTimer or CommDKP:CreateTimer();    -- recycles bid timer frame so multiple instances aren't created
  if not extend then CommDKP.BidTimer:SetShown(not CommDKP.BidTimer:IsShown()); end          -- shows if not shown
  if core.BidInterface and core.BidInterface:IsShown() == false then CommDKP.BidTimer.OpenBid:Show() end
  CommDKP.BidTimer:SetMinMaxValues(0, duration or 20)
  CommDKP.BidTimer.timerTitle:SetText(title)
  CommDKP.BidTimer.itemIcon:SetTexture(itemIcon)
    CommDKP.BidTimer:SetAlpha(1);
    CommDKP.BidTimer:SetScale(core.DB.defaults.BidTimerSize);
  CommDKP.BidTimer:SetScript("OnMouseDown", function(self, button)
      if button == "RightButton" then
        CommDKP.BidTimer:SetAlpha(0);
        CommDKP.BidTimer:SetScale(0.1);
      end
    end)
  if title ~= nil then
    PlaySound(8959);
  end

  -- AD-42 §17 (D-38.16): saved position on UIParent, else centered
  CommDKP:PlaceSaved(CommDKP.BidTimer, core.DB.timerpos, { "CENTER", UIParent, "CENTER", 0, 0 })

  CommDKP.BidTimer:SetScript("OnUpdate", function(self, elapsed)
    timer = timer + elapsed
    Timer = timer;       -- stores external copy of timer for extending
    timerText = CommDKP_round(duration - timer, 1)
    if tonumber(timerText) > 60 then
      timerMinute = math.floor(tonumber(timerText) / 60, 0);
      modulo = tonumber(timerText) % 60;
      if tonumber(modulo) < 10 then modulo = "0"..modulo end
      CommDKP.BidTimer.timertext:SetText(timerMinute..":"..modulo)
    else
      CommDKP.BidTimer.timertext:SetText(timerText)
    end
    if duration >= 120 then
      expiring = 30;
    else
      expiring = 10;
    end
    if tonumber(timerText) < expiring then
      CommDKP.BidTimer:SetStatusBarColor(0.8, 0.1, 0, alpha)
      if alpha > 0 then
        alpha = alpha - 0.005
      elseif alpha <= 0 then
        alpha = 1
      end
    else
      CommDKP.BidTimer:SetStatusBarColor(0, 0.8, 0)
    end

    if tonumber(timerText) == 10 and messageSent[1] == false then
      if audioPlayed == false then
            PlaySound(23639);
          end
      CommDKP:Print(L["TENSECONDSTOBID"])
      messageSent[1] = true;
    end
    if tonumber(timerText) == 5 and messageSent[2] == false then
      CommDKP:Print("5")
      messageSent[2] = true;
    end
    if tonumber(timerText) == 4 and messageSent[3] == false then
      CommDKP:Print("4")
      messageSent[3] = true;
    end
    if tonumber(timerText) == 3 and messageSent[4] == false then
      CommDKP:Print("3")
      messageSent[4] = true;
    end
    if tonumber(timerText) == 2 and messageSent[5] == false then
      CommDKP:Print("2")
      messageSent[5] = true;
    end
    if tonumber(timerText) == 1 and messageSent[6] == false then
      CommDKP:Print("1")
      messageSent[6] = true;
    end
    self:SetValue(timer)
    if timer >= duration then
      if CommDKP.BidAck then   -- AD-54 O-18: Bidding closed clears the indicator (every client)
        local BA = CommDKP.BidAck
        local key = BA.ItemKeyOf(title)
        BA:EndAuctionFor(key, "closed")
        if BA.own and BA.own.itemKey == key then BA:OnOwnEnd("closed") end
      end
      if CurrItemForBid and core.BidInProgress then
        CommDKP:SendChat(L["BIDDINGCLOSED"], "RAID_WARNING")
        events:UnregisterEvent("CHAT_MSG_SYSTEM")
      end
      core.BidInProgress = false;
      EndAuctionContext()                      -- AD-42 §4.1: timer end
      if _G["CommDKPBiddingStartBiddingButton"] then
        _G["CommDKPBiddingStartBiddingButton"]:SetText(L["STARTBIDDING"])
        _G["CommDKPBiddingStartBiddingButton"]:SetScript("OnClick", function (self)
          local pass, err = pcall(ToggleTimerBtn, self)

          if core.BiddingWindow.minBid then core.BiddingWindow.minBid:ClearFocus(); end
          core.BiddingWindow.bidTimer:ClearFocus()
          core.BiddingWindow.cost:ClearFocus()
          if not pass then
            core.BiddingWindow:SetShown(false)
            StaticPopupDialogs["SUGGEST_RELOAD"] = {
              text = "|CFFFF0000"..L["WARNING"].."|r: "..L["MUSTRELOADUI"],
              button1 = L["YES"],
              button2 = L["NO"],
              OnAccept = function()
                ReloadUI();
              end,
              timeout = 0,
              whileDead = true,
              hideOnEscape = true,
              preferredIndex = 3,
            }
            CommDKP:ShowPopupOverFloaters("SUGGEST_RELOAD", core.BiddingWindow)
          end
        end)
        timerToggle = 0;
      end
      core.BiddingInProgress = false;
      CommDKP.BidTimer:SetScript("OnUpdate", nil)
      CommDKP.BidTimer:Hide();
      if core.BidInterface and core.BidInterface.LootTableButtons and #core.BidInterface.LootTableButtons > 0 then   -- AD-13.1
        for i=1, #core.BidInterface.LootTableButtons do
          CommDKP:HideButtonGlow(core.BidInterface.LootTableButtons[i])
        end
      end
      C_Timer.After(2, function()
        if core.BidInterface and core.BidInterface:IsShown() then
          core.BidInterface:Hide()
        end
      end)
    end
  end)
end

function CommDKP:CreateTimer()

  local f;

  f = CreateFrame("StatusBar", nil, UIParent, "BackdropTemplate")
 
  f:SetSize(300, 25)
  f:SetFrameStrata("DIALOG")
  f:SetFrameLevel(18)

  CommDKP:ApplyBackdrop(f, "StatusBg", "StatusBg")
  f:SetStatusBarTexture([[Interface\TargetingFrame\UI-TargetingFrame-BarFill]])
  f:SetMovable(true);
  f:EnableMouse(true);
  f:SetScale(core.DB.defaults.BidTimerSize)
  f:RegisterForDrag("LeftButton");
  f:SetScript("OnDragStart", f.StartMoving);
  f:SetScript("OnDragStop", function()
    f:StopMovingOrSizing();
    local point, _, relativePoint ,xOff,yOff = f:GetPoint(1)
    if not core.DB.timerpos then
      core.DB.timerpos = {}
    end
    core.DB.timerpos["point"] = point;
    core.DB.timerpos["relativePoint"] = relativePoint;
    core.DB.timerpos["x"] = xOff;
    core.DB.timerpos["y"] = yOff;
    CommDKP:PlaceSaved(f, core.DB.timerpos);   -- AD-42 §17 (D-38.16): never leave the live frame on the screen root
  end);

  f.border = CreateFrame("Frame", nil, f, "BackdropTemplate");
  
  f.border:SetPoint("CENTER", f, "CENTER");
  f.border:SetFrameStrata("DIALOG")
  f.border:SetFrameLevel(19)
  f.border:SetSize(300, 25);
  CommDKP:ApplyBackdrop(f.border, "Plaque", "Clear", "trimQuiet")   -- AD-16.3 (e) R3: edge only, bar stays visible
  f.timerTitle = W.CreateText(f, "bodyOutline", nil, "LEFT")
  f.timerTitle:SetWidth(270)
  f.timerTitle:SetHeight(25)
  f.timerTitle:SetTextColor(1, 1, 1, 1);
  f.timerTitle:SetPoint("LEFT", f, "LEFT", 3, 0);
  f.timerTitle:SetText(nil);

  f.timertext = W.CreateText(f, "bodyOutline", nil, "RIGHT")
  f.timertext:SetTextColor(1, 1, 1, 1);
  f.timertext:SetPoint("RIGHT", f, "RIGHT", -5, 0);
  f.timertext:SetText(nil);

  f.itemIcon = f:CreateTexture(nil, "OVERLAY", nil);   -- Title Bar Texture
  f.itemIcon:SetPoint("RIGHT", f, "LEFT", 0, 0);
  f.itemIcon:SetColorTexture(0, 0, 0, 1)
  f.itemIcon:SetSize(25, 25);

  f.OpenBid = CreateFrame("Button", nil, f, "TouchinTipsDKPButtonTemplate")
  f.OpenBid:SetPoint("RIGHT", f.itemIcon, "LEFT", -5, 0);
  f.OpenBid:SetSize(40,25)
  f.OpenBid:SetText(L["BID"]);
  W.StyleButton(f.OpenBid)                               -- AD-16.1 (a): kit button only, no re-layout
  f.OpenBid:SetScript("OnClick", function()
    f.OpenBid:Hide()
    CommDKP:BidInterface_Toggle()
  end)
  f.OpenBid:Show()

  return f;
end

local function BidRow_OnClick(self)
  -- AD-13.3: never split the row label on " " (multi-word Forever names such as "Bank Robbers").
  local player = self.player or (Bids_Submitted[self.index] and Bids_Submitted[self.index].player)
  if not player then return end
  if SelectedBidder.player == player then
    for i=1, numrows do
      W.SetRowSelected(core.BiddingWindow.bidTable.Rows[i], false)
    end
    SelectedBidder = {}
  else
    for i=1, numrows do
      W.SetRowSelected(core.BiddingWindow.bidTable.Rows[i], false)
    end
      W.SetRowSelected(self, true)

      if core.DB.modes.costvalue == "Percent" then
        SelectedBidder = {player=player, dkp=tonumber(self.Strings[3]:GetText())}
      else
        SelectedBidder = {player=player, bid=tonumber(self.Strings[2]:GetText())}
      end
    end
end

local function RightClickMenu(self)
  local menu;

  menu = {
    { text = L["REMOVEENTRY"], notCheckable = true, func = function()
      local who = Bids_Submitted[self.index].player
      local before = OwnAck(who)                                 -- AD-54
      if Bids_Submitted[self.index].bid then
        CommDKP:SendChat(L["YOURBIDOF"].." "..Bids_Submitted[self.index].bid.." "..L["DKP"].." "..L["MANUALLYDENIED"], "WHISPER", nil, Bids_Submitted[self.index].player)
      else
        CommDKP:SendChat(L["YOURBID"].." "..L["MANUALLYDENIED"], "WHISPER", nil, Bids_Submitted[self.index].player)
      end
      table.remove(Bids_Submitted, self.index)
      if CommDKP.BidAck then CommDKP.BidAck:Sync(who, before, (OwnAck(who))) end   -- AD-54: manual denial clears
      if core.DB.modes.BroadcastBids then
        ShareBids()
      end
      SelectedBidder = {}
      for i=1, #core.BiddingWindow.bidTable.Rows do
        W.SetRowSelected(core.BiddingWindow.bidTable.Rows[i], false)
      end
      CommDKP:BidScrollFrame_Update()
    end },
  }
  LibDD:EasyMenu(menu, menuFrame, "cursor", 0 , 0, "MENU", 1);
end

local function BidWindowCreateRow(parent, id) -- Create 3 buttons for each row in the list
    local f = CreateFrame("Button", "$parentLine"..id, parent)
    f.Strings = {}
    f:SetSize(width, height)
    W.StyleRow(f, id)                    -- §12.2.10 stripe + hover; selection via W.SetRowSelected
    f:SetScript("OnClick", BidRow_OnClick)
    for i=1, 3 do
        f.Strings[i] = W.CreateText(f, "body", nil, i == 1 and "LEFT" or "CENTER")
        f.Strings[i]:SetTextColor(1, 1, 1, 1);
    end
    f.Strings[1].rowCounter = W.CreateText(f, "caption", nil, "LEFT")
  f.Strings[1].rowCounter:SetTextColor(MutedRGBA()) -- AD-22.8.3 (BR-084.4): textMuted, alpha 1 (was white @ 0.3)
  f.Strings[1].rowCounter:SetPoint("LEFT", f, "LEFT", 3, -1);

    f.Strings[1]:SetWidth((width/2)-10)
    -- AD-22.8.2 (CDKP-015d, BR-084.1/084.2): the Player cell is one line and never wraps. With its fixed width the
    -- engine end-truncates with "...", so the rank (last in the string) is shortened and the name stays whole.
    if f.Strings[1].SetWordWrap then f.Strings[1]:SetWordWrap(false) end
    if f.Strings[1].SetNonSpaceWrap then f.Strings[1]:SetNonSpaceWrap(false) end
    if f.Strings[1].SetMaxLines then f.Strings[1]:SetMaxLines(1) end
    f.Strings[2]:SetWidth(width/4)
    f.Strings[3]:SetWidth(width/4)
    f.Strings[1]:SetPoint("LEFT", f, "LEFT", 20, 0)
    f.Strings[2]:SetPoint("LEFT", f.Strings[1], "RIGHT", -9, 0)
    f.Strings[3]:SetPoint("RIGHT", 0, 0)

    f:SetScript("OnMouseDown", function(self, button)
      if button == "RightButton" then
        RightClickMenu(self)
      end
    end)

    -- AD-24.3.1 (CDKP-017, BR-17.1/17.2): the shared Roster history tooltip. self.player is read at hover time (BR-17.5),
    -- never captured here. W.StyleRow's KeepHooks re-attaches the §12.2.10 hover fill after these SetScripts (F7).
    f:SetScript("OnEnter", function(self)
      if self.player and CommDKP.ShowPlayerHistoryTooltip then
        CommDKP:ShowPlayerHistoryTooltip(self, self.player)
      end
    end)
    f:SetScript("OnLeave", function(self)
      if GameTooltip:GetOwner() == self then GameTooltip:Hide() end   -- only if this row owns it (handoff, F11)
    end)

    return f
end

local function SortBidTable()             -- sorts the Loot History Table by date
  mode = core.DB.modes.mode;
  table.sort(Bids_Submitted, function(a, b)
      if CommDKP.RollRules.IsRollCapture(core.DB.modes) then
        return CommDKP.RollRules.CompareEntries(a, b)   -- D-39.A: numeric
      elseif mode == "Minimum Bid Values" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Minimum Bid") then
        return a["bid"] > b["bid"]
      elseif mode == "Static Item Values" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Static") then
        return a["dkp"] > b["dkp"]
      end
    end)
end

function CommDKP:BidScrollFrame_Update()
  local numOptions = #Bids_Submitted;
  local index, row
    local offset = FauxScrollFrame_GetOffset(core.BiddingWindow.bidTable) or 0
    local rank;
    local showRows = #Bids_Submitted

    if #Bids_Submitted > numrows then
      showRows = numrows
    end

    SortBidTable()
    -- AD-45 §6.5: tie for the highest roll -> gold roll cells + a one-line notice to the auctioneer only
    local R = CommDKP.RollRules
    local isRoll = R.IsRollCapture(core.DB.modes)
    local tieTop, tieN
    if isRoll then
      tieTop, tieN = R.TopTie(Bids_Submitted)
      if tieN and tieN >= 2 then
        local key = tieTop..":"..tieN
        if key ~= lastTie then
          lastTie = key
          local names = {}
          for _, e in ipairs(Bids_Submitted) do
            if e.roll ~= nil and R.RollValue(e.roll) == tieTop then names[#names + 1] = e.player end
          end
          CommDKP:Print((L["ROLLTIE"]):format(tieTop, table.concat(names, ", ")))
        end
      else
        lastTie = nil
      end
    end
    local muted = MutedHex() -- AD-22.8.3: read once per refresh (BR-084.3)
    -- AD-24.3.3 (BR-17.5): remember which bidder row (if any) owns an open tooltip BEFORE the rows are hidden/repainted.
    local tipRow
    if GameTooltip:IsShown() then
      local tipOwner = GameTooltip:GetOwner()
      for i=1, numrows do
        if tipOwner and core.BiddingWindow.bidTable.Rows[i] == tipOwner then tipRow = tipOwner; break end
      end
    end
    for i=1, numrows do
      row = core.BiddingWindow.bidTable.Rows[i]
      row:Hide()
      row.player = nil                       -- AD-24.3.2: a hidden row never keeps a stale bidder
    end
    for i=1, showRows do
        row = core.BiddingWindow.bidTable.Rows[i]
        index = offset + i
        local entry = Bids_Submitted[index]    -- AD-13.3: always index by scrolled position
        if entry then
            local dkpTable = CommDKP:GetTable(CommDKP_DKPTable, true)
            local dkp_total = CommDKP:Table_Search(dkpTable, entry.player)
            local c
            if dkp_total then
              c = CommDKP:GetCColors(dkpTable[dkp_total[1][1]].class)
            else       -- unprofiled bidder: grey
              c = { r = 0.67, g = 0.67, b = 0.67 }
            end
            local playerDKP = dkp_total and dkpTable[dkp_total[1][1]].dkp or 0
            rank = CommDKP:GetDisplayRank(entry.player, core.AuctionCtx) or ""
            row:Show()
            row.index = index
            row.player = entry.player
            row.Strings[1]:SetText(entry.player.." "..muted.."("..rank..")|r")
            row.Strings[1]:SetTextColor(c.r, c.g, c.b, 1)
            row.Strings[1].rowCounter:SetText(index)
            row.Strings[2]:SetTextColor(1, 1, 1, 1)
            if isRoll then
              local minRoll, maxRoll = R.Range(core.DB.modes.rolls, playerDKP)   -- D-39.D
              row.Strings[2]:SetText(tostring(entry.roll or "")..(entry.range or ""))
              row.Strings[3]:SetText(minRoll.."-"..maxRoll)
              if tieN and tieN >= 2 and entry.roll ~= nil and R.RollValue(entry.roll) == tieTop then
                local g = core.Palette and core.Palette.gold
                if g then row.Strings[2]:SetTextColor(g[1], g[2], g[3], g[4] or 1) end
              end
            elseif mode == "Minimum Bid Values" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Minimum Bid") then
              row.Strings[2]:SetText(entry.bid)
              row.Strings[3]:SetText(CommDKP_round(playerDKP, core.DB.modes.rounding))
            elseif mode == "Static Item Values" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Static") then
              row.Strings[3]:SetText(CommDKP_round(entry.dkp, core.DB.modes.rounding))
            end
        else
            row:Hide()
        end
    end
    if tipRow then                                             -- AD-24.3.3
      if tipRow:IsShown() and tipRow.player then
        CommDKP:ShowPlayerHistoryTooltip(tipRow, tipRow.player) -- re-render for whoever is NOW on this row
      else
        GameTooltip:Hide()                                     -- row emptied (removed / cleared / list shrank)
      end
    end
    if mode == "Minimum Bid Values" or (mode == "Zero Sum" and core.DB.modes.ZeroSumBidType == "Minimum Bid") then
      local costSel = core.DB.modes.CostSelection or "Second Bidder"   -- AD-42 §18 (D-38.17): read-time default, never written back
      if costSel == "First Bidder" and Bids_Submitted[1] then
        core.BiddingWindow.cost:SetText(Bids_Submitted[1].bid)
      elseif costSel == "Second Bidder" then
        if Bids_Submitted[2] then
          core.BiddingWindow.cost:SetText(Bids_Submitted[2].bid)
        elseif Bids_Submitted[1] then
          core.BiddingWindow.cost:SetText(Bids_Submitted[1].bid)
        end
      elseif costSel == "Second Bidder or Min" then
        if Bids_Submitted[2] then
          core.BiddingWindow.cost:SetText(Bids_Submitted[2].bid)
        else
          core.BiddingWindow.cost:SetText(core.BiddingWindow.minBid:GetText())
        end
      end
  end
    -- AD-14.2(c): BidShare skips self, so mirror our list into the auctioneer's own Submit Bid window.
    -- Shallow copy: Bids_Set stores the reference and BidInterface sorts it in place.
    if core.BidInterface and core.DB.modes.BroadcastBids then
      local copy = {}; for i = 1, #Bids_Submitted do copy[i] = Bids_Submitted[i] end
      CommDKP:Bids_Set(copy)
    end
    --FauxScrollFrame_Update(core.BiddingWindow.bidTable, numOptions, numrows, height, nil, nil, nil, nil, nil, nil, true) -- alwaysShowScrollBar= true to stop frame from hiding
end

-- AD-42 §6.5 (36F): the window shows the auction's team while one runs, else the active one. The mismatch band sits
-- above the content and the held switch offer below it; each grows the window only while shown.
local function PaintRaidStrips(f, ctx)
  f.MismatchBand:Update(ctx)
  f.FooterOffer:Update()
  f.NotOnRoster:Update()                       -- after the footer: it sits on top of it
end

-- AD-43 §6.2: group members who sent !bid and are not on the auction team's roster. Shown only in a Community Team
-- auction, to a viewer who may edit that roster; it sits at the bottom of the window, above the held switch offer.
local NOR_H, NOR_GROW = 24, 28

local function NotOnRosterPending()
  local PRM, ctx = CommDKP.PRM, core.AuctionCtx
  if not (PRM and PRM.Raid and ctx and PRM:IsPRMContext(ctx)) then return nil end
  if not CommDKP:CanManage("roster.edit", nil, ctx) then return nil end
  local list = PRM.Raid:NotOnRoster(ctx.teamId)
  if #list == 0 then return nil end
  return list, ctx.teamId
end

local function PaintNotOnRoster(strip)
  local Theme = CommDKP.Theme
  strip.Fill:SetColorTexture(unpack(Theme:Kit("bg2", W.InPRMWindow(strip))))
  strip.Rail:SetColorTexture(Theme:Color("warning"))
  strip.Glyph:SetVertexColor(Theme:Color("warning"))
end

local function CreateNotOnRosterStrip(f)
  local strip = CreateFrame("Frame", nil, f)
  strip:SetHeight(NOR_H)
  local base = f.Content or f
  if strip.SetFrameLevel and base.GetFrameLevel then strip:SetFrameLevel((base:GetFrameLevel() or 0) + 8) end
  strip.cdkpNoTint = true
  strip.Fill = strip:CreateTexture(nil, "BACKGROUND")
  strip.Fill:SetAllPoints()
  strip.Rail = strip:CreateTexture(nil, "BORDER")
  strip.Rail:SetPoint("TOPLEFT")
  strip.Rail:SetPoint("BOTTOMLEFT")
  strip.Rail:SetWidth(3)
  strip.Glyph = strip:CreateTexture(nil, "ARTWORK")
  strip.Glyph:SetSize(12, 12)
  strip.Glyph:SetPoint("LEFT", strip, "LEFT", 8, 0)

  local function Single()                      -- the one pending entry the two buttons speak for
    local list, teamId = NotOnRosterPending()
    if list and #list == 1 then return list[1], teamId end
  end
  strip.Add = W.CreateButton(strip, L["NOROSTER_ADD"] or "Add to Roster", function()
    local entry, teamId = Single()
    if entry then CommDKP.PRM.Toasts:AddNotOnRoster(teamId, entry.name, entry.cl) end
    strip:Update()
  end, { tone = "primary", width = 96 })
  strip.Ignore = W.CreateButton(strip, L["NOROSTER_IGNORE"] or "Ignore", function()
    local entry, teamId = Single()
    if entry then CommDKP.PRM.Raid:IgnoreNotOnRoster(teamId, entry.name) end
    strip:Update()
  end, { width = 60 })
  strip.Review = W.CreateButton(strip, L["NOROSTER_REVIEW"] or "Review", function()
    local _, teamId = NotOnRosterPending()
    if teamId then CommDKP.PRM.Toasts:OpenNotOnRosterReview(strip, teamId) end
  end, { width = 70 })
  strip.Add:SetHeight(18)
  strip.Ignore:SetHeight(18)
  strip.Review:SetHeight(18)
  strip.Ignore:SetPoint("RIGHT", strip, "RIGHT", -6, 0)
  strip.Add:SetPoint("RIGHT", strip.Ignore, "LEFT", -4, 0)
  strip.Review:SetPoint("RIGHT", strip, "RIGHT", -6, 0)

  strip.Text = W.CreateText(strip, "caption", nil, "LEFT", "text")
  if strip.Text.SetWordWrap then strip.Text:SetWordWrap(false) end

  function strip:Update()
    local list = NotOnRosterPending()
    if not list then
      self:Hide()
      return W.GrowWindow(f, "notroster", 0, 0)
    end
    local footer = f.FooterOffer
    self:ClearAllPoints()
    if footer.cdkpShown then
      self:SetPoint("BOTTOMLEFT", footer, "TOPLEFT", 0, 4)
      self:SetPoint("BOTTOMRIGHT", footer, "TOPRIGHT", 0, 4)
    else
      self:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 12, 12)
      self:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -12, 12)
    end
    local one = #list == 1
    self.Add:SetShown(one)
    self.Ignore:SetShown(one)
    self.Review:SetShown(not one)
    self.Text:ClearAllPoints()
    self.Text:SetPoint("LEFT", self.Glyph, "RIGHT", 5, 0)
    self.Text:SetPoint("RIGHT", one and self.Add or self.Review, "LEFT", -6, 0)
    local text
    if one then
      text = (L["NOROSTER_ONE"] or "%s bid via !bid (not on roster)"):format(W.StripEscapes(list[1].name))
    else
      text = (L["NOROSTER_MANY"] or "%d bidders not on roster"):format(#list)
    end
    self.Text:SetText(W.SafeText(text))
    W.SetGlyph(self.Glyph, "bidwave")
    PaintNotOnRoster(self)
    self:Show()
    W.GrowWindow(f, "notroster", 0, NOR_GROW)
  end
  strip:Hide()
  if CommDKP.Theme then
    CommDKP.Theme:Register(strip, function(self) if self:IsShown() then PaintNotOnRoster(self) end end)
  end
  return strip
end

local function BindRaidContext(f)
  f.MismatchBand = W.CreateMismatchBand(f)
  f.MismatchBand:SetPoint("TOPLEFT", f, "TOPLEFT", 12, -30)
  f.MismatchBand:SetPoint("TOPRIGHT", f, "TOPRIGHT", -12, -30)
  f.MismatchBand.onToggle = function(shown) W.GrowWindow(f, "band", shown and 26 or 0, 0) end
  f.FooterOffer = W.CreateFooterOffer(f)
  f.NotOnRoster = CreateNotOnRosterStrip(f)  -- AD-43 §6.2; the window's own Raid listener repaints it (onPaint)
  W.BindWindowTeam(f, function() return core.AuctionCtx end, { onPaint = PaintRaidStrips })
end

function CommDKP:CreateBidWindow()

  local f, content;

  -- UX §12.4.3 / AD-16.4: "window" chrome (floater, group "bidding"). Item card + Auction card + Bids card (with the
  -- Award footer), all anchored to f.Content (BR-9.4.4). Q9 short title. Height 616 (not 524): the officer table has no
  -- scrolling, so all 13 bidder rows stay visible (AC-9.10: no functional regression).
  f, content = CommDKP:CreateForeverWindow("CommDKP_BiddingWindow", 400, 616,
        "Bidding", { group = "bidding" })   -- no locale key exists

  mode = core.DB.modes.mode;

  BindRaidContext(f)                         -- AD-42 §6.5 (36F)

  f:SetPoint("TOPLEFT", UIParent, "TOPLEFT", 300, -200);
  f:SetScript("OnDragStop", function()
    f:StopMovingOrSizing();
    local point, _, relativePoint ,xOff,yOff = f:GetPoint(1)
    if not core.DB.bidpos then
      core.DB.bidpos = {}
    end
    core.DB.bidpos.point = point;
    core.DB.bidpos.relativeTo = nil;   -- AD-42 §17 (D-38.16): no frame objects in SavedVariables
    core.DB.bidpos.relativePoint = relativePoint;
    core.DB.bidpos.x = xOff;
    core.DB.bidpos.y = yOff;
  end);
  -- HookScript (not SetScript): SetScript would wipe the floater registry hooks (§10.1.3).
  f:HookScript("OnHide", function ()
    if core.BidInProgress then
      CommDKP:Print(L["CLOSEDBIDINPROGRESS"])
    end
  end)
  f:HookScript("OnMouseDown", function(self)
    self:SetFrameLevel(10)
    if core.ModesWindow then core.ModesWindow:SetFrameLevel(6) end
    if CommDKP.UIConfig then CommDKP.UIConfig:SetFrameLevel(2) end
  end)

  if core.IsOfficer then
    f.ItemCard = W.CreateCard(content, L["ITEM"], 376, 106)
    f.ItemCard:SetPoint("TOPLEFT", content, "TOPLEFT", 0, 0)
    f.AuctionCard = W.CreateCard(content, L["CARDAUCTION"], 376, 124)
    f.AuctionCard:SetPoint("TOPLEFT", f.ItemCard, "BOTTOMLEFT", 0, -8)
    f.BidsCard = W.CreateCard(content, L["BIDS"], 376, 328, { footer = 38 })
    f.BidsCard:SetPoint("TOPLEFT", f.AuctionCard, "BOTTOMLEFT", 0, -8)
    local ib, ab, bb, ft = f.ItemCard.Body, f.AuctionCard.Body, f.BidsCard.Body, f.BidsCard.Footer

    -- Item card, row 1: ItemIconButton 32 (trimQuiet ring) + the item link in quality color (GameFontNormalLarge)
    f.itemIcon = ib:CreateTexture(nil, "OVERLAY", nil);
    f.itemIcon:SetPoint("TOPLEFT", ib, "TOPLEFT", W.PAD, -8);
    f.itemIcon:SetColorTexture(0, 0, 0, 1)
    f.itemIcon:SetSize(32, 32);

    f.ItemIconButton = CreateFrame("Button", "CommDKPBiddingItemTooltipButtonButton", ib)
    f.ItemIconButton:SetPoint("TOPLEFT", f.itemIcon, "TOPLEFT", 0, 0);
    f.ItemIconButton:SetSize(32, 32);
    f.ItemIconButton.Edges = CommDKP:CreatePixelBorder(f.ItemIconButton, (core.Palette or core.Palettes.Forever).trimQuiet)

    f.item = W.CreateText(ib, "title", nil, "LEFT")
    f.item:SetPoint("LEFT", f.itemIcon, "RIGHT", 8, 0);
    f.item:SetSize(300, 28)
    if f.item.SetWordWrap then f.item:SetWordWrap(false) end

    f.ItemTooltipButton = CreateFrame("Button", "CommDKPBiddingItemTooltipButtonButton", ib)
    f.ItemTooltipButton:SetPoint("TOPLEFT", f.itemIcon, "TOPLEFT", 0, 0);

    f.itemName = W.CreateText(f, "body")       -- hidden itemName field

    -- Item card, row 2: Boss label + the Boss dropdown (shared Award Confirm menu, AD-19.2 012b), 200 wide
    f.bossHeader = W.CreateText(ib, "label", L["BOSS"], "LEFT")
    f.bossHeader:SetPoint("LEFT", ib, "TOPLEFT", W.PAD, -59);

    f.boss = DD:Create_UIDropDownMenu("CommDKPBiddingBossDropDown", ib)      -- kit Forever dropdown (has :SetText/:GetText)
    f.boss:SetPoint("TOPLEFT", ib, "TOPLEFT", 52, -48)                       -- same footprint as the EditBox (UX §13.6.2)
    DD:UIDropDownMenu_SetWidth(f.boss, 200)
    f.bossDropDown = f.boss                                                   -- UX §13.6.2 name alias
    do  -- AD-19 compat shim: plain SetText(v) keeps the checked mark in sync; the zone is left as is.
      local rawSetText = f.boss.SetText
      function f.boss:SetText(v) self.cdkpBoss = v or ""; return rawSetText(self, v or "") end
    end
    function f.boss.SetValue(_, newValue, zone)                               -- AD-11.4: never self
      f.boss.cdkpZone = zone or f.boss.cdkpZone
      f.boss:SetText(newValue); DD:CloseDropDownMenus()
    end
    DD:UIDropDownMenu_Initialize(f.boss, function(self, level, menuList)
      CommDKP:PopulateBossDropdown(self, level, menuList, f.boss.cdkpBoss, f.boss.cdkpZone)
    end)

    -- Auction card, row 1: Minimum Bid (60, right) + Custom · at x 180: Maximum Bid (60) + Custom (labels above)
    f.minBidHeader = W.CreateText(ab, "label", nil, "LEFT")
    f.minBidHeader:SetPoint("TOPLEFT", ab, "TOPLEFT", W.PAD, -6);
    f.cdkpAb, f.cdkpFt = ab, ft                          -- AD-45 §9.3.3: ApplyBidControls re-parents against these

    do
      -- Min Bid (AD-45 §9.3 D-39.1: always created; ApplyBidControls shows it in min-bid styles only)
      f.minBid = CreateFrame("EditBox", nil, ab, "BackdropTemplate")

      f.minBid:SetPoint("TOPLEFT", ab, "TOPLEFT", W.PAD, -20)
      f.minBid:SetAutoFocus(false)
      f.minBid:SetMultiLine(false)
      f.minBid:SetSize(60, W.H)
      f.minBid:SetMaxLetters(8)
      f.minBid.tooltipText = L["MINIMUMBID"];
      f.minBid.tooltipDescription = L["MINBIDTTDESC"]
      f.minBid.tooltipWarning = L["MINBIDTTWARN"]
      f.minBid:SetScript("OnEscapePressed", function(self)    -- clears focus on esc
        self:ClearFocus()
      end)
      f.minBid:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
        GameTooltip:SetText(L["MINIMUMBID"], 0.25, 0.75, 0.90, 1, true);
        GameTooltip:AddLine(L["MINBIDTTDESC"], 1.0, 1.0, 1.0, true);
        GameTooltip:AddLine(L["MINBIDTTWARN"], 1.0, 0, 0, true);
        GameTooltip:AddLine(L["MINBIDTTEXT"], 1.0, 0.5, 0, true);
        GameTooltip:Show();
      end)
      f.minBid:SetScript("OnLeave", function(self)
        GameTooltip:Hide()
      end)
      W.StyleEditBox(f.minBid, { numeric = true })
      f.minBid:Hide()
    end

    f.CustomMinBid = W.CreateCheckbox(ab, nil, L["CUSTOM"]);
    f.CustomMinBid:SetChecked(true)
    f.CustomMinBid:Hide();
    f.CustomMinBid:SetScript("OnEnter", function(self)
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
      GameTooltip:SetText(L["CUSTOMMINBID"], 0.25, 0.75, 0.90, 1, true);
      GameTooltip:AddLine(L["CUSTOMMINBIDTTDESC"], 1.0, 1.0, 1.0, true);
      GameTooltip:AddLine(L["CUSTOMMINBIDTTWARN"], 1.0, 0, 0, true);
      GameTooltip:Show();
    end)
    f.CustomMinBid:SetScript("OnLeave", function(self)
      GameTooltip:Hide()
    end)

    -- Max Bid
    do
      f.maxBidHeader = W.CreateText(ab, "label", L["MAXIMUMBID"], "LEFT")
      f.maxBidHeader:SetPoint("TOPLEFT", ab, "TOPLEFT", 180, -6);

      f.maxBid = CreateFrame("EditBox", nil, ab, "BackdropTemplate")

      f.maxBid:SetPoint("TOPLEFT", ab, "TOPLEFT", 180, -20)
      f.maxBid:SetAutoFocus(false)
      f.maxBid:SetMultiLine(false)
      f.maxBid:SetSize(60, W.H)
      f.maxBid:SetMaxLetters(8)
      f.maxBid.tooltipText = L["MAXIMUMBID"];
      f.maxBid.tooltipDescription = L["MAXBIDTTDESC"]
      f.maxBid.tooltipWarning = L["MAXBIDTTWARN"]
      f.maxBid:SetScript("OnEscapePressed", function(self)    -- clears focus on esc
        self:ClearFocus()
      end)
      f.maxBid:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
        GameTooltip:SetText(L["MAXIMUMBID"], 0.25, 0.75, 0.90, 1, true);
        GameTooltip:AddLine(L["MAXBIDTTDESC"], 1.0, 1.0, 1.0, true);
        GameTooltip:AddLine(L["MAXBIDTTWARN"], 1.0, 0, 0, true);
        GameTooltip:AddLine(L["MAXBIDTTEXT"], 1.0, 0.5, 0, true);
        GameTooltip:Show();
      end)
      f.maxBid:SetScript("OnLeave", function(self)
        GameTooltip:Hide()
      end)
      W.StyleEditBox(f.maxBid, { numeric = true })
      f.maxBidHeader:Hide()
      f.maxBid:Hide()
    end

    f.CustomMaxBid = W.CreateCheckbox(ab, nil, L["CUSTOM"]);
    f.CustomMaxBid:SetPoint("LEFT", f.maxBid, "RIGHT", 10, 0);
    f.CustomMaxBid:SetChecked(core.DB.defaults.CustomMaxBid)
    f.CustomMaxBid:Hide();
    f.CustomMaxBid:SetScript("OnEnter", function(self)
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
      GameTooltip:SetText(L["CUSTOMMAXBID"], 0.25, 0.75, 0.90, 1, true);
      GameTooltip:AddLine(L["CUSTOMMAXBIDTTDESC"], 1.0, 1.0, 1.0, true);
      GameTooltip:AddLine(L["CUSTOMMAXBIDTTWARN"], 1.0, 0, 0, true);
      GameTooltip:Show();
    end)
    f.CustomMaxBid:SetScript("OnLeave", function(self)
      GameTooltip:Hide()
    end)
    -- Auction card, row 2: Bid Timer label + bidTimer (60) + "Seconds" caption · Start Bidding (primary) · Clear Window
    f.bidTimerHeader = W.CreateText(ab, "label", L["BIDTIMER"], "LEFT")
    f.bidTimerHeader:SetPoint("TOPLEFT", ab, "TOPLEFT", W.PAD, -52);

    f.bidTimer = CreateFrame("EditBox", nil, ab, "BackdropTemplate")

    f.bidTimer:SetPoint("TOPLEFT", ab, "TOPLEFT", W.PAD, -66)
      f.bidTimer:SetAutoFocus(false)
      f.bidTimer:SetMultiLine(false)
      f.bidTimer:SetSize(60, W.H)
      f.bidTimer:SetMaxLetters(4)
      f.bidTimer.tooltipText = L["BIDTIMER"];
      f.bidTimer.tooltipDescription = L["BIDTIMERTTDESC"]
      f.bidTimer.tooltipWarning = L["BIDTIMERTTWARN"]
      f.bidTimer:SetScript("OnEscapePressed", function(self)    -- clears focus on esc
        self:ClearFocus()
      end)
      f.bidTimer:SetScript("OnEscapePressed", function(self)    -- clears focus on esc
        self:ClearFocus()
      end)
      f.bidTimer:SetScript("OnEnter", function(self)
      if (self.tooltipText) then
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
        GameTooltip:SetText(self.tooltipText, 0.25, 0.75, 0.90, 1, true);
      end
      if (self.tooltipDescription) then
        GameTooltip:AddLine(self.tooltipDescription, 1.0, 1.0, 1.0, true);
        GameTooltip:Show();
      end
      if (self.tooltipWarning) then
        GameTooltip:AddLine(self.tooltipWarning, 1.0, 0, 0, true);
        GameTooltip:Show();
      end
    end)
    f.bidTimer:SetScript("OnLeave", function(self)
      GameTooltip:Hide()
    end)
    W.StyleEditBox(f.bidTimer, { numeric = true })

    f.bidTimerFooter = W.CreateText(ab, "caption", L["SECONDS"], "LEFT", "textMuted")
    f.bidTimerFooter:SetPoint("LEFT", f.bidTimer, "RIGHT", 5, 0);

    -- B7: the global CommDKPBiddingStartBiddingButton stays the Start/End button; styled primary where it is created.
    f.StartBidding = CreateFrame("Button", "CommDKPBiddingStartBiddingButton", ab, "TouchinTipsDKPButtonTemplate")
    f.StartBidding:SetPoint("TOPLEFT", ab, "TOPLEFT", 128, -66);
    f.StartBidding:SetSize(110, W.H);
    f.StartBidding:SetText(L["STARTBIDDING"]);
    W.StyleButton(f.StartBidding, "primary")
    f.StartBidding:SetScript("OnClick", function (self)
      local pass, err = pcall(ToggleTimerBtn, self)

      if f.minBid then f.minBid:ClearFocus(); end
      if f.maxBid then f.maxBid:ClearFocus(); end
      f.bidTimer:ClearFocus()
      f.cost:ClearFocus()
      if not pass then
        CommDKP:Print(err)
        core.BiddingWindow:SetShown(false)
        StaticPopupDialogs["SUGGEST_RELOAD"] = {
          text = "|CFFFF0000"..L["WARNING"].."|r: "..L["MUSTRELOADUI"],
          button1 = L["YES"],
          button2 = L["NO"],
          OnAccept = function()
            ReloadUI();
          end,
          timeout = 0,
          whileDead = true,
          hideOnEscape = true,
          preferredIndex = 3,
        }
        CommDKP:ShowPopupOverFloaters("SUGGEST_RELOAD", core.BiddingWindow)
      end
    end)
    f.StartBidding:SetScript("OnEnter", function(self)
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
      GameTooltip:SetText(L["STARTBIDDING"], 0.25, 0.75, 0.90, 1, true);
      GameTooltip:AddLine(L["STARTBIDDINGTTDESC"], 1.0, 1.0, 1.0, true);
      GameTooltip:AddLine(L["STARTBIDDINGTTWARN"], 1.0, 0, 0, true);
      GameTooltip:Show();
    end)
    f.StartBidding:SetScript("OnLeave", function(self)
      GameTooltip:Hide()
    end)

    f.ClearBidWindow = CommDKP:CreateButton("LEFT", f.StartBidding, "RIGHT", 6, 0, L["CLEARBIDWINDOW"]);
    f.ClearBidWindow:SetSize(110, W.H)
    f.ClearBidWindow:SetScript("OnClick", CommDKP.ClearBidWindow)
    f.ClearBidWindow:SetScript("OnEnter", function(self)
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
      GameTooltip:SetText(L["CLEARBIDWINDOW"], 0.25, 0.75, 0.90, 1, true);
      GameTooltip:AddLine(L["CLEARBIDWINDOWTTDESC"], 1.0, 1.0, 1.0, true);
      GameTooltip:Show();
    end)
    f.ClearBidWindow:SetScript("OnLeave", function(self)
      GameTooltip:Hide()
    end)


    --------------------------------------------------
    -- Bids card: column strip + the officer table (13 rows, kit rows/selection, region rail). The right-click bidder
    -- menu stays the stock LibDD CommDKPBidWindowMenuFrame (Q4).
    --------------------------------------------------
    f.bidTable = CreateFrame("ScrollFrame", "CommDKP_BidWindowTable", bb)

    f.bidTable:SetSize(width, height*numrows)
    f.bidTable.ScrollBar = FauxScrollFrame_GetChildFrames(f.bidTable)


      f.bidTable.Rows = {}
      for i=1, numrows do
          f.bidTable.Rows[i] = BidWindowCreateRow(f.bidTable, i)
          if i==1 then
            f.bidTable.Rows[i]:SetPoint("TOPLEFT", f.bidTable, "TOPLEFT", 0, 0)
          else
            f.bidTable.Rows[i]:SetPoint("TOPLEFT", f.bidTable.Rows[i-1], "BOTTOMLEFT")
          end
      end
      f.bidTable:SetScript("OnVerticalScroll", function(self, offset)
          FauxScrollFrame_OnVerticalScroll(self, offset, height, CommDKP.BidScrollFrame_Update)
      end)

    ---------------------------------------
    -- Header Buttons
    ---------------------------------------
    local headerButtons = {}
    mode = core.DB.modes.mode;

    W.CreateTableWell(bb)   -- D-38.11: Community Teams table fill; a body texture, so the strip and rows draw above it
    f.BidTable_Headers = W.CreateColumnStrip(bb, 20, "CommDKPDKPTableHeaders")
    f.BidTable_Headers:SetPoint("TOPLEFT", bb, "TOPLEFT", 0, 0)
    f.BidTable_Headers:SetPoint("TOPRIGHT", bb, "TOPRIGHT", 0, 0)
    f.bidTable:SetPoint("TOPLEFT", bb, "TOPLEFT", 4, -22)
    f.BidTable_Headers:Show()
    W.AttachRegionRail(f.bidTable, bb)

    headerButtons.player = CreateFrame("Button", "$ParentButtonPlayer", f.BidTable_Headers)
    headerButtons.bid = CreateFrame("Button", "$ParentButtonBid", f.BidTable_Headers)
    headerButtons.dkp = CreateFrame("Button", "$ParentSuttonDkp", f.BidTable_Headers)

    headerButtons.player:SetPoint("LEFT", f.BidTable_Headers, "LEFT", 4, 0)
    headerButtons.bid:SetPoint("LEFT", headerButtons.player, "RIGHT", 0, 0)
    headerButtons.dkp:SetPoint("LEFT", headerButtons.bid, "RIGHT", 0, 0)

    for _, v in pairs(headerButtons) do
      v:SetHighlightTexture("Interface\\BUTTONS\\BlueGrad64_faded.blp");
    end

    headerButtons.player.t = W.CreateText(headerButtons.player, "label", L["PLAYER"], "LEFT")
    headerButtons.player.t:SetPoint("LEFT", headerButtons.player, "LEFT", 20, 0);

    headerButtons.bid.t = W.CreateText(headerButtons.bid, "label", nil, "CENTER")
    headerButtons.bid.t:SetPoint("CENTER", headerButtons.bid, "CENTER", 0, 0);

    headerButtons.dkp.t = W.CreateText(headerButtons.dkp, "label", nil, "CENTER")
    headerButtons.dkp.t:SetPoint("CENTER", headerButtons.dkp, "CENTER", 0, 0);

    f.BidHeaderButtons = headerButtons
    ApplyBidHeaders(f)                                 -- AD-45 §6.6

      ------------------------------------
      --  AWARD ITEM (Bids card footer: 38 px bg2 band, 1 px line rule)
      ------------------------------------

      f.cost = CreateFrame("EditBox", nil, ft, "BackdropTemplate")

    f.cost:SetPoint("LEFT", ft, "LEFT", 66, 0)
      f.cost:SetAutoFocus(false)
      f.cost:SetMultiLine(false)
      f.cost:SetSize(60, W.H)
      f.cost:SetMaxLetters(8)
      f.cost:SetScript("OnEscapePressed", function(self)    -- clears focus on esc
        self:ClearFocus()
      end)
      f.cost:SetScript("OnEnter", function(self)
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT");
      GameTooltip:SetText(L["ITEMCOST"], 0.25, 0.75, 0.90, 1, true);
      GameTooltip:AddLine(L["ITEMCOSTTTDESC"], 1.0, 1.0, 1.0, true);
      GameTooltip:Show();
    end)
    f.cost:SetScript("OnLeave", function(self)
      GameTooltip:Hide()
    end)
    W.StyleEditBox(f.cost, { numeric = true })

    f.costHeader = W.CreateText(ft, "label", L["ITEMCOST"], "LEFT")
    f.costHeader:SetPoint("LEFT", ft, "LEFT", W.PAD, 0);

    -- AD-45 §9.3 (D-39.1): always created, shown by ApplyBidControls when costvalue == "Percent"
    f.cost.perc = W.CreateText(f.cost, "caption", "%", "LEFT", "textMuted")
    f.cost.perc:SetPoint("LEFT", f.cost, "RIGHT", 3, 0);
    f.cost.perc:Hide()

    f.ItemDE = CommDKP:CreateButton("RIGHT", ft, "RIGHT", -W.PAD, 0, "DE");
    f.ItemDE:SetSize(34, W.H)
    f.ItemDE:SetScript("OnClick", function ()
      CommDKP:ProcessDisenchant(CurrItemForBid)
    end);

    -- B7: f.StartBidding (the table field only) becomes the Award Item button; styled primary where it is created.
    f.StartBidding = CommDKP:CreateButton("RIGHT", f.ItemDE, "LEFT", -6, 0, L["AWARDITEM"]);
    f.StartBidding:SetSize(120, W.H)
    W.StyleButton(f.StartBidding, "primary")
    f.StartBidding:SetScript("OnClick", function ()  -- confirmation dialog to remove user(s)
      -- CDKP-003 (AD-1/BR-6): awarding is refused, never deferred, during lockdown.
      if CommDKP:IsMessagingRestricted() then
        CommDKP:Print(L["BIDDINGLOCKED"])
        return
      end
      if SelectedBidder["player"] then
        if strlen(strtrim(core.BiddingWindow.boss:GetText(), " ")) < 1 then       -- verifies there is a boss name
          StaticPopupDialogs["VALIDATE_BOSS"] = {
            text = L["INVALIDBOSSNAME"],
            button1 = L["OK"],
            timeout = 0,
            whileDead = true,
            hideOnEscape = true,
            preferredIndex = 3,
          }
          CommDKP:ShowPopupOverFloaters("VALIDATE_BOSS", core.BiddingWindow)
          return;
        end

        CommDKP:AwardConfirm(SelectedBidder["player"], tonumber(f.cost:GetText()), f.boss:GetText(), f.boss.cdkpZone or core.DB.bossargs.CurrentRaidZone, CurrItemForBid)   -- BR-12.10.3
      else
        local selected = L["PLAYERVALIDATE"];

        StaticPopupDialogs["CONFIRM_AWARD"] = {
          text = selected,
          button1 = L["OK"],
          timeout = 5,
          whileDead = true,
          hideOnEscape = true,
          preferredIndex = 3,
        }
        CommDKP:ShowPopupOverFloaters("CONFIRM_AWARD", core.BiddingWindow)
      end
    end);

    f:SetScript("OnMouseUp", function(self)    -- clears focus on esc
      local item,_,link = GetCursorInfo();

      if item == "item" then

        local itemName, _, itemIcon = CommDKP:ParseItemLink(link)   -- AD-13.4: cold-cache safe

        CurrItemForBid = link
        CurrItemIcon = itemIcon
        CommDKP:ToggleBidWindow(CurrItemForBid, CurrItemIcon, itemName)
        ClearCursor()
      end
      end)
  end

  ApplyBidControls(f)                                  -- AD-45 §9.3 (D-39.1): show/anchor the mode-only controls

  -- AD-45 §9.3.2 case 1: an open, idle Bid Window re-applies its controls when the context (team) switches.
  if not CommDKP.cdkpBidCtxHooked and CommDKP.PRM and CommDKP.PRM.SwitchContext then
    CommDKP.cdkpBidCtxHooked = true
    hooksecurefunc(CommDKP.PRM, "SwitchContext", function(self, newCtx, opts)
      local bw = core.BiddingWindow
      if bw and bw.minBid and bw:IsShown() and not core.BidInProgress then   -- bw.minBid: officer-built frames only
        ApplyBidControls(bw); ApplyBidHeaders(bw); CommDKP:BidScrollFrame_Update()
      end
    end)
  end

  return f;
end
