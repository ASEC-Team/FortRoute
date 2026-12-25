--!strict
--!native

local Types = require("./Typedefs")
local this, methods = {}, {}

local Players = game:GetService("Players")

-- Base Timing & Recovery Settings
local DEFAULT_RESET_TIMEOUT = 5         -- Base cooldown in seconds before HALF_OPEN trial
local DEFAULT_MAX_RESET_TIMEOUT = 60    -- Maximum timeout cap when adaptive backoff is enabled
local DEFAULT_SUCCESS_THRESHOLD = 2     -- Consecutive successes in HALF_OPEN required to CLOSE
local DEFAULT_ADAPTIVE_TIMEOUT = true   -- Exponentially scale reset timeout on repeated trips
local DEFAULT_WINDOW_DURATION = 10      -- Rolling window size in seconds for global rate checks
local DEFAULT_GLOBAL_TRIP_RATE = 0.5    -- Minimum 50% failure ratio required to trip global route
local DEFAULT_USER_MAX_FAILURES = 3

local serverCapacity = math.max(1, Players.MaxPlayers > 0 and Players.MaxPlayers or 20)
local DEFAULT_GLOBAL_MAX_FAILURES = math.max(DEFAULT_USER_MAX_FAILURES + 2,
	math.ceil(serverCapacity * 0.20 * DEFAULT_USER_MAX_FAILURES))

local function change(self: Breaker, plr: Player?, prev: string, new: string)
	local signal = self._route.OnCircuitChanged
	if not signal then return end

	signal:Fire({
		Route = self._route._path,
		NewState = new,
		OldState = prev,
		Player = plr, -- nil indicates a GLOBAL route change
	})
end

local function getTimeout(baseTimeout: number, trips: number, maxTimeout: number, isAdaptive: boolean?): number
	if not isAdaptive or trips <= 1 then
		return baseTimeout
	end
	local calculated = baseTimeout * (2 ^ (trips - 1))
	return math.min(calculated, maxTimeout)
end

-- UPDATED: Now handles both global and user window resets
local function checkWindowReset(self: Breaker, uStats: UserStats?, now: number)
	local windowDuration = self._route._brkwindow or
		self._route._policy._brkwindow or DEFAULT_WINDOW_DURATION

	-- Global Window Reset
	if (now - self._lastWindowReset) >= windowDuration then
		self._globalFailures = 0
		self._globalSuccesses = 0
		self._lastWindowReset = now
	end

	if uStats and (now - uStats.lastWindowReset) >= windowDuration then
		if uStats.state == "CLOSED" then
			uStats.failures = 0
			uStats.successes = 0
		end
		uStats.lastWindowReset = now
	end
end

function methods:Allow(plr: Player): boolean
	local self = self :: Breaker
	local now = os.clock()

	local route = self._route
	local policy = route._policy

	local baseTimeout = route._brkresettime or policy._brkresettime or DEFAULT_RESET_TIMEOUT
	local maxTimeout = route._brkmaxresettime or policy._brkmaxresettime or DEFAULT_MAX_RESET_TIMEOUT
	local adaptiveEnabled = if route._brkadapttime ~= nil or policy._brkadapttime ~= nil then
		route._brkadapttime or policy._brkadapttime else DEFAULT_ADAPTIVE_TIMEOUT

	if not route._isobreak then
		if self._state == "OPEN" then
			local currentTimeout = getTimeout(baseTimeout, self._globalTrips, maxTimeout, adaptiveEnabled :: boolean)
			if (now - self._globalLastFail) >= currentTimeout then
				self._state = "HALF_OPEN"
				self._globalSuccesses = 0
				change(self, nil, "OPEN", "HALF_OPEN")
			else
				return false
			end
		end
	end

	local uStats = self._users[plr]
	if uStats and uStats.state == "OPEN" then
		local currentTimeout = getTimeout(baseTimeout, uStats.trips, maxTimeout, adaptiveEnabled :: boolean)
		if (now - uStats.lastFail) >= currentTimeout then
			uStats.state = "HALF_OPEN"
			uStats.successes = 0
			change(self, plr, "OPEN", "HALF_OPEN")
		else
			return false
		end
	end

	return true
end

function methods:Failure(plr: Player)
	local self = self :: Breaker
	local now = os.clock()

	local route = self._route
	local policy = route._policy

	local userMax = route._brkumaxfails or route._brkmaxfails or
		policy._brkumaxfails or policy._brkmaxfails or DEFAULT_USER_MAX_FAILURES

	local globalMax = route._brkgmaxfails or policy
		._brkgmaxfails or DEFAULT_GLOBAL_MAX_FAILURES

	local globalRate = route._brkgtriprate or policy
		._brkgtriprate or DEFAULT_GLOBAL_TRIP_RATE

	local uStats = self._users[plr]
	if not uStats then
		uStats = { failures = 0, successes = 0, lastFail = 0, trips = 0, state = "CLOSED", lastWindowReset = now }
		self._users[plr] = uStats :: any
	end

	checkWindowReset(self, uStats, now)

	if uStats.state == "HALF_OPEN" then
		uStats.state = "OPEN"
		uStats.lastFail = now
		uStats.trips += 1
		uStats.successes = 0
		change(self, plr, "HALF_OPEN", "OPEN")

	elseif uStats.state == "CLOSED" then
		uStats.failures += 1
		if uStats.failures >= userMax then
			uStats.state = "OPEN"
			uStats.lastFail = now
			uStats.trips += 1
			uStats.successes = 0
			change(self, plr, "CLOSED", "OPEN")
		end
	end

	if not self._route._isobreak then
		if self._state == "HALF_OPEN" then
			self._state = "OPEN"
			self._globalLastFail = now
			self._globalTrips += 1
			self._globalSuccesses = 0
			change(self, nil, "HALF_OPEN", "OPEN")

		elseif self._state == "CLOSED" then
			self._globalFailures += 1

			local totalRequests = self._globalFailures + self._globalSuccesses
			local failureRate = self._globalFailures / math.max(1, totalRequests)

			if self._globalFailures >= globalMax and failureRate >= globalRate then
				self._state = "OPEN"
				self._globalLastFail = now
				self._globalTrips += 1
				self._globalSuccesses = 0
				change(self, nil, "CLOSED", "OPEN")
			end
		end
	end
end

function methods:Success(plr: Player)
	local self = self :: Breaker
	local now = os.clock()
	local requiredSuccesses = self._route._brksuccthresh or
		self._route._policy._brksuccthresh or DEFAULT_SUCCESS_THRESHOLD

	local uStats = self._users[plr]
	checkWindowReset(self, uStats, now)

	if uStats then
		if uStats.state == "HALF_OPEN" then
			uStats.successes += 1
			if uStats.successes >= requiredSuccesses then
				uStats.state = "CLOSED"
				uStats.failures = 0
				uStats.trips = 0
				uStats.successes = 0
				change(self, plr, "HALF_OPEN", "CLOSED")
			end
		elseif uStats.state == "CLOSED" then
			uStats.failures = 0
		end
	end

	if not self._route._isobreak then
		if self._state == "HALF_OPEN" then
			self._globalSuccesses += 1

			if self._globalSuccesses >= requiredSuccesses then
				self._state = "CLOSED"
				self._globalFailures = 0
				self._globalTrips = 0
				self._globalSuccesses = 0
				change(self, nil, "HALF_OPEN", "CLOSED")
			end
		elseif self._state == "CLOSED" then
			self._globalSuccesses += 1
		end
	end
end

function methods:CleanupUser(plr: Player)
	self._users[plr] = nil
end

local mt = { __index = methods }

export type UserStats = {
	failures: number,
	successes: number,
	lastFail: number,
	trips: number,
	state: Types.CircuitState,
	lastWindowReset: number
}

export type Proto = {
	_state: Types.CircuitState,
	_route: Types.Route & {[string]: any},
	_globalFailures: number,
	_globalSuccesses: number,
	_globalLastFail: number,
	_globalTrips: number,
	_lastWindowReset: number,
	_users: { [Player]: UserStats },
}

export type Breaker = typeof(setmetatable({} :: Proto, mt))

function this.new(route: Types.Route & {[string]: any})
	local b = setmetatable({
		_route = route,
		_state = "CLOSED",
		_globalFailures = 0,
		_globalSuccesses = 0,
		_globalLastFail = 0,
		_globalTrips = 0,
		_lastWindowReset = os.clock(),
		_users = setmetatable({}, { __mode = "k" }),
	}, mt) :: any
	
	Players.PlayerRemoving:Connect(function(plr)
		b._users[plr] = nil
	end)
	
	return b
end

return this