--!strict
--!native

local this, methods = {}, {}

local mt = { __index = methods }
type Proto = {
	Success: boolean,
	Status: number,
	Took: number
}

export type Response = typeof(setmetatable({} :: Proto, mt))
function this.new(startTime: number, req: {[string]: any}, ...: any)
	local status = req.Status or 200
	local succ = (status >= 200 and status < 300) --or status < 100 or status >= 600 -- true
	
	--if typeof(status) == "number" then
	--succ = succ and status >= 200 and status < 300
	--end
	
	local res = setmetatable({
		Took = os.clock() -startTime,
		Status = status,
		Success = succ
		
	} :: Proto, mt)
	
	table.freeze(res)
	return res, ...
end

return this
