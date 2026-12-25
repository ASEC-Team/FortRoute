local Players = game:GetService("Players")
local this, blacklist = {}, {}

local function normalize(path: string)
	if string.sub(path, -1) == "/" then
		return string.sub(path, 1, #path - 1)
	end
	return path
end

local function isSubpath(path: string, basePath: string): boolean
	if path == basePath then return true end
	local prefix = basePath .. "/"

	if string.sub(path, 1, #prefix) == prefix then
		return true
	end
	return false
end

function this.blockPath(player: Player, path: string)
	local list = blacklist[player] or {}
	blacklist[player] = list

	local norm = normalize(path)
	if table.find(list, norm) then return end
	table.insert(list, norm)
end

function this.unblockPath(player: Player, path: string)
	local list = blacklist[player]
	if not list then return end

	local idx = table.find(list, normalize(path))
	if not idx then return end
	table.remove(list, idx)
end

function this.unblockAll(player: Player)
	blacklist[player] = nil
end

function this.isBlockedPath(player: Player, path: string)
	local list = blacklist[player]
	if not list then return false end
	local norm = normalize(path)

	for _, p in ipairs(list) do
		if isSubpath(norm, p) then
			return true
		end
	end

	return false
end

Players.PlayerRemoving:Connect(this.unblockAll)

return this
