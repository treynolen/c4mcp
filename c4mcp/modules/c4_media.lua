-- Layer 3: Media Control
-- Room-centric media status reading and control via get_media and control_media tools.

local c4_home = require("modules.c4_home")

local M = {}

-- No-params marker: forces JSON object encoding (same pattern as device_types.lua)
local NO_PARAMS = { params = "none" }

--------------------------------------------------------------------------------
-- Room Variable Constants (verified on real controller)
--------------------------------------------------------------------------------

local ROOM_VAR = {
    CURRENT_SELECTED_DEVICE = 1000,
    CURRENT_AUDIO_DEVICE    = 1001,
    CURRENT_VIDEO_DEVICE    = 1002,
    CURRENT_VIDEO_PATH      = 1008,
    POWER_STATE             = 1010,
    CURRENT_VOLUME          = 1011,
    HAS_DISCRETE_VOLUME     = 1016,
    HAS_DISCRETE_MUTE       = 1017,
    IS_MUTED                = 1018,
    CURRENT_MEDIA_INFO      = 1031,
    LAST_DEVICE_GROUP       = 1032,
    PLAYING_AUDIO_DEVICE    = 1036,
}

--------------------------------------------------------------------------------
-- Session Info (Phase 2)
--------------------------------------------------------------------------------

--- Parse DA device QUEUE_STATUS (var 1004) into a room→session map
-- @param queue_xml string XML from DA device var 1004
-- @return table {[room_id] = {id=queue_id, state="Play"/"Pause", item="song", rooms={id1,id2,...}}}
local function parse_queue_status(queue_xml)
    if not queue_xml or queue_xml == "" then return {} end

    -- Parse each <queue> block
    local sessions = {}  -- {[queue_id] = {id, state, item, rooms}}
    for queue_block in queue_xml:gmatch("<queue>(.-)</queue>") do
        local queue_id = tonumber(queue_block:match("<id>(%d+)</id>"))
        local state = queue_block:match("<state>(.-)</state>")
        local item = queue_block:match("<item>(.-)</item>")
        local room_ids = {}
        -- Rooms can be: <rooms><id>45</id><id>55</id></rooms>
        local rooms_block = queue_block:match("<rooms>(.-)</rooms>")
        if rooms_block then
            for rid in rooms_block:gmatch("<id>(%d+)</id>") do
                room_ids[#room_ids + 1] = tonumber(rid)
            end
        end
        if queue_id and #room_ids > 0 then
            sessions[queue_id] = {
                id = queue_id,
                state = state,
                item = item,
                rooms = room_ids,
            }
        end
    end

    -- Build room→session lookup
    local room_sessions = {}
    for _, session in pairs(sessions) do
        for _, rid in ipairs(session.rooms) do
            room_sessions[rid] = session
        end
    end
    return room_sessions
end

--- Fetch current session info for all rooms
-- Reads DA device var 1004 (QUEUE_STATUS) once and returns room→session map
local function fetch_session_map()
    local da_id = c4_home.get_da_device_id()
    local queue_xml = C4:GetDeviceVariable(da_id, 1004)
    return parse_queue_status(queue_xml)
end

-- Exported for unit testing
M.parse_queue_status = parse_queue_status

--------------------------------------------------------------------------------
-- Station Discovery (Phase 3) — Lazy TTL Cache
--------------------------------------------------------------------------------

-- Station lists come from a local media-database query, so re-reading them is
-- cheap. A short TTL means favorites added or removed on the controller show
-- up within a few minutes without a driver restart.
local STATION_TTL = 300  -- 5 minutes in seconds
-- {[device_id] = {stations = [...], timestamp = os.time()}}
local _station_cache = {}

--- Clear the station cache so the next get_media re-reads favorites.
-- Called from the driver's device-cache refresh (REFRESH_DEVICES /
-- RefreshDeviceCache) so a manual refresh also picks up new favorites.
function M.clear_station_cache()
    _station_cache = {}
end

--- Discover broadcast audio stations for an MSP source device (uncached)
-- @param device_id number MSP device proxy ID (e.g., TuneIn=20, Spotify=494)
-- @return table Array of {mediaid, name, station_id} or empty table
local function discover_stations_uncached(device_id)
    local stations = {}
    local ok = pcall(function()
        C4:MediaSetDeviceContext(device_id)
    end)
    if not ok then return stations end

    local ok2, result = pcall(function()
        return C4:MediaGetAllBroadcastAudio()
    end)
    if not ok2 or not result or type(result) ~= "table" then
        pcall(function() C4:MediaSetDeviceContext(0) end)
        return stations
    end

    for mediaId, stationId in pairs(result) do
        local nid = tonumber(mediaId)
        if nid then
            local name = nil
            local ok3, info = pcall(function()
                return C4:MediaGetBroadcastAudioInfo(nid)
            end)
            if ok3 and info and type(info) == "table" then
                name = info.name
            end
            stations[#stations + 1] = {
                mediaid = nid,
                name = name or ("Station " .. nid),
                station_id = stationId,
                -- Optional display fields, used when replaying via the MSP driver
                subtitle = ok3 and type(info) == "table" and (info.description or info.genre or info.album) or nil,
                image = ok3 and type(info) == "table" and (info.image or info.img) or nil,
            }
        end
    end

    -- Reset context to avoid interference with other calls
    pcall(function() C4:MediaSetDeviceContext(0) end)

    table.sort(stations, function(a, b) return a.name < b.name end)
    return stations
end

--- Get stations for a device, using lazy TTL cache (1 hour)
-- First call or stale cache triggers a fresh query; subsequent calls within
-- the TTL window return cached results instantly.
local function get_device_stations(device_id)
    local cached = _station_cache[device_id]
    local now = os.time()
    if cached and (now - cached.timestamp) < STATION_TTL then
        return cached.stations
    end
    local stations = discover_stations_uncached(device_id)
    _station_cache[device_id] = { stations = stations, timestamp = now }
    return stations
end

--- Find which media-service source in a room owns a station mediaid
-- @return number|nil source device id, table|nil station record
local function find_station_owner(room_id, mediaid)
    for _, src in ipairs(c4_home.get_room_sources(room_id)) do
        local dev = c4_home.get_device(src.id)
        if dev and dev.c4i == "media_service.c4i" then
            for _, st in ipairs(get_device_stations(src.id)) do
                if st.mediaid == mediaid then return src.id, st end
            end
        end
    end
    return nil, nil
end

--- Should this media-service driver be started with PLAY_RECENT?
-- SELECT_AUDIO_MEDIA on a SiriusXM favorite only switches the room's stored
-- metadata for app-only channels (e.g. 713 RockBar); the SiriusXM driver never
-- tunes. The Control4 app plays favorites by sending PLAY_RECENT to the driver,
-- which tunes every channel type. Other services keep SELECT_AUDIO_MEDIA until
-- their PLAY_RECENT payload format is verified.
local function uses_play_recent(device_id)
    local dev = c4_home.get_device(device_id)
    if not dev then return false end
    local s = string.lower((dev.name or "") .. " " .. (dev.driver_name or ""))
    return s:find("sirius", 1, true) ~= nil
end

--- Build the PLAY_RECENT params the Control4 app sends to an MSP driver
local function play_recent_params(room_id, owner_id, station)
    local info = {
        container = {
            id = tostring(station.station_id),
            itemType = "Channel",
            title = station.name,
            subtitle = station.subtitle,
            image = station.image,
        },
        driverId = owner_id,
    }
    return { rooms = tostring(room_id), info = C4:Base64Encode(C4:JsonEncode(info)) }
end

--------------------------------------------------------------------------------
-- Name Resolution (rooms, sources, stations by name instead of numeric IDs)
--------------------------------------------------------------------------------

local NUMBER_WORDS = {
    zero = "0", one = "1", two = "2", three = "3", four = "4", five = "5",
    six = "6", seven = "7", eight = "8", nine = "9", ten = "10",
}

--- Normalize a name for matching: lowercase, number words to digits, and drop
-- punctuation/spaces ("Hit's One" -> "hits1", "SiriusXM Hits 1" -> "siriusxmhits1")
local function norm(s)
    s = string.lower(tostring(s or ""))
    s = s:gsub("%a+", function(w) return NUMBER_WORDS[w] or w end)
    return (s:gsub("[^%w]", ""))
end

--- Match a name against candidates. A single exact (normalized) match wins;
-- otherwise a single partial match (either name contains the other).
-- @return item|nil, table candidates (the ambiguous matches, possibly empty)
local function match_name(query, items, name_of)
    local q = norm(query)
    if q == "" then return nil, {} end
    local exact, partial = {}, {}
    for _, it in ipairs(items) do
        local n = norm(name_of(it))
        if n ~= "" then
            if n == q then
                exact[#exact + 1] = it
            elseif n:find(q, 1, true) or q:find(n, 1, true) then
                partial[#partial + 1] = it
            end
        end
    end
    if #exact == 1 then return exact[1], exact end
    if #exact > 1 then return nil, exact end
    if #partial == 1 then return partial[1], partial end
    return nil, partial
end

local function name_list(items, fmt, limit)
    local out = {}
    for i, it in ipairs(items) do
        if limit and i > limit then out[#out + 1] = "..."; break end
        out[#out + 1] = fmt(it)
    end
    return table.concat(out, ", ")
end

--- Resolve a media room by name
local function resolve_room(name)
    local items = {}
    for _, rid in ipairs(c4_home.list_media_rooms()) do
        local r = c4_home.get_room(rid)
        if r then items[#items + 1] = r end
    end
    local r, cands = match_name(name, items, function(x) return x.name end)
    if r then return r.id end
    local fmt = function(x) return x.name .. " (" .. x.id .. ")" end
    if #cands > 1 then
        return nil, "Room '" .. tostring(name) .. "' is ambiguous. Matches: " .. name_list(cands, fmt)
    end
    return nil, "Room '" .. tostring(name) .. "' was not found. Media rooms: " .. name_list(items, fmt)
end

--- Resolve a source by name within a room (or within a given source list)
local function resolve_source(room_id, name, items)
    items = items or c4_home.get_room_sources(room_id)
    local s, cands = match_name(name, items, function(x) return x.name end)
    if s then return s.id end
    local fmt = function(x) return x.name .. " (" .. x.id .. ")" end
    if #cands > 1 then
        return nil, "Source '" .. tostring(name) .. "' is ambiguous. Matches: " .. name_list(cands, fmt)
    end
    return nil, "Source '" .. tostring(name) .. "' is not available here. Available: " .. name_list(items, fmt)
end

--- Resolve a saved station/favorite by name across the room's streaming sources
local function resolve_station(room_id, name, service)
    local service_id
    if service ~= nil and service ~= "" then
        local err
        service_id, err = resolve_source(room_id, service)
        if not service_id then return nil, err end
    end
    local items = {}
    for _, src in ipairs(c4_home.get_room_sources(room_id)) do
        local dev = c4_home.get_device(src.id)
        if dev and dev.c4i == "media_service.c4i" and (not service_id or service_id == src.id) then
            for _, st in ipairs(get_device_stations(src.id)) do
                items[#items + 1] = { mediaid = st.mediaid, name = st.name, source_id = src.id, source_name = src.name }
            end
        end
    end
    local st, cands = match_name(name, items, function(x) return x.name end)
    if st then return st.mediaid end
    if #cands > 1 then
        -- Same name on several services: prefer the service already playing here
        local playing = tonumber(C4:GetDeviceVariable(room_id, ROOM_VAR.PLAYING_AUDIO_DEVICE)) or 0
        local on_playing = {}
        for _, c in ipairs(cands) do
            if c.source_id == playing then on_playing[#on_playing + 1] = c end
        end
        if #on_playing == 1 then return on_playing[1].mediaid end
        return nil, "Station '" .. tostring(name) .. "' is ambiguous. Matches: "
            .. name_list(cands, function(c) return c.name .. " (" .. c.source_name .. ", mediaid " .. c.mediaid .. ")" end, 10)
            .. ". Add params.service or use mediaid."
    end
    return nil, "Station '" .. tostring(name) .. "' was not found in this room's saved stations/favorites."
        .. " Use get_media with source_id to list a service's stations."
end

--- Find the other room that is currently playing a named service
local function resolve_service_room(room_id, service)
    local matches, playing = {}, {}
    for _, rid in ipairs(c4_home.list_media_rooms()) do
        if rid ~= room_id and C4:GetDeviceVariable(rid, ROOM_VAR.POWER_STATE) == "1" then
            local dev_id = tonumber(C4:GetDeviceVariable(rid, ROOM_VAR.PLAYING_AUDIO_DEVICE)) or 0
            if dev_id == 0 then
                dev_id = tonumber(C4:GetDeviceVariable(rid, ROOM_VAR.CURRENT_SELECTED_DEVICE)) or 0
            end
            local dev = dev_id ~= 0 and c4_home.get_device(dev_id) or nil
            local r = c4_home.get_room(rid)
            if dev and r then
                local entry = { room_id = rid, room_name = r.name, dev_name = dev.name or "" }
                playing[#playing + 1] = entry
                if match_name(service, { entry }, function(x) return x.dev_name end) then
                    matches[#matches + 1] = entry
                end
            end
        end
    end
    if #matches == 1 then return matches[1].room_id end
    local fmt = function(x) return x.room_name .. " (" .. x.room_id .. ", " .. x.dev_name .. ")" end
    if #matches > 1 then
        return nil, "Several rooms are playing '" .. tostring(service) .. "': " .. name_list(matches, fmt)
            .. ". Use source_room or source_room_id."
    end
    if #playing == 0 then
        return nil, "No other room is playing '" .. tostring(service) .. "' (no other rooms are playing anything)"
    end
    return nil, "No other room is playing '" .. tostring(service) .. "'. Playing now: " .. name_list(playing, fmt)
end

--- Turn name-based params into the numeric params dispatch_action expects.
-- Also accepts a name passed in an ID field (e.g. device_id = "Netflix").
local function resolve_action_params(room_id, action, params)
    local p = {}
    for k, v in pairs(params or {}) do p[k] = v end
    if action == "select_source" then
        if p.device_id ~= nil and not tonumber(p.device_id) then p.source, p.device_id = p.device_id, nil end
        if p.device_id == nil and p.source ~= nil then
            local id, err = resolve_source(room_id, p.source)
            if not id then return nil, err end
            p.device_id = id
        end
    elseif action == "select_station" then
        if p.mediaid ~= nil and not tonumber(p.mediaid) then p.station, p.mediaid = p.mediaid, nil end
        if p.mediaid == nil and p.station ~= nil then
            local id, err = resolve_station(room_id, p.station, p.service)
            if not id then return nil, err end
            p.mediaid = id
        end
    elseif action == "join_session" then
        if p.source_room_id ~= nil and not tonumber(p.source_room_id) then
            p.source_room, p.source_room_id = p.source_room_id, nil
        end
        if p.source_room_id == nil then
            if p.source_room ~= nil then
                local id, err = resolve_room(p.source_room)
                if not id then return nil, err end
                p.source_room_id = id
            elseif p.source_service ~= nil then
                local id, err = resolve_service_room(room_id, p.source_service)
                if not id then return nil, err end
                p.source_room_id = id
            end
        end
    end
    return p
end

-- Room variables update a few seconds after a source/station change
local SETTLE_NOTE = " Note: now_playing can show the previous song for several seconds."

--- Reply text for select_station, naming the station and service
local function station_reply(mediaid, owner_id, station)
    if station then
        local dev = c4_home.get_device(owner_id)
        local svc = (dev and dev.name) or tostring(owner_id)
        return "station selected: " .. station.name .. " on " .. svc .. " (mediaid " .. mediaid .. ")." .. SETTLE_NOTE
    end
    return "station selected (mediaid " .. mediaid .. ", not one of this room's saved stations)." .. SETTLE_NOTE
end

--------------------------------------------------------------------------------
-- Video Path
--------------------------------------------------------------------------------

--- Name a device in a video path. Many devices (e.g. a Roku) have several
-- proxies; if this one isn't a room source itself, use the room source that
-- shares its parent driver (so proxy 1941 reads as "Roku 1").
local function path_device_name(room_id, id)
    local dev = c4_home.get_device(id)
    for _, src in ipairs(c4_home.get_room_sources(room_id)) do
        if src.id == id then return src.name end
    end
    if dev and dev.parent_id then
        for _, src in ipairs(c4_home.get_room_sources(room_id)) do
            local sdev = c4_home.get_device(src.id)
            if sdev and sdev.parent_id == dev.parent_id then return src.name end
        end
    end
    return (dev and dev.name) or ("Device " .. id)
end

--- Parse CURRENT_VIDEO_PATH into [{id, name}], source first, display last
local function parse_video_path(room_id, path_xml)
    local path = {}
    if not path_xml or path_xml == "" then return path end
    local seen = {}
    for id in tostring(path_xml):gmatch("<device>%s*<id>(%d+)</id>") do
        local n = tonumber(id)
        if n and not seen[n] then
            seen[n] = true
            path[#path + 1] = { id = n, name = path_device_name(room_id, n) }
        end
    end
    return path
end

local VIDEO_NOTE = "Shows what was last selected through Control4. App or channel changes made "
    .. "with the device's own remote are not tracked."

--------------------------------------------------------------------------------
-- Room Media Status Builder
--------------------------------------------------------------------------------

--- Build media status for a single room
-- @param room_id number
-- @param session_map table|nil Optional room→session map from fetch_session_map()
-- @param opts table|nil {include_stations = bool, source_id = number}
--   Stations are omitted by default (only station_count is returned) to keep
--   replies small. include_stations lists stations for every source;
--   source_id lists stations for that one source only.
-- @return table Media status object
local function build_room_media_status(room_id, session_map, opts)
    opts = opts or {}
    local room = c4_home.get_room(room_id)
    if not room then return nil, "Room " .. tostring(room_id) .. " not found" end

    -- Single call to get all room variables
    -- On real controllers, keys may be numbers or strings — use tonumber to normalize
    local room_vars = C4:GetDeviceVariables(room_id)
    local rv = {}
    if room_vars then
        for varId, v in pairs(room_vars) do
            local nid = tonumber(varId)
            if nid then rv[nid] = v.value end
        end
    end

    local power = rv[ROOM_VAR.POWER_STATE] == "1"
    local selected = tonumber(rv[ROOM_VAR.CURRENT_SELECTED_DEVICE]) or 0
    local playing_audio = tonumber(rv[ROOM_VAR.PLAYING_AUDIO_DEVICE]) or 0
    local device_group = rv[ROOM_VAR.LAST_DEVICE_GROUP] or ""
    local has_volume = rv[ROOM_VAR.HAS_DISCRETE_VOLUME] == "1"
    local has_mute = rv[ROOM_VAR.HAS_DISCRETE_MUTE] == "1"

    -- Resolve selected device name
    local dev_id, dev_name = c4_home.resolve_selected_device(selected, playing_audio)

    -- Media type
    local media_type = nil
    if device_group == "watch" or device_group == "video" then media_type = "video"
    elseif device_group == "listen" or device_group == "audio" then media_type = "audio"
    end

    -- Now playing (only when power is on to avoid stale data)
    local now_playing = nil
    if power then
        now_playing = c4_home.parse_now_playing(rv[ROOM_VAR.CURRENT_MEDIA_INFO])
    end

    -- Video: which physical device Director routed the selection through
    local video_path, playing_on, video_note = nil, nil, nil
    if power and media_type == "video" then
        video_path = parse_video_path(room_id, rv[ROOM_VAR.CURRENT_VIDEO_PATH])
        if #video_path == 0 then video_path = nil end
        if video_path and #video_path >= 2 and video_path[2].name ~= video_path[1].name then
            playing_on = video_path[2].name
        end
        video_note = VIDEO_NOTE
    end

    -- Volume
    local volume = nil
    if has_volume then
        volume = {
            level = tonumber(rv[ROOM_VAR.CURRENT_VOLUME]),
            muted = rv[ROOM_VAR.IS_MUTED] == "1",
        }
    end

    -- Build controls.actions
    local actions = {
        play = NO_PARAMS,
        pause = NO_PARAMS,
        play_pause = NO_PARAMS,
        stop = NO_PARAMS,
        skip_fwd = NO_PARAMS,
        skip_rev = NO_PARAMS,
        room_off = NO_PARAMS,
        select_source = { params = { device_id = { type = "number" } } },
        join_session = { params = { source_room_id = { type = "number" } } },
        set_channel = { params = { channel = { type = "any" } } },
        channel_up = NO_PARAMS,
        channel_down = NO_PARAMS,
        select_station = { params = { mediaid = { type = "number" } } },
    }
    if has_volume then
        actions.set_volume = { params = { level = { type = "range", min = 0, max = 100 } } }
        actions.volume_up = { params = { step = { type = "range", min = 1, max = 20 } } }
        actions.volume_down = { params = { step = { type = "range", min = 1, max = 20 } } }
    end
    if has_mute then
        actions.mute = NO_PARAMS
        actions.unmute = NO_PARAMS
        actions.mute_toggle = NO_PARAMS
    end

    local selected_device = nil
    if dev_id then
        selected_device = { id = dev_id, name = dev_name }
    end

    -- Session info (from pre-fetched session map)
    local session = nil
    if session_map and session_map[room_id] then
        local s = session_map[room_id]
        -- Resolve room IDs to names for readability
        local room_names = {}
        for _, rid in ipairs(s.rooms) do
            local r = c4_home.get_room(rid)
            room_names[#room_names + 1] = r and r.name or tostring(rid)
        end
        session = {
            id = s.id,
            state = s.state,
            item = s.item,
            rooms = s.rooms,
            room_names = room_names,
        }
    end

    -- Build sources with station enrichment for MSP devices
    local raw_sources = c4_home.get_room_sources(room_id)
    local sources = {}
    for _, src in ipairs(raw_sources) do
        local enriched = { id = src.id, name = src.name, category = src.category }
        local dev = c4_home.get_device(src.id)
        if dev and dev.c4i == "media_service.c4i" then
            local stations = get_device_stations(src.id)
            if #stations > 0 then
                if opts.include_stations or opts.source_id == src.id then
                    enriched.stations = stations
                else
                    enriched.station_count = #stations
                end
            end
        end
        sources[#sources + 1] = enriched
    end

    return {
        room_id = room_id,
        room_name = room.name,
        power = power,
        selected_device = selected_device,
        media_type = media_type,
        volume = volume,
        now_playing = now_playing,
        playing_on = playing_on,
        video_path = video_path,
        video_note = video_note,
        session = session,
        available_sources = sources,
        controls = { actions = actions },
    }
end

--------------------------------------------------------------------------------
-- control_media Action Dispatch
--------------------------------------------------------------------------------

-- Simple transport actions: action_name → C4 command
-- Rating commands sent to media-service (MSP) drivers. Navigators send these
-- to the service driver itself (e.g. Pandora Premium receives ThumbDown with
-- ROOMID/LOCALE/SEQ/NAVID), not to the room.
local THUMB_COMMANDS = {
    thumbs_up = "ThumbUp",
    thumbs_down = "ThumbDown",
}
local _thumb_seq = 0

local SIMPLE_ACTIONS = {
    play = "PLAY",
    pause = "PAUSE",
    play_pause = "PLAYPAUSE",
    stop = "STOP",
    skip_fwd = "SKIP_FWD",
    skip_rev = "SKIP_REV",
    mute = "MUTE_ON",
    unmute = "MUTE_OFF",
    mute_toggle = "MUTE_TOGGLE",
    room_off = "ROOM_OFF",
    channel_up = "PULSE_CH_UP",
    channel_down = "PULSE_CH_DOWN",
}

--- Dispatch a control_media action
-- @param room_id number Target room
-- @param action string Action name
-- @param params table Action parameters
-- @param send_fn function(device_id, command, params) Send command function
-- @return string|nil Success message
-- @return string|nil Error message
local function dispatch_action(room_id, action, params, send_fn)
    params = params or {}

    -- Simple transport/mute/room_off actions
    if SIMPLE_ACTIONS[action] then
        send_fn(room_id, SIMPLE_ACTIONS[action], {})
        return action .. " sent"
    end

    -- set_volume
    if action == "set_volume" then
        local level = tonumber(params.level)
        if level == nil or level < 0 or level > 100 then
            return nil, "level must be 0-100"
        end
        send_fn(room_id, "SET_VOLUME_LEVEL", { LEVEL = level })
        return "volume set to " .. level
    end

    -- set_channel
    if action == "set_channel" then
        local channel = params.channel
        if not channel or tostring(channel) == "" then
            return nil, "channel is required for set_channel"
        end
        send_fn(room_id, "SET_CHANNEL", { CHANNEL = tostring(channel) })
        return "channel set to " .. tostring(channel)
    end

    -- thumbs_up / thumbs_down: rate the current track on the playing streaming service
    if THUMB_COMMANDS[action] then
        local power = C4:GetDeviceVariable(room_id, ROOM_VAR.POWER_STATE)
        local msp_id = tonumber(C4:GetDeviceVariable(room_id, ROOM_VAR.PLAYING_AUDIO_DEVICE)) or 0
        if power ~= "1" or msp_id == 0 then
            return nil, "Room is not playing a streaming service"
        end
        local dev = c4_home.get_device(msp_id)
        if not dev or dev.c4i ~= "media_service.c4i" then
            local name = dev and dev.name or tostring(msp_id)
            return nil, "Current source (" .. name .. ") does not support thumbs up/down"
        end
        _thumb_seq = _thumb_seq + 1
        send_fn(msp_id, THUMB_COMMANDS[action], {
            ROOMID = tostring(room_id),
            LOCALE = "en_US",
            SEQ = tostring(_thumb_seq),
            NAVID = "c4mcp",
        })
        return action .. " sent to " .. (dev.name or tostring(msp_id))
    end

    -- select_station (broadcast audio like TuneIn — requires mediaid from station discovery)
    if action == "select_station" then
        local mediaid = tonumber(params.mediaid)
        if not mediaid then
            return nil, "mediaid is required for select_station (numeric station ID)"
        end
        local method = params.method or "auto"
        if method ~= "auto" and method ~= "recent" and method ~= "media" then
            return nil, "method must be auto, recent or media"
        end
        if method ~= "media" then
            local owner_id, station = find_station_owner(room_id, mediaid)
            if method == "recent" and not owner_id then
                return nil, "Station " .. mediaid .. " not found in this room's streaming sources"
            end
            if owner_id and (method == "recent" or uses_play_recent(owner_id)) then
                send_fn(owner_id, "PLAY_RECENT", play_recent_params(room_id, owner_id, station))
                return station_reply(mediaid, owner_id, station)
            end
        end
        send_fn(room_id, "SELECT_AUDIO_MEDIA", {
            deselect = "0",
            type = "BROADCAST_AUDIO",
            mediaid = mediaid,
        })
        return station_reply(mediaid, find_station_owner(room_id, mediaid))
    end

    -- volume_up / volume_down
    if action == "volume_up" or action == "volume_down" then
        local step = tonumber(params.step) or 5
        if step < 1 or step > 20 then
            return nil, "step must be 1-20"
        end
        local current = tonumber(C4:GetDeviceVariable(room_id, ROOM_VAR.CURRENT_VOLUME)) or 0
        local new_level
        if action == "volume_up" then
            new_level = math.min(100, current + step)
        else
            new_level = math.max(0, current - step)
        end
        send_fn(room_id, "SET_VOLUME_LEVEL", { LEVEL = new_level })
        return "volume " .. (action == "volume_up" and "up" or "down") .. " to " .. new_level
    end

    -- select_source
    if action == "select_source" then
        local device_id = tonumber(params.device_id)
        if not device_id then
            return nil, "device_id is required for select_source"
        end
        if not c4_home.is_room_source(room_id, device_id) then
            local sources = c4_home.get_room_sources(room_id)
            local names = {}
            for _, s in ipairs(sources) do
                names[#names + 1] = s.name .. " (" .. s.id .. ")"
            end
            return nil, "Device " .. device_id .. " is not available in this room. Available: " .. table.concat(names, ", ")
        end
        if c4_home.is_watch_source(room_id, device_id) then
            send_fn(room_id, "SELECT_VIDEO_DEVICE", { deviceid = device_id })
        else
            send_fn(room_id, "SELECT_AUDIO_DEVICE", { deviceid = device_id })
        end
        local src_name = tostring(device_id)
        for _, s in ipairs(c4_home.get_room_sources(room_id)) do
            if s.id == device_id then src_name = s.name end
        end
        return "source selected: " .. src_name .. " (" .. device_id .. ")." .. SETTLE_NOTE
    end

    -- join_session
    if action == "join_session" then
        local source_room_id = tonumber(params.source_room_id)
        if not source_room_id then
            return nil, "source_room_id is required for join_session"
        end
        if source_room_id == room_id then
            return nil, "Cannot join own session"
        end
        local source_room = c4_home.get_room(source_room_id)
        if not source_room then
            return nil, "Source room " .. source_room_id .. " not found"
        end
        if not c4_home.is_media_room(source_room_id) then
            return nil, "Source room is not media-capable"
        end
        -- Read source room's current device
        local source_selected = tonumber(C4:GetDeviceVariable(source_room_id, ROOM_VAR.CURRENT_SELECTED_DEVICE)) or 0
        local source_power = C4:GetDeviceVariable(source_room_id, ROOM_VAR.POWER_STATE)
        if source_power ~= "1" or source_selected == 0 then
            return nil, "Source room is not playing media"
        end
        local da_id = c4_home.get_da_device_id()
        if source_selected == da_id then
            -- Streaming source: ROOM_OFF target first, then delayed ADD_ROOMS_TO_SESSION
            send_fn(room_id, "ROOM_OFF", {})
            C4:SetTimer(3000, function()
                local ok, timer_err = pcall(send_fn, da_id, "ADD_ROOMS_TO_SESSION", {
                    ROOM_ID = tostring(source_room_id),
                    ROOM_ID_LIST = tostring(room_id),
                })
                if not ok then
                    C4:ErrorLog("join_session ADD_ROOMS_TO_SESSION failed: " .. tostring(timer_err))
                end
            end, false)
        else
            -- Hardware source: ADD_ROOMS_TO_SESSION + SELECT_AUDIO_DEVICE
            send_fn(da_id, "ADD_ROOMS_TO_SESSION", {
                ROOM_ID = tostring(source_room_id),
                ROOM_ID_LIST = tostring(room_id),
            })
            -- Only send SELECT_AUDIO_DEVICE if the source device is available in the target room
            if c4_home.is_room_source(room_id, source_selected) then
                send_fn(room_id, "SELECT_AUDIO_DEVICE", { deviceid = source_selected })
            end
        end
        return "join_session initiated for " .. source_room.name
    end

    return nil, "Unknown action '" .. tostring(action) .. "'"
end

--------------------------------------------------------------------------------
-- MCP Tool Registration
--------------------------------------------------------------------------------

function M.register_media_tools(mcp_server)
    -- get_media
    mcp_server:register_tool("get_media", {
        description = "What's playing in each room (music, radio, TV), volume and sources. Services are not devices. Streaming sources with saved stations/favorites show a station_count; to list their stations (with the mediaid values needed for select_station), pass source_id for one source or include_stations=true for all. For video, playing_on names the physical device the selection runs on (e.g. which Roku) and video_path lists the full route; Control4 does not track app changes made with the device's own remote.",
        inputSchema = {
            type = "object",
            properties = {
                room_id = { type = "number", description = "Room ID. Omit to get all media-capable rooms." },
                room = { type = "string", description = "Optional: room name (e.g. \"Office\"), instead of room_id." },
                source = { type = "string", description = "Optional: source name (e.g. \"SiriusXM\"), instead of source_id." },
                source_id = { type = "number", description = "Optional: list stations/favorites for this source device ID only (e.g. the SiriusXM source id from available_sources)." },
                include_stations = { type = "boolean", description = "Optional: list stations/favorites for every streaming source. Can be large; prefer source_id." },
            },
        },
    }, function(args)
        local opts = {
            include_stations = args.include_stations == true,
            source_id = tonumber(args.source_id),
        }
        if args.source_id ~= nil and not opts.source_id then
            return { content = {{ type = "text", text = "Error: source_id must be a number" }}, isError = true }
        end

        -- Fetch session map once for all rooms
        local session_map = fetch_session_map()

        local room_arg = args.room_id
        if room_arg == nil then room_arg = args.room end
        if room_arg ~= nil then
            local room_id = tonumber(room_arg)
            if not room_id then
                if type(room_arg) ~= "string" then
                    return { content = {{ type = "text", text = "Error: room_id must be a number" }}, isError = true }
                end
                local rerr
                room_id, rerr = resolve_room(room_arg)
                if not room_id then
                    return { content = {{ type = "text", text = "Error: " .. rerr }}, isError = true }
                end
            end
            if not c4_home.is_media_room(room_id) then
                local room = c4_home.get_room(room_id)
                if not room then
                    return { content = {{ type = "text", text = "Error: Room " .. room_id .. " not found" }}, isError = true }
                end
                return { content = {{ type = "text", text = "Error: Room " .. room.name .. " (" .. room_id .. ") is not media-capable" }}, isError = true }
            end
            if not opts.source_id and args.source ~= nil then
                local sid, serr = resolve_source(room_id, args.source)
                if not sid then
                    return { content = {{ type = "text", text = "Error: " .. serr }}, isError = true }
                end
                opts.source_id = sid
            end
            if opts.source_id and not c4_home.is_room_source(room_id, opts.source_id) then
                local names = {}
                for _, s in ipairs(c4_home.get_room_sources(room_id)) do
                    names[#names + 1] = s.name .. " (" .. s.id .. ")"
                end
                return { content = {{ type = "text", text = "Error: Source " .. opts.source_id .. " is not available in this room. Available: " .. table.concat(names, ", ") }}, isError = true }
            end
            local status, err = build_room_media_status(room_id, session_map, opts)
            if not status then
                return { content = {{ type = "text", text = "Error: " .. err }}, isError = true }
            end
            return status
        end

        -- No room_id: return all media-capable rooms
        local media_rooms = c4_home.list_media_rooms()
        if not opts.source_id and args.source ~= nil then
            local all_sources, seen = {}, {}
            for _, rid in ipairs(media_rooms) do
                for _, s in ipairs(c4_home.get_room_sources(rid)) do
                    if not seen[s.id] then seen[s.id] = true; all_sources[#all_sources + 1] = s end
                end
            end
            local sid, serr = resolve_source(nil, args.source, all_sources)
            if not sid then
                return { content = {{ type = "text", text = "Error: " .. serr }}, isError = true }
            end
            opts.source_id = sid
        end
        local result = {}
        for _, room_id in ipairs(media_rooms) do
            local status = build_room_media_status(room_id, session_map, opts)
            if status then
                result[#result + 1] = status
            end
        end
        return result
    end, "read")

    -- control_media
    mcp_server:register_tool("control_media", {
        description = "Music, radio, TV in a room: play, pause, volume, station, source, join rooms, room_off. Actions: play, pause, play_pause, stop, skip_fwd, skip_rev, set_volume, volume_up, volume_down, mute, unmute, mute_toggle, room_off, select_source, join_session, set_channel, channel_up, channel_down, select_station, thumbs_up, thumbs_down (rate the current track on streaming services that support it, e.g. Pandora).",
        inputSchema = {
            type = "object",
            properties = {
                room_id = { description = "Target room ID (number), or \"all\" for all media-capable rooms. You can pass room (name) instead." },
                room = { type = "string", description = "Target room name (e.g. \"Office\"), instead of room_id." },
                action = {
                    type = "string",
                    enum = {"play", "pause", "play_pause", "stop", "skip_fwd", "skip_rev", "set_volume", "volume_up", "volume_down", "mute", "unmute", "mute_toggle", "room_off", "select_source", "join_session", "set_channel", "channel_up", "channel_down", "select_station", "thumbs_up", "thumbs_down"},
                    description = "Media action to perform",
                },
                params = {
                    type = "object",
                    description = "Action parameters. set_volume: {level: 0-100}. volume_up/down: {step: 1-20, default 5}. select_source: {device_id: N}. join_session: {source_room_id: N}. set_channel: {channel: N}. select_station: {mediaid: N, method: optional auto|recent|media; auto plays SiriusXM via its driver, others via the room} (get mediaid values from get_media with source_id). Names instead of IDs also work: select_source: {source: \"Netflix\"}. select_station: {station: \"Hits 1\", service: optional \"SiriusXM\"}. join_session: {source_room: \"Office\"} or {source_service: \"Pandora\"} (joins the room currently playing that service).",
                },
            },
            required = {"action"},
        },
    }, function(args)
        -- Write Control (Allowlist / Blocklist) covers devices only, not rooms:
        -- media is open to any key with write scope. A Read key cannot call this.
        if not args.action then
            return { content = {{ type = "text", text = "Error: action is required" }}, isError = true }
        end

        local send_fn = function(device_id, command, params)
            C4:SendToDevice(device_id, command, params or {})
        end

        -- room_id = "all": dispatch to all media-capable rooms
        if args.room_id == "all" or args.room == "all" then
            -- Reject actions that require per-room device/session context.
            -- set_channel is allowed (same channel to all rooms is reasonable).
            if args.action == "select_source" or args.action == "join_session" or args.action == "select_station"
                or THUMB_COMMANDS[args.action] then
                return { content = {{ type = "text", text = "Error: " .. args.action .. " requires a specific room_id, cannot use 'all'" }}, isError = true }
            end
            local media_rooms = c4_home.list_media_rooms()
            local count = 0
            local skipped = 0
            for _, rid in ipairs(media_rooms) do
                local msg = dispatch_action(rid, args.action, args.params, send_fn)
                if msg then
                    count = count + 1
                else
                    skipped = skipped + 1
                end
            end
            local text = args.action .. " sent to " .. count .. " rooms"
            if skipped > 0 then
                text = text .. " (" .. skipped .. " skipped)"
            end
            return { content = {{ type = "text", text = text }}, isError = false }
        end

        -- Single room
        local room_id = tonumber(args.room_id)
        if not room_id then
            local room_arg = args.room_id
            if room_arg == nil then room_arg = args.room end
            if type(room_arg) ~= "string" or room_arg == "" then
                return { content = {{ type = "text", text = "Error: room_id (number), room (name) or \"all\" is required" }}, isError = true }
            end
            local rerr
            room_id, rerr = resolve_room(room_arg)
            if not room_id then
                return { content = {{ type = "text", text = "Error: " .. rerr }}, isError = true }
            end
        end
        if not c4_home.is_media_room(room_id) then
            local room = c4_home.get_room(room_id)
            if not room then
                return { content = {{ type = "text", text = "Error: Room " .. room_id .. " not found" }}, isError = true }
            end
            return { content = {{ type = "text", text = "Error: Room " .. room.name .. " (" .. room_id .. ") is not media-capable" }}, isError = true }
        end

        local params, perr = resolve_action_params(room_id, args.action, args.params)
        if not params then
            return { content = {{ type = "text", text = "Error: " .. perr }}, isError = true }
        end

        local msg, err = dispatch_action(room_id, args.action, params, send_fn)
        if not msg then
            return { content = {{ type = "text", text = "Error: " .. err }}, isError = true }
        end

        local room = c4_home.get_room(room_id)
        local room_name = room and room.name or tostring(room_id)
        return { content = {{ type = "text", text = room_name .. ": " .. msg }}, isError = false }
    end, "write")
end

return M
