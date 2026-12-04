--[[
	Friends.lua  -  Elite Client friends / allies API  (API only, no UI)

	Load it from any script (every load returns the SAME shared instance):
		local Friends = loadstring(game:HttpGet("https://YOUR_HOST/Friends.lua"))()

	-- Targeting modules --------------------------------------------------
		if Friends.isFriend(plr) then continue end        -- never target allies
		local enemies = Friends.filterTargets()           -- all online enemies

	-- ESP modules --------------------------------------------------------
		local color = Friends.getColor(plr)               -- friend / enemy color (nil for self)

	-- Reacting to changes --------------------------------------------------
		local conn = Friends.onChanged(function(event, entry, extra) ... end)
		conn:Disconnect()
		Events: "Added" | "Removed" | "Online" | "Offline"   (entry = friend entry)
		        "PlayerJoined" | "PlayerLeft"                (extra = Player)
		        "Settings"                                   (extra = {key=, value=})

	Targets accepted by every function below:
		Player | character Model | UserId (number / numeric string) | username / display name
	Check functions (isFriend, isEnemy, ...) never yield. add() only yields when you
	pass a UserId / name of someone who is NOT in the current server.

	Friends are stored by UserId and saved to  EliteClient/friends.json
]]

local Players = game:GetService("Players")
local HttpService = game:GetService("HttpService")

-- one shared instance per executor session
local genv = (getgenv and getgenv()) or _G
if genv.__EliteFriends then
	return genv.__EliteFriends
end

local LocalPlayer = Players.LocalPlayer

local Friends = { Version = "1.0.0" }

----------------------------------------------------------------------
-- State
----------------------------------------------------------------------
local entries = {}   -- [userId] = { UserId, Name, DisplayName, AddedAt }
local present = {}   -- [userId] = Player   (everyone currently in the server)
local listeners = {} -- array of callbacks
local connections = {}

local settings = {
	autoTeam = false, -- treat same-team players as friends
	friendColor = Color3.fromRGB(0, 255, 127),
	enemyColor = Color3.fromRGB(255, 60, 60),
}

local savePath = "EliteClient/friends.json"
local saveEnabled = true
local savePending = false

----------------------------------------------------------------------
-- Helpers
----------------------------------------------------------------------
local function emit(event, entry, extra)
	for _, cb in ipairs(table.clone(listeners)) do
		task.spawn(cb, event, entry, extra)
	end
end

local function c3ToTable(c)
	return {
		math.floor(c.R * 255 + 0.5),
		math.floor(c.G * 255 + 0.5),
		math.floor(c.B * 255 + 0.5),
	}
end

local function tableToC3(t, default)
	if type(t) == "table" and type(t[1]) == "number" and type(t[2]) == "number" and type(t[3]) == "number" then
		return Color3.fromRGB(t[1], t[2], t[3])
	end
	return default
end

local function view(e)
	local plr = present[e.UserId]
	return {
		UserId = e.UserId,
		Name = e.Name,
		DisplayName = e.DisplayName,
		AddedAt = e.AddedAt,
		Online = plr ~= nil,
		Player = plr,
	}
end

local function sameTeam(plr)
	if not plr or plr == LocalPlayer then
		return false
	end
	local mine = LocalPlayer.Team
	return mine ~= nil and plr.Team == mine
end

----------------------------------------------------------------------
-- Persistence
----------------------------------------------------------------------
local function canFile()
	return typeof(writefile) == "function" and typeof(readfile) == "function" and typeof(isfile) == "function"
end

local function writeSave()
	if not saveEnabled or not canFile() then
		return false
	end

	local list = {}
	for _, e in pairs(entries) do
		list[#list + 1] = {
			UserId = e.UserId,
			Name = e.Name,
			DisplayName = e.DisplayName,
			AddedAt = e.AddedAt,
		}
	end

	local data = {
		Version = 1,
		Friends = list,
		AutoTeam = settings.autoTeam,
		FriendColor = c3ToTable(settings.friendColor),
		EnemyColor = c3ToTable(settings.enemyColor),
	}

	local ok = pcall(function()
		if typeof(isfolder) == "function" and typeof(makefolder) == "function" then
			local folder = savePath:match("^(.*)/[^/]+$")
			if folder and not isfolder(folder) then
				makefolder(folder)
			end
		end
		writefile(savePath, HttpService:JSONEncode(data))
	end)
	return ok
end

local function scheduleSave()
	if savePending then
		return
	end
	savePending = true
	task.delay(0.5, function()
		savePending = false
		writeSave()
	end)
end

local function readSave()
	if not canFile() then
		return
	end

	local ok, data = pcall(function()
		if not isfile(savePath) then
			return nil
		end
		return HttpService:JSONDecode(readfile(savePath))
	end)
	if not ok or type(data) ~= "table" then
		return
	end

	for _, f in ipairs(type(data.Friends) == "table" and data.Friends or {}) do
		if type(f) == "table" and type(f.UserId) == "number" and f.UserId ~= LocalPlayer.UserId then
			entries[f.UserId] = {
				UserId = f.UserId,
				Name = tostring(f.Name or f.UserId),
				DisplayName = tostring(f.DisplayName or f.Name or f.UserId),
				AddedAt = tonumber(f.AddedAt) or os.time(),
			}
		end
	end

	if type(data.AutoTeam) == "boolean" then
		settings.autoTeam = data.AutoTeam
	end
	settings.friendColor = tableToC3(data.FriendColor, settings.friendColor)
	settings.enemyColor = tableToC3(data.EnemyColor, settings.enemyColor)
end

----------------------------------------------------------------------
-- Target resolution
----------------------------------------------------------------------
-- returns userId, Player? (Player only if currently in the server)
local function resolve(target, allowYield)
	local kind = typeof(target)

	if kind == "Instance" then
		if target:IsA("Player") then
			return target.UserId, target
		elseif target:IsA("Model") then
			local plr = Players:GetPlayerFromCharacter(target)
			if plr then
				return plr.UserId, plr
			end
		end
		return nil
	end

	if kind == "number" then
		return target, present[target]
	end

	if kind == "string" then
		target = (target:gsub("^@", ""))
		local id = tonumber(target)
		if id then
			return id, present[id]
		end

		local lower = target:lower()
		for uid, plr in pairs(present) do
			if plr.Name:lower() == lower or plr.DisplayName:lower() == lower then
				return uid, plr
			end
		end
		for uid, e in pairs(entries) do
			if e.Name:lower() == lower or e.DisplayName:lower() == lower then
				return uid, present[uid]
			end
		end
		if allowYield then
			local ok, uid = pcall(Players.GetUserIdFromNameAsync, Players, target)
			if ok and uid then
				return uid, present[uid]
			end
		end
	end

	return nil
end

-- "self" | "friend" | "team" | "enemy" | "unknown"
local function classify(target)
	local uid, plr = resolve(target, false)
	if not uid then
		return "unknown"
	end
	if uid == LocalPlayer.UserId then
		return "self"
	end
	if entries[uid] then
		return "friend"
	end
	if plr and sameTeam(plr) then
		return "team"
	end
	return "enemy"
end

local function relationIsFriendly(rel)
	return rel == "friend" or (rel == "team" and settings.autoTeam)
end

----------------------------------------------------------------------
-- Public API: list management
----------------------------------------------------------------------
-- returns ok:boolean, entry|reason:string
function Friends.add(target)
	local uid, plr = resolve(target, true)
	if not uid then
		return false, "could not resolve user"
	end
	if uid == LocalPlayer.UserId then
		return false, "cannot add yourself"
	end
	if entries[uid] then
		return false, "already a friend"
	end

	local name, display
	if plr then
		name, display = plr.Name, plr.DisplayName
	else
		local ok, n = pcall(Players.GetNameFromUserIdAsync, Players, uid)
		if not ok or not n then
			return false, "invalid user"
		end
		name, display = n, n
	end

	if entries[uid] then -- added while we yielded
		return false, "already a friend"
	end

	local entry = { UserId = uid, Name = name, DisplayName = display, AddedAt = os.time() }
	entries[uid] = entry

	local v = view(entry)
	emit("Added", v)
	scheduleSave()
	return true, v
end

-- returns ok:boolean, entry|reason:string
function Friends.remove(target)
	local uid = resolve(target, false)
	if not uid or not entries[uid] then
		return false, "not in friend list"
	end

	local entry = entries[uid]
	entries[uid] = nil

	local v = view(entry)
	emit("Removed", v)
	scheduleSave()
	return true, v
end

-- returns true if the target is now a friend
function Friends.toggle(target)
	local uid = resolve(target, true)
	if not uid then
		return false
	end
	if entries[uid] then
		Friends.remove(uid)
		return false
	end
	return (Friends.add(target))
end

function Friends.clear()
	for uid, entry in pairs(table.clone(entries)) do
		entries[uid] = nil
		emit("Removed", view(entry))
	end
	scheduleSave()
end

----------------------------------------------------------------------
-- Public API: queries (non-yielding)
----------------------------------------------------------------------
-- The main check. true for listed friends, and for teammates when auto-team is on.
function Friends.isFriend(target)
	return relationIsFriendly(classify(target))
end

-- true for everyone you are allowed to target (never yourself, never friends)
function Friends.isEnemy(target)
	local rel = classify(target)
	return rel == "enemy" or (rel == "team" and not settings.autoTeam)
end

-- only the explicit list (ignores auto-team)
function Friends.isListed(target)
	local uid = resolve(target, false)
	return uid ~= nil and entries[uid] ~= nil
end

function Friends.isTeammate(target)
	local _, plr = resolve(target, false)
	return plr ~= nil and sameTeam(plr)
end

function Friends.getRelation(target)
	return classify(target)
end

function Friends.getEntry(target)
	local uid = resolve(target, false)
	local e = uid and entries[uid]
	return e and view(e) or nil
end

function Friends.count()
	local n = 0
	for _ in pairs(entries) do
		n += 1
	end
	return n
end

-- sorted by display name; each item has .Online and .Player (if in server)
function Friends.getAll()
	local out = {}
	for _, e in pairs(entries) do
		out[#out + 1] = view(e)
	end
	table.sort(out, function(a, b)
		return a.DisplayName:lower() < b.DisplayName:lower()
	end)
	return out
end

function Friends.getOnlineFriends()
	local out = {}
	for _, v in ipairs(Friends.getAll()) do
		if v.Online then
			out[#out + 1] = v.Player
		end
	end
	return out
end

-- everyone in the server except you
function Friends.getOnlinePlayers()
	local out = {}
	for _, plr in pairs(present) do
		if plr ~= LocalPlayer then
			out[#out + 1] = plr
		end
	end
	return out
end

-- enemies only. Pass your own player list, or omit it to use everyone online.
function Friends.filterTargets(list)
	list = list or Friends.getOnlinePlayers()
	local out = {}
	for _, plr in ipairs(list) do
		if Friends.isEnemy(plr) then
			out[#out + 1] = plr
		end
	end
	return out
end

----------------------------------------------------------------------
-- Public API: colors / settings
----------------------------------------------------------------------
-- friend color, enemy color, or nil for yourself / unresolvable targets
function Friends.getColor(target)
	local rel = classify(target)
	if relationIsFriendly(rel) then
		return settings.friendColor
	end
	if rel == "enemy" or rel == "team" then
		return settings.enemyColor
	end
	return nil
end

function Friends.getColors()
	return settings.friendColor, settings.enemyColor
end

function Friends.setFriendColor(color)
	settings.friendColor = color
	emit("Settings", nil, { key = "friendColor", value = color })
	scheduleSave()
end

function Friends.setEnemyColor(color)
	settings.enemyColor = color
	emit("Settings", nil, { key = "enemyColor", value = color })
	scheduleSave()
end

function Friends.setAutoAddTeam(state)
	settings.autoTeam = state and true or false
	emit("Settings", nil, { key = "autoTeam", value = settings.autoTeam })
	scheduleSave()
end

function Friends.getAutoAddTeam()
	return settings.autoTeam
end

-- Non-yielding avatar image for dropdown icons / paragraph images.
-- If your WindUI build does not accept rbxthumb:// URIs, change it here once.
function Friends.getAvatar(target, size)
	local uid = resolve(target, false)
	if not uid then
		return ""
	end
	size = size or 100
	return string.format("rbxthumb://type=AvatarHeadShot&id=%d&w=%d&h=%d", uid, size, size)
end

----------------------------------------------------------------------
-- Public API: events / persistence control / lifecycle
----------------------------------------------------------------------
function Friends.onChanged(callback)
	table.insert(listeners, callback)
	local handle = {}
	function handle:Disconnect()
		local i = table.find(listeners, callback)
		if i then
			table.remove(listeners, i)
		end
	end
	return handle
end

function Friends.save()
	return writeSave()
end

function Friends.setSaveEnabled(state)
	saveEnabled = state and true or false
end

function Friends.setSavePath(path)
	savePath = path
	scheduleSave()
end

-- Disconnects everything and unregisters the shared instance
-- (call before re-executing an edited Friends.lua).
function Friends.destroy()
	for _, c in ipairs(connections) do
		c:Disconnect()
	end
	table.clear(connections)
	table.clear(listeners)
	if genv.__EliteFriends == Friends then
		genv.__EliteFriends = nil
	end
end

----------------------------------------------------------------------
-- Init
----------------------------------------------------------------------
readSave()

for _, plr in ipairs(Players:GetPlayers()) do
	present[plr.UserId] = plr
	local e = entries[plr.UserId]
	if e then
		e.Name, e.DisplayName = plr.Name, plr.DisplayName
	end
end

table.insert(connections, Players.PlayerAdded:Connect(function(plr)
	present[plr.UserId] = plr
	local e = entries[plr.UserId]
	if e then
		if e.Name ~= plr.Name or e.DisplayName ~= plr.DisplayName then
			e.Name, e.DisplayName = plr.Name, plr.DisplayName
			scheduleSave()
		end
		emit("Online", view(e))
	end
	emit("PlayerJoined", nil, plr)
end))

table.insert(connections, Players.PlayerRemoving:Connect(function(plr)
	present[plr.UserId] = nil
	local e = entries[plr.UserId]
	if e then
		emit("Offline", view(e))
	end
	emit("PlayerLeft", nil, plr)
end))

table.insert(connections, LocalPlayer:GetPropertyChangedSignal("Team"):Connect(function()
	emit("Settings", nil, { key = "team", value = LocalPlayer.Team })
end))

genv.__EliteFriends = Friends
return Friends
