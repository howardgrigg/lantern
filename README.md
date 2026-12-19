# Lantern - Sunday checklist

Lantern is the app on the AV Mac that sends the City morning service to YouTube. It puts together the camera, the Proclaim slides and the desk sound, then streams and records them. Most of the time you just press the scene pictures.

If something looks wrong, check the coloured light at the top right first (just left of Go Live). Green means all good, orange means have a look, red means something needs fixing now, and next to it Lantern says what's up in a few words. Click it to see everything - each problem comes with what to do about it.

There's a tickable copy of this checklist inside Lantern too: **Help › Sunday Checklist** (⌘?). It ticks off the steps it can check for itself.

**First time on a new Mac?** Lantern opens a setup assistant that walks through the camera, slides, sound, Lampstand and YouTube, checking each one works as you go. You can run it again any time from the Lantern menu.

## Before the service (about 30 minutes out)

1. **Turn on the camera and the X32**, then open Proclaim on the second screen like normal.
2. **Open Lantern.** It finds the camera, the slides and the desk sound by itself. Give it 10 seconds or so.
3. **Check the details are right.** The title, passage and preacher at the top come from Lampstand. If they're wrong, go to **Setup** and fix them under *This Week's Service*, then press *Use These Details*.
4. **Check the camera framing.** In **Setup**, press *Test* next to Band and then Sermon. The faint picture over the top is last week's framing - if the camera has been bumped, line it up with the joystick and zoom, then press *Save as …*.
5. **Start the music.** Go back to **Operate** and make sure *Pre-service* is selected (it's key **1**). The music should be playing - press ▶︎ if it isn't.
6. **Check the row of ticks** under the picture (Camera, Slides, Desk sound, YouTube, Service details). Hover over anything orange to see what to do. *Check Everything…* runs the full checks, including the internet speed. Red items marked *Required* have to be fixed before you can go live; orange ones are fine to go ahead with.

About 10 minutes before the start, Lantern reminds you to go live and the Go Live button glows.

## Going live (about 10 minutes out)

1. Press **Go Live**. Lantern runs the checks again and shows you the title - press **Go Live** again to start.
2. The picture gets a red border and an **ON AIR** badge, and the top of the window shows **LIVE** with a timer. You're streaming.
3. YouTube starts the broadcast automatically, there's nothing to do in YouTube Studio. Under the picture you'll see *YouTube is receiving: good* once YouTube confirms it's getting the stream.

YouTube runs 5 seconds behind what you see in Lantern. That's on purpose - it lets Lantern hear what's coming and keep the sound at an even level, turning down just before the band starts and gently up when someone quiet is speaking. You don't need to ride the levels for the stream; the chip under the picture shows how loud the stream is (around −14 LUFS is right). It only changes the stream, not the recording.

## During the service

Press the scene pictures under the main picture, or use the number keys:

| Key | Scene | When |
| --- | --- | --- |
| 1 | Pre-service | Before the service. Plays the music playlist. |
| 2 | Proclaim full | Notices, readings, anything that's just slides |
| 3 | Band | Band without lyrics |
| 4 | Band + lyrics | Singing - lyrics over the band |
| 5 | Sermon | Preacher only |
| 6 | Sermon + slide | Preacher with the slide beside them |

- Leaving **Pre-service** fades the music out and switches to the desk sound by itself.
- Proclaim may switch scenes for you (it sends cues to Lantern). You can always press a button to override it.
- Each scene picture is a live mini version of that scene, so you can see what you'll get before you press it. The one on screen has a ring round it - blue before you go live, red once you're live.
- The little icon in the corner of each picture shows whether it plays the music (♪) or the desk sound.
- The tall meters beside the picture are the desk, the music and what's going out. If the desk one turns orange and says *No sound*, the X32 is connected but nothing's coming through.
- **Cut / Fade** just above the scene pictures picks how the next scene comes in.

### Moving the camera

The camera panel on the right has a joystick (drag it) and a zoom slider. Click in the panel and the arrow keys nudge the camera, hold Shift for bigger steps. The presets underneath show a picture of each framing - click one to move the camera there. The panel stays open while you're live.

While the camera is on air it moves slowly on purpose so it doesn't look jerky. When you move it by hand you'll see an orange **Moved by hand**:

- **Return** puts it back where it should be.
- **Update…** saves where it is now as the new framing (handy if the tripod got bumped).

### Getting the picture right

**Picture…** in the camera panel has the camera's look. You'll mostly set this up once and leave it, but it's worth knowing about:

- **Focus on the Speaker** - with someone standing where the preacher will be, press it and Lantern runs the focus in and out for about 8 seconds and keeps the sharpest point. It remembers it for that preset, so do it once on Sermon and once on Band. It won't run while the camera's on air because the picture goes blurry while it's looking.
- **Lock focus** stops the camera hunting for focus every time someone walks past or the slides change.
- **Set from a White Sheet…** - hold a sheet of white paper up in the middle of the picture and press it. Lantern sets the camera so the paper looks white and keeps it there, so the colours don't shift when a bright slide comes up behind the preacher.
- **Keep faces well exposed** (with Exposure on Manual) - Lantern looks for a face and slowly adjusts the camera so it's not too dark or too bright, even with the big screen behind. If there's no face in view it just holds where it is.
- **The Lantern sliders** tweak the picture after the camera: brightness, contrast, colour, warmth and tint. **Straighten** fixes a camera that's sitting slightly wonky (it zooms in a touch to hide the corners). **Reset** puts them all back.

## Practising

Want to try it out on a weekday? Press **Go Live**, then **Practice Run** instead. Everything works as on Sunday (scenes, camera, the timer, End) and it records to *Movies › Lantern › Practice*, but nothing goes to YouTube. The picture gets a blue **PRACTICE** border so you can't mix them up.

## Ending

1. When the service has finished, **press and hold End Stream** for 2 seconds.
2. The button says *Finishing…* for about 5 seconds while Lantern sends YouTube the last bit of the service (remember it's running behind). Leave the picture where it is until it's done.
3. Lantern ends the YouTube broadcast and closes the recording. The recording is in the *Movies › Lantern* folder.
4. You can quit Lantern.

If you go back to Pre-service at the end and forget to end the stream, Lantern reminds you after a few minutes.

## If something goes wrong

- **Big red "No desk audio" banner:** the X32 USB has dropped out. Check the USB cable into the Mac. Lantern reconnects by itself when it comes back - the stream carries silence until then.
- **"Camera lost":** viewers see a *We'll be right back* slate. Switch to **Proclaim full** (key 2) while Lantern reconnects, or check the camera's network cable and power.
- **Slides frozen or missing:** check Proclaim is still showing on the second screen.
- **"Reconnecting…" under the stream rate:** the internet has wobbled. Lantern keeps trying and will drop the quality for a bit if it has to. Nothing to do unless it lasts more than a minute.
- **"The stream isn't hearing anything from the desk":** Lantern is connected to the X32 but it's silent. Check the USB send on the desk and that nothing is muted.
- **"YouTube isn't receiving anything":** Lantern is sending but YouTube says nothing's arriving - usually a wrong stream key. Check Settings › Stream against YouTube Studio.
- **Lantern quit or crashed while live:** it reopens by itself and resumes the stream after a 15 second countdown (press *Resume Now* to go straight away, or *Don't Resume*). If you open it yourself, a yellow bar offers **Resume Stream** - press it and YouTube carries on with the same broadcast.
- **The Mac says it's hot:** Lantern slows down its own previews to keep the stream smooth. Check nothing is blocking the Mac's vents.

If you're stuck, click the coloured light, take a photo of what it says and send it to Howard.

---

Developers: see [docs/DEVELOPING.md](docs/DEVELOPING.md). The scene layout format is in [docs/SCENES.md](docs/SCENES.md).
