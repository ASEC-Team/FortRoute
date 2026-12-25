--[[
		Credits To @PysephDEV
		- Optimized by @richiitalia for networker.
		
		Packet Size Counter
		- https://devforum.roblox.com/t/remote-packet-size-counter-accurately-measure-the-amount-of-bytes-for-remotes/2320709/1
]]

--!strict
--!native

local BufferSize = require("@self/BufferSize")

local MAX_DATA_DEPTH = 32

local BASE_REMOTE_OVERHEAD = 9
local REMOTEFUNCTION_OVERHEAD = 2
local CLIENT_TO_SERVER_OVERHEAD = 5

local TYPE_OVERHEAD = 1

-- Byte sizes of different types of values
local Float64 = 8
local Float32 = 4
local Float16 = 2
local Int32 = 4
local Int16 = 2
local Int8 = 1

-- Vector3's are stored as 3 Float32s, which equates to 12 bytes. They have a 1-byte overhead
-- for what's presumably type differentiation, so the informal calculation for datatypes is:
-- num_types*num_bytes_in_type + TYPE_OVERHEAD
-- Example:
-- Vector3: 3 float32s, 1 byte overhead: 3*4 + 1 = 13 bytes
-- The structs of datatypes can be found below:
-- https://dom.rojo.space/binary.html
-- !! It should still be benchmarked to see if the bytes are correctly calculated !!

local COLOR3_BYTES = 3*Float32
local VECTOR3_BYTES = 3*Float32

local TypeByteSizes: {[string]: number} = {
	["nil"] = 0,
	EnumItem = Int32,
	boolean = 1,
	number = Float64,
	UDim = Float32 + Int32,
	UDim2 = 2*(Float32 + Int32),
	Ray = 6*Float32,
	Faces = 6,
	Axes = 6,
	BrickColor = Int32,
	Color3 = COLOR3_BYTES,
	Vector2 = 2*Float32,
	Vector3 = VECTOR3_BYTES,
	-- It's unclear how instances are sent, but in binary-storage format they're stored with
	-- 'Referents', which can be found in the binary-storage documentation above.
	-- Benchmarks also show that they take up 4 bytes, excluding byte overhead.
	Instance = Int32,
	Vector2int16 = 2*Int16,
	Vector3int16 = 3*Int16,
	NumberSequenceKeypoint = 3*Float32,
	ColorSequenceKeypoint = 4*Float32,
	NumberRange = 2*Float32,
	Rect = 2*(2*Float32),
	PhysicalProperties = 5*Float32,
	Color3uint8 = 3*Int8,
}

-- https://dom.rojo.space/binary.html#cframe
local CFrameSpecialCases = {
	[CFrame.Angles(0, 0, 0)] 							= true, 	[CFrame.Angles(0, math.rad(180), math.rad(0))] 				= true,
	[CFrame.Angles(math.rad(90), 0, 0)] 				= true, 	[CFrame.Angles(math.rad(-90), math.rad(-180), math.rad(0))] = true,
	[CFrame.Angles(0, math.rad(180), math.rad(180))] 	= true,		[CFrame.Angles(0, math.rad(0), math.rad(180))] 				= true,
	[CFrame.Angles(math.rad(-90), 0, 0)] 				= true,		[CFrame.Angles(math.rad(90), math.rad(180), math.rad(0))] 	= true,
	[CFrame.Angles(0, math.rad(180), math.rad(90))] 	= true,		[CFrame.Angles(0, math.rad(0), math.rad(-90))] 				= true,
	[CFrame.Angles(0, math.rad(90), math.rad(90))] 		= true,		[CFrame.Angles(0, math.rad(-90), math.rad(-90))]			= true,
	[CFrame.Angles(0, 0, math.rad(90))] 				= true,		[CFrame.Angles(0, math.rad(-180), math.rad(-90))] 			= true,
	[CFrame.Angles(0, math.rad(-90), math.rad(90))] 	= true,		[CFrame.Angles(0, math.rad(90), math.rad(-90))] 			= true,
	[CFrame.Angles(math.rad(-90), math.rad(-90), 0)] 	= true,		[CFrame.Angles(math.rad(90), math.rad(90), 0)] 				= true,
	[CFrame.Angles(0, math.rad(-90), 0)] 				= true,		[CFrame.Angles(0, math.rad(90), 0)] 						= true,
	[CFrame.Angles(math.rad(90), math.rad(-90), 0)] 	= true,		[CFrame.Angles(math.rad(-90), math.rad(90), 0)] 			= true,
	[CFrame.Angles(0, math.rad(90), math.rad(180))] 	= true,		[CFrame.Angles(0, math.rad(-90), math.rad(180))] 			= true,
}

-- https://en.wikipedia.org/wiki/Variable-length_quantity
local function GetVLQSize(InitialSize: number, Length: number)
	return math.max(math.ceil(math.log(Length + InitialSize, 128)), InitialSize)
end

-- The floats a value carries, to find nan and inf. Numbers and CFrames are handled apart
local Floats: {[string]: (value: any) -> ...number} = {
	Vector3 = function(v) return v.X, v.Y, v.Z end,
	Vector2 = function(v) return v.X, v.Y end,
	UDim = function(v) return v.Scale end,
	UDim2 = function(v) return v.X.Scale, v.Y.Scale end,
	Color3 = function(v) return v.R, v.G, v.B end,
	NumberRange = function(v) return v.Min, v.Max end,
	Rect = function(v) return v.Min.X, v.Min.Y, v.Max.X, v.Max.Y end,
	NumberSequenceKeypoint = function(v) return v.Time, v.Value, v.Envelope end,
	ColorSequenceKeypoint = function(v) return v.Time, v.Value.R, v.Value.G, v.Value.B end,
	Ray = function(v)
		local o, d = v.Origin, v.Direction
		return o.X, o.Y, o.Z, d.X, d.Y, d.Z
	end
}

type Walk = {
	Threshold: number,
	MaxDepth: number,
	Total: number,
	Seen: {[any]: boolean}?,
	
	Over: boolean, -- Past MaxDepth, which counts without a Threshold too (math.huge)
	Sizeless: boolean, -- No Threshold: buffers are not compressed to know their size
	Safe: boolean, -- Whether to look for nan and inf
	AllowNaN: boolean?,
	AllowInf: boolean?,
	Unsafe: boolean
}

local function checkFloats(Infos: Walk, ...: number)
	for i = 1, select("#", ...) do
		local v = select(i, ...)
		if v -v == 0 then continue end -- Finite
		if v ~= v then
			if not Infos.AllowNaN then Infos.Unsafe = true end
		elseif not Infos.AllowInf then
			Infos.Unsafe = true
		end
	end
end

-- Adds the size of Data to Infos.Total. Stops as soon as it is over the limits: Total is then math.huge, or over Threshold
local function visit(Data: any, Infos: Walk, Depth: number)
	if Infos.Over or Infos.Total > Infos.Threshold or Depth > Infos.MaxDepth then
		Infos.Total = math.huge
		Infos.Over = true
		return
	end
	
	local DataType = typeof(Data)
	local size = TypeByteSizes[DataType]
	if size then
		Infos.Total += size
		if Infos.Safe then
			if DataType == "number" then
				if Data -Data ~= 0 then checkFloats(Infos, Data) end
			else
				local floats = Floats[DataType]
				if floats then checkFloats(Infos, floats(Data)) end
			end
		end
		
	elseif DataType == "string" then
		-- https://data-oriented-house.github.io/Squash/docs/binary/#strings
		Infos.Total += GetVLQSize(1, #Data) +#Data
		
	elseif DataType == "buffer" then
		Infos.Total += if Infos.Sizeless then buffer.len(Data) else (BufferSize.Measure(Data))
		
	elseif DataType == "table" then
		local Seen = Infos.Seen or {}
		Infos.Seen = Seen
		if Seen[Data] then return end
		Seen[Data] = true

		local NumKeys = 1
		local IsArray = Data[1] ~= nil
		for Key, Value in next, Data do
			NumKeys += 1

			if not IsArray then
				visit(Key, Infos, Depth +1)
				if Infos.Over or Infos.Total > Infos.Threshold then return end
				Infos.Total += TYPE_OVERHEAD
			elseif Infos.Safe and type(Key) == "number" and Key -Key ~= 0 then
				checkFloats(Infos, Key)
			end
			
			visit(Value, Infos, Depth +1)
			if Infos.Over or Infos.Total > Infos.Threshold then return end
			Infos.Total += TYPE_OVERHEAD
		end
		Infos.Total += GetVLQSize(1, NumKeys)
		
	elseif DataType == "CFrame" then
		-- Axis-aligned CFrames skip sending rotation and are encoded as only 13 bytes. The others take 6 more, for the
		-- quaternion: I'm assuming they send x,y,z and reconstruct w from `x*x + y*y + z*z + w*w = 1`.
		local Rotation = Data.Rotation
		local extra = 3 *Float16
		for SpecialCase in next, CFrameSpecialCases do
			if SpecialCase == Rotation then
				extra = 0
				break
			end
		end
		
		Infos.Total += 1 +VECTOR3_BYTES +extra
		if Infos.Safe then checkFloats(Infos, Data:GetComponents()) end
		
	elseif DataType == "NumberSequence" or DataType == "ColorSequence" then
		Infos.Total += 4
		for _, Keypoint in next, Data.Keypoints do
			visit(Keypoint, Infos, Depth +1)
			if Infos.Over or Infos.Total > Infos.Threshold then return end
		end
	else
		warn("[PacketSizeCounter]: Unsupported data type: " .. DataType)
	end
end

--- @class PacketSizeCounter
--- The main class for calculating the size of packets.
local PacketSizeCounter = {}

--- @prop BaseRemoteOverhead number
--- @within PacketSizeCounter
--- @readonly
--- The byte overhead of a remote event, in bytes.
PacketSizeCounter.BaseRemoteOverhead = BASE_REMOTE_OVERHEAD


--- @prop RemoteFunctionOverhead number
--- @within PacketSizeCounter
--- @readonly
--- The additional byte overhead of a remote function, in bytes.
PacketSizeCounter.RemoteFunctionOverhead = REMOTEFUNCTION_OVERHEAD


--- @prop ClientToServerOverhead number
--- @within PacketSizeCounter
--- @readonly
--- The additional byte overhead of a client-to-server remote, in bytes.
PacketSizeCounter.ClientToServerOverhead = CLIENT_TO_SERVER_OVERHEAD


--- @prop TypeOverhead number
--- @within PacketSizeCounter
--- @readonly
--- The byte overhead of a type, in bytes.
PacketSizeCounter.TypeOverhead = TYPE_OVERHEAD

--- Measures the arguments of a call from First on, without what the remote adds, and looks for nan and inf on the way.
--- Returns whether they are over the limits, and whether a value is not allowed. Once over, the rest is not looked at.
function PacketSizeCounter.Check(Threshold: number, MaxDepth: number?, AllowNaN: boolean?, AllowInf: boolean?, First: number, ...: any): (boolean, boolean)
	local n = select("#", ...)
	if n < First then return Threshold < 0, false end
	
	local Infos: Walk = {
		MaxDepth = MaxDepth or MAX_DATA_DEPTH,
		Safe = not (AllowNaN and AllowInf),
		Sizeless = Threshold == math.huge,
		Threshold = Threshold,
		AllowNaN = AllowNaN,
		AllowInf = AllowInf,
		Unsafe = false,
		Over = false,
		Total = 0
	}
	
	for i = First, n do -- Up to n: nils in the middle do not hide what comes after
		local Data = select(i, ...)
		if Data == nil then continue end
		Infos.Total += TYPE_OVERHEAD
		visit(Data, Infos, 0)
		if Infos.Over or Infos.Total > Threshold then return true, Infos.Unsafe end
	end
	return Infos.Total > Threshold, Infos.Unsafe
end

--- Returns the byte size of a single data object type. Supports most types.
function PacketSizeCounter.GetDataByteSize(Data: any, Threshold: number?, MaxDepth: number?): number
	local Infos: Walk = {
		Threshold = Threshold or math.huge,
		MaxDepth = MaxDepth or math.huge,
		Total = TYPE_OVERHEAD,
		Sizeless = false,
		Unsafe = false,
		Over = false,
		Safe = false
	}
	visit(Data, Infos, 0)
	return Infos.Total
end

PacketSizeCounter.GetVLQSize = GetVLQSize

table.freeze(PacketSizeCounter)
return PacketSizeCounter