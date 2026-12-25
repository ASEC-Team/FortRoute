--!strict
--!native

--[[
		# FortRoute
		Advanced & Safe Roblox Networking
		
		by richiitalia
		~ Riky47#3355
		
		Version: see FortRoute.VERSION
		(date of the last change).
]]

local RunService = game:GetService("RunService")
local Players = game:GetService("Players")

local Blacklist = require("@self/Router/Route/Request/Blacklist")
local Types = require("@self/Router/Route/Request/Typedefs")
local Router = require("@self/Router")

export type Route = Types.Route
export type Request = Types.Request
export type Response = Types.Response
export type ToServer<T, R = any> = Types.ToServer<T, R>
export type ToClient<T, R = any> = Types.ToClient<T, R>

local isServer = RunService:IsServer()
local this = {}
this.VERSION = "2026.12.25"

this.OnCircuitFailure = Router.OnCircuitFailure :: Types.Signal<Types.FailureData>
this.OnCircuitChanged = Router.OnCircuitChanged :: Types.Signal<Types.CircuitData>
this.OnPlayerFlagged = Router.OnPlayerFlagged :: Types.Signal<Types.FlagData>

function this.autoConnect()
	for _, plr in ipairs(Players:GetPlayers()) do
		this.connect(plr)
	end
	
	Players.PlayerAdded:Connect(this.connect)
	return this
end

function this.replicateStatus()
	Router.setPolicy("statuscodes", true)
	return this
end

function this.aggregate()
	Router.setPolicy("aggregate", true)
	return this
end

function this.mocking()
	Router.setPolicy("mocking", true)
	Router.mocking()
	return this
end

function this.threshold(size: number, depth: number?)
	Router.setPolicy("threshold", math.max(size or 1, 1))
	Router.setPolicy("thresdepth", math.clamp(depth or 32, 1, 150))
	return this
end

function this.ratelimit(rate: number, window: number?)
	if window then Router.setPolicy("ratewindow", math.max(window, 1)) end
	Router.setPolicy("ratelimit", math.max(rate or 1, 1))
	return this
end

function this.timeout(time: number)
	Router.setPolicy("timeout", math.max(time or 0, 0))
	return this
end

function this.circuitBreaker(opt: Types.BreakerOptions?)
	Router.setPolicy("brkuse", true)
	if not opt then return this end
	
	if opt.MaxRouteFailures and opt.MaxUserFailures then
		assert(opt.MaxRouteFailures > opt.MaxUserFailures,
			"When MaxUserFailures is lower than MaxRouteFailures, a single user could be able to trip the system for everybody.")
	end
	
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
	
	Router.setPolicy("brkmaxresettime", opt.MaxResetTimeout)
	Router.setPolicy("brksuccthresh", opt.SuccessThreshold)
	Router.setPolicy("brkadapttime", opt.AdaptiveResetTime)
	Router.setPolicy("brkgmaxfails", opt.MaxRouteFailures)
	Router.setPolicy("brkumaxfails", opt.MaxUserFailures)
	Router.setPolicy("brkresettime", opt.ResetTimeout)
	Router.setPolicy("brkmaxfails", opt.MaxFailures)
	Router.setPolicy("brkgtriprate", opt.TripRate)
	Router.setPolicy("brkwindow", opt.RateWindow)
	return this
end

function this.use(path: string, func: Types.MidFunction, opt: Types.MidOptions?)
	Router.use(path, func, opt)
	return this
end

function this.route(path: string, type: Types.RouteType?): Types.Route
	return if isServer then
		Router.addRoute(path, type) :: any
		else Router.getRoute(path) :: any
end

-- The same route, for the type annotation it is assigned to: no copy, no cost. Configure the route before
--   local Buy: FortRoute.ToServer<BuyData> = FortRoute.typed(FortRoute.route("Shop/Buy"):ServerSchema("Buy"))
function this.typed(route: Types.Route): any
	return route
end

function this.connect(player: Player)
	player:SetAttribute("Connected", true)
	return this
end

function this.blockUserPath(player: Player, path: string)
	Blacklist.blockPath(player, path)
	return this
end

function this.unblockUserPath(player: Player, path: string)
	Blacklist.unblockPath(player, path)
	return this
end

function this.isUserPathBlocked(player: Player, path: string)
	return Blacklist.isBlockedPath(player, path)
end

function this.disconnect(player: Player)
	player:SetAttribute("Connected", false)
	return this
end

function this.isConnected(player: Player)
	return not not player:GetAttribute("Connected")
end

_G.ASEC = _G.ASEC or {}
_G.ASEC.FortRoute = this
return this
