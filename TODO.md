# Revive KBridge — TODO & Feature Parity

Tracking remaining fixes, camera stabilization, and feature parity items with original `viewit/KX-Bridge-Release` across multi-printer management.

---

## 1. Live Camera Reliability (Priority)
> Camera currently defaults to **off** on Cockpit mount so opening `/printers/:id` or OrcaSlicer's Device tab does not hammer `:18088` unintentionally.
- [ ] Investigate Anycubic Kobra 4 `:18088` `HTTP 429` camera lockouts, stalled/frozen MSE fMP4 frames, and WebKitGTK/browser MSE decoding quirks.
- [ ] Audit stream handshake (`video/report`, `startCapture`/`stopCapture` MQTT timing), TCP keepalive/reconnection pacing, and MJPEG/snapshot fallback behavior compared to `viewit/KX-Bridge-Release` and `bloodf/kobracontrol`.
- [ ] Keep camera off by default on Cockpit load until stream reliability is rock-solid (or make auto-start an opt-in per-printer setting).

---

## 2. Large G-Code Uploads (30 MB+ — Replicated 75 MB & Streamed)
> Replicated on a real 75 MB plate; `:gen_tcp` upload now streams from disk in 64 KB chunks with throttled live progress UI across Cockpit, G-Code Library, Fleet, and navbar.
- [x] Replicate and test 30 MB–200 MB `.gcode` / `.bgcode` uploads from OrcaSlicer to Kobra X and Kobra 4 over LAN/Wi-Fi (verified 75 MB plate).
- [x] Stream the multipart upload body from disk in 64 KB chunks over `:gen_tcp` in `ReviveKbridge.Anycubic.Uploader` with throttled progress callbacks instead of concatenating the entire file in RAM.
- [x] Surface/log `Uploader.upload_gcode/4` errors in `Moonraker.Router` and non-blocking `Fleet.dispatch_print/4`.
- [ ] Refresh stale `upload_url` session tokens automatically and retry once if printer HTTP upload rejects an expired `?s=` token.
- [x] Bound `GcodeMeta` thumbnail and `EXCLUDE_OBJECT_DEFINE` regex scans to header slices to avoid scanning whole 50–200 MB files.

---

## 3. Spoolman Integration
- [ ] Add global/per-bridge Spoolman settings (`spoolman_url`, `enabled`, connection test action) persisted in SQLite settings.
- [ ] Implement `ReviveKbridge.Integrations.Spoolman` HTTP client (`GET /api/v1/spool`, `PUT /api/v1/spool/:id/use`, health check).
- [ ] Add **Assign Spool** picker inside Cockpit's Filament Slot Modal (`PrinterLive`) and persist `slot_index -> spool_id` mapping (stored per printer / via `State` KV).
- [ ] Surface Spoolman remaining weight badges & low-spool warnings inside **Print Setup Dialog** (`PrintDialog`) before starting a print, with option to update spool assignment per channel.
- [ ] Track filament extruded/used on print completion/cancellation and deduct remaining filament in Spoolman automatically (plus `POST /server/spoolman/*` Moonraker endpoints if needed).

---

## 4. Obico Integration (Moonraker-Obico / Spaghetti Detection)
- [ ] Audit Moonraker endpoints (`/printer/objects/query`, `/server/files/*`, `/printer/info`, `/webcam/*`) against `moonraker-obico` expectations for multi-printer ports (`7125`, `7126`, ...).
- [ ] Ensure `GET /camera/:id/snapshot` and `GET /camera/:id/stream` respond reliably on demand without hitting firmware `:18088` `HTTP 429` limits (reuse already-open FLV/fMP4 keyframe or throttle reconnects).
- [ ] Expose optional RTSP / raw H.264 stream relay helper for low-CPU `moonraker-obico` WebRTC ingestion.
- [ ] Verify Z-height (`gcode_position[2]`), layer count, and print state transitions (`printing`, `paused`, `standby`, `complete`, `error`) so Obico pause/cancel webhooks work end-to-end.
- [ ] Add Obico status/settings panel per printer (optional link URL, test snapshot, auto-pause telemetry).

---

## 5. Smart Power Switch
> Note: Basic `power_on_url` / `power_off_url` fields and `Fleet.toggle_power/2` HTTP calls exist; wire full switch drivers, Moonraker API, UI, and cooldown automation.
- [ ] Support switch types per printer:
  - [ ] Shelly Gen1 (`/relay/0?turn=on|off`) & Gen2 RPC (`/rpc/Switch.Set?id=0&on=true|false`)
  - [ ] Tasmota (`/cm?cmnd=Power%20On|Off`)
  - [ ] Home Assistant REST (`POST /api/services/switch/turn_on|turn_off` with Bearer token & `entity_id`)
  - [ ] Generic HTTP GET/POST webhook (`power_on_url` / `power_off_url`)
- [ ] Poll or query live switch power state (`ON` / `OFF` / watts if available) periodically or on demand.
- [ ] Add 1-click Power toggle buttons (with confirmation) in **Fleet** cards and **Printer Cockpit** header/settings.
- [ ] Implement Moonraker `machine.device_power` JSON-RPC & HTTP endpoints (`/machine/device_power/devices`, `/machine/device_power/status`, `/machine/device_power/device`).
- [ ] Add safe **Auto-Power-Off after print** per printer: wait until `print_state` finishes (`complete`/`standby`) AND `nozzle_temp <= cooldown_threshold` (e.g. `50°C`) + grace delay before cutting power.

---

## 6. Home Assistant MQTT Discovery
- [ ] Add external MQTT broker configuration (`host`, `port`, `username`, `password`, `tls`, `discovery_prefix`, `enabled`) using pure-Elixir `MqttCodec` / supervision worker.
- [ ] Publish Home Assistant MQTT Discovery configs per printer (`homeassistant/<component>/revive_kbridge_<printer_id>_<entity>/config`) with shared `device` identifiers & LWT availability (`offline`/`online`).
- [ ] Publish sensors & binary sensors:
  - [ ] Print state, Kobra state, progress `%`, current/total layers, Z height, elapsed & remaining time, active filename
  - [ ] Nozzle current/target °C, Bed current/target °C, Part cooling fan `%`, Speed mode
  - [ ] Connected / active print binary sensors
  - [ ] ACE / AMS slot summary sensors (material, hex color, loaded status) & ACE dryer temp/humidity/remaining time
- [ ] Publish entities & command subscriptions:
  - [ ] `light` entity (Chamber Light ON/OFF + brightness)
  - [ ] `camera` entity (active job thumbnail / live snapshot JPEG)
  - [ ] `button` entities (Pause, Resume, Stop Print, Home All, Restart Camera)
  - [ ] `switch` entity (Smart Power Switch if configured)

---

## 7. OrcaSlicer Filament Sync & Profile Matching
> Note: Stock OrcaSlicer `lane_data` (`lane0..laneN`), Happy Hare `mmu` arrays, and `/server/files/directory` endpoints are implemented.
- [x] Audit & implement live filament **Sync** for stock OrcaSlicer (`GET /server/database/item?namespace=lane_data`, `printer.objects.query` `mmu` gate arrays, and `/server/files/directory`).
- [ ] Support writing slot edits back cleanly when OrcaSlicer posts `lane_data` updates (`POST /server/database/item`) or triggers Moonraker filament sync actions.
- [ ] Bundle OrcaSlicer filament catalog (`orca_filaments.json`) and add a **Brand / Profile Picker** per slot inside Cockpit's Filament Slot Modal (syncing `tray_info_idx`, `filament_vendor`, and `filament_name` into `lane_data`).
- [ ] Add **OrcaSlicer Custom User Profile ZIP Import** (`~/.config/OrcaSlicer/user/<id>/filament/*.json`) persisted in SQLite.
- [ ] Add **third-party RFID tag matching** (e.g., ACE RFID tags with `sku`/`brand_name`/`material_name`) auto-matched to imported OrcaSlicer vendor + filament profiles.

---

## 8. Secondary UI Polish
- [ ] **Bulk selection & batch delete** in `/files` (**Bridge Library** & **On Printer** tabs).
- [ ] **Live Temperature History Chart** on Printer Cockpit (`nozzle` + `bed` rolling 60-point sparkline/chart).
- [ ] **Multi-language UI (i18n)** via Gettext (`en`, `de`, `es`, `fr`, `it`, `zh-cn`).
