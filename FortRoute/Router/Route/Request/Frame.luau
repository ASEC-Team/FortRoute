--!strict
--!native

--[[
	What a call looks like on the wire: one buffer, then the arguments that are not in it.

	Single call:  flags, [route id], [request id], [status], [payload up to the end]
	Batch:        BATCH, then for each call: flags, [route id], [request id], [status], [argument count],
	              [payload length, payload]
	The arguments of a batch follow the buffer, all calls in a row: each call takes as many as its count.

	The payload is the schema data, written by PackIt without its header: both peers run the same build, and the
	route's options say the rest. Counts and lengths are 1 byte under 255, else 255 + 2 bytes, else 255 + 0xFFFF + 4.
	Nothing here is trusted: reading errors on anything out of place.
]]

local this = {}

local ROUTE_ID, REQUEST_ID, STATUS = 1, 2, 4 -- Fields present
local PAYLOAD, COMPRESSED, ARGS = 8, 16, 32
local BATCH = 128 -- Alone in the first byte
local KNOWN = ROUTE_ID +REQUEST_ID +STATUS +PAYLOAD +COMPRESSED

local SHORT, MID = 255, 0xFFFF
local MISSING = 255
local band, btest = bit32.band, bit32.btest

export type Call = {
	route: number?,
	request: number?,
	status: number?,
	compressed: boolean,

	b: buffer?, -- Where the payload is, nil without one
	start: number,
	stop: number,
	args: number -- Batches only
}

-- [[ Numbers ]]
local function sizeOf(value: number): number
	return if value < SHORT then 1 elseif value < MID then 3 else 7
end

local function putNumber(b: buffer, offset: number, value: number): number
	if value < SHORT then
		buffer.writeu8(b, offset, value)
		return offset +1
	end

	buffer.writeu8(b, offset, SHORT)
	if value < MID then
		buffer.writeu16(b, offset +1, value)
		return offset +3
	end
	buffer.writeu16(b, offset +1, MID)
	buffer.writeu32(b, offset +3, value)
	return offset +7
end

local function getNumber(b: buffer, offset: number): (number, number)
	local value = buffer.readu8(b, offset)
	if value < SHORT then return value, offset +1 end
	value = buffer.readu16(b, offset +1)
	if value < MID then return value, offset +3 end
	return buffer.readu32(b, offset +3), offset +7
end

-- [[ Single call ]]
-- Bytes before the payload
function this.headSize(route: number?, request: number?, status: number?): number
	return 1 +(if route then 1 else 0) +(if request then 2 else 0) +(if status then 2 else 0)
end

-- Fills the first bytes of b, sized with headSize
function this.writeHead(b: buffer, route: number?, request: number?, status: number?, payload: boolean, compressed: boolean)
	local flags, offset = 0, 1
	if route then
		flags += ROUTE_ID
		buffer.writeu8(b, offset, route)
		offset += 1
	end
	if request then
		flags += REQUEST_ID
		buffer.writei16(b, offset, request)
		offset += 2
	end
	if status then
		flags += STATUS
		buffer.writeu16(b, offset, status)
	end
	if payload then flags += PAYLOAD end
	if compressed then flags += COMPRESSED end
	buffer.writeu8(b, 0, flags)
end

local function readHead(b: buffer, offset: number, flags: number): (Call, number)
	offset += 1
	local call: Call = {
		compressed = btest(flags, COMPRESSED), start = 0, stop = 0, args = 0,
		route = nil, request = nil, status = nil, b = nil
	}

	if btest(flags, ROUTE_ID) then
		call.route = buffer.readu8(b, offset)
		offset += 1
	end
	if btest(flags, REQUEST_ID) then
		local id = buffer.readi16(b, offset)
		if id == 0 or id == -32768 then error("Tampering with header ID.") end
		call.request = id
		offset += 2
	end
	if btest(flags, STATUS) then
		call.status = buffer.readu16(b, offset)
		offset += 2
	end
	if call.compressed and not btest(flags, PAYLOAD) then error("Tampering with header bits.") end
	return call, offset
end

local function read(b: any): Call
	if type(b) ~= "buffer" then error("Tampering with header type.") end
	local len = buffer.len(b)
	if len < 1 then error("Tampering with buffer length, missing header.") end

	local flags = buffer.readu8(b, 0)
	if band(flags, KNOWN) ~= flags then error("Tampering with header bits.") end

	local call, offset = readHead(b, 0, flags)
	if btest(flags, PAYLOAD) then
		call.b, call.start, call.stop = b, offset, len
	elseif offset ~= len then
		error("Tampering with buffer length.")
	end
	return call
end

-- nil is a call with nothing to say: no aggregation, no reply, no payload
local EMPTY: Call = table.freeze({ compressed = false, start = 0, stop = 0, args = 0 }) :: any
function this.read(b: buffer?): (boolean, any)
	if b == nil then return true, EMPTY end
	return pcall(read, b)
end

-- [[ Batches ]]
export type Batch = { b: buffer, offset: number, args: {[number]: any}, n: number, size: number, calls: number }

function this.newBatch(): Batch
	local b = buffer.create(256)
	buffer.writeu8(b, 0, BATCH)
	return { b = b, offset = 1, args = {}, n = 0, size = 1, calls = 0 }
end

function this.isBatch(b: any): boolean
	return type(b) == "buffer" and buffer.len(b) > 0 and buffer.readu8(b, 0) == BATCH
end

-- Bytes a call adds, without its arguments. head: headSize of frame
function this.recordSize(frame: buffer, head: number, n: number): number
	local len = buffer.len(frame) -head
	return head +(if n > 0 then sizeOf(n) else 0)
		+(if btest(buffer.readu8(frame, 0), PAYLOAD) then sizeOf(len) +len else 0)
end

local function room(batch: Batch, size: number): buffer
	local need = batch.offset +size
	if need <= buffer.len(batch.b) then return batch.b end

	local b = buffer.create(math.max(buffer.len(batch.b) *2, need))
	buffer.copy(b, 0, batch.b, 0, batch.offset)
	batch.b = b
	return b
end

-- frame: the call written as a single one. record: its recordSize. size: what it counts for, arguments included
function this.push(batch: Batch, frame: buffer, head: number, record: number, size: number, n: number, ...: any)
	local b = room(batch, record)
	local offset, len = batch.offset, buffer.len(frame) -head

	buffer.copy(b, offset, frame, 0, head)
	if n > 0 then buffer.writeu8(b, offset, buffer.readu8(frame, 0) +ARGS) end
	offset += head

	if n > 0 then
		offset = putNumber(b, offset, n)
		for i = 1, n do batch.args[batch.n +i] = (select(i, ...)) end
		batch.n += n
	end
	if btest(buffer.readu8(frame, 0), PAYLOAD) then
		offset = putNumber(b, offset, len)
		buffer.copy(b, offset, frame, head, len)
		offset += len
	end

	batch.offset = offset
	batch.size += size
	batch.calls += 1
end

-- Adds every call of another batch
function this.append(batch: Batch, other: Batch)
	local len = other.offset -1
	buffer.copy(room(batch, len), batch.offset, other.b, 1, len)
	for i = 1, other.n do batch.args[batch.n +i] = other.args[i] end

	batch.offset += len
	batch.n += other.n
	batch.size += other.size -1
	batch.calls += other.calls
end

-- The bytes to send, and leaves the batch empty: the arguments are returned to unpack
function this.flush(batch: Batch): (buffer, {[number]: any}, number)
	local out = buffer.create(batch.offset)
	buffer.copy(out, 0, batch.b, 0, batch.offset)

	local args, n = batch.args, batch.n
	batch.offset, batch.size, batch.calls = 1, 1, 0
	batch.args, batch.n = {}, 0
	return out, args, n
end

local function readBatch(b: buffer, n: number): {Call}
	local len = buffer.len(b)
	local calls, offset, used = {}, 1, 0
	if len < 2 then error("Tampering with batch requests.") end

	while offset < len do
		local flags = buffer.readu8(b, offset)
		if band(flags, KNOWN +ARGS) ~= flags then error("Tampering with header bits.") end

		local call: Call
		call, offset = readHead(b, offset, flags)
		if btest(flags, ARGS) then
			call.args, offset = getNumber(b, offset)
			used += call.args
			-- The remote may leave out nils at the end, so a few more than what arrived is fine
			if call.args == 0 or used > n +MISSING then error("Tampering with batch requests.") end
		end
		if btest(flags, PAYLOAD) then
			local size
			size, offset = getNumber(b, offset)
			if offset +size > len then error("Tampering with buffer length.") end
			call.b, call.start, call.stop = b, offset, offset +size
			offset += size
		end
		if offset > len then error("Tampering with buffer length.") end
		table.insert(calls, call)
	end
	return calls
end

-- n: how many arguments came with it
function this.readBatch(b: buffer, n: number): (boolean, any)
	return pcall(readBatch, b, n)
end

return this
