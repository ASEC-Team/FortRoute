--!strict
--!native

local EncodingService = game:GetService("EncodingService")
local RunService = game:GetService("RunService")
local Players = game:GetService("Players")

local Blacklist = require("@self/Blacklist")
local Response = require("@self/Response")
local PacketSC = require("@self/PacketSC")
local Signal = require("@self/GoodSignal")
local Breaker = require("@self/Breaker")
local Types = require("@self/Typedefs")
local Frame = require("@self/Frame")
local Bucket = require("@self/Bucket")

local MAX_UNRELIABLE_SIZE = 900 -- Roblox drops bigger unreliable events
local MAX_UNRELIABLE_BATCH_SIZE = 850
local MAX_BATCH_ARGS = 200 -- Arguments that travel beside a batch
local COMPRESS_THRESHOLD = 128
local MAX_BUFFER_COST = 1 +5 -- What bufferSize adds, at most
local MAX_HELD = 256 -- Calls a client keeps for routes it has not asked for yet

-- What a compressed payload can expand to: a few bytes could otherwise fill the memory
local MIN_EXPANDED, EXPANSION = 256 *1024, 64

local this, methods = {}, {}
local gbuckets, lvln, lvl = {},
	{ "CLEAN", "MODERATE", "CRITICAL" }, {
		CRITICAL = 3,
		MODERATE = 2,
		CLEAN = 1
	}

local isServer = RunService:IsServer()
-- Batches of one remote. all: for everyone. each: one per player, used from the first call of the frame that is not
-- for everyone, so every player gets the calls in the order they were made
type Queue = { all: Frame.Batch, each: {[Player]: Frame.Batch}, split: boolean }
local queues: {[any]: Queue} = {}
local multiplexed = {}

local THREAT_CONTEXT = if isServer then lvl.CRITICAL else lvl.MODERATE
local RUN_CONTEXT = if isServer then "Server" else "Client"
local SEND_OPT_CALL: SendOptions = { Call = true }
local LocalPlayer = Players.LocalPlayer :: Player

type SendOptions = {
	DropEmpty: boolean?,
	Failed: boolean?,
	Call: boolean?,
}

--[[ local deb: any, debi = setmetatable({}, { __mode = "v" }), 0
local function debug(req: Request?)
	if req then
		debi += 1
		deb[tostring(debi)] = req
	end
	
	warn(deb)
end ]]

local function useBreaker(req: Request)
	-- Isolated routes use their own breaker only; the others fall back to the global policy
	if req._route._isobreak then
		return req._route._brkuse
	end

	return req._route._brkuse or req._route._policy._brkuse
end

local function getBucket(policy: Types.Policy, pool: {[Player]: Bucket.Bucket}, player: Player)
	local bucket = pool[player] or Bucket.new(policy, if isServer then player else nil)
	pool[player] = bucket
	return bucket
end

local function sendBatch(remote: any, player: Player?, batch: Frame.Batch)
	if batch.calls < 1 then return end
	local b, args, n = Frame.flush(batch)
	
	if not isServer then
		remote:FireServer(b, table.unpack(args, 1, n))
	elseif player then
		remote:FireClient(player, b, table.unpack(args, 1, n))
	else
		remote:FireAllClients(b, table.unpack(args, 1, n))
	end
end

local function batches()
	for remote, queue in queues do
		sendBatch(remote, nil, queue.all)
		if queue.split then
			for player, batch in queue.each do
				if player.Parent then sendBatch(remote, player, batch) else queue.each[player] = nil end
			end
			queue.split = false
		end
	end
end

-- Bytes of a buffer as a remote sends it
local function bufferSize(len: number): number
	return PacketSC.TypeOverhead +PacketSC.GetVLQSize(1, len) +len
end

-- Only the batch that is full leaves early
local function addToBatch(remote: any, player: Player?, batch: Frame.Batch, max: number, frame: buffer, head: number, record: number, size: number, n: number, ...: any)
	if batch.size +size > max or batch.n +n > MAX_BATCH_ARGS then sendBatch(remote, player, batch) end
	Frame.push(batch, frame, head, record, size, n, ...)
end

local function pushbatch(req: Request, player: Player?, frame: buffer, ...: any)
	local route = req._route
	local remote = route._remote :: any
	
	local queue = queues[remote]
	if not queue then
		queue = { all = Frame.newBatch(), each = {}, split = false }
		queues[remote] = queue
	end
	
	local n = select("#", ...)
	local head = Frame.headSize(route._id, req._id, req.Status)
	local record = Frame.recordSize(frame, head, n)
	local size = record
	for i = 1, n do size += PacketSC.GetDataByteSize((select(i, ...))) end
	
	-- The receiver refuses bigger batches, unless they are a single call
	local max = route._policy._threshold or math.huge
	if route._unrel then max = math.min(max, MAX_UNRELIABLE_BATCH_SIZE) end
	
	if not isServer or not player and not queue.split then
		return addToBatch(remote, nil, queue.all, max, frame, head, record, size, n, ...)
	end
	
	if not queue.split then
		-- What was for everyone so far comes first for each player
		queue.split = true
		if queue.all.calls > 0 then
			for _, plr in Players:GetPlayers() do
				local batch = queue.each[plr] or Frame.newBatch()
				queue.each[plr] = batch
				Frame.append(batch, queue.all)
			end
			Frame.flush(queue.all)
		end
	end
	
	for _, plr in if player then { player } else Players:GetPlayers() do
		local batch = queue.each[plr] or Frame.newBatch()
		queue.each[plr] = batch
		addToBatch(remote, plr, batch, max, frame, head, record, size, n, ...)
	end
end

local warned: {[any]: boolean} = {}
local function checkUnreliable(req: Request, frame: any, ...: any)
	if warned[req._route] then return end
	
	local size = if type(frame) == "buffer" then bufferSize(buffer.len(frame)) else 0
	for i = 1, select("#", ...) do size += PacketSC.GetDataByteSize((select(i, ...))) end
	if size <= MAX_UNRELIABLE_SIZE then return end
	
	warned[req._route] = true
	warn(`[FortRoute]: Unreliable route {req._route._path} sent about {size} bytes, Roblox drops over {MAX_UNRELIABLE_SIZE}.`)
end

local function broadcast(req: Request, ...: any): any?
	if not isServer then return error("Broadcast can only be called on the server-side.") end
	if not req._route._broadcast then return error(`No broadcast on route {req._route._path}.`) end
	
	if req._route._batchable then
		pushbatch(req, nil, ...)
		return
	end
	
	if req._route._unrel then checkUnreliable(req, ...) end
	return req._route._broadcast(req._route._remote, ...)
end

local function output(req: Request, ...: any): ...any?
	if req._route._batchable then
		pushbatch(req, if isServer then req.Player else nil, ...)
		return
	end
	
	if req._route._unrel then checkUnreliable(req, ...) end
	if isServer then
		return req._route._output(req._route._remote, req.Player, ...)
	end
	
	return req._route._output(req._route._remote, ...)
end

local function args(mid: Types.Middleware, ...: any): (boolean, string?)
	local received = select("#", ...) +1
	local o = mid.opt.OptionalArgs
		
	if (received < mid.a and not o) or (received > mid.a and not mid.v) then
		return false, `{mid.s}:{mid.l}:{mid.n or "cfn"} Parameters Mismatch, Expected {mid.a -1} got {received -1}`
	end
	
	return true, nil
end

-- The first of these middlewares that does not take the arguments of the call, and why
local function mismatch(mids: {Types.Middleware}, ...: any): string?
	local received = select("#", ...) +1
	for _, mid in mids do
		if received == mid.a then continue end
		local allow, reason = args(mid, ...)
		if not allow then return reason end
	end
	return nil
end

local function limits(req: Request)
	local gbucket = getBucket(req._route._policy, gbuckets, req.Player)
	local allow, reason = gbucket:Allow()

	if not allow then
		req:SetStatus(429):Drop(`Global {reason}.`, lvl.MODERATE)
		return false
	end
	
	return true
end

local codec: (req: Request, response: boolean) -> Codec?
local expandedLimit: (req: Request) -> number

-- Whether what the call carries is over the route's limits, and whether it has a nan or inf the route does not allow.
-- One walk for both: it comes after the rate limits, and never goes past the size and depth allowed.
-- Schema payloads are left to their schema
local function exceeds(req: Request, ...: any): (boolean, boolean)
	local route = req._route
	local threshold = route._threshold or route._policy._threshold or math.huge
	
	-- Thresholds limit the payload only, not what the remote adds: Threshold(0) means "no payload allowed"
	-- The schema payload counts for its real size. Only when that is too much, for the size Roblox may compress it to
	local call = req._call
	local limit, first = threshold, 1
	if call and call.b then
		first = 2
		local len = call.stop -call.start
		if len +MAX_BUFFER_COST <= limit and select("#", ...) < 2 then return false, false end -- Nearly every call
		local size = bufferSize(len)
		
		-- Compressing to know takes a lot longer than anything else here, so only where it can change the answer: a
		-- sender that compresses already did, when it made the payload smaller. Over expandedLimit it is refused anyway
		local c = if size > limit and not call.compressed then codec(req, false) else nil
		if c and len <= expandedLimit(req) and not (c.headless and c.compress and len >= c.threshold) then
			local payload = buffer.create(len)
			buffer.copy(payload, 0, call.b, call.start, len)
			size = PacketSC.GetDataByteSize(payload) -PacketSC.TypeOverhead
		end
		limit -= size
	end
	
	if limit < 0 then return true, false end
	return PacketSC.Check(limit, route._thresdepth or route._policy._thresdepth,
		route._allownan, route._allowinf, first, ...)
end

-- Why a call can't go through: its status and the reason, nil when it can
local function refusal(req: Request, ...: any): (number?, string?)
	local over, unsafe = exceeds(req, ...)
	if over then return 413, "Payload Threshold Exceeded." end
	if unsafe then return 400, "Bad Request, Unsafe value." end
	return nil, nil
end

local function threshold(req: Request, ...: any): boolean
	local status, reason = refusal(req, ...)
	if not status then return true end
	
	req:SetStatus(status):Drop(reason, THREAT_CONTEXT)
	return false
end

local function requests(req: Request, ...: any?)
	if not req._route._batchable and not req._route
		._isorate and not limits(req) then return false end -- Batches count once, see this.batch
	
	if req._route._debroute and req._route._busy then
		req:SetStatus(409):Drop("Route is busy.", lvl.CLEAN)
		return false
	end
	
	local bucket = req._bucket :: Bucket.Bucket
	local allow, reason = bucket:Allow()
	
	if not allow then
		local busy = reason == "Debounced"
		
		req:SetStatus(429):Drop(`Route {reason} for calling user.`, if busy then lvl.CLEAN else THREAT_CONTEXT)
		return false
	end
	
	if not threshold(req, ...) then return false end
	
	-- Move up if performance is prioritized over tampering checks.
	if isServer and useBreaker(req) and not req._route._breaker:Allow(req.Player) then
		req:SetStatus(503):Drop("Service Unavailable, Circuit Breaker Open.", lvl.CLEAN)
		return false
	end
	
	if not bucket:CountAllow() then
		req:SetStatus(401):Drop("Forbidden, Access Limit Reached.", THREAT_CONTEXT)
		return false
	end
	
	-- Locks are acquired last, so a rejected request never holds one,
	-- and are owned by this request so only it can release them (see send)
	if req._route._debounce then
		bucket:Lock()
		req._locked = true
	end
	
	if req._route._debroute then
		req._route._busy = true
		req._ownsbusy = true
	end
	
	return allow
end

local function schema(schema: string): any
	local PackIt = _G.ASEC.PackIt
	if not PackIt then
		error("PackIt not found, please install and require.")
	end
	
	local s = PackIt.get(schema)
	if s then return s end
		
	error(`Schema {schema} not found, please define and initialize.`)
end

-- The schema of what this side sends, when it is a patch and so is the data
function this.patchOf(route: RouteProto, data: any): any?
	local name = if isServer then route._responseschema else route._requestschema
	if not name or type(data) ~= "table" or route._policy._mocking then return nil end
	
	local s = schema(name)
	return if s:Type() == "Patch" then s else nil
end

local function cleanargs(...: any?)
	local notnil = false
		
	for i=1, select("#", ...) do
		if select(i, ...) ~= nil then
			notnil = true
			break
		end
	end
		
	if notnil then return ... end
	return
end

-- How a route writes and reads its schema, resolved once. headless: the payload has no PackIt header.
-- Routes with a Variant or an Engine keep it: their payloads may need a migration
type Codec = {
	name: string,
	schema: any,
	headless: boolean,
	write: any,
	read: any,
	
	compress: any?, -- Enum.CompressionAlgorithm
	threshold: number,
	level: number?
}

function codec(req: Request, response: boolean): Codec?
	local r: any = req._route
	local name = if response then r._responseschema else r._requestschema
	if not name then return nil end
	
	local cache = if response then "_rescodec" else "_reqcodec"
	if r[cache] then return r[cache] end
	
	local key = if response then "_res" else "_req"
	local compress = r[`{key}shcompress`]
	if compress == nil then compress = Enum.CompressionAlgorithm.Zstd.Value end
	
	local algo = if compress then Enum.CompressionAlgorithm:FromValue(compress) else nil
	local threshold, level = r[`{key}shthreshold`], r[`{key}shlevel`]
	local variant, engine, mode = r[`{key}shvariant`], r[`{key}shengine`], r[`{key}shmode`]
	local headless = not variant and not engine
	
	local skip = r[`{key}shsanitize`]
	local trust = skip
	if response and not isServer and skip == nil then trust = true end -- What comes from the server is trusted
	
	local c: Codec = {
		headless = headless,
		schema = schema(name),
		name = name,
		
		write = if headless then { SkipSanitize = skip, Mode = mode } else {
			SkipSanitize = skip, Mode = mode, Variant = variant, Engine = engine,
			Compress = if algo then { Threshold = threshold, Level = level, Type = algo } else nil
		},
		read = { SkipSanitize = trust, Mode = if headless then mode else nil },
		
		threshold = threshold or COMPRESS_THRESHOLD,
		compress = algo,
		level = level
	}
	r[cache] = c
	return c
end

function expandedLimit(req: Request): number
	local threshold = req._route._threshold or req._route._policy._threshold or 0
	return math.max(MIN_EXPANDED, threshold *EXPANSION)
end

local function expand(req: Request, b: buffer, algo: any): buffer
	local size = EncodingService:GetDecompressedBufferSize(b, algo)
	if not size or size > expandedLimit(req) then error("compressed payload too large", 0) end
	return EncodingService:DecompressBuffer(b, algo)
end

local function slice(b: buffer, start: number, stop: number): buffer
	local out = buffer.create(stop -start)
	buffer.copy(out, 0, b, start, stop -start)
	return out
end

-- The call as one buffer: its header, then data written by the schema
local function encodeData(req: Request, c: Codec, data: any): buffer
	local route, id, status = req._route._id, req._id, req.Status
	local head = Frame.headSize(route, id, status)
	
	local b: buffer
	local compressed = false
	if c.headless then
		local _, out = c.schema:Write(nil, head, data, c.write)
		b = out
		
		if c.compress and buffer.len(b) -head >= c.threshold then
			local succ, small = pcall(EncodingService.CompressBuffer, EncodingService,
				slice(b, head, buffer.len(b)), c.compress, c.level)
			
			if succ and buffer.len(small) < buffer.len(b) -head then
				b = buffer.create(head +buffer.len(small))
				buffer.copy(b, head, small)
				compressed = true
			end
		end
	else
		local full = c.schema:Serialize(data, c.write)
		b = buffer.create(head +buffer.len(full))
		buffer.copy(b, head, full)
	end
	
	Frame.writeHead(b, route, id, status, true, compressed)
	return b
end

-- The call as one buffer, then the arguments that are not in it
local function encode(req: Request, ...: any): ...any?
	local data = ...
	local c = if data then codec(req, isServer) else nil
	if c then
		if select("#", ...) < 2 then return encodeData(req, c, data) end
		return encodeData(req, c, data), cleanargs(select(2, ...))
	end

	local route, id, status = req._route._id, req._id, req.Status
	local head = Frame.headSize(route, id, status)
	if head < 2 then return nil, cleanargs(...) end

	local b = buffer.create(head)
	Frame.writeHead(b, route, id, status, false, false)
	return b, cleanargs(...)
end

local function load(req: Request, c: Codec, call: Frame.Call): any
	local b = call.b :: buffer
	if not c.headless then
		-- Its own header says how it was compressed
		local payload = slice(b, call.start, call.stop)
		if buffer.len(payload) >= 5 and buffer.readu8(payload, 0) >= 4 and buffer.readu8(payload, 4) < 255 then
			local algo = Enum.CompressionAlgorithm:FromValue(buffer.readu8(payload, 4))
			local size = algo and EncodingService:GetDecompressedBufferSize(slice(payload, 5, buffer.len(payload)), algo :: any)
			if not size or size > expandedLimit(req) then error("compressed payload too large", 0) end
		end
		return c.schema:Load(payload, c.read)
	end
	
	local start, stop = call.start, call.stop
	if call.compressed then
		if not c.compress then error("compression is off for this route", 0) end
		b = expand(req, slice(b, start, stop), c.compress)
		start, stop = 0, buffer.len(b)
	end
	
	local data, at = c.schema:Read(b, start, c.read, stop)
	if at < stop then error(`{stop -at} bytes this schema doesn't know`, 0) end
	return data
end

local function loadCall(req: Request, c: Codec, call: Frame.Call?): any
	if not call or not call.b then error("not a payload", 0) end
	return load(req, c, call)
end

local function decode(req: Request, ...: any?): ...any?
	local data = ...
	local c = codec(req, not isServer)
	if not c then return ... end
	
	if not data then
		-- fix R (2026-11-23): nil / false skipped the schema and reached the handler; a schema route always takes data
		if isServer then req:SetStatus(422):Fail(`Missing Payload for Schema {c.name}`, THREAT_CONTEXT); return end
		return ...
	end

	local succ, res = pcall(loadCall, req, c, req._call)
	if not succ then
		local why = tostring(res)
		req:SetStatus(422):Fail(`Bad Payload for Schema {c.name}: {string.match(why, ":%d+:%s*(.*)") or why}`, THREAT_CONTEXT)
		return
	end

	if select("#", ...) < 2 then return res end
	return res, select(2, ...)
end

local function invokeReply(req: Request, frame: buffer?, ...: any): ...any?
	local succ, call = Frame.read(frame)
	if not succ then
		req.Status = 500
		return Response.new(req._start or os.clock(), req :: any)
	end

	if call.status then req.Status = call.status end
	req._call = call
	if call.b then return Response.new(req._start or os.clock(), req :: any, decode(req, true, ...)) end
	return Response.new(req._start or os.clock(), req :: any, decode(req, ...))
end

-- Releases the request's Debounce lock / route busy flag (idempotent)
local function release(req: Request)
	if req._locked and req._bucket then
		req._bucket:Unlock()
		req._locked = false
	end

	if req._ownsbusy then
		req._route._busy = false
		req._ownsbusy = false
	end
end

-- Encodes a reply. A client measures its own as the server will, so a legit one is never flagged for it
local function reply(req: Request, ...: any): ...any?
	if isServer then return encode(req, ...) end
	
	local frame = table.pack(encode(req, ...))
	local b = frame[1] :: buffer?
	local head = Frame.headSize(req._route._id, req._id, req.Status)
	local payload = b and buffer.len(b) > head
	req._call = if payload then { compressed = false, b = b, start = head, stop = buffer.len(b :: buffer), args = 0 } :: any else nil
	
	local status, reason
	if payload then status, reason = refusal(req, true, table.unpack(frame, 2, frame.n))
		else status, reason = refusal(req, table.unpack(frame, 2, frame.n)) end
	if not status then return table.unpack(frame, 1, frame.n) end
	
	req:SetStatus(status):Flag(reason :: string, THREAT_CONTEXT)
	return encode(req)
end

local function send(req: Request, opt: SendOptions, ...: any): ...any?
	if req._handled then return Response.new(req._start or os.clock(), req :: any) end
	
	-- A reply is encoded first: when its schema refuses it the caller gets a 500 at once, instead of waiting for an
	-- answer that never comes, then the error goes on to whoever replied
	local out, refused
	if req._thread and not req._mock then
		out = table.pack(pcall(reply, req, ...))
		if not out[1] then
			refused = out[2]
			req.Status = 500
			opt = { Failed = true }
			out = table.pack(true, encode(req))
		end
	end
	req._handled = true
	
	if req._timeout then
		task.cancel(req._timeout)
		req._timeout = nil
	end
	
	if not opt.Failed and useBreaker(req) then
		req._route._breaker:Success(req.Player)
	end

	-- Outgoing reply calls (Response / AsyncResponse) keep their Debounce lock until the reply arrives,
	-- otherwise a second call could go out while the first one is still waiting
	local hold = opt.Call and req._route._reply
	if not hold then release(req) end

	if req._thread then
		release(req)
		if coroutine.status(req._thread) == "suspended" then
			if req._mock then
				task.spawn(req._thread, Response.new(req._start or os.clock(), req :: any, cleanargs(...)))
				return
			end
			
			local out = out :: any
			task.spawn(req._thread, table.unpack(out, 2, out.n))
			if refused then error(refused, 0) end
			return
		end
		
		if req._mock then
			req._res = table.pack(Response.new(req._start or os.clock(), req :: any, cleanargs(...)))
			return
		end
		
		local out = out :: any
		req._res = table.pack(table.unpack(out, 2, out.n))
		if refused then error(refused, 0) end
		return
	end
	
	if not req._route._reply and not opt.Call then return end
	if opt.DropEmpty and select("#", ...) < 1 and not (req._route
		._reply and req.Status and not opt.Call) then return release(req) end

	-- The client encodes before its own checks, see clientOut
	local frame = req._frame
	req._frame = nil
	
	if req._route._async and opt.Call then
		if frame then
			output(req, table.unpack(frame, 1, frame.n))
		else
			req._id = req._route._nextId()
			output(req, encode(req, ...))
		end
		local res = table.pack(req._route._waitAsync(req :: any))
		release(req)
		return Response.new(req._start or os.clock(), req :: any, table.unpack(res, 1, res.n))
	end

	-- Response (RemoteFunction): the reply comes back as (header, ...) straight from the invoke;
	-- read its status and run the response schema like clientIn does (was returned raw, header included)
	if req._route._reply and opt.Call then
		local res = if frame then table.pack(pcall(output, req, table.unpack(frame, 1, frame.n)))
			else table.pack(pcall(output, req, encode(req, ...)))
		release(req)
		if not res[1] then
			req.Status = 500
			return Response.new(req._start or os.clock(), req :: any)
		end
		return invokeReply(req, table.unpack(res, 2, res.n))
	end

	release(req)
	if frame then return Response.new(req._start or os.clock(), req :: any, output(req, table.unpack(frame, 1, frame.n))) end
	return Response.new(req._start or os.clock(), req :: any, output(req, encode(req, ...)))
end

-- The same as send, for calls nobody answers
local function fire(req: Request, ...: any): Response.Response
	req._handled = true
	if useBreaker(req) then req._route._breaker:Success(req.Player) end
	release(req)
	return Response.new(req._start or os.clock(), req :: any, output(req, ...))
end

local function timeout(req: Request)
	if req._handled or not req._thread then return false end
	
	local t = req._route._timeout or req._route._policy._timeout
	if not t or t <= 0 then return true end

	req._timeout = task.delay(t, function()
		if req._handled then return end
		req._timeout = nil
		
		-- The thread is the one waiting to reply: Fail resumes it (cancelled, the caller never got an answer)
		req:SetStatus(504):Fail("Request Timed Out.", lvl.CLEAN)
	end)
	
	return true
end

function methods:Next(): ...any
	local self = self :: Request
	local args = self._args
	if not args then return end -- Not running
	
	local idx = self._idx +1
	self._idx = idx

	local route, len1, len2 = self._route, self._len1, self._len2
	local mid = if idx <= len1 then self._rmids[idx]
		elseif idx <= len2 then route._mids[idx -len1]
		else route._calls[idx -len2]

	if not mid then return end
	return mid.func(self :: any, table.unpack(args, 1, args.n))
end

local function pipeline(req: Request, ...: any)
	if req._handled then return end -- fix R: a request failed while decoding never reaches the handlers
	
	-- The lengths are of now: a middleware added while the call runs must not run one twice
	req._idx, req._len1, req._len2 = 0, #req._rmids, #req._rmids +#req._route._mids
	req._args = table.pack(...)

	local succ, err = pcall(methods.Next, req)
	if succ then
		-- Fire-and-forget requests that were not terminated by the handler still
		-- have to release their locks (debounce) and count as a breaker success
		if not req._handled and not req._thread and not req._route._reply then
			req._handled = true
			if useBreaker(req) then req._route._breaker:Success(req.Player) end
			release(req)
		end
		return
	end
	
	req:SetStatus(500):Fail(`Internal Pipeline Error: {err}`, lvl.CLEAN)
end

-- Runs the handlers. A call that waits for a reply needs the pipeline in a thread of its own, the others are already in one:
-- remotes and batches start one for each call
local function start(req: Request, ...: any): boolean
	if not req._thread then
		pipeline(req, ...)
		return false
	end
	
	task.spawn(pipeline, req, ...)
	return timeout(req)
end

local function endpoint(req: Request)
	if #req._route._calls < 1 then
		req:SetStatus(404):Drop("Bad Request, No Endpoint.", THREAT_CONTEXT)
		return false
	end
	
	return true
end

local function process(id: number?)
	if not id then return false end
	if isServer then return id > 0 end
	return id < 0
end

function methods:_output(...: any?)
	return output(self :: Request, ...)
end

function methods:_empty(): ...any?
	return encode(self :: Request)
end

function methods:Flag(reason: string, level: number): Request
	local self = self :: Request
	self._route.OnPlayerFlagged:Fire({
		LevelName = lvln[level] or "CUSTOM",
		Route = self._route._path,
		Player = self.Player,
		Reason = reason,
		Level = level
	})
	
	return self
end

function methods:SetStatus(status: any?): Request
	local self = self :: Request
	self.Status = status
	return self
end

function methods:Drop(reason: string?, level: number?): Request
	local self = self :: Request
	if reason then self:Flag(reason, level or lvl.CLEAN) end
	
	send(self, { DropEmpty = true, Call = self._out })
	return self
end

function methods:Fail(reason: string?, level: number?): Request
	local self = self :: Request
	
	if isServer and useBreaker(self) then
		self._route.OnCircuitFailure:Fire({
			Route = self._route._path, Player = self.Player
		})
		self._route._breaker:Failure(self.Player)
	end
	
	local self = self :: Request
	if reason then self:Flag(reason, level or lvl.CLEAN) end
		
	send(self, { Failed = true, DropEmpty = true, Call = self._out })
	return self
end

function methods:Reply(...: any?): Request
	local self = self :: Request
	send(self, { Call = self._out }, ...)
	return self
end

-- Blocks this route for the player (server, rest of the session) and drops the request.
function methods:Block(reason: string?, level: number?): Request
	local self = self :: Request
	if isServer then Blacklist.blockPath(self.Player, self._route._path) end
	return self:Drop(reason, level)
end

-- Blocks a path (and every sub-path) for the player and drops the request.
function methods:BlockPath(path: string, reason: string?, level: number?): Request
	local self = self :: Request
	if isServer then Blacklist.blockPath(self.Player, path) end
	return self:Drop(reason, level)
end

export type RouteProto = {
	OnCircuitFailure: Types.Signal,
	OnCircuitChanged: Types.Signal,
	OnPlayerFlagged: Types.Signal,
	
	_brkmaxresettime: number?,
	_brksuccthresh: number?,
	_brkadapttime: boolean?,
	_brkumaxfails: number?,
	_brkgmaxfails: number?,
	_brkresettime: number?,
	_brkmaxfails: number?,
	_brkuse: boolean?,

	_signalAsync: (req: Request, ...any) -> (),
	_expects: (req: Request) -> boolean?, -- nil: nobody waits for this id. false: someone else's
	_attr: RemoteEvent|RemoteFunction|UnreliableRemoteEvent|IntValue,
	_remote: RemoteEvent|RemoteFunction|UnreliableRemoteEvent,
	_waitAsync: (req: Request) -> ...any?,
	_broadcast: ((...any) -> ())?,
	_output: (...any) -> ...any?,
	_nextId: () -> number,
	_async: boolean,
	_unrel: boolean,
	_reply: boolean,
	_path: string,
	_id: number?,

	_throttled: {[string]: any}, -- See Throttle
	_waiting: number?, -- Calls waiting for the player to be connected

	_buckets: {[Player]: Bucket.Bucket},
	_breaker: Breaker.Breaker,

	_routermids: Types.MidsPipeline,
	_calls: {Types.Middleware},
	_mids: {Types.Middleware},

	_responseschema: string?,
	_resshsanitize: boolean?,
	_resshthreshold: number?,
	_resshcompress: number?,
	_resshvariant: number?,
	_resshengine: number?,
	_resshlevel: number?,
	_resshmode: string?,

	_reqshthreshold: number?,
	_reqshsanitize: boolean?,
	_reqshcompress: number?,
	_requestschema: string?,
	_reqshvariant: number?,
	_reqshengine: number?,
	_reqshlevel: number?,
	_reqshmode: string?,

	_debounce: boolean?,
	_spammode: boolean?,
	_debroute: boolean?,
	_cooldown: number?,
	_busy: boolean?,

	_allownan: boolean?,
	_allowinf: boolean?,
	
	-- Policy
	_policy: Types.Policy, -- Global
	_thresdepth: number?,
	_ratewindow: number?,
	_ratelimit: number?,
	_threshold: number?,
	_batchable: boolean?,
	_isobreak: boolean?,
	_isorate: boolean?,
	_timeout: number?,
	_count: number?,
	
	_mock: {
		handler: Types.MockHandler,
		data: {[number]: any, n: number}
	}
}

type Proto = {
	Player: Player,
	Status: any?,
	
	_res: {[number]: any, n: number},
	_rmids: {Types.Middleware},
	_args: {[number]: any, n: number}?, -- What the handlers get, and which one is next
	_idx: number,
	_len1: number,
	_len2: number,
	_bucket: Bucket.Bucket?,
	_locked: boolean?,
	_ownsbusy: boolean?,
	_route: RouteProto,
	_batched: boolean?,
	_call: Frame.Call?, -- What came in, or what the client is about to send
	_frame: {[number]: any, n: number}?,
	_start: number?,
	_timeout: thread?,
	_handled: boolean,
	_thread: thread?,
	_mock: boolean?,
	_out: boolean?,
	_id: number?
}

local mt = { __index = methods }
export type Request = typeof(setmetatable({} :: Proto, mt))

local function setupRoute(req: Request, id: number?): RouteProto?
	if not id then return req._route end
	
	local route = multiplexed[id]
	if not route or route._remote ~= req._route._remote then -- Unknown, or of another type
		req:SetStatus(403):Drop("Bad Request, Tampering with route ids.", lvl.CRITICAL)
		return nil
	end
	
	req._route = route
	return route
end

local function serverIn(req: Request, succ: boolean, call: any, ...: any): (Request, boolean, boolean)
	if not succ then
		return req:SetStatus(403):Drop(`Bad Request, {string.match(call, ":%d+:%s*(.*)") or call}`, lvl.CRITICAL), false, false
	end
	
	local reqid, status = call.request, call.status
	req._call = call
	
	local route = setupRoute(req, call.route)
	if not route then return req, false, false end
	
	if call.b and not route._requestschema then
		return req:SetStatus(403):Drop("Bad Request, Tampering with payloads.", lvl.CRITICAL), false, false
	end
	
	if req._batched ~= route._batchable then
		return req:SetStatus(403):Drop("Bad Request, Tampering with batch requests.", lvl.CRITICAL), false, false
	end
	
	req._bucket = getBucket(route :: any, route._buckets, req.Player)
	req._id = reqid
	
	if process(reqid) then
		-- Only a reply someone waits for is read: decoding the others is work any client could ask for, without limits
		local waiting = route._expects(req :: any)
		if waiting == nil then return req, false, true end
		if not waiting then
			return req:SetStatus(403):Drop("Bad Request, Tampering with restricted requests.", lvl.CRITICAL), false, false
		end
		
		local refused, reason = refusal(req, ...)
		if refused then
			req:SetStatus(refused):Flag(reason :: string, THREAT_CONTEXT)
			route._signalAsync(req :: any)
			return req, false, true
		end
		
		req.Status = status
		if not call.b and type(status) == "number" and status >= 400 and (...) == nil then
			route._signalAsync(req :: any) -- Refused by the client: there is no data to miss
		else
			route._signalAsync(req :: any, decode(req, ...))
		end
		return req, false, true
	end
	
	-- Never answered: a reply without an id is a new call for the other side, which would answer it in turn, forever
	if req._route._async and not reqid then
		return req:SetStatus(400):Flag("Bad Request, Missing request id.", lvl.CRITICAL), false, true
	end
	
	if not endpoint(req) then return req, false, false end
	req._rmids = req._route._routermids()
	
	if not req._route._policy._statuscodes and status then
		return req:SetStatus(403):Drop("Bad Request, Tampering status system.", lvl.CRITICAL), false, false
	end
		
	local wrong, what = mismatch(req._rmids, ...), "Global Middleware"
	if not wrong then wrong, what = mismatch(route._mids, ...), "Middleware" end
	if not wrong then wrong, what = mismatch(route._calls, ...), "Endpoint" end
	if wrong then
		return req:SetStatus(400):Drop(`Bad Request, {what} {wrong}.`, lvl.CRITICAL), false, false
	end
	
	if not req.Player:GetAttribute("Connected") then
		return req:SetStatus(401):Drop("Unauthorized, Not Connected.", lvl.CRITICAL), false, false
	end
	
	if Blacklist.isBlockedPath(req.Player, route._path) then
		return req:SetStatus(403):Drop("Forbidden, Blocked Endpoint.", lvl.CLEAN), false, false
	end
	
	-- Move up if limiting is prioritized over tampering checks.
	if not requests(req, ...) then return req, false, false end
	
	return req, start(req, decode(req, ...)), false
end

local function clientIn(req: Request, succ: boolean, call: any, ...: any): (Request, boolean, boolean)
	if not succ then
		return req:SetStatus(500):Fail("Internal Header Error", lvl.CLEAN), false, false
	end
	
	local reqid, status = call.request, call.status
	req._call = call
	
	local route = setupRoute(req, call.route)
	if not route then return req, false, false end
	
	req.Status = status
	req._id = reqid
	
	if process(reqid) then
		if route._expects(req :: any) then route._signalAsync(req :: any, decode(req, ...)) end
		return req, false, true
	end
	
	if req._route._async and not reqid then return req, false, true end
	if not endpoint(req) then return req, false, false end
	req._rmids = route._routermids()
	
	return req, start(req, decode(req, ...)), false
end

function this.serverIn(route: RouteProto, thread: thread?, batch: boolean?, player: Player, ...: any): (boolean, Request, boolean, boolean)
	-- Every field a call uses: adding them later would make the table grow more than once
	local req: Request = setmetatable({
		Player = player,
		_handled = false,
		_batched = batch,
		_thread = thread,
		_route = route,
		
		Status = nil, _call = nil, _bucket = nil, _id = nil, _rmids = nil,
		_args = nil, _idx = 0, _len1 = 0, _len2 = 0
	} :: any, mt)
	
	local succ, res, yield, abort = pcall(serverIn, req, ...)
	if succ then return true, res, yield, abort end
	req:SetStatus(500):Fail(`Internal Server Error: {res}`, lvl.CLEAN)
	return false, req, false, false
end

function this.clientIn(route: RouteProto, thread: thread?, batch: boolean?, _player: any, ...: any): (boolean, Request, boolean, boolean)
	local req = setmetatable({
		Player = LocalPlayer,
		_batched = batch,
		_thread = thread,
		_route = route,
		
		Status = nil, _handled = false, _call = nil, _id = nil, _rmids = nil,
		_args = nil, _idx = 0, _len1 = 0, _len2 = 0
	} :: any, mt)
	
	local succ, res, yield, abort = pcall(clientIn, req, ...)
	if succ then return true, res, yield, abort end
	req:SetStatus(500):Fail(`Internal Client Error: {res}`, lvl.CLEAN)
	return false, req, false, false
end

function this.broadcast(route: RouteProto, ...: any)
	if route._reply then
		error("Multiple player calls are not supported for Response types.")
	end
	
	local req: Request = setmetatable({
		_route = route
	} :: any, mt)

	broadcast(req, encode(req, ...))
end

function this.serverOut(route: RouteProto, players: {Player}|Player, ...: any): ...any?
	local req = setmetatable({
		_start = os.clock(),
		Player = players,
		_route = route,
		_out = true

	} :: Proto, mt)
	
	if typeof(players) == "Instance" then
		if not route._reply then return fire(req, encode(req, ...)) end
		return send(req, SEND_OPT_CALL, ...)
	end
	
	if route._reply then
		error("Multiple player calls are not supported for Response types.")
	end
	
	local data = table.pack(encode(req, ...))
	local copy = table.clone(req)
	
	for i, player in ipairs(players) do
		copy.Player = player
		output(copy, table.unpack(data, 1, data.n))
	end
end

-- refused: takes the status of a call that never left
local function clientOut(route: RouteProto, refused: {status: number?}?, ...: any): ...any?
	local plr = LocalPlayer
	local dropped = false
	
	local bucket = getBucket(route :: any, route._buckets, plr)	
	local req = setmetatable({
		_bucket = bucket,
		_start = os.clock(),
		_route = route,
		Player = plr,
		_out = true,

		Status = nil, _handled = false, _call = nil, _id = nil, _frame = nil, _locked = nil, _ownsbusy = nil
	} :: any, mt)
	
	-- Encoded once, before the guards: they measure what goes on the wire, as the server will, and send reuses it
	if route._async then req._id = route._nextId() end
	local data = ...
	local c = if data and select("#", ...) == 1 then codec(req, false) else nil

	-- Most calls are only a payload: frame is for the others, and for those that wait for a reply
	local frame, b: buffer?
	if c then
		b = encodeData(req, c, data)
	else
		frame = table.pack(encode(req, ...))
		b = frame[1]
	end
	
	local head = Frame.headSize(route._id, req._id, nil)
	local allowed
	if b and buffer.len(b) > head then
		req._call = { compressed = false, b = b, start = head, stop = buffer.len(b), args = 0 } :: any
		allowed = if frame then requests(req, true, table.unpack(frame, 2, frame.n)) else requests(req, true)
	else
		allowed = if frame then requests(req, table.unpack(frame, 2, frame.n)) else requests(req)
	end
	
	if not allowed then
		if refused then refused.status = req.Status end
		return
	end
	
	-- Also when others are still waiting, or this call would arrive before them
	if not plr:GetAttribute("Connected") or (route._waiting or 0) > 0 then
		route._waiting = (route._waiting or 0) +1
		local t = task.delay(math.max(route._timeout or route._policy._timeout, 1), function() dropped = true end)
		
		repeat
			if dropped then
				route._waiting -= 1
				if refused then refused.status = 429 end
				req:SetStatus(429):Drop("Request Dropped, Player Not Connected.", lvl.CLEAN)
				return
			end
			task.wait()
		until plr:GetAttribute("Connected")
		route._waiting -= 1
		task.cancel(t)
	end
	
	if not route._reply then
		if frame then return fire(req, table.unpack(frame, 1, frame.n)) end
		return fire(req, b)
	end
	req._frame = frame or { b, n = 1 }
	return send(req, SEND_OPT_CALL, ...)
end

function this.clientOut(route: RouteProto, ...: any): ...any?
	return clientOut(route, nil, ...)
end

-- Same call, for who wants to know whether it left: the status it was refused with, nil otherwise
function this.clientTry(route: RouteProto, ...: any): number?
	local refused: {status: number?} = {}
	clientOut(route, refused, ...)
	return refused.status
end

-- Aggregating, a client may receive calls of a route it has not asked for yet. A remote of its own would keep them until
-- someone connects, so they are kept here
local early: {[number]: {() -> ()}} = {}
local held = 0

-- Whether this client has not asked for the route yet
function this.unknown(id: number?): boolean
	return id ~= nil and not multiplexed[id]
end

-- Whether the call was kept for later
function this.hold(route: RouteProto, id: number?, deliver: () -> ()): boolean
	if isServer or not id or multiplexed[id] then return false end
	if route._unrel then return true end -- May be lost anyway
	if held >= MAX_HELD then
		if held == MAX_HELD then
			held += 1
			warn(`[FortRoute]: Over {MAX_HELD} calls arrived for routes this client never asked for, the next ones are lost.`)
		end
		return true
	end
	
	local list = early[id] or {}
	early[id] = list
	table.insert(list, deliver)
	held += 1
	return true
end

function this.multiplex(route: RouteProto, id: number)
	multiplexed[id] = route :: any
	
	local list = early[id]
	if list then
		early[id] = nil
		held = math.max(0, math.min(held, MAX_HELD) -#list)
		-- Once the caller had the time to connect to it
		task.defer(function() for _, deliver in list do task.spawn(deliver) end end)
	end
	return this
end

-- Splits a batch into its calls, and calls deliver(call, arguments...) for each one, as serverIn / clientIn take them.
-- own: each call needs a thread of its own. Nothing is delivered when it is refused as a whole (malformed, too big, or over the global limits), and flagged
function this.batch(route: RouteProto, player: Player?, own: boolean, deliver: (call: Frame.Call, ...any) -> (), b: buffer, ...: any)
	local n = select("#", ...)
	local succ, calls = Frame.readBatch(b, n)
	
	if isServer then
		-- The remote is shared: flags and limits belong to the route of the first call
		local first = succ and calls[1].route and multiplexed[calls[1].route]
		local req = setmetatable({
			Player = player,
			_route = first or route
			
		} :: any, mt) :: Request
		
		if not succ then
			req:Flag(`Bad Request, {string.match(calls, ":%d+:%s*(.*)") or calls}`, lvl.CRITICAL)
			return
		end
		if not limits(req) then return end
		
		-- Callers never fill a batch past the global threshold: over it there can only be one call, which has its own
		local max = req._route._policy._threshold
		if #calls > 1 and max then
			local size = buffer.len(b)
			for i = 1, n do
				if size <= max then
					size += PacketSC.GetDataByteSize((select(i, ...)), max, req._route._policy._thresdepth)
				end
			end
			if size > max then
				req:Flag("Payload Threshold Exceeded.", THREAT_CONTEXT)
				return
			end
		end
	elseif not succ then
		warn(`[FortRoute]: Bad batch: {calls}`)
		return
	end
	
	local args, used, at, last, turn = { ... }, 0, 0, #calls, 0
	local function nextCall()
		at += 1
		local call: Frame.Call = calls[at]
		local first = used +1
		used += call.args

		if call.b then -- A payload goes first, as true
			if call.args < 1 then return deliver(call, true) end
			return deliver(call, true, table.unpack(args, first, used))
		end
		deliver(call, table.unpack(args, first, used))
	end

	-- The calls share a thread until one waits, then the next ones go on in another: a thread for each would take longer
	-- than most calls. Not when they wait for a reply: whoever answers must find a thread that is only of that call
	local function many()
		turn += 1
		local mine = turn -- Changes when this thread waited: the others already went on
		repeat nextCall() until at >= last -1 or own or turn ~= mine
	end
	while at < last -1 do task.spawn(many) end
	nextCall() -- Nobody is behind the last one: this thread will do
end

function this.mockTemplate(route: RouteProto, ...: any?): ...any?
	local sh = if isServer then
		route._requestschema else
		route._responseschema

	if not sh then return ... end
	return schema(sh):Template(), ...
end

function this.mockPipeline(route: RouteProto, thread: thread, ...: any?): (boolean, Request, boolean, boolean)
	local req = setmetatable({
		Player = Players.LocalPlayer or Players:FindFirstChildWhichIsA("Player"),
		_rmids = route._routermids(),
		_thread = thread,
		_route = route,
		_mock = true

	} :: Proto, mt)
	
	task.spawn(pipeline, req, ...)
	return true, req, timeout(req) :: any, false
end

batches()
RunService.Heartbeat:Connect(batches)

Players.PlayerRemoving:Connect(function(plr)
	for _, queue in queues do queue.each[plr] = nil end
end)

return this
