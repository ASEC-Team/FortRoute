--!strict
--!native

local Types = require("./Typedefs")
local this, methods = {}, {}

-- Server-side slack for timing guards: the client spaces calls at send time,
-- the server measures at arrival, so network jitter can bunch legit calls.
local MIN_TOLERANCE = .05
local MAX_TOLERANCE = .25

local function tolerance(player: Player?): number
	if not player then return 0 end -- Client side: enforce exactly
	local ok, ping = pcall(player.GetNetworkPing, player) -- Cached, non-yielding
	return math.clamp(if ok then ping else 0, MIN_TOLERANCE, MAX_TOLERANCE)
end

function methods:Allow(): (boolean, string?)
	local self = self :: Bucket
	if self._busy then return false, "Debounced" end
	
	local cooldown = self._policy._cooldown
	local ratelimit = self._policy._ratelimit
	local now = os.clock()
	
	local slack = if (cooldown and cooldown > 0) or (ratelimit and ratelimit > 0)
		then tolerance(self._player) else 0
	
	if cooldown and cooldown > 0 then
		if now -self._lastcall < cooldown -slack then
			if self._policy._spammode then
				self._lastcall = now
			end
			
			return false, "Cooldown"
		end
	end
	
	if ratelimit and ratelimit > 0 then
		local window: number = self._policy._ratewindow or 60	
		local windowStart = now -window +slack
		local validIndex = #self._timestamps +1 -- None inside the window: all expired (was 1, which pruned none)

		for i, timestamp in self._timestamps do
			if timestamp > windowStart then
				validIndex = i
				break
			end
		end

		if validIndex > 1 then
			local records = #self._timestamps
			table.move(self._timestamps, validIndex, records, 1)
			
			for i = records -validIndex +2, records do
				self._timestamps[i] = nil
			end
		end

		if #self._timestamps >= ratelimit then
			return false, "RateLimited"
		end
		
		table.insert(self._timestamps, now)
	end
	
	self._lastcall = now
	return true, nil
end

function methods:CountAllow()
	local self = self :: Bucket
	
	local c = self._policy._count
	if not c then return true end
	
	if self._callcount >= c then
		return false
	end
	
	self._callcount += 1
	return true
end

function methods:Lock()
	self._busy = true
end

function methods:Unlock()
	self._busy = false
end

local mt = { __index = methods }
export type Proto = {
	_policy: Types.Policy,
	_player: Player?,
	_timestamps: {number},
	_callcount: number,
	_lastcall: number,
	_busy: boolean
}

export type Bucket = typeof(setmetatable({} :: Proto, mt))

-- player: only passed on the server, enables jitter tolerance
function this.new(policy: Types.Policy, player: Player?)
	return setmetatable({
		_timestamps = {},
		_policy = policy,
		_player = player,
		_callcount = 0,
		_lastcall = 0,
		_busy = false
		
	}, mt) :: any
end

return this
