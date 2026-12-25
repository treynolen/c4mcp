# C4MCP — Control4 MCP Server

**[Download c4mcp.c4z](https://github.com/treynolen/c4mcp/releases/latest/download/c4mcp.c4z)**

A Control4 DriverWorks driver that exposes your smart home via the [Model Context Protocol (MCP)](https://modelcontextprotocol.io/) over HTTP. Point any MCP-compatible AI client — Claude Code, Claude Desktop, OpenClaw, etc. — at your controller and control your home with natural language.

**Requires**: Control4 OS 3.3.0+. Generating the HTTPS certificate on the controller requires OS 3.4.1+.

> **Based on [oliverpell/c4mcp](https://github.com/oliverpell/c4mcp) by Oliver Pell.** This fork started from his version 3, which provides the MCP server, security and device control it is built on. It has since grown well beyond that and is developed separately. See [What this fork adds](#what-this-fork-adds).

## What It Does

- Runs an MCP server directly on the Control4 controller — no external server needed
- Exposes device state, room layout, and control via standard MCP tools
- Supports lights, thermostats, blinds, locks, relays, sensors, experience buttons, and more
- Room-centric media control — play/pause, volume, source selection, broadcast audio stations, multi-room sessions
- Bearer token authentication for LAN security
- HTTP and HTTPS transport

## What this fork adds

| Area | Added since version 3 of the original |
|---|---|
| **Lighting scenes** | List, run and turn off Advanced Lighting scenes by name, and see which are active |
| **Voice scenes** | Run the voice scenes and programming you made for Alexa, choosing which ones the AI may use |
| **Alarm systems** | Partition state, open zones by name, and arming in the modes your panel offers. Disarming is off unless you allow it |
| **Thermostats** | Separate heat and cool setpoints, detected automatically, in each thermostat's own scale (°F or °C) |
| **Music and TV** | Names instead of ID numbers, thumbs up/down, a fix for SiriusXM channels that didn't tune, faster favorites updates, and which device a video source runs on |
| **Owner controls** | Separate Allow and Block lists, a choice to block scenes that include blocked lights, and hiding devices that are hidden in Composer |
| **Smaller AI models** | Shorter replies, lookup by name, clearer tool descriptions, and an [instructions template](docs/ai-instructions.md) tested with local models |
| **Upkeep** | The device list refreshes by itself after changes in Composer |

Tested mainly on one home controller running OS 4.3.0. On OS 3.4.3, reading device states and the alarm features have been tested on a second system. Arming and disarming have been tested on two alarm panels, a DSC PowerSeries and a DSC Neo, so other brands may behave differently. Voice scenes rely on an undocumented request to Control4's Alexa Voice Scene driver, so a future update from Control4 could break them. The full history is in the changelog at the end of the [documentation](c4mcp/www/documentation.html).

## Quick Start

1. [Download c4mcp.c4z](https://github.com/treynolen/c4mcp/releases/latest/download/c4mcp.c4z) (or build from source — see [Building](#building))
2. Install `c4mcp.c4z` on your controller via Composer Pro (search under Controllers)
3. Go to the driver's **Actions** tab and press **Generate API Key**, entering a name and choosing the **Write** scope (Read can only view; Full can also edit Device Profiles). Copy the key from the **Last Generated Key** property (auto-clears after 30s)
4. Configure your MCP client to connect to `http://<controller-ip>:9201/mcp` with the API key as a Bearer token

See the full [documentation](c4mcp/www/documentation.html) for client configuration examples, HTTPS setup, device profiles, troubleshooting, and more.

## Building

Requires [DriverPackager and DriverValidator](https://snap-one.github.io/docs-driverworks/) (Windows/WSL) in PATH.

```bash
make build    # Build c4mcp.c4z
make clean    # Remove build artifacts
```

Install the resulting `c4mcp/build/c4mcp.c4z` on your controller via Composer Pro.

## Project Structure

```
c4mcp/
├── driver.lua            # Entry point
├── driver.xml            # Driver manifest
├── c4mcp.c4zproj         # Build project file
├── modules/
│   ├── mcp_server.lua    # MCP JSON-RPC protocol handler
│   ├── http_server.lua   # Raw TCP → HTTP server
│   ├── server.lua        # Server lifecycle (HTTP/HTTPS)
│   ├── auth.lua          # API key authentication
│   ├── c4_home.lua       # Smart home data layer
│   ├── c4_media.lua      # Media status and control
│   ├── c4_scenes.lua     # Lighting scenes
│   ├── c4_voice.lua      # Voice scenes (Alexa Voice Scene driver)
│   ├── control.lua       # Device control dispatch
│   ├── device_config.lua # Custom device profiles
│   └── device_types.lua  # Per-type control handlers
└── www/
    └── documentation.html     # Full documentation
```

## License

[MIT](LICENSE). Original work © 2026 Oliver Pell.
