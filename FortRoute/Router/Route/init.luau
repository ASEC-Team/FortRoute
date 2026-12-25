--!strict
--!native

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Players = game:GetService("Players")

type AsyncRequest = {
	timer: thread?,
	req: { Player: Player, Status: any? },
	thread: thread
}

local Blacklist = require("@self/Request/Blacklist")
local Frame = require("@self/Request/Frame")
local Response = require("@self/Request/Response")
local Throttle = require("@self/Request/Throttle")
local Signal = require("@self/Request/GoodSignal")
local Promise = require("@self/Request/Promise")
local Breaker = require("@self/Request/Breaker")
local Types = require("@self/Request/Typedefs")
local Request = require("@self/Request")

local this, methods = {}, {}
local routes, routers = {}, {}

local types = {
	Unreliable = "UnreliableRemoteEvent",
	AsyncResponse = "RemoteEvent",
	Response = "RemoteFunction",
	Event = "RemoteEvent"
}

local isServer = RunService:IsServer()
local remotes: Folder, gPolicy: Types.Policy

local function policy(defs: {[string]: any}?)
	if gPolicy then return gPolicy end
	gPolicy = defs or {}
		
	if isServer then return gPolicy end
	for k, v in remotes:GetAttributes() do
		gPolicy[`_{k}`] = v
	end
	
	return gPolicy
end

local function directory(name: string, parent: Instance, attributes: {[string]: any}?)
	if string.gsub(name, "[%p%s]", "") == "" then error(`Invalid path for route.`) end
	local dir
	
	if isServer or (remotes and policy()._mocking and not isServer) then
		dir = parent:FindFirstChild(name) or Instance.new("Folder")
	else
		dir = parent:WaitForChild(name)
	end
	
	if not dir:IsA("Folder") then
		error(`Folder name: {name} already in use by a remote!`)
	end
	
	if attributes then
		for k, v in pairs(attributes) do
			if string.sub(k, 1, 1) == "_" then
				k = string.sub(k, 2)
			end
			
			dir:SetAttribute(k, v)
		end
	end
	
	dir.Name = name
	dir.Parent = parent
	return dir
end

local function getInstance(parent: Instance, name: string, t: string, mocking: boolean?)
	local i = if isServer or (mocking and not isServer) then
			parent:FindFirstChild(name) or Instance.new(t)
		else
			parent:WaitForChild(name)
	
	i.Name = name
	return i
end

local remIds = 0
local function remote(parent: Instance, name: string, t: string): (RemoteEvent|RemoteFunction, RemoteEvent|RemoteFunction|IntValue, number?)
	local p = policy()
	
	local r
	if p._aggregate then
		r = getInstance(remotes, t, t, p._mocking)
		r.Parent = remotes
		t = "IntValue"
	end
	
	local a = getInstance(parent, name, t, p._mocking)
	if not (a:IsA("RemoteEvent") or a:IsA("RemoteFunction")
		or a:IsA("UnreliableRemoteEvent") or a:IsA("IntValue")) then
		
		error(`Remote name: {name} already in use by a folder!`)
	end
	
	local id
	if p._aggregate then
		if isServer then
			id = remIds
			
			if id >= 256 then
				error("Cannot define more than 256 routes.")
			end
			
			remIds += 1
			a.Value = id
		else
			id = a.Value
		end
	end
	
	task.defer(function() -- Parent at the end of the setup chain
		a.Parent = parent
	end)
	
	return r or a, a, id
end

local function response(route: Route, reply: boolean?, succ: boolean, req: Request.Request, yield: boolean?, abort: boolean?): ...any?
	if not succ then return warn("Response error:", req) end
	if abort == nil then return warn("Invalid abort value") end
	if not reply or abort then return end

	if yield then
		if route._async and not req._mock then
			req:_output(coroutine.yield())
			return 
		end
		return coroutine.yield()
	end

	if req._res then
		if route._async and not req._mock then
			req:_output(table.unpack(req._res, 1, req._res.n))
			return  
		end
		return table.unpack(req._res, 1, req._res.n)
	end

	if not route._policy._statuscodes then return end
	return req:_empty()
end

local function input(route: Route, reply: boolean)
	local enter = if isServer then Request.serverIn else Request.clientIn :: any
	
	local function receive(player: Player?, batch: boolean?, succ: boolean, call: any, ...: any): ...any
		if succ and not isServer and Request.unknown(call.route) then
			local args = table.pack(...)
			if Request.hold(route :: any, call.route, function()
				receive(player, batch, succ, call, table.unpack(args, 1, args.n))
			end) then return end
		end
		
		local thread = reply and coroutine.running() or nil
		return response(route, reply, enter(route :: any, thread, batch, player, succ, call, ...))
	end
	
	local function handle(player: Player?, frame: any, ...: any): ...any
		if Frame.isBatch(frame) and route._id then
			Request.batch(route :: any, player, reply, function(call, ...)
				receive(player, true, true, call, ...)
			end, frame, ...)
			return
		end
		
		local succ, call = Frame.read(frame)
		if succ and call.b then return receive(player, nil, true, call, true, ...) end
		return receive(player, nil, succ, call, ...)
	end
	
	if isServer then return handle end
	return function(...: any): ...any
		return handle(nil, ...)
	end
end

local function configure(route: Route, conf: string, value: any?)
	if value == nil or not isServer then return route end -- false is a setting: Compress = {}, SkipSanitize = false
	
	if route._attr.Parent then
		error(`Cannot configure route after initialization.`)
	end
	
	local r: any = route
	r[`_{conf}`] = value
	r._reqcodec, r._rescodec = false, false
	route._attr:SetAttribute(conf, value)
	return route
end

function methods:MockCall(handler: Types.MockHandler|any, ...: any?): ...any?
	local thread = coroutine.running()
	
	if typeof(handler) == "function" then
		return response(self, true, Request.mockPipeline(self, thread, (handler :: any)(Request.mockTemplate(self, ...))))
		
	elseif handler then
		return response(self, true, Request.mockPipeline(self, thread, handler, ...))
	end
	
	return response(self, true, Request.mockPipeline(self, thread, Request.mockTemplate(self, ...)))
end

function methods:MockResponse(handler: Types.MockHandler|any, ...: any?)
	local mock = {}
	if typeof(handler) == "function" then
		mock.data = table.pack(...)
		mock.handler = handler
	else
		mock.data = table.pack(handler, ...)
	end
	
	self._mock = mock
	return self
end

function methods:Call(...: any): ...any?
	if self._policy._mocking then
		local res = Response.new(os.clock(), {})
		local mock = self._mock
		
		if not mock then
			return res, Request.mockTemplate(self)
		end
		
		if mock.handler then
			return res, mock.handler(Request.mockTemplate(self,
				table.unpack(mock.data, 1, mock.data.n)))
		end
		
		return res, Request.mockTemplate(self,
			table.unpack(mock.data, 1, mock.data.n))
	end
	
	if isServer then
		if select(1, ...) == true then
			return Request.broadcast(self, select(2, ...))
		end
		
		return Request.serverOut(self, ...)
	end
	
	return Request.clientOut(self, ...)
end

function methods:CallExcept(p: {Player}|Player, ...: any)
	if not isServer then
		error("CallExcept can only be used on in server-side.")
	end
	
	local bl = {}
	if typeof(p) == "table" then
		for _, plr in p do bl[plr] = true end
	else
		bl[p] = true
	end
	
	local plrs = Players:GetPlayers()
	local wl = {}
	
	for _, plr in ipairs(plrs) do
		if bl[plr] then continue end
		table.insert(wl, plr)
	end
	
	return self:Call(wl, ...)
end

function methods:ThrottleCall(subject: string, time: number, ...: any)
	Throttle.call(self, subject, time, methods.Call, ...)
	return self
end

methods.CallExceptAsync = Promise.promisify(methods.CallExcept)
methods.MockCallAsync = Promise.promisify(methods.MockCall)
methods.CallAsync = Promise.promisify(methods.Call)

function methods:ClientSchema(tag: string, options: Types.SchemaOptions?): Route
	configure(self, "responseschema", tag)
	if not options then return self end

	configure(self, "resshsanitize", options.SkipSanitize)
	configure(self, "resshvariant", options.Variant)
	configure(self, "resshengine", options.Engine)
	configure(self, "resshmode", options.Mode)
	
	if not options.Compress then return self end
	local type = options.Compress.Type
	
	configure(self, "resshthreshold", options.Compress.Threshold)
	configure(self, "resshcompress", if type then type.Value else false)
	
	return configure(self, "resshlevel", options.Compress.Level)
end

function methods:ServerSchema(tag: string, options: Types.SchemaOptions?): Route
	configure(self, "requestschema", tag)
	if not options then return self end
	
	configure(self, "reqshsanitize", options.SkipSanitize)
	configure(self, "reqshvariant", options.Variant)
	configure(self, "reqshengine", options.Engine)
	configure(self, "reqshmode", options.Mode)
	
	if not options.Compress then return self end
	local type = options.Compress.Type
	
	configure(self, "reqshthreshold", options.Compress.Threshold)
	configure(self, "reqshcompress", if type then type.Value else false)
	
	return configure(self, "reqshlevel", options.Compress.Level)
end

function methods:CircuitBreaker(opt: Types.BreakerOptions?)
	configure(self, "brkuse", true)
	if not opt then return self end
	
	local userFails = opt.MaxUserFailures or opt.MaxFailures
	local routeFails = opt.MaxRouteFailures

	if userFails and routeFails and userFails >= routeFails then
		error(string.format(		
				"MaxUserFailures (%d) must be strictly less than MaxRouteFailures (%d) to prevent a single user from tripping the global route.",
				userFails, routeFails ), 2)
	end

	if opt.ResetTimeout and opt.ResetTimeout <= 0 then
		error("ResetTimeout must be greater than 0 seconds.", 2)
	end

	if opt.MaxResetTimeout then
		if opt.MaxResetTimeout <= 0 then
			error("MaxResetTimeout must be greater than 0 seconds.", 2)
		end
		if opt.ResetTimeout and opt.MaxResetTimeout < opt.ResetTimeout then
			error("MaxResetTimeout cannot be less than ResetTimeout.", 2)
		end
	end

	if opt.SuccessThreshold and opt.SuccessThreshold <= 0 then
		error("SuccessThreshold must be at least 1.", 2)
	end

	if opt.RateWindow and opt.RateWindow <= 0 then
		error("RateWindow must be greater than 0 seconds.", 2)
	end

	if opt.TripRate and (opt.TripRate <= 0 or opt.TripRate > 1) then
		error("TripRate must be a decimal ratio between 0 and 1 (e.g., 0.5 for 50%).", 2)
	end

	configure(self, "brkmaxresettime", opt.MaxResetTimeout)
	configure(self, "brksuccthresh", opt.SuccessThreshold)
	configure(self, "brkadapttime", opt.AdaptiveResetTime)
	configure(self, "brkgmaxfails", opt.MaxRouteFailures)
	configure(self, "brkumaxfails", opt.MaxUserFailures)
	configure(self, "brkresettime", opt.ResetTimeout)
	configure(self, "brkmaxfails", opt.MaxFailures)
	configure(self, "brkgtriprate", opt.TripRate)
	return configure(self, "brkwindow", opt.RateWindow)
end

function methods:Threshold(size: number, depth: number?)
	configure(self, "thresdepth", math.clamp(depth or 32, 1, 150))
	return configure(self, "threshold", math.max(size or 0, 0)) -- Payload bytes, 0 = no payload
end

function methods:Debounce(route: boolean?): Route
	configure(self, "debroute", route)
	return configure(self, "debounce", true)
end

function methods:Batchable(): Route
	if not self._policy._aggregate then
		error("Batching can only be enabled using aggregation policy.")
	end
	
	if self._type == "Response" then
		error("Batching cannot be used for route type Response.")
	end
	
	return configure(self, "batchable", true)
end

function methods:Timeout(time: number): Route
	return configure(self, "timeout", math.max(time or 0, 0))
end

function methods:RateLimit(rate: number, window: number?): Route
	if window then configure(self, "ratewindow", math.max(window, 1)) end
	return configure(self, "ratelimit", math.max(rate or 1, 1))
end

function methods:Cooldown(time: number, spam: boolean?): Route
	configure(self, "cooldown", math.max(time or 0, 0))
	return configure(self, "spammode", not not spam)
end

function methods:Count(max: number)
	return configure(self, "count", math.max(max or 1, 1))
end

function methods:Isolate(opt: Types.IsolationOptions?)
	configure(self, "isobreak", if opt then opt.CircuitBreaker else true)
	return configure(self, "isorate", if opt then opt.RateLimit else true)
end

function methods:AllowUnsafe(opt: Types.UnsafeOptions?)
	configure(self, "allownan", if opt then opt.NaN else true)
	return configure(self, "allowinf", if opt then opt.Inf else true)
end

function methods:BlockUser(player: Player): Route
	Blacklist.blockPath(player, (self :: Route)._path)
	return self
end

function methods:UnblockUser(player: Player): Route
	Blacklist.unblockPath(player, (self :: Route)._path)
	return self
end

function methods:Connect(func: Types.MidFunction, options: Types.MidOptions?): Route
	table.insert((self :: Route)._calls, this.middleware(func, options))
	return self
end

function methods:Use(func: Types.MidFunction, options: Types.MidOptions?): Route
	table.insert((self :: Route)._mids, this.middleware(func, options))
	return self
end

local mt = { __index = methods }
local weakkeys = { __mode = "k" }

export type Route = typeof(setmetatable({} :: Request.RouteProto, mt))
function this.middleware(func: Types.MidFunction, opt: Types.MidOptions?)
	local s, l, n, a, v = debug.info(func, "slna")
	
	return {
		opt = opt :: any or {},
		func = func,
		s = s, l = l,
		n = n, v = v,
		a = math.max(a, 1)
	}
end

function this.init(pol: Types.Policy)
	if remotes then return end
	-- error("Cannot configure policy after initialization.")
	remotes = directory("Routes", ReplicatedStorage, pol :: any)
	policy(pol)
end

function this.new(path: string, type: Types.RouteType?, midsGetter: Types.MidsPipeline)
	local route = routes[path]
	if route then return route end
	
	local paths = {}
	for segment in string.gmatch(path, "[^/]+") do
		table.insert(paths, segment)
	end

	if #paths == 0 then error("Route path cannot be empty") end
	local name = paths[#paths]

	local parent = remotes
	for i=1, #paths -1 do
		parent = directory(paths[i], parent)
	end

	-- A client only retrieves the route: the server says its type, which picks the remote when aggregating
	if not isServer and not policy()._mocking then
		type = parent:WaitForChild(name):GetAttribute("type")
	end
	
	local t = types[type or "Event"]
	if isServer and not t then error(`Invalid route type: {type}`) end
	
	local r, a, id = remote(parent, name, t)
	if isServer then
		a:SetAttribute("type", type)
	else
		type = a:GetAttribute("type") or type
	end
	
	local async = type == "AsyncResponse"
	local route: Route = setmetatable({
		OnCircuitFailure = Signal.new(),
		OnCircuitChanged = Signal.new(),
		OnPlayerFlagged = Signal.new(),
		
		_buckets = setmetatable({}, weakkeys),
		_reply = async or type == "Response",
		_unrel = type == "Unreliable",
		_async = async,
		_routermids = midsGetter,
		_policy = policy() :: any, -- Meh
		_throttled = {},
		_path = path,
		_remote = r,
		_calls = {},
		_mids = {},
		_attr = a,
		_id = id,
		
		-- Settings nobody chose, read on every call: finding out that a field is missing takes 3 times longer
		_requestschema = false, _responseschema = false, _reqcodec = false, _rescodec = false,
		_debounce = false, _debroute = false, _busy = false, _cooldown = false, _ratelimit = false, _count = false,
		_threshold = false, _thresdepth = false, _allownan = false, _allowinf = false,
		_isobreak = false, _isorate = false, _brkuse = false
	} :: any, mt)
	
	if route._async then
		local id, pending = 0, {} :: {[number]: AsyncRequest}
		route._nextId = isServer
			and function()
				repeat id = (id %32767) +1 until not pending[id]
				return id
				
			end or function()
				repeat id = (id %32767) +1 until not pending[-id]
				return -id
			end
		
		-- Wakes the caller without a reply
		local function giveUp(id: number, info: AsyncRequest)
			if pending[id] ~= info then return end
			pending[id] = nil
			if info.timer then task.cancel(info.timer) end
			if coroutine.status(info.thread) == "suspended" then
				(info.req :: any):SetStatus(408)
				task.spawn(info.thread)
			end
		end
		
		route._waitAsync = function(req: Request.Request): ...any?
			local thread = coroutine.running()
			local id = req._id :: number
			
			local info: AsyncRequest = { thread = thread, req = req :: any }
			pending[id] = info
			
			-- 0: no limit, as for the peer that handles it
			local t = route._timeout or route._policy._timeout or 60
			if t > 0 then
				info.timer = task.delay(t, function()
					info.timer = nil
					if pending[id] == info and coroutine.status(thread) == "suspended" then
						req:Flag("Request Timed Out, Peer failed to reply", 1) -- CLEAN
					end
					giveUp(id, info)
				end)
			end
			
			return coroutine.yield()
		end
		
		route._signalAsync = function(req: Request.Request, ...)
			local id = req._id :: number
			local info = pending[id]
			if not info then return end -- Gave up while the reply was being read
			
			info.req.Status = req.Status
			pending[id] = nil
			if info.timer then task.cancel(info.timer) end
			task.defer(info.thread, ...)
		end
		
		route._expects = function(req: Request.Request): boolean?
			local info = pending[req._id :: number]
			if not info then return nil end
			return info.req.Player == req.Player
		end
		
		if isServer then
			Players.PlayerRemoving:Connect(function(plr) -- Who left will not reply
				for id, info in table.clone(pending) do
					if info.req.Player == plr then giveUp(id, info) end
				end
			end)
		end
	end
	
	if not isServer then
		for k, v in a:GetAttributes() do
			(route :: any)[`_{k}`] = v
		end
	end
	
	route._breaker = Breaker.new(route :: any)
	routes[path] = route
	
	Players.PlayerRemoving:Connect(function(plr)
		route._buckets[plr] = nil
	end)
	
	if id then
		Request.multiplex(route, id)
		local main = routers[t]
		
		if main then
			route._broadcast = main._broadcast
			route._output = main._output
			return route
		end
	end
	
	if type == "Response" then
		local handler = input(route, true)
		
		if isServer then
			r.OnServerInvoke = handler
			route._output = function(...)
				warn("Client is being invoked trought a remote function at route", route._path, "use AsyncResponse instead.")
				return (r :: RemoteFunction):InvokeServer(...) -- Should never be used.
			end
		else
			r.OnClientInvoke = handler
			route._output = r.InvokeServer
		end
	else
		local handler = input(route, route._async)
		
		if isServer then
			route._broadcast = r.FireAllClients
			route._output = r.FireClient
			r.OnServerEvent:Connect(handler :: any)
		else
			route._output = r.FireServer
			r.OnClientEvent:Connect(handler)
		end
	end

	routers[t] = route
	return route
end

return this
