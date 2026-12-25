--!strict
--!native

local RunService = game:GetService("RunService")
local Signal = require("@self/Route/Request/GoodSignal")
local Types = require("@self/Route/Request/Typedefs")
local Route = require("@self/Route")
local Global = require("@self/Global")

type Node = {
	middlewares: { Types.Middleware },
	children: { [string]: Node },
	route: Route.Route?
}

local isServer = RunService:IsServer()

local function createNode(): Node
	return {
		route = nil,
		middlewares = {},
		children = {}
	}
end

local function splitPath(path: string): { string }
	local segments = {}
	for segment in string.gmatch(path, "[^/]+") do
		table.insert(segments, segment)
	end
	return segments
end

local root, cache = createNode(), {}
local known: {[string]: any} = {} -- Remote routes already made and connected, by path
local this, policy = {}, {
	_threshold = 8 *1024,
	_ratewindow = 60,
	_timeout = 10
} :: Types.Policy

local function invalidate()
	table.clear(cache)
end

local function getNode(path: string): Node
	local current = root
	local segments = splitPath(path)

	if #segments == 0 then
		if not current.children[""] then
			current.children[""] = createNode()
		end
		return current.children[""]
	end

	for _, segment in segments do
		if not current.children[segment] then
			current.children[segment] = createNode()
		end
		current = current.children[segment]
	end
	return current
end

local onPlayerFlagged = Signal.new() :: Types.Signal
this.OnPlayerFlagged = onPlayerFlagged

local onCircuitChanged = Signal.new() :: Types.Signal
this.OnCircuitChanged = onCircuitChanged

local onCircuitFailure = Signal.new() :: Types.Signal
this.OnCircuitFailure = onCircuitFailure

local initializing = true
function this.setPolicy(conf: string, value: any)
	if not initializing then 
		error("Cannot configure policies after initialization.") 
	end
	
	policy[`_{conf}`] = value
	return this
end

function this.mocking()
	task.defer(Route.init, policy)
end

function this.use(path: string, func: Types.MidFunction, options: Types.MidOptions?)
	if not initializing then 
		error("Cannot add Middlewares after initialization.") 
	end

	local node = if path == "*" then root else getNode(path)
	table.insert(node.middlewares, Route.middleware(func, options))
end

function this.getRoute(path: string)
	if isServer then
		local route = getNode(path).route
		if route then return route end

		error(`Path {path} does not yet contain a route`)
	end

	return this.addRoute(path)
end

function this.addRoute(path: string, t: Types.RouteType?)
	local global = Global.is(t)
	local route = known[path]
	if route and not global then return route end -- Its events are connected once, however many times it is asked for
	initializing = false

	local node = getNode(path)
	if global then -- Server-to-server (Router/Global): same path tree and middlewares, no remotes
		local route = Global.new(path, t :: string, function()
			return this.matchRoute(path) or {}
		end)
		invalidate()
		node.route = route :: any
		this.matchRoute(path)
		return route :: any
	end
	Route.init(policy)

	local route = Route.new(path, t, function()
		local pipeline = this.matchRoute(path)
		return pipeline or {}
	end)

	invalidate()
	route.OnPlayerFlagged:Connect(function(...)
		onPlayerFlagged:Fire(...)
	end)
	
	route.OnCircuitChanged:Connect(function(...)
		onCircuitChanged:Fire(...)
	end)
	
	route.OnCircuitFailure:Connect(function(...)
		onCircuitFailure:Fire(...)
	end)

	known[path] = route
	node.route = route
	this.matchRoute(path)

	return route
end

function this.matchRoute(path: string): { Types.Middleware }?
	if cache[path] then return cache[path]  end

	local segments = splitPath(path)
	local pipeline: { Types.Middleware } = {}

	local function appendMiddlewares(targetNode: Node)
		for _, mw in targetNode.middlewares do
			table.insert(pipeline, mw)
		end
	end

	appendMiddlewares(root)
	if #segments == 0 then
		local emptyNode = root.children[""]
		if emptyNode then
			appendMiddlewares(emptyNode)
		end
		cache[path] = pipeline
		return pipeline
	end

	local current = root
	for _, segment in segments do
		local wcNode = current.children["*"]
		if wcNode then
			appendMiddlewares(wcNode)
		end

		current = current.children[segment]
		if not current then
			return nil
		end

		appendMiddlewares(current)
	end

	cache[path] = pipeline
	return pipeline
end

return this