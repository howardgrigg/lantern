# Lantern — Build Plan

A native macOS app that replaces the OBS + plugins setup for live streaming City on a Hill's City morning service to YouTube.

Name: **Lantern**, the streaming companion to Lampstand.

---

## 1. Goals and non-goals

**Goals**

- One reliable app with no third-party plugins. Every dependency is pinned and nothing changes unless we change it.
- Simple enough for rostered AV volunteers who only serve every few weeks.
- Matches the current OBS workflow: the same six scenes, Proclaim MIDI scene triggers, PTZ presets, and pre-service music.
- Pulls service details from Lampstand and creates the YouTube broadcast automatically.

**Non-goals (v1)**

- No general-purpose scene builder. Scene structure (which layers, which scenes) is defined in `scenes.json`. Positions, crops and look are adjusted on screen in **Layout mode** (section 6.2).
- No multi-camera support, though the design shouldn't rule it out later.
- No multistreaming (Facebook etc.).
- No Mac App Store distribution. Ship signed with Developer ID and notarized.

---

## 2. Environment

| Item | Detail |
|---|---|
| Machine | M1 Mac mini running **macOS 27**. **The deployment target is macOS 27 only**, with no back-compat code or availability checks for older versions. |
| Also running on the same Mac | Proclaim (its output goes to **display 2**) |
| Camera | AVKANS 20x NDI PTZ, NDI\|HX2 (HX3 on some firmware), VISCA over IP, NDI PTZ control. Goes on a tripod each week, so its position varies. |
| Desk | Behringer X32. The stream mix comes **into** the Mac over the X32 USB interface. |
| Audio outputs from the Mac | Two devices are in use: the **X32 USB** and the **3.5 mm headphone jack**. Proclaim's audio goes to one, and the streaming app's output (pre-service music to the foyer) goes to the other, so the desk can route them separately. The output device must be selectable in the app. |
| Slides | Proclaim, white text on black. Captured from display 2. |
| Scene triggers | Proclaim sends MIDI cues (currently to OBS). |
| Destination | YouTube Live (RTMPS) |

**Frame rate:** New Zealand mains is 50 Hz, so to avoid flicker from stage and house lighting, run the camera at **1080p25 or 1080p50** and set the output frame rate to match the camera. Make it configurable, defaulting to 25.

---

## 3. Scenes

All layouts are on a 1920×1080 canvas, and coordinates live in `scenes.json`.

| # | Scene | Video | Audio | Camera preset |
|---|---|---|---|---|
| 1 | **Pre-service** | Background graphic, "Stream starting soon" text, service title and preacher from Lampstand, countdown to start time | **Playlist** | none |
| 2 | **Proclaim full** | Display 2, full frame | X32 | unchanged |
| 3 | **Band** | Camera, full frame | X32 | Band |
| 4 | **Band + lyrics** | Camera, full frame, with the slide **luma-keyed** into a lower-third band | X32 | Band |
| 5 | **Sermon** | Camera, full frame | X32 | Sermon |
| 6 | **Sermon + slide** | Left: portrait crop from the centre of the camera. Right: the slide in a card with a slight perspective tilt and a soft shadow | X32 | Sermon |

- **Transitions:** Cut, plus a crossfade with a configurable duration (default 400 ms).
- **Camera moves:** Entering a scene with a different preset recalls that preset at a configurable speed. The move is shown on air, which is current practice.
- **Lower-third key:** Each scene defines a source crop rectangle and a destination rectangle, so we can crop the text area of the slide and scale it into the band. Add an optional gradient or dark bar behind it for readability, plus key controls for threshold, softness and gain. Use a "screen" blend or luminance-to-alpha, both of which handle anti-aliased text cleanly.

---

## 4. Architecture

### 4.0 Platform and UI approach

- **A native SwiftUI app throughout.** Use SwiftUI for every window, view, settings screen, menu, sheet and alert, and follow current macOS design conventions so it looks and behaves like a first-party Mac app.
- Use the latest SwiftUI and Swift APIs available on macOS 27: the Observation framework (`@Observable`) for view models, the `Settings` scene, `Window`/`WindowGroup` scenes, `.commands` for menus and keyboard shortcuts, `Table`, `Form`, `LabeledContent`, `Inspector` and native controls. Don't use `ObservableObject`/Combine patterns unless there's a specific need.
- Drop to AppKit **only** where SwiftUI has no equivalent. The expected case is the Metal program and preview views (`NSViewRepresentable` around an `MTKView`/`CAMetalLayer`). Keep each bridge small and isolated, and note why it exists.
- Swift 6 language mode with strict concurrency checking enabled.
- Use native Apple frameworks first (ScreenCaptureKit, VideoToolbox, AVFoundation/AVAudioEngine, CoreMIDI, Network, Security/Keychain, MetricKit). The only third-party dependencies are the NDI SDK and HaishinKit.

### 4.1 Modules

Swift Package Manager, with one app target and small internal modules:

```
Lantern/
  App/                 SwiftUI app, windows, view models
  Core/                ProgramClock, config loading, logging, health model
  Sources/
    NDISource          NDI SDK receiver (camera video + PTZ)
    ScreenSource       ScreenCaptureKit capture of display 2
    ImageSource        static graphics
    TextSource         Core Text → texture (titles, countdown)
  Compositor/          Metal renderer, layer model, key/crop/perspective shaders, transitions
  Audio/               AVAudioEngine graph: X32 input, playlist player, foyer output, stream mix, delay, meters
  Output/
    StreamOutput       RTMPS to YouTube via HaishinKit
    RecordOutput       crash-safe local recording
  Control/
    MIDIControl        CoreMIDI virtual destination + mapping
    PTZControl         NDI PTZ, VISCA-over-IP fallback
  Integrations/
    LampstandClient    fetch today's service
    YouTubeClient      OAuth + liveBroadcasts/liveStreams
  Tests/
```

### 4.2 Program clock and pipeline

- A single `ProgramClock` ticks at the output frame rate using `CVDisplayLink` or a high-priority dispatch timer, not the screen refresh.
- On each tick, the compositor pulls the **latest** frame from each source (never queuing) and renders the current scene into a `CVPixelBuffer` from a pool, which is IOSurface-backed and Metal-compatible.
- The rendered buffer fans out to the preview, the stream encoder and the recorder.
- A source that stalls must never stall the clock.

### 4.3 Sources

**NDISource**
- Load the NDI runtime (`libndi_advanced`/`libndi` for macOS) and use the standard SDK. HX2/HX3 receive is supported.
- Discover by source name, and save the chosen name in config.
- Request the fastest colour format (UYVY) and convert in a Metal shader.
- Watchdog: if no frame arrives for more than 1 s, show the last frame with a small "camera lost" badge in preview only, and reconnect with backoff. After 10 s, show a fallback slate on the camera layer.
- NDI requires attribution ("NDI® is a registered trademark of Vizrt NDI AB") in About and docs.

**ScreenSource**
- ScreenCaptureKit `SCStream` of display 2 at 1920×1080, with no cursor, at the output frame rate.
- Needs the Screen Recording permission. The preflight check covers it.
- Restart the stream if it stops (for example, when the display is reconnected or the resolution changes).
- *Optional later:* if Proclaim has NDI output, add it as an alternative slide source.

### 4.4 Compositor (Metal)

- Layer model: `source`, `crop` (normalised rect), `dest` (rect, or 4 corners for perspective), `opacity`, `key` (`none` | `luma{threshold, softness, gain}` | `screen`), `shadow`, `cornerRadius`.
- One render pass per frame, with layers drawn back to front.
- The transition renders both scenes and mixes them.
- Golden-image tests: render each scene with fixture frames and compare against reference PNGs within a tolerance.

### 4.5 Audio

This is the trickiest part of the app, so spike it first (see M0).

```
X32 USB input (selectable channel pair) ─► Delay (ms, for camera sync) ─┐
                                                                        ├─► Stream mix (48 kHz stereo) ─► encoder/recorder
Playlist player ─┬─────────────────────────────────── stream gain ──────┘
                 └─► Foyer output device (3.5 mm jack or X32 USB, selectable)
```

- **Playlist:** a folder of audio files with shuffle and loop, and crossfades between tracks if easy.
- **Per-scene audio:** Pre-service uses the playlist on the stream. Every other scene uses X32 on the stream.
- **Leaving pre-service:** fade the playlist out on the stream over about 3 s. The foyer output either fades out at the same time (default) or keeps playing until stopped manually; make this configurable.
- **Two audio devices:** the input and foyer output may be different hardware with different clocks. Run a separate engine or AUHAL per device and bridge them with a ring buffer plus drift-correcting resampling (`AVAudioConverter`). Note that AVAudioEngine binds to one output device per engine.
- **Meters:** peak and RMS for X32 in, playlist, and the stream mix.
- **Audio delay:** slider from 0 to 500 ms, saved in config. Calibrate once with a clap test.

### 4.6 Output

**StreamOutput**
- HaishinKit (pin the version) for RTMPS to `rtmps://a.rtmps.youtube.com/live2`.
- Video: VideoToolbox H.264 High, 1080p at the program frame rate, CBR about 6 Mbps, keyframe every 2 s.
- Audio: AAC-LC 160 kbps, 48 kHz.
- Reconnect automatically with exponential backoff, capped at 10 s, and keep compositing while disconnected. Details are in section 7.
- Expose: state, bitrate, dropped frames, reconnect count.

**RecordOutput**
- `AVAssetWriter` writing fragmented MP4 (`movieFragmentInterval` about 2 s), so a crash still leaves a playable file.
- Encoded separately at a higher bitrate (H.264 or HEVC, about 15 Mbps), saved to a dated file in a configurable folder.
- Check free disk space in preflight.

### 4.7 Control

**MIDIControl**
- Create a CoreMIDI **virtual destination** named "Lantern", so Proclaim can target it directly without needing the IAC driver. Also listen on any chosen existing source.
- Mapping table: `{ channel, type: note|programChange|cc, number } → action`. Actions include `scene(id)`, `transition(cut|fade)`, `ptzPreset(n)`, `playlist(start|stop|fade)`.
- **Learn mode:** press Learn, fire the cue in Proclaim, and pick the action. This means the plan doesn't depend on knowing Proclaim's exact messages.

**PTZControl**
- Prefer NDI PTZ calls on the receiver (`NDIlib_recv_ptz_*`: pan/tilt speed, zoom, focus, store/recall preset). Fall back to VISCA over IP on UDP (port configurable, default 52381; some cameras use 1259).
- Presets: **1 = Band, 2 = Sermon**, stored in the camera's own memory.
- Recall speed is configurable.

**Weekly camera setup mode** (key volunteer feature)
- Full-screen camera preview with pan/tilt joystick (drag or arrow keys), zoom and focus controls.
- An optional **ghost overlay** shows last week's saved still for that preset at 30–50% opacity, so the framing can be matched quickly.
- Buttons: **Save as Band** and **Save as Sermon**. Each stores the camera preset and saves a reference still.
- **Test Band** and **Test Sermon** recall each preset to check it.

**Live camera control during the service**

For on-the-fly adjustments, such as a group coming on stage or a bumped tripod, without leaving the main window.

- **Camera panel in the main window** (collapsible, beside the program preview): pan/tilt joystick (drag pad), zoom rocker, and nudge buttons. Includes a small **camera-only preview** so the operator sees what the camera is doing even when the program shows Proclaim.
- **On-air-friendly movement:**
  - Speed is capped at a configurable **slow "on air" maximum** while the camera is in the program, and full speed is allowed when it isn't.
  - The joystick uses a speed curve (fine control near centre) with eased starts and stops, so adjustments look deliberate rather than jerky.
  - Nudge buttons and arrow keys do small fixed-step moves. Use Shift for bigger steps. Keyboard shortcuts work while the main window is focused, but not while typing in a text field.
- **Extra quick-recall presets:** besides Band and Sermon, add up to 4 extra presets, for example **Wide stage** (for when a group comes up) and **Lectern / Notices**. They have one-tap recall buttons, are saved in setup mode like the others, and can be mapped to MIDI.
- **Temporary adjustment vs. fixing the preset:**
  - After a manual move, the camera is marked **"Adjusted"** (amber badge) and a **Return to preset** button appears.
  - **Update preset from current** (with confirmation) re-saves the current position as that scene's preset. This is the fix for a bumped tripod, so every later recall uses the corrected framing. The reference still for the ghost overlay is updated too.
  - **Scene-change rule:** when switching to a scene that uses the *same* preset, the app does **not** recall it, so a live adjustment isn't undone. A scene with a *different* preset recalls normally. Make this behaviour configurable.
- **Optional hardware control:** support a USB or Bluetooth game controller through Apple's **GameController** framework (native, no plugins). The analog sticks give smooth pan/tilt/zoom, and buttons map to presets. A cheap controller makes on-air moves much smoother than a mouse. Nothing is required; it's off unless a controller is connected.
- **Safety:** all PTZ commands go through the PTZControl actor with rate limiting (no command floods), and a lost connection shows on the camera panel without affecting the stream. Releasing the joystick or controller always sends an explicit stop, so the camera never keeps drifting after a dropped message. A watchdog re-sends the stop if no acknowledgement arrives.

### 4.8 Integrations

**LampstandClient**
- `GET {lampstand}/api/live/next-service?location=city` with a bearer token stored in Keychain.
- Fetch at launch and on demand. Cache the last good response, and allow manual overrides in the UI.

**YouTubeClient**
- OAuth 2.0 for an installed app (loopback redirect), with the refresh token stored in Keychain.
- One **persistent liveStream** (a reusable stream key) created once.
- Per service: create a **liveBroadcast** with the title, description and scheduled start built from Lampstand data, using configurable templates. Set privacy to public/unlisted from config, `enableAutoStart = true` and **`enableAutoStop = false`**, then bind it to the persistent stream. Optionally set a thumbnail.
  - Auto-stop must be off: if it's on, a network blip or app restart could end the broadcast on YouTube, and you can't resume an ended broadcast.
- **Go Live** starts sending, and YouTube auto-starts the broadcast. **End** stops sending and then explicitly transitions the broadcast to `complete` through the API.
- Handle quota and auth errors clearly. Fall back to "stream key only" mode if the API fails.

---

## 5. Lampstand endpoint (to build in Lampstand)

`GET /api/live/next-service?location=city` → the next service at that location, starting from today.

```json
{
  "id": "svc_2026_12_20_city_am",
  "location": "city",
  "starts_at": "2026-12-20T10:00:00+13:00",
  "title": "Advent: The Light Has Come",
  "series": "Advent 2026",
  "series_artwork": { "url": "https://…/media/advent.png", "width": 1400, "height": 1400 },
  "series_artwork_wide": { "url": "https://…/media/advent-wide.png", "width": 1920, "height": 1080 },
  "passage": "John 1:1–14",
  "preacher": { "name": "…", "role": "…" },
  "service_leader": { "name": "…" },
  "team": "Red",
  "youtube": { "title": null, "description": null, "privacy": null }
}
```

- The `youtube.*` fields are optional overrides. When they're null, the app uses its templates, for example a title of `{title} | {passage} | {preacher.name}`.
- Auth uses a read-only API token scoped to this endpoint.

---

## 6. UI

**Main window (operate)**
- Large program preview, plus a small preview of the next scene for fade transitions.
- Six big scene buttons with keyboard shortcuts 1–6, with the active scene highlighted.
- Fade or cut toggle.
- Collapsible **camera panel**: joystick, zoom, nudges, preset buttons (Band, Sermon, Wide stage, …), camera-only preview, Adjusted badge with Return to preset and Update preset (see 4.7).
- Audio meters and a pre-service playlist control (play/skip/fade).
- **Status bar:** camera (NDI) state, slides capture state, audio devices, stream state and bitrate, dropped frames, recording state, and CPU/thermal.
- **Go Live** and **End Stream** buttons, each with a confirmation step.

**Setup tab**
- Camera framing (see 4.7).
- Service info: fetched from Lampstand, editable.
- YouTube: broadcast status, with a link to it.

**Preflight checklist**, shown at launch and before Go Live:
- Camera found and receiving
- Display 2 present and capturing, with Screen Recording permission granted
- X32 input present and showing signal
- Foyer output device present
- Lampstand data fetched
- YouTube authorised and broadcast created
- Recording disk has more than 20 GB free
- MIDI destination online

### 6.1 Settings window

A standard macOS **Settings** window (the SwiftUI `Settings` scene, opened with Cmd-,), using a tab per area and `Form`-based layouts. **Nothing should require hand-editing a file to set up the system.** Every hardware address, device and credential lives here.

| Tab | Settings |
|---|---|
| **Camera** | NDI source picker (discovered sources plus a refresh button); **camera IP address** (used for VISCA and as an NDI discovery hint); NDI "extra IPs" for discovery across subnets; PTZ control method (NDI / VISCA-UDP / VISCA-TCP) and VISCA port; preset numbers for Band and Sermon; recall speed; a **Test connection** button with a result line. |
| **Slides** | Display picker for the Proclaim output (listed by name and resolution); alternatively an NDI source if Proclaim's NDI output is used; luma key defaults (threshold, softness, gain) with a live preview. |
| **Audio** | X32 input device and channel pair; foyer output device (3.5 mm jack or X32 USB) and channel pair; audio delay (ms) with a clap-test helper; playlist folder; pre-service fade time; whether the foyer music keeps playing after pre-service; input level meters. |
| **Stream** | Frame rate (25/50); stream bitrate and adaptive-bitrate floor; audio bitrate; YouTube account (Sign in / Sign out); default privacy; title and description templates with a live preview from Lampstand data; fallback stream key (stored in Keychain). |
| **Recording** | On/off; folder; bitrate/codec; minimum free-space warning. |
| **Lampstand** | Server URL; API token (Keychain); location; **Test** button showing the fetched service. |
| **MIDI** | List of mappings (`Table`) with **Learn**, edit and delete; incoming-message monitor. |
| **Scenes** | Transition defaults, the `scenes.json` location (Reveal in Finder / Reload), and a button to open **Layout mode** (section 6.2). |
| **Advanced** | Log folder (Reveal in Finder); export/import settings (one JSON file, for backup or moving to a new Mac); reset to defaults; developer fault-injection menu toggle. |

Behaviour:
- Validate every field as it's entered (IP address format, port ranges, reachable URL). Invalid values are shown inline and never saved.
- Changes apply immediately where safe. Any change that would interrupt the live output (frame rate, input device) is **locked while live**, with an explanation.
- Credentials and tokens go in the Keychain, never in the JSON settings file.
- Settings are stored as versioned JSON in Application Support, with the "last known good" backup described in section 7.

### 6.2 Layout mode (on-screen scene layout)

A dedicated editing mode for adjusting how existing scenes look, by direct manipulation on a large preview. It **edits** layers that already exist in `scenes.json`; it does not add or remove layers or create scenes (that stays in the JSON, done by a developer or Claude Code).

**Entering and safety**
- Opened from the toolbar (**Layout**) or from Settings › Scenes.
- **Editing never touches the live program output.** Layout mode works on a separate editing copy of the scene, rendered from live sources (camera, slides) so you see real framing and real lyrics, plus a **sample slide** option for when Proclaim isn't showing anything.
- Available while live, but changes only reach air when you press **Apply**. While live, a clear banner says "Editing: not on air".

**Canvas (SwiftUI, over the Metal preview)**
- Scene picker across the top (the six scenes).
- Click a layer to select it, or pick it from a layer list in the sidebar (order shown but not editable).
- Drag to move; corner and edge handles to resize; hold Option to resize from the centre and Shift to keep aspect ratio.
- **Crop mode** for a layer (double-click or a toolbar toggle): drag crop edges on the source image, with the area outside dimmed. Used for the portrait sermon crop and the lyric text area.
- **Perspective mode** for the slide card: drag the four corners, or use an angle slider.
- Snap guides to canvas centre lines, edges, title-safe and action-safe areas, and other layers' edges, with an option to toggle snapping off. Arrow keys nudge by 1 px, Shift-arrow by 10 px.
- Overlay toggles: safe-area guides, grid, and the **YouTube player controls overlay** (so lyrics don't sit under the progress bar).

**Inspector (SwiftUI `Inspector`)**
- Exact position and size (px), crop values, rotation/perspective angle, opacity, corner radius.
- Key settings for keyed layers: mode, threshold, softness, gain, with a "show matte" toggle that displays the key as black and white to make tuning easy.
- Background bar for the lower third: on/off, colour, opacity, height, gradient.
- Shadow: on/off, blur, offset, opacity.
- Text layers (pre-service): font, size, colour, alignment; the content still comes from Lampstand data and templates.

**Saving**
- Full undo/redo (Cmd-Z / Shift-Cmd-Z) for the editing session.
- **Apply** writes to `scenes.json` atomically (temp file, then rename), keeps the previous version as a backup, and hot-reloads the scene. If the scene is on air, the change cross-fades in.
- **Revert** discards unsaved changes; **Restore previous** rolls back to the last saved backup.
- Layout values are validated before saving (inside canvas bounds, crop within source, sensible key values). Invalid edits can't be applied.

**Implementation notes**
- The Metal preview is the bridged `MTKView` (section 4.0). Handles, guides, selection and the inspector are SwiftUI views overlaid on it, using a shared canvas-to-view coordinate transform.
- The compositor's layer model (section 4.4) is the single source of truth. Layout mode edits a copy of that model, and the same renderer draws both the editing preview and the program, so what you see is exactly what goes to air.
- Golden-image tests cover saved layouts, so a layout change can't silently break rendering.

---

## 7. Error handling, crash avoidance and stream continuity

This is a first-class requirement, not polish. The guiding rule: **once live, the program output and the stream keep going no matter what fails.** Any single input can die and the stream degrades gracefully instead of stopping.

### 7.1 Coding rules (enforced)

- No `!` force-unwraps, `try!`, `fatalError`, `precondition` or `as!` in app code. Enforce this with SwiftLint rules that fail the build. Tests may use them.
- Every module defines typed errors (`enum NDIError: Error`, etc.). Errors become **health states** shown in the UI, never uncaught exceptions or crashes.
- Every C API call (NDI SDK, Core Audio, CoreMIDI, VideoToolbox) checks its return status and handles failure. Use thin Swift wrappers that convert status codes to typed errors.
- Every network and file operation has a timeout and is async. Nothing on the render thread or audio thread ever blocks, allocates, or takes a lock.
- Array indexing, frame sizes and pixel formats from external sources are validated before use. Unexpected frame dimensions from the camera are scaled, not trusted.
- No modal dialogs while live. Problems appear as non-blocking banners in the status bar, with an optional alert sound.

### 7.2 Supervised components

- Every source, output and integration is a **state machine**: `idle → starting → running → degraded → failed → restarting`.
- A central `Supervisor` owns them, applies restart policies (exponential backoff with jitter, capped), and publishes a single health model for the UI.
- One component failing never takes another down. For example, a YouTube API error doesn't affect the RTMP stream, and a camera loss doesn't affect audio.

### 7.3 Failure behaviour by component

| Failure | What happens on air | Recovery |
|---|---|---|
| Camera / NDI lost | Last good frame held for up to 10 s, then a branded "We'll be right back" slate on the camera layer. Slide and other layers continue. | Reconnect with backoff, and restore the image automatically when frames return. Re-send the PTZ preset for the current scene. |
| Screen capture stops (display unplugged, Proclaim changes resolution) | Last good slide frame held, then the slide layer is hidden. | Restart `SCStream`; follow display reconnection through `SCShareableContent`. |
| X32 USB audio disappears | Stream continues with **silence** (never a gap in the audio track) and a big red "No desk audio" banner. | Listen for Core Audio device-change notifications and reattach when the device returns. Handle `AVAudioEngineConfigurationChange` by rebuilding the graph. |
| Foyer output device lost | Stream unaffected. | Reattach when the device returns. |
| Playlist file corrupt or missing | Skip to the next track. If none are playable, play silence and show a warning. | None needed. |
| Internet drop or RTMP disconnect | Compositing, encoding and **local recording continue**. | Reconnect without restarting the encoder. After 3 failed attempts, fail over to YouTube's **backup ingest URL** (`rtmps://b.rtmps.youtube.com/live2?backup=1`), then alternate between the two. |
| Network congestion | Send buffer grows. | **Adaptive bitrate:** step down (6 → 4.5 → 3 Mbps) when the send buffer exceeds a threshold, and step back up slowly after 60 s of being healthy. |
| Encoder error (VideoToolbox session invalidated) | Brief freeze of under 1 s. | Recreate the compression session and force a keyframe. |
| YouTube API / OAuth failure | None. The stream is independent of the API. | Retry; fall back to "stream key only" mode. |
| Lampstand unreachable | None. | Use cached data and manual overrides. |
| Bad or corrupt config | None. | Validate against a schema at load; on failure, use "last known good" and show what was wrong. Never crash on config. Write config atomically (write to a temp file, then rename). |
| Thermal pressure (`ProcessInfo.thermalState` serious/critical) | Stream protected. | Reduce the preview frame rate first, then the recording bitrate, and never the stream. Show a warning. |
| Low disk space | Recording stops with a warning; stream unaffected. | None needed. |
| Memory growth | None. | Capped pixel-buffer pools; drop frames instead of queuing; memory watermark logged and alerted. |

### 7.4 Crash recovery (belt and braces)

Even with all of the above, plan for the app dying.

- **Process isolation for the NDI SDK:** run NDI receive and PTZ in an **XPC service**, passing frames back as IOSurfaces. If the C library crashes, only the helper dies; the main app holds the last frame and relaunches the helper. Do this in M6. Earlier milestones can run it in-process behind the same protocol.
- **Live-state journal:** while live, write a small state file every few seconds (broadcast ID, current scene, recording path, timestamps).
- **Auto-relaunch:** a tiny launchd agent (`KeepAlive` on abnormal exit) relaunches the app. On launch, if the journal says it was live, show a one-click **"Resume stream"** that reconnects to the same broadcast and stream key, returns to the last scene, and starts a new recording part. Target: back on air within 15 s.
- With auto-stop off (4.8), YouTube keeps the broadcast open through the gap, so viewers see a pause rather than an ended stream.
- **Crash diagnostics:** MetricKit diagnostic payloads plus local crash logs saved in the log folder.

### 7.5 Operator safeguards

- Quitting, or pressing Cmd-Q, while live requires a typed confirmation.
- **End Stream** requires a hold-to-confirm (about 2 s).
- Prevent sleep while running with an `IOPMAssertion`, and opt out of App Nap.
- Preflight blocks **Go Live** on hard failures and warns on soft ones (for example, the camera missing still lets you go live on Proclaim full).
- Preflight includes an **upload speed check**: upload must be at least 2× the stream bitrate.

### 7.6 Observability

- Structured logs (`os.Logger` plus a rotating file in `~/Library/Logs/Lantern/`), with every state transition and error logged with context.
- A per-service **session report** saved after End: uptime, reconnects, dropped frames, bitrate graph, faults, and recovery times. This makes post-Sunday review easy.
- The status bar shows a single traffic light (green/amber/red) with detail on click.

### 7.7 Testing for resilience

- **Fault-injection debug menu** (dev builds only): kill the NDI helper, block the network, stop screen capture, remove the audio device, corrupt the config, force an encoder error, and crash the app.
- **Network Link Conditioner** runs: 5% packet loss, a 2 Mbps cap, and a 30 s total outage. The stream must survive all three.
- **Soak test:** a 4-hour run with random faults injected every 5–10 min. Pass criteria: no crash, no memory growth over 10%, the stream recovers from every network fault, and the recording is continuous.
- Run Thread Sanitizer and Address Sanitizer builds of the test suite regularly.
- Unit tests for every state machine and restart policy.
- **Every milestone's acceptance criteria include its relevant fault tests,** not just the happy path.

### 7.8 Performance budget

- CPU under 50% and GPU under 40% on the M1 with Proclaim running.
- Under 1 frame of compositor latency, and under 0.1% dropped frames over a 2-hour run.

---

## 8. Milestones

Each milestone ends with a demo and its acceptance checks passing.

**M0 — Spikes (de-risk).** Throwaway code is fine.
1. NDI receive from the AVKANS on the M1, showing the frame rate and latency.
2. HaishinKit RTMPS from a test pattern to an **unlisted** YouTube test broadcast.
3. ScreenCaptureKit capture of display 2 while Proclaim is running.
4. Audio: X32 USB in plus a playlist going out to the 3.5 mm jack at the same time, with the stream mix recorded for 30 min to check for drift.

**M1 — Pipeline.** The program clock drives camera → compositor → preview → stream, with one scene and X32 audio. 30 min to YouTube unlisted with no drops.

**M2 — Scenes.** All six scenes from `scenes.json`, luma key, perspective card, text/countdown, cut and fade transitions, golden-image tests.

**M3 — Audio.** Playlist, foyer output, per-scene audio sources, fades, delay, meters, drift correction.

**M4 — Control and layout.** MIDI virtual destination with learn mode, PTZ presets, scene-to-preset recall, setup mode with ghost overlay, live camera panel with on-air speed limits, extra presets, update-preset-from-current, optional game controller. Layout mode (6.2): move, resize, crop, perspective, snapping, inspector, key matte view, undo, apply and hot-reload.

**M5 — Integrations.** Lampstand endpoint (in the Lampstand repo) and client, YouTube OAuth and broadcast creation, title templates.

**M6 — Recording and hardening.** Fragmented MP4 recording, preflight, NDI XPC isolation, launchd relaunch with resume, adaptive bitrate, backup ingest failover, session reports, fault-injection menu, 4-hour soak test.

*From M1 onwards, the supervisor, health model and coding rules in section 7 apply. Don't leave error handling to M6.*

**M7 — Parallel run.** Run alongside OBS for 2–3 Sundays (OBS live, Lantern streaming unlisted), then cut over. Keep OBS installed and frozen as a backup.

---

## 9. Open questions

- Is the Mac mini the same machine that runs Proclaim on display 2? yes
- Does Proclaim currently send MIDI notes or program changes, and over the IAC bus or network MIDI? Learn mode covers either, but it's useful to know. not sure
- Which X32 USB channels carry the stream mix? cant remember
- Does the foyer music keep playing after the stream leaves pre-service, or fade out at the same time? its fade out is controlled manually at the sound desk
- Is the stream public or unlisted by default? Is there a standard description and thumbnail? public, no present description but the title follows a set format
- Does the camera run at 1080p25 or 1080p50 now? not sure
- Does the Proclaim version in use have NDI output? If so, it could replace screen capture. it does do NDI but it hasnt been that reliable when using it with obs so we switched to the screen capturey


---

## 10. Notes for Claude Code

- **This is a native SwiftUI app targeting macOS 27 only.** Follow section 4.0: SwiftUI everywhere, AppKit only for the Metal views, and no availability checks or fallbacks for older macOS versions.
- Start with M0 and don't build UI polish before the spikes pass.
- Treat section 7 as binding. If a design choice trades reliability for convenience, choose reliability and note why.
- Pin all SPM dependencies to exact versions.
- Keep the realtime paths (render, audio) free of allocations and locks. Use lock-free ring buffers between threads.
- Keep the UI on the main actor only. Sources, compositor and audio run on their own actors or queues.
- Keep `scenes.json` human-readable and documented, since it's the main thing a future maintainer will edit.
- Write a `README.md` for volunteers (the Sunday checklist) separately from developer docs.
