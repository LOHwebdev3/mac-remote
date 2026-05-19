# Mac Remote

Control your Mac's system volume — plus a Stream Deck-style grid of custom shortcuts — from a phone app connected over USB.

```
[ Phone (Flutter app) ]  --ws://127.0.0.1:8765 (via USB)-->  [ Mac (Node server) ]  --osascript-->  [ macOS ]
```

The app always connects to `127.0.0.1:8765`. You bridge that to the Mac with `adb reverse` (Android) or, on iOS, by routing the phone's loopback through Personal Hotspot over USB — see [Connecting over USB](#connecting-over-usb) below.

## Components

- `server/` — Node.js WebSocket server (runs on your Mac, controls volume via `osascript`)
- `mobile/` — Flutter app, runs on iOS + Android

## 1. Run the Mac server

```bash
cd server
npm install        # only first time
npm start
```

It listens on port 8765 on localhost. With the USB bridge below, the phone reaches it as if it were running on the phone itself.

## 2. Run the mobile app

Requires the [Flutter SDK](https://docs.flutter.dev/get-started/install).

```bash
cd mobile
flutter pub get    # only first time
flutter run        # picks up a connected device / simulator
```

To target a specific device, run `flutter devices` and then `flutter run -d <id>`.

## 3. Use it

1. Set up the USB bridge below (one-time per session for Android, persistent for iPhone hotspot).
2. Launch the app — it auto-connects on start. If the status dot is red/grey, tap **Reconnect**.
3. Drag the volume slider; toggle Mute; switch to the **Shortcuts** tab to fire actions.

## Connecting over USB

### Android — via `adb reverse`

With the phone plugged in and USB debugging enabled, run on the Mac (once per reboot/replug):

```bash
adb reverse tcp:8765 tcp:8765
```

The phone's `localhost:8765` is now forwarded to the Mac. Open the app — it connects automatically.

### iPhone — via Personal Hotspot over USB

iOS doesn't allow apps to reach a Mac TCP port over USB directly, but Personal Hotspot creates a routable USB link to the Mac. Since the app only dials `127.0.0.1`, you need an extra hop on the Mac side:

1. iPhone: **Settings → Personal Hotspot → Allow Others to Join**, plug in via USB.
2. On the Mac, find the iPhone-USB IP (e.g. `172.20.10.1` is the iPhone, `172.20.10.2` is the Mac side).
3. Forward the Mac's loopback to that interface:
   ```bash
   # listens on the hotspot-side IP and forwards to localhost:8765
   socat TCP-LISTEN:8765,fork,reuseaddr,bind=172.20.10.2 TCP:127.0.0.1:8765
   ```
4. **Caveat**: with the IP entry removed, the iOS app dials `127.0.0.1` and can't reach the Mac's hotspot IP directly. iPhone use is on hold until either (a) you add the IP field back, or (b) you proxy the connection — TBD. Easiest path today is Android via `adb reverse`.

## Shortcuts (Stream Deck-style)

The app's **Shortcuts** tab shows a grid of buttons defined on the Mac in `server/shortcuts.json`. Configuration is **Mac-only by design** — the phone can list and trigger shortcuts, but cannot create or modify them.

### Configure in your browser

When `npm start` is running, open:

```
http://127.0.0.1:8766/
```

A local web GUI lets you add / edit / reorder / delete shortcuts and Save. The save endpoint is bound to `127.0.0.1` only — unreachable from the phone or LAN. Saving broadcasts the new list to connected phone clients, so the app refreshes automatically.

You can also still edit `server/shortcuts.json` by hand; changes are picked up live (reopen the tab in the app to refresh).

Each entry:

```json
{ "id": "unique-id", "label": "Display Name", "type": "applescript|shell|key", ... }
```

- `type: "applescript"` — `command` is a single-line AppleScript string. Run via `osascript -e`.
- `type: "shell"` — `command` is a shell command. Run via `/bin/sh -c`.
- `type: "key"` — `key` is a character (e.g. `"q"`, `" "`) and `modifiers` is an array from `command | control | option | shift`. Sent via `System Events` keystroke (requires Accessibility permission for the Node process the first time).

Example `server/shortcuts.json`:

```json
[
  { "id": "play-pause", "label": "Play / Pause", "type": "key", "key": " ", "modifiers": [] },
  { "id": "lock", "label": "Lock", "type": "key", "key": "q", "modifiers": ["command", "control"] },
  { "id": "screenshot", "label": "Screenshot", "type": "shell", "command": "screencapture -i ~/Desktop/shot.png" }
]
```

## Protocol

WebSocket JSON messages on `ws://<mac-ip>:8765`.

Client → server:
- `{ "type": "get_state" }`
- `{ "type": "set_volume", "value": 0..100 }`
- `{ "type": "set_muted", "value": true|false }`
- `{ "type": "get_shortcuts" }`
- `{ "type": "run_shortcut", "id": "<id>" }`

Server → client:
- `{ "type": "state", "volume": 0..100, "muted": bool }` (broadcast on change)
- `{ "type": "shortcuts", "items": [ { "id", "label", "icon" }, ... ] }` — display info only; command bodies stay on the Mac
- `{ "type": "shortcut_result", "id": "<id>", "ok": bool, "error": "<msg>" }`

## Notes / limits

- No auth — anyone on your LAN who can reach port 8765 can change your volume. Don't expose to public networks.
- Volume range is 0–100 (macOS native).
- If your Mac's IP changes (DHCP), update it in the app.
