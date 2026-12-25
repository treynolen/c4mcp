-- Voice scenes (Control4's Alexa Voice Scene driver, voice-scene.c4z)
-- The owner creates voice scenes in that driver and hangs programming on each
-- one's Turn On / Turn Off event. Alexa's commands reach it as a UIRequest
-- "ProcessAlexaRequest", which C4:SendUIRequest can send too, so the same scenes
-- and programming can run without Alexa. Worked out on a real controller with
-- driver version 194; it is not documented by Control4 and could change, so the
-- driver's reply is checked and anything unexpected is reported as a failure.
--
-- Programming can do anything (unlock, open, disarm) and Write Control can't see
-- inside it, so a scene can only be used after the owner allows it in Composer.
-- The driver's saved data also holds Amazon tokens and voice PINs: only the scene
-- names and the gateway address are ever read from it.

local c4_home = require("modules.c4_home")
local c4_scenes = require("modules.c4_scenes")

local M = {}

local CONFIG_TAG = "<config_data_file>voice-scene.c4z</config_data_file>"
local DEFAULT_GATEWAY = "https://api.amazonalexa.com/v3/events"

local _generation = nil
local _device_id = nil
local _scenes = {}    -- array of {id, name}
local _gateway = nil
local _allowed = {}   -- {["6"] = "Nap Time"}: id and the name it had when allowed

local function xml_unescape(s)
    s = s:gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", "\""):gsub("&apos;", "'")
    return (s:gsub("&amp;", "&"))
end

--- Read the value that follows a JSON key in XML-escaped text (any depth of escaping)
local function value_after(text, key, pattern, max_len)
    local pos = 1
    while true do
        local s = text:find(key, pos, true)
        if not s then return nil end
        local part = text:sub(s, s + max_len)
        for _ = 1, 4 do
            local value = part:match("^" .. key .. "\"%s*:%s*" .. pattern)
            if value then return value end
            part = xml_unescape(part)
        end
        pos = s + #key
    end
end

--- Find the Voice Scene driver and its scenes in the raw project XML
-- @return device_id|nil, scenes array, gateway|nil
function M.parse_project(xml)
    if type(xml) ~= "string" then return nil, {}, nil end
    local at = xml:find(CONFIG_TAG, 1, true)
    if not at then return nil, {}, nil end
    local device_id = tonumber(xml:sub(math.max(1, at - 2000), at):match(".*<item><id>(%d+)</id>"))
    local stop = xml:find("<item>", at, true)
    local data = xml:sub(at, stop and stop - 1 or #xml)
    local scenes = {}
    local json = value_after(data, "VC_VoiceScenes", "(%b{})", 200000) or value_after(data, "VC_VoiceScenes", "(%b[])", 200000)
    if json then
        local ok, list = pcall(function() return C4:JsonDecode(json) end)
        if ok and type(list) == "table" then
            for key, entry in pairs(list) do
                local id = tonumber(key)
                local name = type(entry) == "table" and entry._SceneName
                if id and type(name) == "string" and name ~= "" then scenes[#scenes + 1] = { id = id, name = name } end
            end
        end
    end
    table.sort(scenes, function(a, b) return a.name:lower() < b.name:lower() end)
    local url = value_after(data:gsub("\\/", "/"), "eventGateway", "\"(https://api[%w%.]*%.amazonalexa%.com/v3/events)\"", 400)
    return device_id, scenes, url
end

local function load(force)
    local gen = c4_home.cache_generation
    if not force and _generation ~= nil and gen == _generation then return end
    _generation = gen or 0
    local ok, xml = pcall(function() return C4:GetProjectItems() end)
    _device_id, _scenes, _gateway = M.parse_project(ok and xml or nil)
end

local function scene_by_id(id)
    for _, sc in ipairs(_scenes) do if sc.id == id then return sc end end
    return nil
end

--- Allowed only while the name is unchanged: ids start over if the Voice Scene
-- driver is replaced, and must not end up allowing a different scene
local function is_allowed(sc)
    return _allowed[tostring(sc.id)] == sc.name
end

--------------------------------------------------------------------------------
-- Owner's choice (Composer properties)
--------------------------------------------------------------------------------

function M.set_allowed(saved)
    _allowed = {}
    if type(saved) ~= "table" then return end
    for id, name in pairs(saved) do
        if tonumber(id) and type(name) == "string" then _allowed[tostring(id)] = name end
    end
end

function M.get_allowed()
    return _allowed
end

--- Text for a drop-down entry. The list is comma separated, so names can't have commas.
local function entry_text(id, name)
    return (name:gsub(",", " ")) .. " (" .. id .. ")"
end

--- Allow a scene chosen from the drop-down. @return boolean changed
function M.allow_entry(text)
    load(true)
    local id = tonumber(tostring(text or ""):match("%((%d+)%)%s*$"))
    local sc = id and scene_by_id(id)
    if not sc then return false end
    _allowed[tostring(id)] = sc.name
    return true
end

--- Stop allowing a scene. @return boolean changed
function M.remove_entry(text)
    local id = tostring(text or ""):match("%((%d+)%)%s*$")
    if not id or not _allowed[id] then return false end
    _allowed[id] = nil
    return true
end

--- Contents for the three properties
-- @return allowed text, entries that can be added, entries that can be removed
function M.property_lists()
    load()
    local names, add, remove = {}, {}, {}
    for _, sc in ipairs(_scenes) do
        if not is_allowed(sc) then add[#add + 1] = entry_text(sc.id, sc.name) end
    end
    for id, name in pairs(_allowed) do
        local sc = scene_by_id(tonumber(id))
        local current = sc and sc.name == name
        names[#names + 1] = name .. (current and "" or " [renamed or deleted: remove it, then add it again]")
        remove[#remove + 1] = entry_text(id, name)
    end
    table.sort(names); table.sort(remove)
    local text = #names > 0 and table.concat(names, ", ") or "None"
    if not _device_id then text = "No Alexa Voice Scene driver found in this project" end
    return text, add, remove
end

--------------------------------------------------------------------------------
-- Use by clients
--------------------------------------------------------------------------------

--- Does an allowed voice scene have this name? Returns its name or nil.
function M.allowed_name_like(name)
    local q = c4_scenes.normalize_name(name)
    for _, allowed in pairs(_allowed) do
        if q ~= "" and c4_scenes.normalize_name(allowed) == q then return allowed end
    end
    return nil
end

function M.list_allowed()
    load()
    local out = {}
    for _, sc in ipairs(_scenes) do if is_allowed(sc) then out[#out + 1] = sc.name end end
    return out
end

local NOT_ALLOWED = " is not allowed here. Only the home owner can allow it, in Composer Pro (Add Voice Scene)"

--- Find an allowed scene: exact name, or a unique allowed scene whose name contains the text
function M.find_scene(name)
    local q = c4_scenes.normalize_name(name)
    if q == "" then return nil, "scene (name) is required" end
    local exact, blocked, partial = {}, nil, {}
    for _, sc in ipairs(_scenes) do
        local n = c4_scenes.normalize_name(sc.name)
        if n == q then
            if is_allowed(sc) then exact[#exact + 1] = sc else blocked = sc end
        elseif #q >= 3 and is_allowed(sc) and n:find(q, 1, true) then
            partial[#partial + 1] = sc
        end
    end
    if #exact == 1 then return exact[1] end
    if #exact == 0 and blocked then return nil, "Voice scene '" .. blocked.name .. "'" .. NOT_ALLOWED end
    if #exact == 0 and #partial == 1 then return partial[1] end
    local names = {}
    for _, sc in ipairs(#exact > 0 and exact or partial) do names[#names + 1] = sc.name end
    if #names > 1 then return nil, "Voice scene '" .. tostring(name) .. "' is ambiguous. Matches: " .. table.concat(names, ", ") end
    local all = M.list_allowed()
    return nil, "Voice scene '" .. tostring(name) .. "' was not found. " .. (#all > 0 and ("Allowed voice scenes: " .. table.concat(all, ", ")) or "No voice scenes are allowed yet")
end

local function region_for(gateway)
    if gateway:find("//api.eu.", 1, true) then return "eu-west-1" end
    if gateway:find("//api.fe.", 1, true) then return "us-west-2" end
    return "us-east-1"
end

--- Run a scene's Turn On or Turn Off programming
-- @return string|nil message, string|nil error
function M.run(sc, turn_on)
    local request = '{"directive":{"header":{"namespace":"Alexa.SceneController","name":"' .. (turn_on and "Activate" or "Deactivate")
        .. '","payloadVersion":"3","messageId":"c4mcp-' .. os.time() .. '","correlationToken":"c4mcp"},"endpoint":{"endpointId":"SceneDriver:'
        .. string.format("%d:%d", sc.id * 10, sc.id * 10 + 1) .. '","cookie":{}},"payload":{}}}'
    -- The driver remembers the gateway from each request, so hand back its own
    local gateway = _gateway or DEFAULT_GATEWAY
    local ok, reply = pcall(function()
        return C4:SendUIRequest(_device_id, "ProcessAlexaRequest",
            { request = request, region = region_for(gateway), alexa_endpoint = gateway, iddevice = tostring(_device_id) })
    end)
    local what = sc.name .. " (" .. (turn_on and "on" or "off") .. ")"
    if not ok then return nil, "Voice scene " .. what .. " failed: " .. tostring(reply) end
    local wanted = turn_on and "ActivationStarted" or "DeactivationStarted"
    if not xml_unescape(tostring(reply)):find('"name"%s*:%s*"' .. wanted .. '"') then
        return nil, "Voice scene " .. what .. " was not confirmed by the Voice Scene driver, so it may not have run. Don't tell the user it worked"
    end
    return "Voice scene started: " .. what .. ". Its programming runs in Control4, and this doesn't confirm each step finished"
end

local ON_WORDS = { on = true, activate = true, start = true, turn_on = true, ["turn on"] = true }
local OFF_WORDS = { off = true, deactivate = true, stop = true, turn_off = true, ["turn off"] = true }

local function err(text) return { content = {{ type = "text", text = "Error: " .. text }}, isError = true } end

function M.register_voice_tools(mcp_server)
    mcp_server:register_tool("get_voice_scenes", {
        description = "List voice scenes: the home's own routines (e.g. Bedtime, Nap Time) you may run. Each can be turned on or off with control_voice_scene. Only scenes the home owner allowed are listed. Control4 keeps no on/off state for them.",
        inputSchema = { type = "object", properties = {} },
    }, function()
        load()
        if not _device_id then return err("No Alexa Voice Scene driver found in this project") end
        local names = M.list_allowed()
        return { voice_scenes = names, note = #names == 0 and "The home owner hasn't allowed any voice scenes yet (Composer Pro, Add Voice Scene)"
            or "A button or indicator with the same name may only show status. Use control_voice_scene to run the routine." }
    end, "read")

    mcp_server:register_tool("control_voice_scene", {
        description = "Run a routine (voice scene) by name, e.g. Bedtime or Nap Time, with action on or off. Runs the home owner's own programming, which can change many things, so use it only when the user asks for that routine. Not for lighting scenes: use control_scene for those.",
        inputSchema = {
            type = "object",
            properties = {
                scene = { type = "string", description = "Voice scene name from get_voice_scenes, e.g. \"Nap Time\"" },
                action = { type = "string", enum = { "on", "off" }, description = "Default: on" },
            },
            required = { "scene" },
        },
    }, function(args)
        local word = tostring(args.action or "on"):lower()
        if not ON_WORDS[word] and not OFF_WORDS[word] then return err("action must be on or off") end
        load(true)  -- check names against the driver's current list, not a cached one
        if not _device_id then return err("No Alexa Voice Scene driver found in this project") end
        local sc, find_err = M.find_scene(args.scene)
        if not sc then return err(find_err) end
        local msg, run_err = M.run(sc, ON_WORDS[word] == true)
        if not msg then return err(run_err) end
        return { content = {{ type = "text", text = msg }}, isError = false }
    end, "write")
end

return M
