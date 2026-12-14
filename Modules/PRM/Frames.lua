if select(2, ...).AbortLoadForMigration then return end
--[[
	PRM framed WHISPER transport (CDKP-065, AD-70 §3). Splits encoded pages into single addon messages of at most
	255 bytes, with acks and missing-piece retry, so a reordered or cut transfer cannot corrupt a page.
	Sends only through CommDKP.Sync:SendCommMessage (CommGate-wrapped, BR-PR19), only by WHISPER, only on the PRM
	SYNC and CTL prefixes. Loads right after Wire.lua; Shell and CommDKP.Sync are referenced at call time.

	Frames (ASCII, base36 digits [0-9a-z]):
	  data  ~1 XXX PP i n payload       XXX stream id, PP page (0-based), piece i of n
	  fin   ~1 XXX PP 0 0               PP = total page count
	  ack   ~a XXX NN HH (PP MM)*       NN lowest undelivered page, HH highest page with a piece,
	                                    PP MM = every page in [NN, HH] still incomplete and its piece mask.
	                                    Until the Fin has arrived NN itself is listed, so "NN == total with no
	                                    entry for NN" is the only form that acknowledges a Fin.
--]]

local _, core = ...
local CommDKP = core.CommDKP
CommDKP.PRM = CommDKP.PRM or {}
local PRM = CommDKP.PRM
PRM.Frames = PRM.Frames or {}
local Frames = PRM.Frames
local Wire = PRM.Wire

local floor, ceil, min, max = math.floor, math.ceil, math.min, math.max

------------------------------------------------
-- AD-70 §3.2: constants
------------------------------------------------
Frames.VERSION = 1
Frames.HEADER = 9
Frames.PAYLOAD = 246
Frames.MAX_FRAME = 255
Frames.MAX_PIECES = 10
Frames.MAX_PAGES = 1295
Frames.WINDOW = 12
Frames.FRAME_INTERVAL = 0.5
Frames.ACK_EVERY = 12
Frames.ACK_IDLE = 1.5
Frames.ACK_GRACE = 2
Frames.ACK_WAIT = 8
Frames.ACK_RETRIES = 3
Frames.HOLD = 5
Frames.RX_IDLE = 30
Frames.MAX_AHEAD = 24
Frames.DECODE_RETRIES = 2
Frames.MAX_TX = 4
Frames.MAX_RX = 6
Frames.MAX_RX_CTL = 4
Frames.TOMBSTONE = 60
Frames.CTL_KINDS = { PULL = true, PULLR = true, JOINOK = true }

local MAX_ID = 46655                          -- zzz
local MAX_PP = 1295                           -- zz
local MAX_ACK_ENTRIES = 61
local DEFAULT_EXPECT_TTL = 120

Frames.stats = Frames.stats or { sent = 0, resent = 0, probes = 0, acks = 0, dropped = 0, decodeFail = 0, delivered = 0 }
local stats = Frames.stats

local tx = {}                                 -- list of open send streams
local rx = {}                                 -- [key] = receive stream
local tombs = {}                              -- [key] = { expires, total } ; total nil: failed stream, never answered
local expected = {}                           -- [lower(name) .. "\0" .. prefix] = { expires, onProgress, onDone }
local caps = {}                               -- [lower(canonical)] = version
local serial = math.random(0, MAX_ID)
Frames.tx, Frames.rx = tx, rx

local function IsSecret(v)
	return issecretvalue ~= nil and issecretvalue(v) == true
end

local function Call(fn, ...)
	if not fn then return end
	local args, n = { ... }, select("#", ...)
	xpcall(function() fn(unpack(args, 1, n)) end, geterrorhandler())
end

local function Canonical(name)
	if type(name) ~= "string" or IsSecret(name) then return nil end
	local c = PRM.Store.CanonicalName(name)
	if c and PRM.Store.IsFullName(c) then return c end
	return nil
end

local function ValidPrefix(prefix)
	return prefix == Wire.PREFIXES.SYNC or prefix == Wire.PREFIXES.CTL
end

------------------------------------------------
-- AD-70 §3.1: frame codec
------------------------------------------------
local DIGITS = "0123456789abcdefghijklmnopqrstuvwxyz"
local D = "[0-9a-z]"
local ID, PAIR = "(" .. D .. D .. D .. ")", "(" .. D .. D .. ")"
local DATA_PATTERN = "^~1" .. ID .. PAIR .. "(" .. D .. ")(" .. D .. ")"
local ACK_PATTERN = "^~a" .. ID .. PAIR .. PAIR

local function B36(value, width)
	local out = ""
	for _ = 1, width do
		local r = value % 36
		out = DIGITS:sub(r + 1, r + 1) .. out
		value = (value - r) / 36
	end
	return out
end

local function IsIndex(v, hi)
	return type(v) == "number" and v == floor(v) and v >= 0 and v <= hi
end

-- nil when a field does not fit.
function Frames.EncodeData(id, page, i, n, payload)
	if not (IsIndex(id, MAX_ID) and IsIndex(page, MAX_PP) and IsIndex(i, Frames.MAX_PIECES)
		and IsIndex(n, Frames.MAX_PIECES) and i >= 1 and i <= n) then return nil end
	if type(payload) ~= "string" or #payload < 1 or #payload > Frames.PAYLOAD then return nil end
	return "~1" .. B36(id, 3) .. B36(page, 2) .. B36(i, 1) .. B36(n, 1) .. payload
end

function Frames.EncodeFin(id, total)
	if not (IsIndex(id, MAX_ID) and IsIndex(total, MAX_PP)) then return nil end
	return "~1" .. B36(id, 3) .. B36(total, 2) .. "00"
end

-- entries: array of { page, mask }
function Frames.EncodeAck(id, nn, hh, entries)
	if not (IsIndex(id, MAX_ID) and IsIndex(nn, MAX_PP) and IsIndex(hh, MAX_PP)) then return nil end
	local out = { "~a", B36(id, 3), B36(nn, 2), B36(hh, 2) }
	for k = 1, min(entries and #entries or 0, MAX_ACK_ENTRIES) do
		out[#out + 1] = B36(entries[k][1], 2) .. B36(entries[k][2], 2)
	end
	return table.concat(out)
end

-- { kind = "data"|"fin"|"bad"|"ack", ... } for anything that matches a frame header, else nil.
function Frames.Parse(msg)
	local id, page, i, n = msg:match(DATA_PATTERN)
	if id then
		local f = { id = tonumber(id, 36), page = tonumber(page, 36), i = tonumber(i, 36), n = tonumber(n, 36) }
		local len = #msg - Frames.HEADER
		if f.i == 0 and f.n == 0 and len == 0 then
			f.kind = "fin"
		elseif f.i >= 1 and f.i <= f.n and f.n <= Frames.MAX_PIECES and len >= 1 and len <= Frames.PAYLOAD
			and f.page < Frames.MAX_PAGES then
			f.kind, f.payload = "data", msg:sub(Frames.HEADER + 1)
		else
			f.kind = "bad"
		end
		return f
	end
	local aid, nn, hh = msg:match(ACK_PATTERN)
	if not aid then return nil end
	local f = { kind = "ack", id = tonumber(aid, 36), nn = tonumber(nn, 36), hh = tonumber(hh, 36), entries = {} }
	local rest = msg:sub(Frames.HEADER + 1)
	if #msg > Frames.MAX_FRAME or #rest % 4 ~= 0 or rest:find("[^0-9a-z]") then
		f.kind = "bad"
		return f
	end
	for at = 1, #rest, 4 do
		f.entries[tonumber(rest:sub(at, at + 1), 36)] = tonumber(rest:sub(at + 2, at + 3), 36)
	end
	return f
end

local function HasBit(mask, i)
	return floor(mask / 2 ^ (i - 1)) % 2 == 1
end

local function Emit(prefix, target, text, prio)
	Wire:NoteWhisper(target)
	stats.sent = stats.sent + 1
	CommDKP.Sync:SendCommMessage(prefix, text, "WHISPER", target, prio)
	if Wire.SendHook then Wire.SendHook(prefix, text, "WHISPER", target, prio) end
end

local function Disarm(s)
	if s.timer then
		s.timer:Cancel()
		s.timer = nil
	end
end

------------------------------------------------
-- AD-70 §3.3: sender
------------------------------------------------
local Step

local function Arm(s, delay)
	Disarm(s)
	if s.closed then return end
	-- floor: a float remainder of a few ulps would re-arm without the clock ever moving
	s.timer = C_Timer.NewTimer(max(0.05, delay), function()
		s.timer = nil
		Step(s)
	end)
end

local function Finish(s, ok, why)
	if s.closed then return end
	s.closed = true
	Disarm(s)
	for k = #tx, 1, -1 do
		if tx[k] == s then table.remove(tx, k) end
	end
	s.frames, s.resend, s.current = {}, {}, nil
	Call(s.onDone, ok, why)
end

local function Unacked(s)
	local n = 0
	for _, f in ipairs(s.frames) do
		if not f.acked then n = n + 1 end
	end
	return n
end

local function Transmit(s, f)
	local now = GetTime()
	f.sentAt, s.lastSend, s.lastEvent = now, now, now
	Emit(s.prefix, s.target, f.text, s.prio)
end

local function AddFrame(s, f)
	s.frames[#s.frames + 1] = f
	Transmit(s, f)
end

local function SendFin(s)
	s.finSent = true
	AddFrame(s, { fin = true, page = s.pages, text = Frames.EncodeFin(s.id, s.pages) })
end

-- Sends the next new frame. false: the stream was closed.
local function SendNext(s)
	local cur = s.current
	if not cur then
		if s.pages >= Frames.MAX_PAGES then
			s.capped = true
			SendFin(s)
			return true
		end
		local ok, text, flag = pcall(s.producer, s)
		if s.closed then return false end
		if not ok then
			geterrorhandler()(text)
			Finish(s, false, "abort")
			return false
		end
		if flag == "abort" then
			Finish(s, false, "abort")
			return false
		end
		if text == nil then
			SendFin(s)
			return true
		end
		if type(text) ~= "string" or #text == 0 or #text > Wire.MAX_PAGE then
			PRM:Trace("frames: bad page from the producer")
			Finish(s, false, "abort")
			return false
		end
		cur = { text = text, page = s.pages, n = ceil(#text / Frames.PAYLOAD), i = 0 }
		s.current, s.pages = cur, s.pages + 1
	end
	cur.i = cur.i + 1
	local payload = cur.text:sub((cur.i - 1) * Frames.PAYLOAD + 1, cur.i * Frames.PAYLOAD)
	local frame = { page = cur.page, i = cur.i, text = Frames.EncodeData(s.id, cur.page, cur.i, cur.n, payload) }
	if cur.i >= cur.n then s.current = nil end
	AddFrame(s, frame)
	return true
end

Step = function(s)
	if s.closed then return end
	if PRM.Store.readOnly then return Finish(s, false, "abort") end
	if CommDKP:IsMessagingRestricted() then
		s.lastEvent = GetTime()                              -- a lockdown is not a missing ack
		return Arm(s, Frames.HOLD)
	end
	while #s.resend > 0 do
		local f = table.remove(s.resend, 1)
		f.queued = nil
		if not f.acked and not f.gone then
			stats.resent = stats.resent + 1
			Transmit(s, f)
			return Arm(s, Frames.FRAME_INTERVAL)
		end
	end
	if not s.finSent and Unacked(s) < Frames.WINDOW then
		if SendNext(s) then Arm(s, Frames.FRAME_INTERVAL) end
		return
	end
	local waited = GetTime() - s.lastEvent
	if waited < Frames.ACK_WAIT then return Arm(s, Frames.ACK_WAIT - waited) end
	if s.retries >= Frames.ACK_RETRIES then return Finish(s, false, "stall") end
	s.retries = s.retries + 1
	for _, f in ipairs(s.frames) do
		if not f.acked then
			stats.probes = stats.probes + 1
			Transmit(s, f)
			break
		end
	end
	s.lastEvent = GetTime()
	Arm(s, Frames.FRAME_INTERVAL)
end

local function OnAck(s, ack)
	local now = GetTime()
	s.lastEvent = now
	local complete = s.finSent and ack.nn == s.pages and ack.entries[ack.nn] == nil
	if complete then return Finish(s, true, s.capped and "capped" or "done") end

	local progress = false
	local keep = {}
	for _, f in ipairs(s.frames) do
		if not f.fin and f.page < ack.nn then
			if not f.acked then progress = true end
			f.gone = true                                    -- delivered: never needed again
		else
			if not f.fin and f.page <= ack.hh then
				-- an incomplete page is listed (a page that failed to decode comes back with mask 0)
				local mask = ack.entries[f.page]
				local held = mask == nil or HasBit(mask, f.i)
				if held and not f.acked then progress = true end
				f.acked = held
			end
			if not f.acked and not f.queued and f.sentAt <= now - Frames.ACK_GRACE then
				f.queued = true
				s.resend[#s.resend + 1] = f
			end
			keep[#keep + 1] = f
		end
	end
	s.frames = keep
	-- only progress resets the probe count, so a receiver that lost the stream cannot keep it alive
	if progress then s.retries = 0 end
	Arm(s, s.lastSend + Frames.FRAME_INTERVAL - now)
end

-- producer(stream) -> text|nil[, "abort"]. opts = { prio, onDone = function(ok, why) }.
function Frames:Open(prefix, target, producer, opts)
	if PRM.Store.readOnly then return nil, "readonly" end
	if not ValidPrefix(prefix) then return nil, "bad_prefix" end
	local name = Canonical(target)
	if not name then return nil, "not_full_name" end
	if not (CommDKP.IsCommGateInstalled and CommDKP:IsCommGateInstalled()) then return nil, "no_gate" end   -- BR-PR19
	if #tx >= Frames.MAX_TX then return nil, "busy" end
	opts = opts or {}
	serial = (serial + 1) % (MAX_ID + 1)
	local s = { id = serial, prefix = prefix, target = name, producer = producer, prio = opts.prio or "BULK",
		onDone = opts.onDone, frames = {}, resend = {}, pages = 0, retries = 0, lastSend = 0, lastEvent = GetTime() }
	tx[#tx + 1] = s
	Arm(s, 0)
	return s
end

-- One-page stream, for control kinds larger than one message.
function Frames:SendOne(prefix, target, text, prio)
	if type(text) ~= "string" or #text == 0 or #text > Wire.MAX_PAGE then return false, "too_large" end
	local pending = text
	local s, why = self:Open(prefix, target, function()
		local page = pending
		pending = nil
		return page
	end, { prio = prio })
	if not s then return false, why end
	return true, "framed"
end

function Frames:Cancel(stream)
	if stream then Finish(stream, false, "cancel") end
end

------------------------------------------------
-- AD-70 §3.4 - 3.6: receiver
------------------------------------------------
local function ExpectKey(name, prefix)
	return name:lower() .. "\0" .. prefix
end

function Frames:Expect(sender, prefix, opts)
	local name = Canonical(sender)
	if not (name and ValidPrefix(prefix)) then return end
	opts = opts or {}
	expected[ExpectKey(name, prefix)] = { expires = GetTime() + (opts.ttl or DEFAULT_EXPECT_TTL),
		onProgress = opts.onProgress, onDone = opts.onDone }
end

function Frames:Unexpect(sender, prefix)
	local name = Canonical(sender)
	if name and prefix then expected[ExpectKey(name, prefix)] = nil end
end

local function Expected(from, prefix)
	local e = expected[ExpectKey(from, prefix)]
	if e and GetTime() > e.expires then
		expected[ExpectKey(from, prefix)] = nil
		return nil
	end
	return e
end

local function SendAck(s, nn, hh, entries)
	if CommDKP:IsMessagingRestricted() or PRM.Store.readOnly then return false end
	stats.acks = stats.acks + 1
	Emit(s.prefix, s.from, Frames.EncodeAck(s.id, nn, hh, entries), "ALERT")
	return true
end

local function Ack(s)
	local nn = s.nn
	local hh = nn
	for page in pairs(s.pages) do
		if page > hh then hh = page end
	end
	local entries = {}
	if not (s.total and nn >= s.total) then
		if s.total then hh = min(hh, max(nn, s.total - 1)) end
		for page = nn, hh do
			local p = s.pages[page]
			if not p or p.got < p.n then
				local mask = 0
				if p then
					for i = 1, p.n do
						if p[i] then mask = mask + 2 ^ (i - 1) end
					end
				end
				entries[#entries + 1] = { page, mask }
			end
		end
	end
	if SendAck(s, nn, hh, entries) then s.since = 0 end
end

local function Drop(s)
	s.closed = true
	Disarm(s)
	if rx[s.key] == s then rx[s.key] = nil end
end

local RxTick

local function ArmRx(s)
	Disarm(s)
	if s.closed then return end
	local idle = GetTime() - s.lastAt
	local delay = Frames.RX_IDLE - idle
	if s.since > 0 and idle < Frames.ACK_IDLE then delay = Frames.ACK_IDLE - idle end
	s.timer = C_Timer.NewTimer(max(0.1, delay), function()
		s.timer = nil
		RxTick(s)
	end)
end

RxTick = function(s)
	if s.closed then return end
	local idle = GetTime() - s.lastAt
	if idle >= Frames.RX_IDLE then
		PRM:Trace("frames: idle stream dropped")
		return Drop(s)
	end
	if s.since > 0 and idle >= Frames.ACK_IDLE then Ack(s) end
	ArmRx(s)
end

-- The one page that is next in order. false: it did not decode.
local function Deliver(s, page)
	local text = table.concat(page, "", 1, page.n)
	local env = Wire:Decode(text)
	if not env then return false end
	s.pages[s.nn] = nil
	s.nn = s.nn + 1                                          -- before the handler: it may re-enter
	stats.delivered = stats.delivered + 1
	Frames:NoteCap(s.from, Frames.VERSION)
	if s.prefix == Wire.PREFIXES.CTL and not Frames.CTL_KINDS[env.k] then
		PRM:Trace("frames: framed control kind refused")
	elseif PRM.Shell and PRM.Shell.OnMessage then
		Call(function() PRM.Shell:OnMessage(s.prefix, env, s.sender, "WHISPER") end)
	end
	return true
end

-- Delivers every complete page in order and closes the stream once the Fin is satisfied.
local function Advance(s)
	if s.busy then return end
	s.busy = true
	while not s.closed do
		local page = s.pages[s.nn]
		if not (page and page.got == page.n) then break end
		if not Deliver(s, page) then
			local at = s.nn
			s.pages[at] = nil
			stats.decodeFail = stats.decodeFail + 1
			s.failed[at] = (s.failed[at] or 0) + 1
			if s.failed[at] > Frames.DECODE_RETRIES then
				PRM:Trace("frames: page %d never decoded, stream dropped", at)
				Drop(s)
				tombs[s.key] = { expires = GetTime() + Frames.TOMBSTONE }
				local e = Expected(s.from, s.prefix)
				if e then Call(e.onDone, s.from, false) end
			else
				Ack(s)
			end
			break
		end
	end
	s.busy = nil
	if s.closed or not (s.total and s.nn >= s.total) then return end
	Ack(s)
	Drop(s)
	tombs[s.key] = { expires = GetTime() + Frames.TOMBSTONE, total = s.total }
	local e = Expected(s.from, s.prefix)
	if e then Call(e.onDone, s.from, true) end
end

local function NewStream(key, prefix, from, sender, id)
	local count, ctl, oldest = 0, 0, nil
	local lower = from:lower()
	for _, s in pairs(rx) do
		count = count + 1
		if s.prefix == Wire.PREFIXES.CTL then
			ctl = ctl + 1
			if prefix == s.prefix and s.from:lower() == lower then return nil end   -- one per sender
		end
		if not oldest or s.lastAt < oldest.lastAt then oldest = s end
	end
	if prefix == Wire.PREFIXES.CTL and ctl >= Frames.MAX_RX_CTL then return nil end
	if count >= Frames.MAX_RX then Drop(oldest) end
	local s = { key = key, prefix = prefix, from = from, sender = sender, id = id,
		nn = 0, pages = {}, failed = {}, since = 0, lastAt = GetTime() }
	rx[key] = s
	return s
end

local function OnStreamFrame(prefix, f, from, sender)
	local now = GetTime()
	local key = from:lower() .. "\0" .. prefix .. "\0" .. f.id
	for k, t in pairs(tombs) do
		if now > t.expires then tombs[k] = nil end
	end
	local tomb = tombs[key]
	if tomb then
		if tomb.total then
			SendAck({ prefix = prefix, from = from, id = f.id }, tomb.total, tomb.total)
		end
		return
	end

	local expect
	if prefix == Wire.PREFIXES.SYNC then
		expect = Expected(from, prefix)
		if not expect then
			stats.dropped = stats.dropped + 1
			return
		end
	elseif (f.kind == "data" and f.page ~= 0) or (f.kind == "fin" and f.page ~= 1) then
		stats.dropped = stats.dropped + 1
		return
	end

	local s = rx[key]
	if f.kind == "data" then
		local nn = s and s.nn or 0
		local p = s and s.pages[f.page]
		if f.page > nn + Frames.MAX_AHEAD or (p and p.n ~= f.n) or (s and s.total and f.page >= s.total) then
			stats.dropped = stats.dropped + 1
			return
		end
	end
	if not s then
		s = NewStream(key, prefix, from, sender, f.id)
		if not s then
			stats.dropped = stats.dropped + 1
			return
		end
	end
	s.lastAt = now
	s.since = s.since + 1                                    -- duplicates count: a probe must be answered

	local fresh = false
	if f.kind == "data" then
		if f.page >= s.nn then
			local page = s.pages[f.page]
			if not page then
				page = { n = f.n, got = 0 }
				s.pages[f.page] = page
			end
			if not page[f.i] then
				page[f.i] = f.payload
				page.got = page.got + 1
				fresh = true
			end
		end
	else
		s.total = s.total or f.page
	end

	if fresh and expect then Call(expect.onProgress, from) end
	if s.closed then return end                              -- the callback may have caused an eviction
	Advance(s)
	if s.closed then return end
	if f.kind == "fin" or s.since >= Frames.ACK_EVERY then Ack(s) end
	ArmRx(s)
end

-- Called by Wire:OnReceive for WHISPER messages that start with "~". false: not a frame, decode it normally.
function Frames:OnRaw(prefix, msg, sender)
	local f = Frames.Parse(msg)
	if not f then return false end
	local from = Canonical(sender)
	if not from or CommDKP:IsSelf(from) or not ValidPrefix(prefix) or PRM.Store.readOnly or f.kind == "bad" then
		stats.dropped = stats.dropped + 1
		return true
	end
	if f.kind == "ack" then
		local lower = from:lower()
		for _, s in ipairs(tx) do
			if s.id == f.id and s.prefix == prefix and s.target:lower() == lower then
				OnAck(s, f)
				break
			end
		end
	else
		OnStreamFrame(prefix, f, from, sender)
	end
	return true
end

------------------------------------------------
-- AD-70 §3.7: capability
------------------------------------------------
function Frames:NoteCap(name, v)
	local c = Canonical(name)
	if not c or type(v) ~= "number" or IsSecret(v) or v < 1 or v ~= floor(v) then return end
	caps[c:lower()] = v
end

function Frames:IsCapable(name)
	local c = Canonical(name)
	return c ~= nil and caps[c:lower()] ~= nil
end
