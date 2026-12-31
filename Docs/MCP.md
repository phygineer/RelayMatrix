# Relay Matrix Local MCP Server

Relay Matrix includes an optional, **localhost-only (`127.0.0.1`)** Model Context Protocol (MCP) server built directly on Apple's `Network.framework`. It lets local AI assistants (Antigravity, Claude Desktop, Cursor, Codex, or custom scripts) inspect audio endpoints, build mix-minus patches, control live routing, read event logs, and trigger on-device speech listening and transcription.

## Security & Privacy Model

- **Off by default:** The server does not listen until you explicitly toggle **Enable Local MCP Server** on inside the app (**Setup** tab or **Activity → Speech & Control** widget).
- **Loopback only:** Bound strictly to `127.0.0.1` (default port `47621`). Never exposed to LAN or external interfaces.
- **Live audit trail:** Every MCP request (`initialize`, `tools/list`, `tools/call`) is recorded in both the **Setup** MCP activity list and the main **Activity → Event Log** (`MCP` category).
- **Build-time opt-out:** You can strip all MCP server code and UI completely from the binary at build time:

  ```bash
  ./Scripts/build.sh --no-mcp
  # or
  ENABLE_MCP=0 ./Scripts/build.sh
  ```

## Quick Start

1. Build and launch Relay Matrix (MCP is compiled in by default):
   ```bash
   ./Scripts/build.sh && ./Scripts/run.sh
   ```
2. Open the **Setup** tab (or **Activity → Speech & Control** widget) and toggle **Enable Local MCP Server** on.
3. Verify the health endpoint:
   ```bash
   curl http://127.0.0.1:47621/health
   ```

## MCP Client Configuration

Add the following to your MCP client configuration (also available via one-click **Copy JSON** in the **Setup** tab):

```json
{
  "mcpServers": {
    "relay-matrix": {
      "url": "http://127.0.0.1:47621/mcp"
    }
  }
}
```

Protocol: **MCP Streamable HTTP / JSON-RPC 2.0** (`POST http://127.0.0.1:47621/mcp`).

---

## Available Tools (23)

### Status & Endpoint Discovery

| Tool | Parameters | Description |
|---|---|---|
| `get_status` | *(none)* | Returns `running`, `starting`, `paused`, `editable`, `status`, endpoint counts, `active_sends`, `xruns`, and `virtual_mics`. |
| `refresh_endpoints` | *(none)* | Rescans connected Core Audio hardware devices and active audio app processes. |
| `list_endpoints` | *(none)* | Lists all Core Audio input/output devices (UID, channels, sample rate, virtual flag) and running audio applications (bundle ID, name, PIDs). |
| `list_relays` | *(none)* | Lists installed `RelayMic01`–`RelayMic12` HAL drivers in `/Library/Audio/Plug-Ins/HAL` and whether each is active in Core Audio. |

### Patch & Mix-Minus Management

| Tool | Parameters | Description |
|---|---|---|
| `get_patch` | *(none)* | Returns current sources, destinations, master levels/mutes, mix-minus exclusions, and active/blocked routes. |
| `add_source` | `name` or `key`, optional `kind` (`device`\|`application`), optional `mute_original` (default `true`) | Adds an input device or running audio app to the patch (requires routing stopped). |
| `remove_source` | `name` (name, key, or UUID) | Removes a source from the patch (requires routing stopped). |
| `add_destination` | `name` or `uid` | Adds an output device or virtual mic to the patch (requires routing stopped). |
| `remove_destination` | `name` (name, UID, or UUID) | Removes a destination from the patch (requires routing stopped). |
| `set_send` | `source`, `destination`, optional `enabled` (bool), optional `level` (`0.0`–`1.0`) | Enables/disables or adjusts gain on a single matrix send (works live). |
| `set_destination_master` | `destination`, optional `level` (`0.0`–`1.0`), optional `muted` (bool) | Adjusts master volume or mute on an output column (works live). |
| `set_mix_minus` | `destination`, `exclude_source` (source name/ID, or empty to clear) | Sets or clears mix-minus feedback exclusion for a destination. |
| `clear_sends` | *(none)* | Disables all sends in the matrix immediately. |
| `reset_patch` | *(none)* | Removes all sources, destinations, and sends (requires routing stopped). |

### Live Routing Control

| Tool | Parameters | Description |
|---|---|---|
| `start_routing` | *(none)* | Starts the Core Audio routing graph with the current patch (including Bluetooth duplex priming if needed). |
| `stop_routing` | *(none)* | Stops live audio routing immediately. |
| `toggle_pause` | optional `paused` (bool) | Pauses or resumes live audio output instantaneously while keeping the Core Audio graph warm. |

### Listening & On-Device Transcription

| Tool | Parameters | Description |
|---|---|---|
| `set_transcription` | `enabled` (bool) | Starts or stops on-device speech recognition via Apple's `Speech` framework (`requiresOnDeviceRecognition = true`). |
| `get_transcription` | optional `limit` (default `25`) | Returns transcription status, live partial text, and recent timestamped transcript history. |
| `clear_transcription` | *(none)* | Clears local transcription history. |
| `listen_and_transcribe` | optional `duration_seconds` (`1`–`30`, default `5`), optional `stop_after` (bool, default `false`) | Ensures on-device transcription is active, listens for `duration_seconds`, and returns newly captured segments plus live partial text. |

### Activity & Event Log

| Tool | Parameters | Description |
|---|---|---|
| `get_activity_log` | optional `category` (`Routing`\|`Devices`\|`MCP`\|`Errors`), optional `limit` (default `50`) | Reads timestamped in-app activity events. |
| `clear_activity_log` | *(none)* | Clears the in-app event log. |

---

## Example JSON-RPC Requests

### List all tools
```bash
curl -s http://127.0.0.1:47621/mcp \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}' | jq .
```

### Listen and transcribe for 5 seconds
```bash
curl -s http://127.0.0.1:47621/mcp \
  -H 'Content-Type: application/json' \
  -d '{
    "jsonrpc":"2.0",
    "id":2,
    "method":"tools/call",
    "params":{
      "name":"listen_and_transcribe",
      "arguments":{"duration_seconds":5,"stop_after":true}
    }
  }' | jq .
```

### Pause live audio routing
```bash
curl -s http://127.0.0.1:47621/mcp \
  -H 'Content-Type: application/json' \
  -d '{
    "jsonrpc":"2.0",
    "id":3,
    "method":"tools/call",
    "params":{"name":"toggle_pause","arguments":{"paused":true}}
  }' | jq .
```
