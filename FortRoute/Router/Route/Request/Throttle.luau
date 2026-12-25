--!strict
--!native

--[[
	What Route:ThrottleCall() has still to send, one queue per subject. The first call opens a window of `time`,
	when it closes everything in the queue leaves, in order.

	- Whole data: the newest call replaces the ones it makes useless, those for the same players.
	- Patches (schema:Patch()): put together field by field, or the fields of the calls in between would be lost.
	  Only with the same players and the same other arguments: these may say what is being patched.
	- A patch refused by the client's own limits is kept and tried again later: no other call will repeat its fields.
]]

local RunService = game:GetService("RunService")
local Request = require("./")

local isServer = RunService:IsServer()
local this = {}

local RETRY_MAX = 1 -- Seconds between two tries of a refused patch, at most, unless the window is longer

-- Refused for now: 409 busy, 429 rate limit, cooldown, debounce, not connected yet. The others would be refused again
local LATER = { [409] = true, [429] = true }

type Entry = {
	target: any, -- nil on clients
	extras: {[number]: any, n: number},
	schema: any?, -- Of patches only
	data: any
}

type Queue = {
	entries: {Entry},
	time: number,
	open: boolean, -- Whether its window is running
	tries: number
}

local function has(target: any, player: Player): boolean
	if target == true or target == player then return true end
	return typeof(target) == "table" and table.find(target, player) ~= nil
end

-- Whether everyone in b is in a too
local function covers(a: any, b: any): boolean
	if a == b or a == true then return true end
	if b == true then return false end
	if typeof(b) ~= "table" then return has(a, b) end
	for _, player in b do
		if not has(a, player) then return false end
	end
	return true
end

local function overlaps(a: any, b: any): boolean
	if a == b or a == true or b == true then return true end
	if typeof(b) ~= "table" then return has(a, b) end
	for _, player in b do
		if has(a, player) then return true end
	end
	return false
end

local function sameExtras(a: Entry, b: Entry): boolean
	if a.extras.n ~= b.extras.n then return false end
	for i = 1, a.extras.n do
		if a.extras[i] ~= b.extras[i] then return false end
	end
	return true
end

local function sharesField(a: any, b: any): boolean
	for key in a do
		if b[key] ~= nil then return true end
	end
	return false
end

-- The patch waiting that this one can be added to. Never past one with the same field for some of the same players:
-- the newer value would arrive first
local function match(entries: {Entry}, new: Entry): number?
	for i = #entries, 1, -1 do
		local old = entries[i]
		if not sameExtras(old, new) then continue end
		if covers(old.target, new.target) and covers(new.target, old.target) then return i end
		if overlaps(old.target, new.target) and sharesField(old.data, new.data) then return nil end
	end
	return nil
end

local function add(entries: {Entry}, new: Entry)
	if new.schema then
		local i = match(entries, new)
		if not i then table.insert(entries, new) return end
		entries[i].data = new.schema:Apply(entries[i].data, new.data)
		return
	end
	
	for i = #entries, 1, -1 do
		if covers(new.target, entries[i].target) then table.remove(entries, i) end
	end
	table.insert(entries, new)
end

-- Newer calls may have come while it was being refused: their fields win
local function putBack(entries: {Entry}, old: Entry, at: number): number
	local i = match(entries, old)
	if not i then
		table.insert(entries, math.min(at, #entries +1), old)
		return at +1
	end
	entries[i].data = (old.schema :: any):Apply(old.data, entries[i].data)
	return at
end

local function queueOf(route: any, subject: string, time: number): Queue
	local queue = route._throttled[subject]
	if not queue then
		queue = { entries = {}, open = false, time = time, tries = 0 }
		route._throttled[subject] = queue
	end
	return queue
end

-- The status of a patch the client refused, nil when it left
local function dispatch(route: any, entry: Entry, call: (...any) -> ...any): number?
	local extras = entry.extras
	if isServer then
		if entry.schema then
			call(route, entry.target, entry.data, table.unpack(extras, 1, extras.n))
		else
			call(route, entry.target, table.unpack(extras, 1, extras.n))
		end
	elseif entry.schema then
		return Request.clientTry(route, entry.data, table.unpack(extras, 1, extras.n))
	else
		call(route, table.unpack(extras, 1, extras.n))
	end
	return nil
end

local function open(route: any, subject: string, queue: Queue, time: number, call: (...any) -> ...any)
	queue.open = true
	task.delay(time, function()
		route._throttled[subject] = nil
		local at = 1
		
		-- A thread each: one that waits or fails does not stop the others
		for _, entry in queue.entries do
			task.spawn(function()
				local status = dispatch(route, entry, call)
				if not status or not LATER[status] then return end
				
				local next = queueOf(route, subject, queue.time)
				at = putBack(next.entries, entry, at)
				next.tries = math.max(next.tries, queue.tries +1)
				
				-- Each try would make this cooldown start again: it leaves with the next call
				if next.open or route._cooldown and route._spammode then return end
				open(route, subject, next, math.max(next.time, math.min(next.time *2 ^next.tries, RETRY_MAX)), call)
			end)
		end
	end)
end

local function push(route: any, subject: string, time: number, call: (...any) -> ...any, target: any, ...: any)
	local schema = Request.patchOf(route, ...)
	local new: Entry
	if schema then
		-- A copy: the caller may empty its own right after. Unknown fields fail here, before touching what is waiting
		new = { target = target, schema = schema, data = schema:Apply({}, (...)), extras = table.pack(select(2, ...)) }
	else
		new = { target = target, schema = nil, data = nil, extras = table.pack(...) }
	end
	if typeof(target) == "table" then new.target = table.clone(target) end
	
	local queue = queueOf(route, subject, time)
	queue.time = time
	add(queue.entries, new)
	if not queue.open then open(route, subject, queue, time, call) end
end

-- call: Route.Call, the rest is what it takes: on the server, who to call comes first
function this.call(route: any, subject: string, time: number, call: (...any) -> ...any, ...: any)
	if isServer then return push(route, subject, time, call, ...) end
	push(route, subject, time, call, nil, ...)
end

return this
