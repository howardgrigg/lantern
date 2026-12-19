# scenes.json

Every scene's look lives in one file:

```
~/Library/Application Support/Lantern/scenes.json
```

Lantern writes the default layouts there on first launch. You can edit it in **Layout mode** (Program › Layout…, ⇧⌘L), which is the easy way, or by hand in a text editor, then press *Reload from Disk* in Settings › Scenes.

The file is safe to mess with:

- It's validated when it loads. If something is wrong (a frame miles off the canvas, a crop outside 0–1, a twisted perspective quad), Lantern says what and where, and uses the last good copy (`scenes.json.bak`) or the built-in defaults. A bad edit never takes the stream down.
- Saves are atomic, and the previous version is kept as `scenes.json.bak`. *Restore Previous Saved Layout* in Layout mode brings it back.
- Unknown keys are ignored and missing ones get defaults, so older and newer files both load.

## Shape

```jsonc
{
  "version": 1,
  "canvas": { "width": 1920, "height": 1080 },
  "scenes": [ /* six scenes, in button order */ ]
}
```

### Scene

```jsonc
{
  "id": "sermon-slide",        // fixed; Proclaim's MIDI cues and settings refer to it
  "name": "Sermon + slide",    // shown on the button
  "shortcut": "6",             // number key
  "audio": "desk",             // "desk" (X32) or "playlist" (pre-service music)
  "cameraPreset": "sermon",    // preset recalled on entry, or omit for none
  "layers": [ /* bottom to top */ ]
}
```

The six ids are `preservice`, `proclaim`, `band`, `band-lyrics`, `sermon`, `sermon-slide`.

### Layer

Layers draw bottom to top, in order.

| Key | Meaning |
| --- | --- |
| `id` | Unique within the scene. |
| `name` | Label in Layout mode (optional). |
| `enabled` | `false` hides it without deleting it. |
| `source` | What to draw - see below. |
| `crop` | Part of the source to use, **0–1** of its width and height: `{x, y, width, height}`. Default is the whole thing. |
| `frame` | Where it goes on the canvas, in **pixels**: `{x, y, width, height}`. |
| `corners` | Optional perspective. Four `[x, y]` canvas points: top left, top right, bottom right, bottom left. When set, the layer is drawn into this quad instead of `frame` (the frame is still used for handles and hit testing). Must be convex. |
| `opacity` | 0–1. |
| `cornerRadius` | Rounded corners in pixels, measured on the source before perspective. |
| `key` | Keying - see below. `mode: "none"` for none. |
| `shadow` | Optional drop shadow: `{enabled, blur, offsetX, offsetY, opacity}` in pixels. Follows the perspective quad. |
| `text` | For text layers: `{font, size, weight, color, alignment, monospacedDigits}`. Text shrinks to fit the frame if needed. |

### Sources

```jsonc
{ "type": "camera" }                                    // the NDI camera
{ "type": "slides" }                                    // Proclaim (display 2 capture)
{ "type": "image", "name": "preservice-background.png" } // a file next to scenes.json
{ "type": "text", "template": "{title}" }
{ "type": "color", "colors": ["#101820"] }
{ "type": "gradient", "colors": ["#14202E", "#05080C"] } // top to bottom
```

Colours are `#RRGGBB` or `#RRGGBBAA`. A missing image file is skipped, so the default pre-service scene shows its gradient until you drop a `preservice-background.png` in the folder.

### Text placeholders

From Lampstand (or the details typed in Setup):

`{title}` `{series}` `{passage}` `{preacher}` / `{preacher.name}` `{preacher.role}` `{service_leader}` `{location}` `{date}` `{date.short}` `{time}` `{countdown}`

`{countdown}` counts down to the service start as `MM:SS` (or `H:MM:SS`), then reads "Starting now". Anything that's empty is dropped along with the separator next to it, so `{passage} · {preacher.name}` won't leave a stray dot. An unknown placeholder is left as written so a typo is obvious.

### Keys

```jsonc
"key": { "mode": "luma", "threshold": 0.12, "softness": 0.25, "gain": 1.2 }
```

- `luma` - dark becomes transparent. Brightness below `threshold` is fully clear, then it fades in over `softness`; `gain` multiplies the result. This is what puts Proclaim's white-on-black lyrics over the band.
- `screen` - screen blend. Black disappears and white stays white, with soft edges kept. Good for anti-aliased text on black.
- `none`.

In Layout mode, *Show matte* displays the key as black and white (white is kept) so you can set the threshold without guessing.

## How the defaults are built

- **Band + lyrics**: camera full frame, a dark gradient bar across the bottom third, then Proclaim cropped to the lyric area (`crop` 0.1, 0.55, 0.8, 0.4) and luma keyed into the bar.
- **Sermon + slide**: the camera cropped to a centre portrait strip (`crop.x` 0.289, `width` 0.422 → 810×1080 on the left), and the slide in a card on the right, tilted about 10° in perspective with rounded corners and a soft shadow. The tilt is just the four `corners`, so drag them in Layout mode for any angle.
- **Pre-service**: gradient, optional background image, "Stream starting soon", the title, passage and preacher, and the countdown.

If you break one beyond repair, *Reset This Scene to Default* in Layout mode puts it back.
