-- Device Type Handler Registry
-- Unified dispatch for get_state and control actions across all device types.
-- Dependency chain: c4_home → device_types → device_config

local device_config = require("modules.device_config")

local M = {}

-- No-params marker: forces JSON object encoding
local NO_PARAMS = { params = "none" }

--------------------------------------------------------------------------------
-- Shared helpers (moved from c4_home to avoid circular deps)
--------------------------------------------------------------------------------

--- Split a comma-separated string into a table
function M.split_csv(str)
    if not str or str == "" then return {} end
    local result = {}
    for item in str:gmatch("([^,]+)") do
        result[#result + 1] = item
    end
    return result
end

--- Scan GetDeviceVariables result for a variable by name (logs on missing)
function M.get_var_by_name(vars, name, deviceId)
    if not vars then
        C4:ErrorLog("c4_home: GetDeviceVariables returned nil for device " .. tostring(deviceId))
        return nil
    end
    for _, v in pairs(vars) do
        if v.name == name then return v.value end
    end
    C4:ErrorLog("c4_home: variable '" .. name .. "' not found on device " .. tostring(deviceId))
    return nil
end

--- Silent variable lookup for optional/capability-gated variables
function M.try_get_var(vars, name)
    if not vars then return nil end
    for _, v in pairs(vars) do
        if v.name == name then return v.value end
    end
    return nil
end

--------------------------------------------------------------------------------
-- Action schema builder: converts parsed action defs to controls.actions format
--------------------------------------------------------------------------------

local function build_action_schema(action_def)
    if type(action_def) ~= "table" or not action_def.command then
        return NO_PARAMS
    end
    if not action_def.params or not next(action_def.params) then
        return NO_PARAMS
    end
    local params_meta = {}
    for pname, pspec in pairs(action_def.params) do
        params_meta[pname] = {}
        if pspec.type == "enum" then
            params_meta[pname].type = "enum"
            params_meta[pname].values = pspec.values
        elseif pspec.type == "range" then
            params_meta[pname].type = "range"
            params_meta[pname].min = pspec.min
            params_meta[pname].max = pspec.max
        else
            params_meta[pname].type = "any"
        end
    end
    return { params = params_meta }
end

--------------------------------------------------------------------------------
-- Type handler registry
--------------------------------------------------------------------------------

local _handlers = {}

--- Register a device type handler
function M.register(type_name, handler)
    _handlers[type_name] = handler
end

--- Get handler for a device type
function M.get_handler(type_name)
    return _handlers[type_name]
end

--- Dispatch an action for a device
-- @param type_name string Device type
-- @param device_id number
-- @param dev table Device info from cache
-- @param action string Action name
-- @param params table Action parameters
-- @param send_cmd function(device_id, command, params) → msg, err
-- @return string|nil Success message
-- @return string|nil Error message
function M.dispatch(type_name, device_id, dev, action, params, send_cmd)
    local handler = _handlers[type_name]
    if not handler then
        return nil, "No handler for device type: " .. tostring(type_name)
    end

    -- 1. Try built-in action
    if handler.actions and handler.actions[action] then
        local action_def = handler.actions[action]
        if action_def.handler then
            return action_def.handler(device_id, dev, params or {}, send_cmd)
        end
        -- Declarative: merge fixed_params
        local c4_params = {}
        if action_def.fixed_params then
            for k, v in pairs(action_def.fixed_params) do
                c4_params[k] = v
            end
        end
        return send_cmd(device_id, action_def.command, c4_params)
    end

    -- 2. Try profile action
    local config = device_config.get_config(device_id, dev.driver_name)
    local action_def = device_config.resolve_config_action(config, action)
    if not action_def then
        -- For custom_device, also try resolve_action_def (includes generic fallback)
        if type_name == "custom_device" then
            action_def = device_config.resolve_action_def(config, action)
        end
    end

    if action_def then
        -- Refuse driver-plumbing commands even if a profile was edited by hand in Composer
        if device_config.is_forbidden_command(action_def.command) then
            return nil, "Command '" .. tostring(action_def.command) .. "' is not allowed in Device Profiles"
        end
        local user_params = params or {}
        -- Validate params
        if action_def.params and next(action_def.params) then
            local ok, err = device_config.validate_params(action_def, user_params)
            if not ok then return nil, err end
        end
        -- Determine target
        local target_id = device_id
        if action_def.target == "parent" then
            target_id = dev.parent_id or device_id
        end
        -- Build C4 params
        local c4_params = device_config.build_c4_params(action_def, user_params)
        return send_cmd(target_id, action_def.command, c4_params)
    end

    -- 3. Not found — build error with available actions
    local available = {}
    if handler.actions then
        for name, _ in pairs(handler.actions) do
            available[#available + 1] = name
        end
    end
    if config and config.actions then
        for name, _ in pairs(config.actions) do
            available[#available + 1] = name
        end
    end
    table.sort(available)
    return nil, "Unknown action '" .. tostring(action) .. "'. Available: " .. table.concat(available, ", ")
end

--------------------------------------------------------------------------------
-- Type handlers
--------------------------------------------------------------------------------

-- Light
M.register("light", {
    actions = {
        on = { command = "SET_LEVEL", fixed_params = { LEVEL = 100 }, schema = {} },
        off = { command = "SET_LEVEL", fixed_params = { LEVEL = 0 }, schema = {} },
        toggle = { command = "TOGGLE", schema = {} },
        set_level = {
            handler = function(device_id, dev, args, send_cmd)
                local level = tonumber(args.level)
                if not level or level < 0 or level > 100 then
                    return nil, "level must be 0-100"
                end
                return send_cmd(device_id, "SET_LEVEL", { LEVEL = level })
            end,
            schema = { level = { type = "range", min = 0, max = 100 } },
        },
        set_color = {
            handler = function(device_id, dev, args, send_cmd)
                if not args.color then return nil, "color is required for set_color" end
                return send_cmd(device_id, "SET_COLOR", { COLOR = args.color })
            end,
            schema = { color = { type = "any" } },
        },
    },
    get_state = function(device_id, dev, vars)
        local try_var = M.try_get_var
        local level = tonumber(try_var(vars, "Brightness Percent"))
        local light_state = try_var(vars, "LIGHT_STATE")
        -- supports_color from Navigator Dynamic Capabilities variable (not in project XML caps)
        local nav_caps = try_var(vars, "Navigator Dynamic Capabilities")
        local supports_color = nav_caps and nav_caps:find("<supports_color>True</supports_color>") ~= nil

        -- Use project capabilities to determine dimmer support
        local caps = dev.capabilities or {}
        local is_dimmable = caps.dimmer ~= "False"
        -- Fall back to Navigator Dynamic Capabilities if no project caps
        if not caps.dimmer then
            is_dimmable = nav_caps and nav_caps:find("<dimmer>True</dimmer>") ~= nil
        end

        local state = {
            power = light_state == "1" or (light_state == nil and level ~= nil and level > 0),
            controls = {},
        }

        -- Build controls.actions based on capabilities
        local actions = {
            on = NO_PARAMS,
            off = NO_PARAMS,
            toggle = NO_PARAMS,
        }
        if is_dimmable then
            state.level = level
            actions.set_level = { params = { level = { type = "range", min = 0, max = 100 } } }
        end
        if supports_color then
            state.supports_color = true
            actions.set_color = { params = { color = { type = "any" } } }
        end
        state.controls.actions = actions

        return state
    end,
})

-- Blind
M.register("blind", {
    actions = {
        open = { command = "SET_LEVEL_TARGET", fixed_params = { LEVEL_TARGET_NAME = "Open" }, schema = {} },
        close = { command = "SET_LEVEL_TARGET", fixed_params = { LEVEL_TARGET_NAME = "Closed" }, schema = {} },
        stop = { command = "STOP", schema = {} },
        set_level = {
            handler = function(device_id, dev, args, send_cmd)
                if args.level == nil then
                    return nil, "level is required for set_level action"
                end
                return send_cmd(device_id, "SET_LEVEL_TARGET", { LEVEL_TARGET = tonumber(args.level) })
            end,
            schema = { level = { type = "range", min = 0, max = 100 } },
        },
    },
    get_state = function(device_id, dev, vars)
        local get_var = M.get_var_by_name
        local opening = get_var(vars, "Opening", device_id)
        local closing = get_var(vars, "Closing", device_id)

        local actions = {
            open = NO_PARAMS,
            close = NO_PARAMS,
            set_level = { params = { level = { type = "range", min = 0, max = 100 } } },
        }
        -- Only include stop if can_stop capability is not False
        local caps = dev.capabilities or {}
        if caps.can_stop ~= "False" then
            actions.stop = NO_PARAMS
        end

        return {
            level = tonumber(get_var(vars, "Level", device_id)),
            moving = (opening == "1") or (closing == "1"),
            controls = { actions = actions },
        }
    end,
})

-- Lock
M.register("lock", {
    actions = {
        lock = { command = "LOCK", schema = {} },
        unlock = {
            handler = function(device_id, dev, args, send_cmd)
                return send_cmd(device_id, "UNLOCK", {})
            end,
            schema = {},
        },
    },
    get_state = function(device_id, dev, vars)
        local status = M.get_var_by_name(vars, "LOCK_STATUS", device_id)
        return {
            locked = (status == "Locked"),
            battery = tonumber(M.try_get_var(vars, "BATTERY_LEVEL")),
            controls = {
                actions = {
                    lock = NO_PARAMS,
                    unlock = NO_PARAMS,
                },
            },
        }
    end,
})

-- Relay
M.register("relay", {
    actions = {
        open = { command = "OPEN", schema = {} },
        close = { command = "CLOSE", schema = {} },
        toggle = { command = "TOGGLE", schema = {} },
        trigger = {
            handler = function(device_id, dev, args, send_cmd)
                local duration = tonumber(args.duration_ms) or 500
                return send_cmd(device_id, "TRIGGER", { TIME = duration })
            end,
            schema = { duration_ms = { type = "range", min = 0, max = 60000 } },
        },
    },
    get_state = function(device_id, dev, vars)
        return {
            state = M.get_var_by_name(vars, "RelayState", device_id),
            controls = {
                actions = {
                    open = NO_PARAMS,
                    close = NO_PARAMS,
                    toggle = NO_PARAMS,
                    trigger = { params = { duration_ms = { type = "range", min = 0, max = 60000 } } },
                },
            },
        }
    end,
})

-- Security: alarm partitions (security.c4i), plus the older securitysystem.c4i.
-- Partitions list their own arm modes in the arm_states capability. Codes are
-- never asked for or sent: the panel driver applies the partition's stored default.
-- Disarming is off unless the owner turns on "Allow Disarming through MCP";
-- control.send_device_command enforces that for every route.
local PARTITION_C4I = "security.c4i"
-- Security drivers use the partition's stored Default User Code only for commands
-- from this interface, the one Composer programming uses (see PrxPartitionDisarm in
-- snap-one/drivers-template-code-public). With any other they use UserCode as sent.
local PROGRAMMING_INTERFACE = "DirectorProgramming"

--- Trimmed value, or nil when blank
local function text_var(vars, name)
    local v = tostring(M.try_get_var(vars, name) or ""):match("^%s*(.-)%s*$")
    return v ~= "" and v or nil
end

local function partition_state(vars)
    local s = text_var(vars, "PARTITION_STATE")
    return s and s:upper():gsub("%s+", "_") or nil
end

local function arm_modes(dev)
    local modes = {}
    for _, m in ipairs(M.split_csv((dev.capabilities or {}).arm_states or "")) do
        m = m:match("^%s*(.-)%s*$")
        if m ~= "" then modes[#modes + 1] = m end
    end
    return modes
end

local function is_true(v) return v == true or tostring(v):lower() == "true" end

local function xml_unescape(s)
    s = s:gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", "\""):gsub("&apos;", "'")
    return (s:gsub("&amp;", "&"))
end

-- Zones open right now, per partition: { [partition_id] = { [zone_id] = true } }.
-- Built from the live events partitions send to navigators. The panel proxy also
-- saves an <open> flag per zone, but it can be out of date (seen on a DSC Neo,
-- where it kept naming a closed door), so only the names are read from there.
local _live_zones = {}

--- Record a zone opening or closing from an OnDataToUI system event
-- @param data string Event XML
-- @return boolean true if it was a partition's zone event
function M.note_zone_event(data)
    data = tostring(data or "")
    local zone = data:match("<zone_state>(.-)</zone_state>")
    local device_id = tonumber(data:match('name="iddevice"[^>]*>%s*(%d+)%s*<'))
    if not zone or not device_id then return false end
    local zone_id = tonumber(zone:match("<id>%s*(%d+)%s*</id>"))
    local open = zone:match("<is_open>%s*(.-)%s*</is_open>")
    if not zone_id or not open then return false end
    _live_zones[device_id] = _live_zones[device_id] or {}
    _live_zones[device_id][zone_id] = (is_true(open) or open == "1") or nil
    return true
end

--- Zone names as the owner typed them, by zone ID, from the panel proxy's saved
-- state (<zone_info> entries of securitypanel.c4i, a sibling of the partitions)
local function zone_names(dev)
    local names, panel_id = {}, nil
    if not dev.parent_id then return names end
    local c4_home = require("modules.c4_home")
    for _, id in ipairs(c4_home.get_child_devices(dev.parent_id)) do
        local sibling = c4_home.get_device(id)
        if sibling and sibling.c4i == "securitypanel.c4i" then panel_id = id end
    end
    if not panel_id then return names end
    local ok, xml = pcall(function() return C4:GetProjectItems() end)
    if not ok or type(xml) ~= "string" then return names end
    local first = xml:find("<item><id>" .. panel_id .. "</id>", 1, true)
    if not first then return names end
    local next_item = xml:find("<item>", first + 1, true)
    local state = xml:sub(first, next_item and next_item - 1 or #xml):match("<state>(.-)</state>")
    for z in xml_unescape(state or ""):gmatch("<zone_info>(.-)</zone_info>") do
        local id = tonumber(z:match("<id>%s*(%d+)%s*</id>"))
        local name = xml_unescape(z:match("<name>(.-)</name>") or ""):match("^%s*(.-)%s*$")
        if id and name ~= "" then names[id] = name end
    end
    return names
end

--- Open zones of a partition, from its live events. They are only used when they
-- account for every zone in the partition's own OPEN_ZONE_COUNT, because a zone that
-- was already open when the driver started sends nothing until it changes.
-- @return array of {id, name}, or nil when nothing is open or the zones aren't certain
local function open_zones(dev, vars)
    local count = tonumber(text_var(vars, "OPEN_ZONE_COUNT")) or 0
    if count <= 0 then return nil end
    local ids = {}
    for id in pairs(_live_zones[dev.id] or {}) do ids[#ids + 1] = id end
    if #ids ~= count then return nil end
    table.sort(ids)
    local names, zones = zone_names(dev), {}
    for _, id in ipairs(ids) do zones[#zones + 1] = { id = id, name = names[id] or ("Zone " .. id) } end
    return zones
end

local function arm_partition(device_id, dev, mode, args, send_cmd)
    local modes = arm_modes(dev)
    if #modes == 0 then return nil, "This partition doesn't list any arm modes" end
    local arm_type
    for _, m in ipairs(modes) do
        if m:lower() == tostring(mode or ""):lower() then arm_type = m end
    end
    if not arm_type then return nil, "mode must be one of: " .. table.concat(modes, ", ") end

    local vars = C4:GetDeviceVariables(device_id)
    if text_var(vars, "IS_ACTIVE") == "0" then return nil, "This partition is not in use" end
    local state = partition_state(vars)
    local params = { ArmType = arm_type, UserCode = "", InterfaceID = PROGRAMMING_INTERFACE }
    if state == "DISARMED_NOT_READY" then
        if not is_true(args.bypass_open_zones) then
            local names = {}
            for _, z in ipairs(open_zones(dev, vars) or {}) do names[#names + 1] = z.name end
            return nil, "Not armed: the partition is not ready (" .. (text_var(vars, "OPEN_ZONE_COUNT") or "unknown number of")
                .. " open zone(s)" .. (#names > 0 and ": " .. table.concat(names, ", ") or "") .. "). Close them, or if the user explicitly asks to bypass them, repeat with bypass_open_zones true"
        end
        params.Bypass = "true"
    elseif state ~= "DISARMED_READY" then
        return nil, "Not armed: the partition must be disarmed first, and its state is " .. (state or "unknown")
    end
    local ok, err = send_cmd(device_id, "PARTITION_ARM", params)
    if not ok then return nil, err end
    return ok .. " (" .. arm_type .. "). This only means the command was sent: check get_devices for EXIT_DELAY or ARMED before saying it is armed"
end

--- arm_stay / arm_away / arm_night: a mode on partitions, a command on securitysystem.c4i
local function arm_action(mode, legacy_command)
    return {
        handler = function(device_id, dev, args, send_cmd)
            if dev.c4i == PARTITION_C4I then return arm_partition(device_id, dev, mode, args, send_cmd) end
            return send_cmd(device_id, legacy_command, args.code and { CODE = args.code } or {})
        end,
        schema = {},
    }
end

M.register("security", {
    actions = {
        arm = {
            handler = function(device_id, dev, args, send_cmd)
                if dev.c4i ~= PARTITION_C4I then return nil, "Use arm_stay, arm_away or arm_night on this device" end
                return arm_partition(device_id, dev, args.mode, args, send_cmd)
            end,
            schema = {},
        },
        arm_stay = arm_action("Stay", "ARM_STAY"),
        arm_away = arm_action("Away", "ARM_AWAY"),
        arm_night = arm_action("Night", "ARM_NIGHT"),
        disarm = {
            handler = function(device_id, dev, args, send_cmd)
                if dev.c4i ~= PARTITION_C4I then
                    return send_cmd(device_id, "DISARM", args.code and { CODE = args.code } or {})
                end
                local ok, err = send_cmd(device_id, "PARTITION_DISARM", { UserCode = "", InterfaceID = PROGRAMMING_INTERFACE })
                if not ok then return nil, err end
                return ok .. ". This only means the command was sent: check get_devices before saying it is disarmed. If it stays armed, the partition may have no default user code set in Composer Pro"
            end,
            schema = {},
        },
    },
    get_state = function(device_id, dev, vars)
        local can_disarm = require("modules.control").is_disarm_allowed()
        if dev.c4i ~= PARTITION_C4I then
            local code = { params = { code = { type = "any" } } }
            return {
                armed_mode = M.get_var_by_name(vars, "ARMED_STATE", device_id),
                alarm_state = M.get_var_by_name(vars, "ALARM_STATE", device_id),
                disarm_allowed = can_disarm,
                controls = { actions = { arm_stay = code, arm_away = code, arm_night = code, disarm = can_disarm and code or nil } },
            }
        end
        local state = partition_state(vars)
        local delay = tonumber(text_var(vars, "DELAY_TIME_REMAINING")) or 0
        local actions = {}
        local modes = arm_modes(dev)
        if #modes > 0 then
            actions.arm = { params = {
                mode = { type = "enum", values = modes },
                bypass_open_zones = { type = "enum", values = { "true", "false" } },
            } }
        end
        if can_disarm then actions.disarm = NO_PARAMS end
        local zones = open_zones(dev, vars)
        local unnamed = not zones and (tonumber(text_var(vars, "OPEN_ZONE_COUNT")) or 0) > 0
        local last_tripped = unnamed and text_var(vars, "LAST_ZONE_FAULTED") or nil
        return {
            open_zones = zones,
            last_zone_tripped = last_tripped,
            open_zones_note = last_tripped and "The open zones could not be identified. last_zone_tripped may already be closed" or nil,
            partition_state = state or "UNKNOWN",
            armed_type = text_var(vars, "ARMED_TYPE"),
            in_alarm = state == "ALARM" or text_var(vars, "ALARM_STATE") == "1",
            alarm_type = text_var(vars, "ALARM_TYPE"),
            open_zone_count = tonumber(text_var(vars, "OPEN_ZONE_COUNT")),
            delay_seconds_remaining = delay > 0 and delay or nil,
            trouble = text_var(vars, "TROUBLE_TEXT"),
            last_arm_failed = text_var(vars, "LAST_ARM_FAILED"),
            disarm_allowed = can_disarm,
            controls = { actions = actions },
        }
    end,
})

-- Thermostat helpers

local function normalize_scale(value)
    local first = tostring(value or ""):upper():match("^%s*([CF])")
    return first
end

--- Scale a thermostat uses, "C" or "F": its own SCALE variable (what the Control4
-- screens follow), or the project's scale when it has none
function M.device_scale(vars)
    return normalize_scale(M.try_get_var(vars, "SCALE")) or require("modules.c4_home").get_scale()
end

--- Keep only the readings in the scale in use, so the two can't be mixed up.
-- A reading that exists only in the other scale is kept.
function M.keep_scale(state, scale)
    local use, drop = "_c", "_f"
    if scale == "F" then use, drop = "_f", "_c" end
    for _, name in ipairs({ "temperature", "outdoor_temperature", "heat_setpoint", "cool_setpoint", "single_setpoint" }) do
        if state[name .. use] ~= nil then state[name .. drop] = nil end
    end
end

--- Read a setpoint as celsius, fahrenheit (nil, nil when the thermostat doesn't use it)
-- The proxy leaves unused setpoints at 0 in both scales, which can't be a real
-- reading (0C is 32F), so that is treated as "not set".
local function read_setpoint(vars, prefix)
    local c = tonumber(M.try_get_var(vars, prefix .. "_SETPOINT_C"))
    local f = tonumber(M.try_get_var(vars, prefix .. "_SETPOINT_F"))
    if (c or 0) == 0 and (f or 0) == 0 then return nil, nil end
    if not f then f = math.floor((c * 9 / 5 + 32) * 10 + 0.5) / 10 end
    if not c then c = math.floor(((f - 32) * 5 / 9) * 10 + 0.5) / 10 end
    return c, f
end

--- Work out which setpoints a thermostat uses: "single", "heat", "cool" or "heat_cool"
-- A Device Profile always wins. Otherwise: the has_single_setpoint capability,
-- then can_heat/can_cool or the HVAC modes list (Control4 recommends modes over
-- the can_* capabilities, so a False there proves nothing), then whichever
-- setpoints hold a value.
local function detect_setpoint_type(device_id, dev, vars)
    local cfg = device_config.get_thermostat_config(device_id)
    if cfg.user_configured then return cfg.setpoint_type end

    local caps = dev.capabilities or {}
    local function cap(name) return tostring(caps[name] or ""):lower() == "true" end
    if cap("has_single_setpoint") then return "single" end

    local single_set = read_setpoint(vars, "SINGLE") ~= nil
    local heat_set = read_setpoint(vars, "HEAT") ~= nil
    local cool_set = read_setpoint(vars, "COOL") ~= nil
    -- Only the single setpoint is in use, whatever else the driver declares
    if single_set and not heat_set and not cool_set then return "single" end

    local heat, cool = cap("can_heat"), cap("can_cool")
    for _, mode in ipairs(M.split_csv(M.try_get_var(vars, "HVAC_MODES_LIST") or "")) do
        local name = mode:lower():match("^%s*(.-)%s*$")
        if name == "heat" then heat = true elseif name == "cool" then cool = true end
    end
    if not heat and not cool and not single_set then
        heat, cool = heat_set, cool_set
    end
    if heat and cool then return "heat_cool" end
    if heat then return "heat" end
    if cool then return "cool" end
    return "single"
end

-- Thermostat (dynamic action schemas from variables)
M.register("thermostat", {
    actions = {
        set_mode = {
            handler = function(device_id, dev, args, send_cmd)
                if not args.mode then return nil, "mode is required for set_mode" end
                return send_cmd(device_id, "SET_MODE_HVAC", { MODE = args.mode })
            end,
            -- schema is dynamic, built in get_state
        },
        set_setpoint = {
            handler = function(device_id, dev, args, send_cmd)
                if not args.setpoint then return nil, "setpoint is required for set_setpoint" end
                local setpoint = tonumber(args.setpoint)
                if not setpoint then return nil, "setpoint must be a number" end
                local vars = C4:GetDeviceVariables(device_id)
                local scale = M.device_scale(vars)
                if args.scale ~= nil and args.scale ~= "" then scale = normalize_scale(args.scale) end
                if scale ~= "C" and scale ~= "F" then
                    return nil, "scale must be 'C' or 'F'"
                end
                local celsius, fahrenheit
                if scale == "F" then
                    fahrenheit = setpoint
                    celsius = (setpoint - 32) * 5 / 9
                else
                    celsius = setpoint
                    fahrenheit = setpoint * 9 / 5 + 32
                end
                local kelvin = celsius + 273.15
                local setpoint_type = detect_setpoint_type(device_id, dev, vars)
                local target = args.setpoint_target and tostring(args.setpoint_target):lower() or nil
                if target and target ~= "heat" and target ~= "cool" then
                    return nil, "setpoint_target must be 'heat' or 'cool'"
                end
                local sp_command
                if setpoint_type == "single" then
                    sp_command = "SET_SETPOINT_SINGLE"
                else
                    if setpoint_type == "heat_cool" then
                        if not target then
                            -- Follow the current mode; in Auto or Off either could be meant
                            local mode = tostring(M.try_get_var(vars, "HVAC_MODE") or ""):lower()
                            if mode:find("heat", 1, true) then target = "heat"
                            elseif mode:find("cool", 1, true) then target = "cool"
                            else
                                return nil, "This thermostat has separate heat and cool setpoints: add setpoint_target 'heat' or 'cool'"
                            end
                        end
                    elseif target and target ~= setpoint_type then
                        return nil, "This thermostat only has a " .. setpoint_type .. " setpoint"
                    else
                        target = setpoint_type
                    end
                    sp_command = target == "cool" and "SET_SETPOINT_COOL" or "SET_SETPOINT_HEAT"
                end
                return send_cmd(device_id, sp_command, {
                    CELSIUS = celsius,
                    FAHRENHEIT = fahrenheit,
                    KELVIN = kelvin,
                })
            end,
            -- schema is dynamic
        },
        set_fan = {
            handler = function(device_id, dev, args, send_cmd)
                if not args.fan_mode then return nil, "fan_mode is required for set_fan" end
                return send_cmd(device_id, "SET_FAN_MODE", { MODE = args.fan_mode })
            end,
        },
        set_hold = {
            handler = function(device_id, dev, args, send_cmd)
                if not args.hold_mode then return nil, "hold_mode is required for set_hold" end
                return send_cmd(device_id, "SET_MODE_HOLD", { MODE = args.hold_mode })
            end,
        },
    },
    get_state = function(device_id, dev, vars)
        local get_var = M.get_var_by_name
        local split_csv = M.split_csv

        local hvac_modes = split_csv(get_var(vars, "HVAC_MODES_LIST", device_id) or "")
        local hold_modes = split_csv(get_var(vars, "HOLD_MODES_LIST", device_id) or "")
        local fan_modes = split_csv(get_var(vars, "FAN_MODES_LIST", device_id) or "")
        local hvac_mode = get_var(vars, "HVAC_MODE", device_id)
        local caps = dev.capabilities or {}

        local state = {
            temperature_c = tonumber(get_var(vars, "TEMPERATURE_C", device_id)),
            temperature_f = tonumber(get_var(vars, "TEMPERATURE_F", device_id)),
            hvac_state = get_var(vars, "HVAC_STATE", device_id),
            hold_mode = get_var(vars, "HOLD_MODE", device_id),
            scale = M.device_scale(vars),
            controls = {},
        }

        -- Conditionally include humidity based on capabilities
        if caps.has_humidity == "true" then
            state.humidity = tonumber(get_var(vars, "HUMIDITY", device_id))
        end

        -- Conditionally include outdoor temperature based on capabilities
        if caps.has_outdoor_temperature == "true" then
            state.outdoor_temperature_c = tonumber(get_var(vars, "OUTDOOR_TEMPERATURE_C", device_id))
            state.outdoor_temperature_f = tonumber(get_var(vars, "OUTDOOR_TEMPERATURE_F", device_id))
        end

        -- Build controls.actions dynamically
        local actions = {}

        -- hvac_mode and modes
        if #hvac_modes > 0 then
            state.hvac_mode = hvac_mode
            actions.set_mode = { params = { mode = { type = "enum", values = hvac_modes } } }
        end

        -- Setpoint type: Device Profile if set, otherwise detected
        local setpoint_type = detect_setpoint_type(device_id, dev, vars)

        -- Setpoint range from capabilities, with fallbacks
        local sp_min = 5
        local sp_max = 35
        if setpoint_type == "heat_cool" then
            sp_min = tonumber(caps.setpoint_heat_min_c) or sp_min
            sp_max = tonumber(caps.setpoint_cool_max_c) or sp_max
        elseif setpoint_type == "heat" then
            sp_min = tonumber(caps.setpoint_heat_min_c) or sp_min
            sp_max = tonumber(caps.setpoint_heat_max_c) or sp_max
        elseif setpoint_type == "cool" then
            sp_min = tonumber(caps.setpoint_cool_min_c) or sp_min
            sp_max = tonumber(caps.setpoint_cool_max_c) or sp_max
        else -- "single"
            sp_min = tonumber(caps.setpoint_single_min_c) or sp_min
            sp_max = tonumber(caps.setpoint_single_max_c) or sp_max
        end

        -- Setpoint action (always available)
        -- Range is given in the thermostat's scale, which is what set_setpoint assumes
        if state.scale == "F" then
            sp_min = math.floor(sp_min * 9 / 5 + 32 + 0.5)
            sp_max = math.floor(sp_max * 9 / 5 + 32 + 0.5)
        end
        local setpoint_params = {
            setpoint = { type = "range", min = sp_min, max = sp_max, unit = state.scale },
            scale = { type = "enum", values = {"C", "F"} },
        }
        if setpoint_type == "heat_cool" then
            setpoint_params.setpoint_target = { type = "enum", values = {"heat", "cool"} }
        end
        actions.set_setpoint = { params = setpoint_params }

        -- Fan modes
        if #fan_modes > 0 then
            state.fan_mode = get_var(vars, "FAN_MODE", device_id)
            actions.set_fan = { params = { fan_mode = { type = "enum", values = fan_modes } } }
        end

        -- Hold modes
        if #hold_modes > 0 then
            actions.set_hold = { params = { hold_mode = { type = "enum", values = hold_modes } } }
        end

        -- Merge profile-defined actions
        local config = device_config.get_config(device_id, dev.driver_name)
        if config and config.actions then
            for name, action_def in pairs(config.actions) do
                actions[name] = build_action_schema(action_def)
            end
        end

        state.controls.actions = actions

        -- Setpoints, also while off (hvac_mode shows that). Unused ones are left out.
        state.setpoint_type = setpoint_type
        if setpoint_type == "single" then
            state.single_setpoint_c, state.single_setpoint_f = read_setpoint(vars, "SINGLE")
        end
        if setpoint_type == "heat" or setpoint_type == "heat_cool" then
            state.heat_setpoint_c, state.heat_setpoint_f = read_setpoint(vars, "HEAT")
        end
        if setpoint_type == "cool" or setpoint_type == "heat_cool" then
            state.cool_setpoint_c, state.cool_setpoint_f = read_setpoint(vars, "COOL")
        end
        M.keep_scale(state, state.scale)

        return state
    end,
})

-- Sensor (read-only)
M.register("sensor", {
    actions = {},
    get_state = function(device_id, dev, vars)
        local try_var = M.try_get_var
        local state = {
            battery = tonumber(try_var(vars, "BATTERY_LEVEL")),
            controls = { actions = {} },
        }
        if dev.c4i == "contactsingle.c4i" then
            state.sensor_type = "contact"
            local contact = M.get_var_by_name(vars, "CONTACT_STATE", device_id)
            state.triggered = (contact == "Open")
        elseif dev.c4i == "motionsensor.c4i" then
            state.sensor_type = "motion"
            local motion_state = M.get_var_by_name(vars, "MOTION_SENSOR_STATE", device_id)
            state.triggered = (motion_state == "Active")
            state.last_triggered = try_var(vars, "LAST_TRIGGERED")
        else
            state.sensor_type = "unknown"
        end
        return state
    end,
})

-- Custom device (experience buttons) — 3-layer: base → builtin profile → user profile
M.register("custom_device", {
    actions = {
        select = { command = "SELECT", schema = {} },
    },
    get_state = function(device_id, dev, vars, vars_cache)
        local get_var = M.get_var_by_name
        -- STATE lives on the parent device
        local var_device_id = dev.parent_id or device_id
        local eb_vars
        if var_device_id ~= device_id then
            if vars_cache and vars_cache[var_device_id] then
                eb_vars = vars_cache[var_device_id]
            else
                eb_vars = C4:GetDeviceVariables(var_device_id)
                if vars_cache then vars_cache[var_device_id] = eb_vars end
            end
        else
            eb_vars = vars
        end
        local config = device_config.get_config(device_id, dev.driver_name)
        local state_var_name = (config and config.state_var) or "STATE"
        local raw_state = get_var(eb_vars, state_var_name, var_device_id)
        local state_val = tonumber(raw_state) or raw_state
        local label = device_config.get_state_label(config, state_val)

        -- Build actions: base "select" + profile actions
        local actions_schema = { select = NO_PARAMS }
        if config and config.actions then
            for name, action_def in pairs(config.actions) do
                actions_schema[name] = build_action_schema(action_def)
            end
        end

        local result = {
            value = state_val,
            label = label,
            controls = { actions = actions_schema },
        }

        if config then
            result.category = config.category
            if config.states then
                local available_states = {}
                for k, v in pairs(config.states) do
                    available_states[tostring(k)] = v
                end
                result.available_states = available_states
            end
            -- Extra variables (silent lookup — absence is expected)
            if config.extra_vars and #config.extra_vars > 0 then
                local extra = {}
                for _, var_name in ipairs(config.extra_vars) do
                    local val = M.try_get_var(eb_vars, var_name)
                    if val ~= nil then
                        extra[var_name] = val
                    end
                end
                if next(extra) then result.extra = extra end
            end
        end

        return result
    end,
})

-- Camera (minimal)
M.register("camera", {
    actions = {},
    get_state = function(device_id, dev, vars)
        return { streaming_url = "" }
    end,
})

-- Door station (minimal)
M.register("door_station", {
    actions = {},
    get_state = function(device_id, dev, vars)
        return { state = "idle" }
    end,
})

return M
