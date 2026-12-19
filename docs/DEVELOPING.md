# Developing Lantern

This is the developer side. The volunteer guide is the [README](../README.md), the scene file format is [SCENES.md](SCENES.md), and the proposed Lampstand endpoint is [LAMPSTAND_ENDPOINT.md](LAMPSTAND_ENDPOINT.md). The design itself is in [plan.md](../plan.md).

## Building

Needs macOS 27 and Xcode 27.

```sh
brew install xcodegen swiftlint
xcodegen generate            # Lantern.xcodeproj from project.yml (the .xcodeproj isn't the source of truth)
open Lantern.xcodeproj
```

Or from the shell:

```sh
xcodebuild -project Lantern.xcodeproj -scheme Lantern -derivedDataPath build/dd build
cd LanternKit && swift test  # all the logic tests
```

- The NDI SDK is **not** needed to build. `CNDI` mirrors the few NDI structs and Lantern loads `libndi` at run time with `dlopen`. At run time it looks in `/Library/NDI SDK for Apple/lib/macOS`, `/usr/local/lib`, the app's Frameworks folder and `$NDI_RUNTIME_DIR_V6`. Install the free NDI Tools or SDK on the Mac to get it. If it isn't found, the camera shows as failed with a message saying so and everything else keeps working.
- SwiftLint runs as a build phase with `--strict` and enforces §7.1 (no force unwraps, `try!`, `as!`, `fatalError`, `precondition`). Tests and spikes are excluded.
- Release builds need a Developer ID certificate and notarisation (hardened runtime is on, sandbox off). `com.apple.security.cs.disable-library-validation` is set so the separately signed NDI dylib can load.

## Layout

```
project.yml                 xcodegen spec for the app
Lantern/                    the SwiftUI app (thin: views + AppModel)
  App/AppModel.swift        @Observable @MainActor; owns every component and the supervisor
  Views/Main/               main window: toolbar, program monitor + meters, scene strip, camera inspector
  Views/ Settings/ Layout/  sheets and shared views, settings tabs, layout mode
  Support/                  Info.plist, entitlements, launchd watchdog
LanternNDIHelper/           the camera helper XPC service (built twice: NDIHelper and NDIHelperB)
LanternKit/                 Swift package with everything testable
  Sources/
    LanternCore             health, supervisor, restart policy, scenes.json + settings models & validation,
                            atomic files, Keychain, journal, logging, lock-free buffers, program clock,
                            concurrency helpers (`withTimeout`, `firstAnswer`, `UnsafeSendable`)
    CNDI                    C header mirroring NDI's ABI (no SDK needed)
    LanternSources          NDI receiver (in-process and via the helper), ScreenCaptureKit capture, stills, text rasteriser
    LanternCompositor       Metal compositor (shaders compiled at run time)
    LanternAudio            desk input, drift resampler, playlist, foyer output, stream mixer
    LanternOutput           program feed, RTMPS (HaishinKit), fragmented MP4 recording
    LanternControl          MIDI, VISCA, PTZ control, game controller
    LanternIntegrations     Lampstand and YouTube clients, loopback OAuth
    LanternEngine           ProgramEngine: the per-tick loop tying it together
  Spikes/                   M0 command-line spikes
  Tests/
```

## How it fits together

**The program clock is the master.** `ProgramClock` ticks at 25 (or 50) fps. Each tick, `ProgramEngine`:

1. pulls exactly `48000 / fps` frames of audio from `StreamMixer`,
2. hands them to `ProgramFeed`, tagged with the tick number (a lock-free `PairRing` beside the sample ring),
3. asks the compositor to render the program frame, which on completion goes to the preview `TripleBuffer` and to `ProgramFeed.deliver`, which sends audio then video to the stream and the recorder.

A session (Go Live, Resume, Practice) starts at the first video tick delivered after `ProgramFeed.reset()`, and **both** audio and video timestamps are counted in ticks from there, so they share one clock however long the engine ran before going live. Missed ticks are counted as dropped rather than caught up: a slow frame costs one frame, not sync. Their **audio is still pulled** (the engine pulls one tick's audio for each missed tick, up to a second's worth, `ProgramClock.Tick.missed`), because a gap in the audio timeline doesn't survive the recording: the AAC track closes it up, and the audio runs a frame early from then on.

**Video sources never block the render.** `NDISource` and `ScreenSource` post into a `FrameMailbox` (a triple buffer) from their own threads. The compositor takes whatever is newest. A source that stalls holds its last frame for 1 s, then is "lost" after 10 s. A lost camera draws the "We'll be right back" slate, and lost slides just hide that layer.

**Audio drifts are absorbed at the edges.** The X32 runs on its own clock. `DeskInput` writes into a ring, and `DriftResampler` reads it at the program's rate, nudging the ratio (±0.5 %, PI control on ring fill) to keep the fill at a target. The lip-sync delay is just extra target fill. The playlist decoder writes two rings, one for the stream and one for the foyer device, so the foyer is fully independent of the stream.

**Realtime rules.** Render and audio callbacks take no locks and don't allocate. They use `Synchronization.Atomic`, `TripleBuffer` and `AudioRingBuffer` (SPSC). Everything else is actors or the main actor.

**Supervision.** Every component is a `SupervisedComponent` registered with the `Supervisor` actor. A component reports `running / degraded / failed` through its `HealthReporter`; a failure schedules a restart with exponential backoff and jitter (`RestartPolicy`). The UI reads one `HealthSnapshot`. Soft components (Lampstand, YouTube, foyer, playlist, MIDI, PTZ) can only make the light amber - they can never take the stream down.

**Crash recovery.** While live, `AppModel` writes `live-journal.json` every 3 s. A launchd agent (`Support/lantern-watchdog`, registered via `SMAppService` on first Go Live) relaunches Lantern with `--resume` if it disappears while the journal says live; it gives up after 5 relaunches in 30 minutes or once the journal is 30 minutes stale, so a crash-at-launch can't loop. Relaunched with `--resume`, Lantern resumes by itself after a cancellable 15 s countdown (nobody may be at the desk); opened by hand, it just offers **Resume Stream**. Either way it reconnects to the same broadcast (YouTube's `enableAutoStop` is off, so it waits).

**Camera helper (plan §7.4).** NDI runs in an XPC service inside the app bundle (`Contents/XPCServices/LanternNDIHelper*.xpc`), so a crash in the NDI library only kills the helper. `NDIRemoteSource` is the app side; the helper runs the ordinary `NDISource` and sends each frame back as an IOSurface (shared memory, no copy). Things that matter:

- **Last frame held through a crash.** The app's pixel buffer keeps the surface alive after the helper dies, so the program holds the last frame (then the slate after 10 s) while the supervisor restarts it.
- **Two copies of the helper.** launchd won't relaunch a crashed service within 10 s of its last launch, so after a crash `NDIRemoteSource` switches between `NDIHelper` and `NDIHelperB`. Recovery measured at 0.6 s instead of ~8 s.
- **Priority.** An XPC service only runs at its caller's priority while it has a request in hand; otherwise macOS treats it as background work (priority 4) and frames dropped to ~6 fps. Lantern sends `holdPriority`, which the helper answers only when the camera stops.
- **Buffer reuse.** In the helper, the last 8 frames sent are kept out of the pool (14 buffers) so the helper can't overwrite a surface Lantern is still compositing.
- **Discovery** also goes through the helper, so the NDI library never loads in Lantern itself.
- **Fallback:** Settings › Advanced › *Run the camera in a separate helper process* (on by default; takes effect on relaunch) switches to the in-process receiver behind the same `NDICamera` protocol.
- **Self-test** (Debug builds, no camera or NDI runtime needed): `build/dd/Build/Products/Debug/Lantern.app/Contents/MacOS/Lantern --camera-helper-test` runs a built-in test pattern through the helper, checks the pixels arrive through shared memory, crashes the helper four times, and checks the last frame is held and frames come back. Prints PASS/FAIL per check.

**Camera back after an outage.** If the camera was out for 5 s or more (it may have rebooted and gone home), Lantern sends it to the current scene's preset when it returns. Shorter blips, like a helper restart, leave it alone so a hand adjustment isn't undone.

**Encoder failure (plan §7.3).** HaishinKit doesn't recover from VideoToolbox losing its session: it logs a warning per frame and the connection stays up with no video. `StreamOutput.watchEncoder` spots frames going in, under audio-only bitrate going out and nothing queued (so not the network) for 6 s, and drops the connection; the reconnect builds a fresh stream and encoder. Tested with `spike-soak --encoder-fault-at <s>`: caught in ~6 s, back at full bitrate, sync +11 ms after.

**Diagnostics.** MetricKit crash/hang reports are saved as JSON in `~/Library/Logs/Lantern/Diagnostics/` on the next launch. Memory footprint is logged every 10 minutes against a baseline taken 5 minutes after launch; growth over 1 GB raises a banner. The session report includes peak memory and encoder restarts.

**Thermal.** Plan §7.3 says to cut the recording bitrate after the previews. On Apple silicon the encoders are fixed-function hardware, so bitrate barely changes heat, and AVAssetWriter can't change bitrate mid-file anyway (it would mean a new file part mid-service). Lantern slows the previews (½ at *serious*, ¼ at *critical*) and never touches the stream or recording.

**NDI receiver lifetime.** Each connection is a `CaptureSession` with its own receiver and flags, and only that session's capture thread destroys its receiver (under the lock PTZ uses) once it has left `recvCapture`. A slow-to-stop thread can never touch a newer receiver or have its receiver freed underneath it.

**Config safety.** `settings.json` and `scenes.json` are written atomically with a `.bak`. Loading validates, then falls back to `.bak`, then to the defaults, and reports what happened. Settings are merged over the defaults so new keys appear without migrations.

## Spikes (M0)

Run from `LanternKit/`:

| Spike | What it proves | Run |
| --- | --- | --- |
| `spike-ndi` | NDI discovery and receive fps, UYVY handling | `swift run spike-ndi` (list) / `swift run spike-ndi "CAMERA NAME"` |
| `spike-screen` | ScreenCaptureKit of display 2 at 1080p | `swift run spike-screen` → `/tmp/lantern-slide.png` |
| `spike-audio` | X32 in + playlist + foyer out, drift correction over time | `swift run spike-audio` lists devices, then `swift run spike-audio <inputUID> <foyerUID> <folder> [seconds]` → `/tmp/lantern-audio-spike.wav` |
| `spike-rtmp` | Engine → HaishinKit RTMPS to YouTube; switches to Sermon + slide at 30 s | `swift run spike-rtmp <streamKey> [seconds] [rtmps-url]` (use a private test broadcast) |

**Do these on the real hardware before trusting anything else.** In particular:

- `spike-rtmp`: confirm in YouTube's stream health that the bitrate is steady (we ask VideoToolbox for constant bitrate) and the keyframe interval reads 2 s.
- `spike-audio`: leave it running for an hour and check the reported ratio settles and the fill stays near target.
- `spike-ndi`: check what the AVKANS actually sends (frame rate, UYVY vs BGRA), and set the stream frame rate to match.

## Soak and sync testing (no hardware needed)

`spike-soak` runs the real engine (clock, compositor, mixer, feed) with moving test patterns and a tone, optionally streaming and recording, and prints render latency, dropped ticks, CPU and memory every 10 s. Every 10 s it puts a **sync marker** on the program - one tick of white and a beep from the same tick - and `Spikes/check-sync.py` measures the A/V offset of each marker in a recording or a captured stream.

```sh
cd LanternKit && swift build -c release --product spike-soak
# Local RTMP server (ffmpeg) to stream to:
ffmpeg -listen 1 -i rtmp://127.0.0.1:1935/live/test -c copy -f flv /tmp/rtmp.flv &
.build/release/spike-soak --minutes 10 --cycle --rtmp rtmp://127.0.0.1:1935/live/test --record /tmp/soak
python3 Spikes/check-sync.py /tmp/rtmp.flv
python3 Spikes/check-sync.py "/tmp/soak/<date> soak.mp4"
```

Kill and restart the ffmpeg server mid-run to exercise reconnects (it accepts one publisher per run, so restart it for each session).

What it showed (Apple silicon Mac mini, Dec 2026), and what changed because of it:

| Finding | Fix |
| --- | --- |
| Video timestamps counted from engine start, audio from Go Live: **recordings would have been silent for however long Pre-service ran**. | Tick-tagged audio, shared session base (`ProgramFeed`), with unit tests. Recording sync now +5 ms mean. |
| HaishinKit 2.3.3 doesn't reset its chunk-header compression state when an `RTMPConnection` reconnects, so **reconnecting after a drop garbled the new session** (server: I/O error). | `StreamOutput` makes a fresh connection + stream for every connect. Reconnects now recover ~2 s after the server is back. |
| If the first connect failed, `start` threw and only the supervisor retried, always on the primary ingest. | The reconnect loop (with backup alternation) owns every connect after config checks. |
| Over RTMP, audio arrived **~88 ms late**: each track's timestamps start at its first accepted packet, codecs drop input until running, and AAC priming isn't signalled in FLV. | Wait 500 ms after publish so both tracks start on the same tick, then trim 78 ms from the start of the audio (`StreamOutput.sessionAudioTrim`). RTMP sync now +7…+19 ms, after reconnects too. Re-tune with `LANTERN_RTMP_AUDIO_TRIM=<frames>` if a real YouTube test (clap test) disagrees. |
| Render: ~2.5 ms per 1080p frame average with no outputs, flat over 12 minutes (21 % of one core, 83 MB). | - |
| 45-minute soak, streaming + recording + scene cycling: 0 dropped ticks, 0 late frames, 0 reconnects, peak 32 ms. Average render time crept from ~2 to ~4.8 ms (levelling off) and CPU from 25 to 37 %; memory 99 → 116 MB. Recording alone reproduces it; no outputs doesn't. Memory is the writer's sample table (~0.4 MB/min, expected). The render-time creep isn't the fragment interval (tested). | Flush the `CVMetalTextureCache` every 50 frames (it was never flushed). The creep turned out to be the Mac's clocks (see the 2-hour soaks below). |
| 2-hour soaks with random faults: the **recording's audio drifted earlier by 40 ms with every dropped tick** (−505 ms after 13 of them; stream connections were fine because each re-aligns). Missed ticks left a gap in the audio timeline, which the MP4's AAC track closes up. `spike-soak --stall-every 20` reproduces it: −867 ms after 19 dropped ticks in 3 minutes. | Pull the audio of missed ticks too. Same test: +7 ms mean, no drift. 2-hour soak with a stall every 5 minutes on top of everything else (79 dropped ticks, 15 faults): the recording stayed at +3.5 to +10 ms average in every 20-minute stretch, +7 ms overall. |
| Render time and CPU in 2-hour soaks went in steps from ~3 to ~12 ms and from 15 to 45 %, not tied to scenes or faults. With 3 minutes of artificial CPU load at 40 and 80 minutes it **dropped to 2.2–2.8 ms and 20 %** both times, and went back up when the load stopped. So it's macOS running light work on slower cores and clocks when the Mac is otherwise idle, not Lantern doing more work. | None needed while it's inside budget (52 late frames in 2 hours, worst 89 ms). If it ever shows as stutter, ask for performance cores (thread workgroups / QoS) on the clock and render path. Memory still creeps about 14 MB/hour. |
| A/V sync over 45 minutes (desk tone fed by its own 10 ms timer, like the X32): no drift; markers wander between about −60 and +17 ms (mean −31 ms, audio slightly early) as the desk ring's fill level moves. | Within lip-sync tolerance. Worth watching on the real X32; the lip-sync delay setting covers a fixed offset. |

The sync numbers use ffmpeg's decoder. YouTube's ingest should behave the same, but do a clap test on the first real stream and adjust the lip-sync delay (Settings › Audio) for the camera's own latency anyway.

## UI snapshots

Debug builds render the main screens offscreen with demo states (idle, live, problems, the setup assistant, checklist, settings, layout) in light and dark:

```sh
build/dd/Build/Products/Debug/Lantern.app/Contents/MacOS/Lantern --snapshot /tmp/lantern-snapshots
```

Useful for reviewing layout without the hardware or a screen. Demo states live at the bottom of `AppModel.swift` (they set private state). The monitor, scene thumbnails and preset pictures show the golden-image PNGs (`Snapshots.loadDemoStills`). The main window is rendered in a real, fully transparent window so the toolbar and inspector are included; the offscreen capture sometimes leaves the inspector's sidebar material or a selected segment blank in dark mode, which is the capture, not the app.

## Tests

`swift test` in `LanternKit` (76 tests, also clean under `--sanitize=thread` and `--sanitize=address`): restart policy, program clock skipped ticks, state machine, supervisor restarts, lock-free buffers, templates, Lampstand JSON, scene validation and round trip, settings merge/validation, journal, drift resampler against fast/slow/44.1k simulated devices, VISCA bytes, MIDI parsing and mapping, OAuth PKCE, YouTube error mapping, the YouTube thumbnail and series artwork, picture correction (rotation direction, fill, exposure), camera measurement (face brightness, linear colour, sharpness) and the camera assists against simulated cameras, VISCA picture bytes, the loudness leveller (BS.1770 meter, levelling, look-ahead, silence hold, slew, limiter), and program-feed A/V timing (session start alignment, continuity across dropped frames, restarts).

**Golden images:** `LanternCompositorTests` renders every scene with fixture camera and slide images and compares against `Tests/LanternCompositorTests/Golden/*.png` (more than 12 levels per channel counts as different; under 0.5 % of pixels may differ). After an intended visual change, re-record with:

```sh
LANTERN_RECORD_GOLDEN=1 swift test --filter GoldenImage
```

and look at the PNGs before committing them.

**Fault injection:** in Debug builds (or with Settings › Advanced › *Show the Faults menu*), the **Faults** menu kills the camera receiver, crashes the camera helper process, stops screen capture, removes desk audio, drops the stream connection, kills the video encoder (no video out until the stream is rebuilt), corrupts settings.json or crashes the app. Use it before each release while streaming to a private test broadcast and check that each one recovers, or at least degrades the way §7 says it should.

## Stream delay and loudness

The stream runs `delaySeconds` (5 s) behind the program so a look-ahead leveller can keep it near YouTube's −14 LUFS. The recording is untouched (DeChaff wants the raw desk sound).

- **The delay holds raw frames.** Each program frame is copied out of the compositor's small pool into the delay's own pool as NV12, BT.709 video range (`VTPixelTransferSession`; about 3 MB a 1080p frame, so about 400 MB for 5 s at 25 fps, and 1.6 GB at the 10 s / 50 fps maximum). Audio waits as PCM (about 2 MB).
- **Video is encoded by Lantern as it leaves the delay** (`StreamVideoEncoder`, VideoToolbox: H.264 High, CBR, 2 s GOP, no B-frames, hardware, tagged BT.709). HaishinKit 2.3.3 publishes externally compressed H.264 as is (`RTMPStream.append` with a compressed sample buffer) and sends the AVC header whenever the format changes. Audio is encoded to AAC by HaishinKit. Encoding after the delay rather than before means bitrate changes apply at once to what's being sent, and a new connection can ask for a keyframe. (The first version held compressed frames instead, which needed far less memory but sent a backlog out at the old bitrate.)
- **Release clock** is the program feed's own timeline: anything `delaySeconds` older than the newest thing in goes out, in timestamp order, video first on a tie. No wall clock, so no drift.
- **Each connection starts with a forced keyframe** on the first frame out of the delay, with the audio from that same sample (then `sessionAudioTrim`, 74 ms, for AAC priming). Encoded frames from before the connection are dropped. While disconnected, frames leaving the delay aren't encoded at all.
- **Encoder failure** (VideoToolbox session lost) is now caught directly: frames in, none out for 3 s → a new encoder session, which starts on a keyframe. The connection isn't touched. (The old watchdog had to infer it from HaishinKit's send rate and rebuild the whole connection.)
- **Adaptive bitrate** still comes from HaishinKit's network monitor, applied to our encoder, and takes effect on the next frame sent, as before the delay.
- **Ending:** `StreamOutput.finish()` stops taking program and plays out the delay at normal speed before `stop()`. The End Stream button shows *Finishing…* meanwhile. The recording keeps going until then too.

**The leveller** (`LanternAudio/LoudnessLeveler.swift`) is DeChaff's slow leveller made live. As audio enters the delay it measures K-weighted energy per 100 ms (BS.1770) and the peak of every millisecond. As audio leaves, every 100 ms it:

- reads the loudness over ±2 s, with BS.1770 gating (−50 LUFS absolute, −10 LU relative), so pauses don't count. Silence gives no reading, and the gain holds as in DeChaff.
- turns down **early** when something louder is coming (up to 6 dB/s, looking up to 5 s ahead), so the band never blasts.
- turns up **once** something quieter has started (3 dB/s), so the end of a song isn't boosted.
- ignores drift under 1 dB, so speech doesn't pump.
- clamps the gain to +12/−12 dB.
- runs a 7 ms look-ahead peak limiter at −1.5 dBFS after the gain.

Settings › Stream › *Loudness* has the target, the maximum boost and the delay. Levelling needs at least 3 s of delay. The default is 5 s, chosen by measuring (see `spike-level` below).

Measured (spike-soak `--vary-level` to a local RTMP server, the tone jumping between −34 and −6 LUFS every 20 s):

- the capture measured −14.8 LUFS integrated with ffmpeg's `ebur128`
- A/V offset +19 ms (audio late, the safe side) with the leveller, and the same within noise without it
- an encoder fault recovered in 3 s with the connection kept
- a reconnect started clean on a keyframe, sync +24 ms

**How long a delay?** `spike-level` runs a recording through the leveller exactly as the stream does (raw 48 kHz stereo float in and out; usage at the top of `Spikes/spike-level/main.swift`). On the full 29/11/2026 livestream (2 h 17 min):

| | Integrated | Loudness range | Short-term within ±2 LU of −14 | Momentary blasts (≥0.4 s, 6 LU over) |
|-|-|-|-|-|
| Original | −14.9 | 14.0 LU | 15 % | 2 |
| No delay | −13.9 | 4.6 LU | 81 % | 10 |
| 1 s | −14.0 | 4.4 LU | 83 % | 0 |
| 2–10 s | −14.0 | 4.3–4.4 LU | 82–83 % | 0 |

On a hard step (a −25 LUFS speaker, then a band at −6.5), the loudest 400 ms of the band's first 3 s was −1.7 with no delay, −7.4 at 2 s, and −11.8 from 3 s up. So 3 s catches the worst case and anything beyond is spare. 5 s leaves margin.

Encoding ourselves looked much cheaper than HaishinKit's video path in 3-minute runs, but render time and CPU in long runs are dominated by the Mac's clock speed (see the soak results above), so that comparison doesn't mean much.

2-hour soak of this design (streaming at 5 s delay, recording, scene cycling, changing levels, 15 random disconnects and encoder failures): all faults recovered, every connection +17 to +25 ms, integrated −13.9 LUFS.

## Camera picture

Three layers, in the order the picture goes through them:

1. **The camera's own processing**, set by Lantern (`CameraImageSettings`, sent by `PTZControl.applyImage` on connect and when it changes):
   - exposure: auto, or a fixed level
   - white balance: auto, indoor, outdoor or locked red/blue
   - focus: auto, or locked at a position, with one per preset (`CameraPreset.focus`), re-sent 1.5 s after a recall because cameras differ on whether presets restore focus

   Over NDI these are `NDIlib_recv_ptz_exposure_*`, `_white_balance_*` and `_focus`, which all take 0–1, so any NDI camera works the same way. They're passed through the camera helper like the other PTZ commands. Over VISCA they're standard Sony bytes: Bright mode for manual exposure, `04 35`/`43`/`44` for white balance, `04 48` for focus position, mapped to 0x1000–0xF000. Value ranges vary by camera, so check them against the AVKANS.

2. **Lantern's assists** steer layer 1 from measurements. They're off unless asked for.
   - **How they measure:** while one runs, the engine renders a 960×540 camera-only frame *without* Lantern's correction about 4 times a second (`ProgramEngine.cameraAnalysisFrames`). Rendering it through the compositor means it never holds the camera helper's frames, and it's always BGRA. `CameraAnalysis.measure` finds the largest face (Vision) and takes the brightness of its middle, the mean linear colour of the centre of the picture, and sharpness (variance of the Laplacian) around the face or the centre.
   - **The decisions** are pure functions in `CameraAssist`, tested against simulated cameras:
     - **Faces well exposed:** steps of at most 0.012 every 0.5 s, a ±0.035 dead band, and no change without a face.
     - **White sheet:** proportional steps on red/blue until the centre is neutral within 2 %. It refuses a centre that's too dark or strongly coloured.
     - **Focus sweep:** 13 coarse positions, then 6 fine ones around the best, with 450 ms settle each, about 8 s in all. It measures the same area throughout, the face found at the start, so blur can't move the target. Not allowed while the camera is on air.
   - **Driver:** `AppModel+CameraPicture.swift`. Runtime changes (exposure steering, sweep positions) go to `PTZControl.set…` without saving. Results (focus, white balance) are saved to settings.

3. **Lantern's correction** (`PictureCorrection`, Settings › camera.correction): exposure in stops, contrast, saturation, warmth, tint and rotation (±5°), applied in the layer shader to camera layers only. Rotation zooms in by `zoomToFill` (1.06 at 2°) so the corners stay picture. It's skipped entirely when neutral, so golden images are unaffected. Tested: rotation direction, no black corners, exposure brightens.

UI: the camera inspector's **Picture…** popover (`Views/Main/CameraPicture.swift`).

None of layer 1 or 2 has met the real camera yet. Check first, at church:
- that the NDI exposure and white-balance calls do anything on the AVKANS (some cameras ignore some PTZ calls over NDI; VISCA is the fallback)
- which way red and blue go
- how long the lens takes to settle (the 450 ms)

## YouTube thumbnail

When the broadcast is prepared, Lantern takes the series artwork from Lampstand: the 16:9 picture (`series_artwork_wide`, the website banner) if the series has one, else the square one (`series_artwork`). `YouTubeThumbnail` resizes a wide picture to 1280×720, or puts a square one over a blurred, darkened copy of itself, then Lantern calls `thumbnails.set`. This happens once per broadcast and picture (remembered in UserDefaults). YouTube only allows custom thumbnails on verified channels; a refusal is logged and shown next to *Broadcast ready*, and YouTube picks a frame as usual. Toggle: Settings › Stream › *Use the series artwork as the thumbnail*. `LANTERN_THUMB_IN=art.jpg LANTERN_THUMB_OUT=thumb.jpg swift test --filter ThumbnailTests` renders one to look at.

## Releasing

`scripts/release.sh` builds a copy for other Macs: it runs the tests, archives, signs with Developer ID (Xcode's cloud-managed certificate for team 2R53HYKRFR, so Xcode must be signed in to that team), notarises and staples the app, then wraps it in `build/release/Lantern-<version>.dmg`, which is notarised and stapled too. It needs notary credentials in the Keychain once per Mac:

```
xcrun notarytool store-credentials lantern-notary --apple-id <your Apple ID> --team-id 2R53HYKRFR
```

That asks for an app-specific password (account.apple.com › Sign-In and Security › App-Specific Passwords). Bump `MARKETING_VERSION` **and** `CURRENT_PROJECT_VERSION` in `project.yml` for each release: Sparkle compares the build number, and the script refuses to build one that isn't higher than the published release.

### Updates (Sparkle)

Installed copies update themselves with [Sparkle](https://sparkle-project.org) 2.11.0, pinned like HaishinKit. `Lantern/App/Updater.swift` wraps it:

- Lantern checks once a day (`SUScheduledCheckInterval`) and Sparkle asks before installing. You can also use **Lantern › Check for Updates…** or Settings › Advanced › Updates.
- **Never while live.** The delegate refuses every check while Lantern is going live, live or ending a stream (`AppModel.isStreamBusy`), and the menu item is disabled. Install and Relaunch quits the ordinary way, so the typed END confirmation still guards a stream as a last resort.
- Debug builds don't check in the background. Check for Updates… still works for testing.
- If `SUPublicEDKey` or `SUFeedURL` is empty, updates are switched off and the menu item is hidden.

The feed is `SPARKLE_FEED_URL` in `project.yml`: `https://github.com/howardgrigg/lantern/releases/latest/download/appcast.xml`, the `appcast.xml` attached to the newest GitHub release. **The repository must be public** (or releases moved to a public repo with `LANTERN_REPO=owner/repo`), because Sparkle downloads without signing in. The appcast lists only the newest release.

`scripts/release.sh` signs the disk image with the EdDSA private key in the login Keychain (Sparkle's default `ed25519` account, shared with other apps signed on this Mac) and writes `build/release/appcast.xml`. `scripts/release.sh --publish` then creates the `v<version>` GitHub release with both files attached (needs `gh auth login`). Without `--publish` it stops there, and you can attach the files by hand.

The public half of the key is `SPARKLE_PUBLIC_KEY` in `project.yml`. **Back up the private key:** without it, installed copies can't be updated, ever. Sparkle's tools are in `build/spm/artifacts/sparkle/Sparkle/bin` after a release build or `xcodebuild -resolvePackageDependencies -clonedSourcePackagesDirPath build/spm`:

```
generate_keys -x lantern-sparkle-key.txt   # export, keep it in a password manager
generate_keys -f lantern-sparkle-key.txt   # import on another Mac that will build releases
``` The app isn't sandboxed and has the hardened runtime with two exceptions: microphone input and `disable-library-validation`, because the NDI runtime is a separately signed library loaded at run time, in both camera helpers too.

## Where this deviates from the plan (on purpose)

- **Sparkle is a third dependency** besides the NDI runtime and HaishinKit (§2). It's pinned to an exact version and only offers updates we publish, so "nothing changes unless we change it" still holds. It never runs a check while live.

- **Recording uses the older AVAssetWriter API** (`AVAssetWriterInput.append`, `isReadyForMoreMediaData`). It's deprecated in macOS 27 in favour of `inputReceiver(for:)` and async appends, but the old API is well understood with fragmented MP4 and can't suspend the delivery queue. The deprecation warnings are expected; revisit once the new API has had a release or two.
- **The stream runs 5 s behind the program** (not in the plan), for the loudness leveller. See above.
- **Two camera helper services** instead of one, to dodge launchd's 10 s relaunch throttle (see above).
- **No recording-bitrate step for heat** (see Thermal above).
- **VISCA preset recall speed** uses the PTZOptics `preset speed` extension (`81 01 06 01 VV WW 02 FF`). If the AVKANS ignores it, recall runs at the camera's own speed; NDI PTZ recall takes a proper speed, which is another reason NDI is the default control method.
- **Lampstand `live/next-service` doesn't exist yet.** The client falls back to `sermons/sunday/{date}` with a 10 am start. See [LAMPSTAND_ENDPOINT.md](LAMPSTAND_ENDPOINT.md).
- **Upload speed check** in preflight uses macOS's built-in `networkQuality -u` instead of a test server.
- **Quit while live** uses an `NSAlert` with a typed "END" (SwiftUI can't block termination with a sheet). It's the only AppKit dialog in the app.

## Volunteer-facing behaviour worth knowing

- **Main window layout** (`Views/Main/`), by task:
  - **Toolbar:** Operate/Setup; service title with start time, or LIVE and the timer; one status light with the worst problem as a sentence (idle parts, like the stream before Go Live, don't count), opening `HealthDetail`; Layout; camera inspector toggle; Go Live / End Stream.
  - **Monitor row:** program monitor with tally border, plus tall dB-scaled meters (Desk shows *No sound* when connected but silent).
  - **Status line:** readiness chips before going live; connection, kbps, YouTube's view and recording once live; Cut/Fade.
  - **Scene strip:** live thumbnails, with a `matchedGeometryEffect` tally ring (accent pre-live, red on air, blue in practice).
  - **Music bar:** dimmed on desk scenes while stopped.
  - **Camera inspector:** native `.inspector`, pinned open while live, with presets shown as their reference stills.
  - Red is kept for on air; problems are orange. The main window is dark unless Settings › Advanced › *Dark main window* is off.
- **Scene thumbnails:** `ProgramEngine.thumbnails` (up to 8, 480×270). While `AppModel.thumbnailsWanted > 0`, the engine renders one scene per odd tick, round robin, so each thumbnail refreshes about every 0.5 s at 25 fps with six scenes. They're skipped when the engine is shedding load (divider > 2). The soak tool doesn't turn them on, so their GPU cost hasn't been measured on the church Mac yet.
- **Readiness chips** (before going live): camera, slides, desk sound, YouTube, service details, each with plain advice on hover (`Readiness` in `Banners.swift`; `Advice.swift` holds all the "what to do" text).
- **Time-aware prompts** (`AppModel.updateTimeAwareBanners`): go-live reminder from 10 minutes before the start (and the Go Live button pulses); "not live yet" after the start; desk silence for 20 s while live on a desk scene; "service finished?" after 8 minutes back on Pre-service.
- **YouTube's own view**: while live and signed in, `liveStreams.status` is polled every 30 s (1 quota unit each); if YouTube reports no data for ~50 s while we think we're connected, a banner suggests checking the stream key.
- **Broadcast reuse**: the broadcast id is remembered per service date, so editing the title updates the existing broadcast instead of creating a second one.
- **Practice runs**: Go Live › Practice Run does everything but YouTube and records to `Practice/`.
- **Setup assistant**: first launch (when nothing is configured), and Lantern › Setup Assistant…
- Scene number keys only work in the main window; the Program menu shows them as hints so typing elsewhere can't cut on air. Go Live / End Stream (in the toolbar) use custom styles that stay red when the window isn't active.

## Not done yet

- Nothing has been tried against the camera, X32, Proclaim MIDI or real YouTube yet - that's the spikes' job. The engine, stream (local RTMP server), reconnects, recording and A/V sync have been soak-tested without hardware (above).
- The camera helper has only been tested with its built-in test pattern; the first real check is NDI from the AVKANS (spike-ndi, then the app).
- Network Link Conditioner runs (5 % loss, 2 Mbps cap, 30 s outage) need the Additional Tools install and a GUI; not run.
- Slides over NDI is offered in Settings but only screen capture is wired up as the slide source.
- Multiple stream destinations, scene editor for adding new scenes (layers can be edited, not added), per-layer animation.
- App icon (the asset catalog has empty slots).
