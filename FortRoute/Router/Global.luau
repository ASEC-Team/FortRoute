--!strict

--[[
	Global routes: server-to-server messages over MessagingService, made by FortRoute.route(path, "Global..").
	Server only. Any route type starting with "Global" lands here; PROTOCOLS lists the ones that exist ("Global" =
	fire to every server, no reply). The remote route code (Route / Request) is not involved.

	Shared with remote routes: the Router's path tree and middlewares (FortRoute.use("Live/*", fn) runs for
	"Live/Changed"), Route.middleware, :Use / :Connect, :ServerSchema (PackIt; the buffer travels as base64), CallAsync.

	Wire: the first path segment is the MessagingService topic ("Studio/" prefixed in Studio, so tests never reach
	live servers); "Live/Changed" and "Live/Stop" share topic "Live". Envelope { v = protocol, p = path, o = origin
	server, i = id, d = args }. A receiver drops newer protocols, its own echo, ids already seen and (with :MaxAge)
	messages older than that by the message's Sent. :Call delivers on the calling server at once (Self = true) and
	publishes for the others.

	Request seen by middlewares / handlers: { Player = nil, Origin, Sent, Self, Path, Status } with Next, Drop, Fail,
	SetStatus, Flag (warns: there is no player to flag).

	Limits (MessagingService): 1 KB per message (checked before publishing), publishes 600 + 240·players a minute per
	server (one queue with backoff retries keeps under it), 20 + 8·players subscriptions per server (one per topic).
]]

local RunService = game:GetService("RunService")
local MessagingService = if RunService:IsServer() then game:GetService("MessagingService") else nil :: any
local EncodingService = game:GetService("EncodingService")
local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")

local Promise = require("./Route/Request/Promise")
local Types = require("./Route/Request/Typedefs")
local Route = require("./Route")

local PROTOCOL = 1 -- Envelope version: receivers ignore newer ones
local PROTOCOLS = { Global = true } -- Route types handled here (GlobalResponse etc. later)
local MAX_SIZE = 1000 -- Characters per message (MessagingService: 1 KiB)
local SEEN_TIME = 120 -- Seconds a message id is remembered for dedupe
local RETRIES = { 1, 2, 4 } -- Seconds between publish attempts
local SUBSCRIBE_RETRY_MAX = 30

local isStudio = RunService:IsStudio()
local origin = if game.JobId ~= "" then game.JobId else HttpService:GenerateGUID(false) -- Studio has no JobId

local this, methods = {}, {}
local mt = { __index = methods }
local reqMethods = {}
local reqMt = { __index = reqMethods }

type Envelope = { v: number, p: string, o: string, i: number, d: {[string]: any} }

type Proto = {
	_path: string,
	_type: string,
	_topic: string,
	_routermids: Types.MidsPipeline,
	_mids: {Types.Middleware},
	_calls: {Types.Middleware},
	_maxage: number?,
	_requestschema: string?,
	_schemaopts: Types.SchemaOptions?,
}
export type GlobalRoute = typeof(setmetatable({} :: Proto, mt))

type ReqProto = {
	Player: nil,
	Origin: string,
	Sent: number,
	Self: boolean,
	Path: string,
	Status: any?,
	Next: (self: GlobalRequest) -> (),
	_route: GlobalRoute,
	_handled: boolean,
}
export type GlobalRequest = typeof(setmetatable({} :: ReqProto, reqMt))

local topics: {[string]: {[string]: GlobalRoute}} = {} -- Topic → path → route
local seen: {[string]: number} = {} -- "origin:id" → when
local counter, swept = 0, 0

-- [[ Helpers ]]
local function now(): number
	return DateTime.now().UnixTimestampMillis /1000
end

local function schema(tag: string): any
	local PackIt = _G.ASEC and _G.ASEC.PackIt
	if not PackIt then error("PackIt not found, please install and require.") end
	return PackIt.get(tag)
end

-- Same arity check as remote routes (Request.args)
local function args(mid: Types.Middleware, n: number): (boolean, string?)
	local received = n +1
	if (received < mid.a and not mid.opt.OptionalArgs) or (received > mid.a and not mid.v) then
		return false, `{mid.s}:{mid.l}:{mid.n or "cfn"} Parameters Mismatch, Expected {mid.a -1} got {received -1}`
	end
	return true, nil
end

-- Args → a JSON-safe dict ("1".."n" + n: holes and nils survive)
local function pack(route: GlobalRoute, ...: any): {[string]: any}
	local out: {[string]: any} = { n = select("#", ...) }
	for i = 1, out.n do out[tostring(i)] = select(i, ...) end
	local tag = route._requestschema
	if tag and out["1"] ~= nil then
		local opts = route._schemaopts or {}
		local buf = schema(tag):Serialize(out["1"], {
			SkipSanitize = opts.SkipSanitize, Variant = opts.Variant, Engine = opts.Engine, Mode = opts.Mode,
			Compress = opts.Compress or { Type = Enum.CompressionAlgorithm.Zstd :: any },
		})
		out["1"] = buffer.tostring(EncodingService:Base64Encode(buf))
		out.s = true
	end
	return out
end

local function unpackArgs(route: GlobalRoute, d: {[string]: any}): (boolean, {[number]: any, n: number} | string)
	local n = tonumber(d.n) or 0
	local list = table.create(n) :: {[number]: any, n: number}
	list.n = n
	for i = 1, n do list[i] = d[tostring(i)] end
	local tag = route._requestschema
	if tag then
		if not d.s or type(list[1]) ~= "string" then return false, `Missing Payload for Schema {tag}` end
		local ok, data = pcall(function()
			local buf = EncodingService:Base64Decode(buffer.fromstring(list[1]))
			return schema(tag):Load(buf, { SkipSanitize = route._schemaopts and route._schemaopts.SkipSanitize })
		end)
		if not ok then return false, `Bad Payload for Schema {tag}: {data}` end
		list[1] = data
	end
	return true, list
end

-- [[ Request ]]
function reqMethods.SetStatus(self: GlobalRequest, status: any?): GlobalRequest
	self.Status = status
	return self
end

function reqMethods.Flag(self: GlobalRequest, reason: string, _level: number?): GlobalRequest
	warn(`[FortRoute] Global {self.Path} from {self.Origin}: {reason}`)
	return self
end

function reqMethods.Drop(self: GlobalRequest, reason: string?, level: number?): GlobalRequest
	self._handled = true
	if reason then self:Flag(reason, level) end
	return self
end

reqMethods.Fail = reqMethods.Drop

-- [[ Delivery ]]
local function deliver(route: GlobalRoute, env: Envelope, sent: number, self: boolean)
	local ok, list = unpackArgs(route, env.d)
	local req = setmetatable({
		Player = nil, Origin = env.o, Sent = sent, Self = self, Path = route._path, Status = nil,
		_route = route, _handled = false,
	} :: any, reqMt) :: GlobalRequest
	if not ok then
		req:SetStatus(422):Drop(list :: string)
		return
	end
	local data = list :: {[number]: any, n: number}

	if #route._calls < 1 then
		req:SetStatus(404):Drop("No Endpoint.")
		return
	end
	local rmids = route._routermids()
	for _, group in ipairs({ rmids, route._mids, route._calls }) do
		for _, mid in ipairs(group) do
			local allow, reason = args(mid, data.n)
			if not allow then
				req:SetStatus(400):Drop(`Bad Request, {reason}.`)
				return
			end
		end
	end

	local idx, len1, len2 = 0, #rmids, #rmids +#route._mids
	function req:Next()
		if self._handled then return end
		idx += 1
		local mid = (idx <= len1 and rmids[idx]) or (idx <= len2 and route._mids[idx -len1]) or route._calls[idx -len2]
		if not mid then return end
		return mid.func(self :: any, table.unpack(data, 1, data.n))
	end
	local okRun, err = pcall(req.Next, req)
	if not okRun then req:SetStatus(500):Fail(`Internal Pipeline Error: {err}`) end
end

local function receive(topic: string, message: any)
	local env = type(message) == "table" and message.Data
	if type(env) ~= "table" or type(env.v) ~= "number" or type(env.p) ~= "string" or type(env.o) ~= "string"
		or type(env.i) ~= "number" or type(env.d) ~= "table" then return end
	if env.v > PROTOCOL or env.o == origin then return end

	local key = `{env.o}:{env.i}`
	local t = now()
	if seen[key] then return end
	seen[key] = t
	if t -swept > 10 then
		swept = t
		for k, at in pairs(seen) do
			if t -at > SEEN_TIME then seen[k] = nil end
		end
	end

	local route = topics[topic] and topics[topic][env.p]
	if not route then return end
	local sent = tonumber(message.Sent) or t
	if route._maxage and t -sent > route._maxage then return end
	deliver(route, env :: Envelope, sent, false)
end

-- [[ Transport ]]
local function topicName(path: string): string
	local first = string.match(path, "^[^/]+") :: string
	return if isStudio then `Studio/{first}` else first
end

local function subscribe(topic: string)
	task.spawn(function()
		local wait = 1
		while true do
			local ok, err = pcall(MessagingService.SubscribeAsync, MessagingService, topic, function(message)
				receive(topic, message)
			end)
			if ok then return end
			warn(`[FortRoute] Global subscribe {topic} failed ({err}), retrying in {wait}s`)
			task.wait(wait)
			wait = math.min(wait *2, SUBSCRIBE_RETRY_MAX)
		end
	end)
end

local queue: {{ Topic: string, Env: Envelope }} = {}
local sentAt: {number} = {} -- Publish times in the last minute
local worker: thread? = nil

local function budget(): number
	return 600 +240 *#Players:GetPlayers()
end

local function work()
	while #queue > 0 do
		local t = os.clock()
		while sentAt[1] and t -sentAt[1] >= 60 do table.remove(sentAt, 1) end
		if #sentAt >= budget() then
			task.wait(60 -(t -sentAt[1]))
			continue
		end
		local job = table.remove(queue, 1) :: { Topic: string, Env: Envelope }
		table.insert(sentAt, t)
		for attempt = 0, #RETRIES do
			local ok, err = pcall(MessagingService.PublishAsync, MessagingService, job.Topic, job.Env)
			if ok then break end
			if attempt == #RETRIES then
				warn(`[FortRoute] Global publish {job.Env.p} failed: {err}`)
			else
				task.wait(RETRIES[attempt +1])
			end
		end
	end
	worker = nil
end

-- [[ Route ]]
-- Sends to every server: this one at once, the others through MessagingService. Returns false + reason when the
-- message can't be sent (too large, bad schema data); the publish itself is queued
function methods.Call(self: GlobalRoute, ...: any): (boolean, string?)
	local okPack, d = pcall(pack, self, ...)
	if not okPack then return false, `Encode error: {d}` end
	counter += 1
	local env: Envelope = { v = PROTOCOL, p = self._path, o = origin, i = counter, d = d :: any }
	local size = #HttpService:JSONEncode(env)
	if size > MAX_SIZE then return false, `Message too large ({size} > {MAX_SIZE})` end

	task.spawn(deliver, self, env, now(), true)
	table.insert(queue, { Topic = self._topic, Env = env })
	if not worker then worker = task.spawn(work) end
	return true, nil
end

methods.CallAsync = Promise.promisify(methods.Call)

-- Messages older than this many seconds (by MessagingService's Sent) are dropped
function methods.MaxAge(self: GlobalRoute, seconds: number): GlobalRoute
	self._maxage = math.max(0, seconds)
	return self
end

-- The first argument travels as this PackIt schema (same options as remote routes)
function methods.ServerSchema(self: GlobalRoute, tag: string, options: Types.SchemaOptions?): GlobalRoute
	schema(tag)
	self._requestschema = tag
	self._schemaopts = options
	return self
end

function methods.Use(self: GlobalRoute, func: Types.MidFunction, options: Types.MidOptions?): GlobalRoute
	table.insert(self._mids, Route.middleware(func, options))
	return self
end

function methods.Connect(self: GlobalRoute, func: Types.MidFunction, options: Types.MidOptions?): GlobalRoute
	table.insert(self._calls, Route.middleware(func, options))
	return self
end

-- [[ API ]]
function this.is(kind: string?): boolean
	return kind ~= nil and string.sub(kind, 1, 6) == "Global"
end

function this.new(path: string, kind: string, midsGetter: Types.MidsPipeline): GlobalRoute
	if not RunService:IsServer() then error(`Global route {path} is server only.`) end
	if not PROTOCOLS[kind] then error(`Unsupported global route type: {kind}`) end
	if not string.match(path, "^[^/]+") then error("Route path cannot be empty") end

	local topic = topicName(path)
	local group = topics[topic]
	if group and group[path] then return group[path] end

	local route = setmetatable({
		_path = path,
		_type = kind,
		_topic = topic,
		_routermids = midsGetter,
		_mids = {},
		_calls = {},
	} :: Proto, mt)

	if not group then
		group = {}
		topics[topic] = group
		subscribe(topic)
	end
	(group :: any)[path] = route
	return route
end

return this
