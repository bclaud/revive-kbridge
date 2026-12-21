# Revive KBridge

A multi-printer **Anycubic Kobra (Firmware 2.0 / LAN mode)** Moonraker bridge written in **Elixir** and **Phoenix LiveView**, packed as a Nix flake (`mixRelease` + NixOS module).

> Designed as a modern, multi-printer replacement for the original KX-Bridge with native fleet supervision, per-printer Moonraker HTTP/WebSocket ports, rich LiveView controls, and stock OrcaSlicer integration.

---

## Features

- **Multi-Printer Fleet Supervision (`/`)**
  - Runs each printer under an isolated `:rest_for_one` OTP supervision subtree (`State` → `MqttClient` → `Camera` → per-printer `Bandit` Moonraker listener).
  - Sticky top navigation bar with **1-click quick printer switcher** pills (live online/printing status & progress) + mobile selector.
  - LAN SSDP auto-discovery on `:18910` and AES/MD5 credential extraction (no manual cloud tokens needed).
- **Per-Printer Moonraker HTTP & WebSocket API (`:7125`, `:7126`, …)**
  - Exposes Moonraker/Klipper-compatible HTTP and JSON-RPC WebSocket (`/websocket`) listeners so OrcaSlicer connects directly to each printer on its own port.
  - Visiting a printer's Moonraker root (`GET http://<host>:7125/`) automatically redirects (`302`) to that printer's Cockpit in Revive KBridge (`http://<host>:7120/printers/:id`), so OrcaSlicer's **Device** tab opens straight into the right printer.
- **OrcaSlicer Upload & Stock 2.5.3 Live Filament Sync**
  - Handles OrcaSlicer `.gcode` / `.bgcode` uploads and prints (`print=false` prepares the file and opens the slot-mapping dialog in Cockpit; `print=true` checks slot compatibility and blocks mismatches).
  - Includes a built-in per-printer **Kobra G-Code Adapter** (documented at `/gcode-adapter`) that automatically rewrites OrcaSlicer Klipper `SET_VELOCITY_LIMIT ACCEL=` → `M204 S` and `SET_PRESSURE_ADVANCE ADVANCE=` → `M900 K` (keeping `SQUARE_CORNER_VELOCITY` untouched and skipping `.bgcode`), synthesizes missing Anycubic flush-matrix/touchscreen metadata (`paint_info`, `project_info`, `exclude_object`, `ams_info`, `statistics`), injects `M75` after initial `T0`, and prepends Layer-1 object-skip Z-sync — matching Anycubic Slicer Next 2.0.0.7 output on Kobra X & Kobra 4.
  - Implements stock **OrcaSlicer 2.5.3** `lane_data` (`GET /server/database/item?namespace=lane_data`), Happy Hare `mmu` gate arrays (`gate_status`, `gate_material`, `gate_color`, `gate_temperature`), and `/server/files/directory` so OrcaSlicer's **Sync** button populates live loaded filaments directly.
- **Printer Cockpit (`/printers/:id`)**
  - **Active Print Card & Header Actions:** Pause, Resume, Stop Print (`cancel`), Mid-Print Object Skipping (`skip/query_obj` + SVG), Z-height, layer progress, and ETA.
  - **ACE Pro / ACE Gen 2 & Toolhead Filament Management:** Visual slot cards with color swatches, material selection modal, feed/retract controls, and ACE dryer presets (`Dry PLA`, `Dry PETG`, `Stop Dry`).
  - **Print Setup Dialog:** Maps G-code channels (`T0..TN`) to compatible loaded slots, supports pre-print object skipping (`EXCLUDE_OBJECT_DEFINE`), and toggles Auto-Leveling / Vibration Compensation.
  - **Motion & Homing Joypad:** 3×3 XY pad, Z rocker, Home XY / Home Z / Home All (XYZ) / Motors Off, unified step presets (`0.1 / 1 / 5 / 10 / 50 mm` + custom input).
  - **Thermals, Cooling & Lighting:** Nozzle/Bed targets & presets (`Off`, `PLA`, `PETG`, `ABS`), part cooling fan slider, speed mode selector (`Silent`, `Std`, `High`, `Ultra`), and Chamber Light toggle.
  - **Live Camera (Opt-In / Experimental):** Off by default on page load with Start / Stop / Reset controls and zero-transcode MSE fMP4 remuxing (FLV → fMP4) + MJPEG fallback. *(Ongoing camera reliability work is tracked in [`TODO.md`](TODO.md#1-live-camera-reliability-priority).)*
- **G-Code Library (`/files`)**
  - Card grid with embedded `.gcode` and binary `.bgcode` thumbnail extraction, metadata badges (time, layers, filament), last-job status, preview modal, download (`GET /files/:id/download`), and **On Printer** (`file/listLocal`) management tab.

---

## Quick Start

### 1. NixOS Module (Flake)

Add `revive-kbridge` to your NixOS flake inputs and enable the systemd service:

```nix
# flake.nix
{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixpkgs-unstable";
    revive-kbridge = {
      url = "github:bclaud/revive-kbridge";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };
}
```

```nix
# configuration.nix / host module
{ inputs, ... }:
{
  imports = [ inputs.revive-kbridge.nixosModules.default ];

  services.revive-kbridge = {
    enable = true;
    openFirewall = true; # opens 7120 (Web UI) and 7125-7130 (Moonraker ports)
    # Optional overrides:
    # port = 7120;
    # host = "localhost";
    # dataDir = "/var/lib/revive-kbridge";
    # moonrakerPortRange = { from = 7125; to = 7130; };
  };
}
```

The NixOS module runs SQLite Ecto migrations automatically before starting the release, stores data under `/var/lib/revive-kbridge`, generates and persists `SECRET_KEY_BASE` locally in `${dataDir}/.secret_key_base`, and runs `ffmpeg` on `PATH` if camera MJPEG fallback is used.

### 2. Local Development (`nix develop`)

```bash
git clone https://github.com/bclaud/revive-kbridge.git
cd revive-kbridge
nix develop
mix setup
mix phx.server
```

Open **`http://localhost:7120`** in your browser to open the Fleet dashboard, discover your printers on the LAN, and assign each printer a Moonraker port (`7125`, `7126`, ...).

### 3. Connecting OrcaSlicer

In OrcaSlicer (tested on **stock OrcaSlicer 2.5.3**):
1. Edit the printer connection settings (Wi-Fi icon next to Printer).
2. Set **Host Type** to **Octo/Klipper**.
3. Set **Hostname, IP or URL** to `http://<bridge-host>:7125` (or `:7126`, matching the printer's configured `moonraker_port`).
4. Click **Test** — OrcaSlicer connects to the printer's dedicated Moonraker bridge, supports **Sync** in the Filament section, and loads the printer's Cockpit directly in the **Device** tab.

---

## Configuration (Environment Variables)

| Variable | Default | Description |
| --- | --- | --- |
| `PORT` | `7120` | Phoenix Web UI HTTP port |
| `PHX_HOST` | `localhost` | Public hostname for Phoenix URL generation |
| `REVIVE_KBRIDGE_DATA_DIR` | `priv/data` (dev) / `~/.local/share/revive-kbridge` (prod) | Directory for SQLite database and uploaded `.gcode`/`.bgcode` files |
| `DATABASE_PATH` | `${REVIVE_KBRIDGE_DATA_DIR}/revive_kbridge.db` | SQLite database file path |
| `REVIVE_KBRIDGE_CERTS_DIR` | `priv/certs` in app dir | Directory containing `anycubic_slicer.crt` and `anycubic_slicer.key` |
| `SECRET_KEY_BASE` | auto-generated in dev / systemd script | Phoenix cookie & LiveView signing secret |

### About `priv/certs/anycubic_slicer.{crt,key}`

Anycubic Kobra Firmware 2.0 printers enforce mutual TLS (mTLS) on their local LAN MQTT broker (`:9883`). `priv/certs/anycubic_slicer.crt` and `priv/certs/anycubic_slicer.key` are the shared, generic Anycubic Slicer Next client certificate and key extracted from Anycubic's public slicer protocol (identical to upstream `viewit/KX-Bridge-Release`) — they are **not** user-specific or account credentials.

---

## Roadmap

Remaining camera stabilization work and feature-parity items (Spoolman, Obico, Smart Power Switch drivers, Home Assistant MQTT Discovery, OrcaSlicer profile/RFID matching) are tracked in **[`TODO.md`](TODO.md)**.

---

## Credits & Acknowledgments

This project stands on the shoulders of the community reverse-engineering and tooling work done by:

- **[KX-Bridge / OrcaSlicer-KX](https://gitea.it-drui.de/viewit/OrcaSlicer-KX)** by **viewit** — the original KX-Bridge implementation, Anycubic Firmware 2.0 local MQTT/HTTP protocol & credential reverse engineering, mTLS client certificates, ACE mapping, and Moonraker bridge architecture.
- **[KobraControl](https://github.com/bloodf/kobracontrol)** by **bloodf** — inspiration for multi-printer UX, filament slot editing dialogs, ACE Gen 2 / ACE Pro controls, motion joypad ergonomics, and print workflows.
- **[OrcaSlicer](https://github.com/OrcaSlicer/OrcaSlicer)** — Moonraker `lane_data` and Happy Hare `mmu` filament synchronization specification.

---

## License

MIT
