# Timeshift

Two Mac apps for time-shifted 4K SDI playback, made by North Coast Church. They record an SDI feed and play it back on another Mac while it's still being recorded, anywhere from about a minute to hours behind live, with shared cue markers.

- **Timeshift Recorder** captures SDI from an UltraStudio or DeckLink (auto-detects the format), encodes 10-bit HEVC with the Mac's hardware encoder (quality-based by default, with a data-rate ceiling), keeps SDI audio channels 1–8 (or just 1–2 or 1–4) as uncompressed 24- or 16-bit PCM, and writes 4-second segment files. It shares them on the network.
- **Timeshift Player** finds the Recorder, copies segments to local disk as they're written, and plays them out SDI through a DeckLink, with a preview and transport controls on the Mac's screen.

## Requirements

- An Apple Silicon Mac running macOS 13 or later. Live captioning on the Recorder needs macOS 26 (everything else works on 13 and later).
- Blackmagic Desktop Video installed on every Mac that captures or plays out.
- A 4K-capable DeckLink or UltraStudio device, such as an UltraStudio 4K Mini or a DeckLink 8K Pro, on the Recorder and on any Player with SDI output. A Player can also run with only the on-screen preview.

## Download

Ready-to-run apps are on the [Releases](../../releases) page.

The apps aren't notarized by Apple yet, so macOS blocks them after download ("Apple could not verify…"). To fix that, move each app to Applications and run these in Terminal:

```
xattr -cr "/Applications/Timeshift Player.app"
codesign --force --deep --sign - "/Applications/Timeshift Player.app"
```

Do the same with `Timeshift Recorder.app` if you use it. You only need to do this once per Mac. From version 0.4 on, the apps update themselves (see **Updating the apps**), so you won't need these commands again.

## Updating the apps

Installing a new version only replaces the apps. Your recordings, markers, captions and marker presets are kept, because they're stored outside the apps:

| What | Where it's kept |
|---|---|
| Recordings | `~/Movies/Timeshift Recordings` (or the folder you chose in the Recorder) |
| Markers and captions | Inside each recording's folder (`markers.json`, `captions.json`) |
| Marker presets, including ones you've added | `marker-presets.json` in the Recorder's recordings folder |
| Downloaded copies on a Player | `~/Movies/Timeshift Player Cache` |
| App settings (devices, quality, audio format, monitor mutes, caption look) | Each Mac's app preferences |

### Automatic updates (version 0.4 and later)

Each app checks the [Releases](../../releases) page once a day. When there's a newer version, it asks whether to **Install and Restart** or **Skip for Now**. Installing downloads the new version, prepares it for this Mac (no Terminal commands needed), replaces the app and opens it again.

Open **Settings…** (⌘,) in either app to see the current version, turn the daily check off, or press **Check for Updates**. **Check for Updates…** is also in the app menu.

- The Recorder won't restart while recording, and the Player won't while playing. The update is offered again once you stop.
- The app must be in a folder this Mac account can change, such as Applications on an administrator account.
- If macOS asks again for Local Network access after an update, allow it.

To update by hand instead, quit the app and replace it in Applications with the new version, then run the two Terminal commands under **Download**. To keep a separate copy of your presets, or move them to another Recorder Mac, use **Export…** in **Edit Presets…** on the Recorder.


## Use

1. **Recorder Mac:** Open Timeshift Recorder and choose the input. When the format badge shows the signal, press **Record** (⌘R). Recordings go to `~/Movies/Timeshift Recordings` unless you change the folder.
   Type a **Recording name** first (for example "Sunday 9am") and it becomes part of the folder name, such as `2026-12-06 09.00.00 - Sunday 9am`. The name also shows in both apps' recording lists.
2. **Player Mac:** Open Timeshift Player. It connects to the first Recorder it finds. You can also type the Recorder's IP address. The newest recording is selected automatically.
3. Choose the DeckLink output and press **Start Output**. The SDI output runs continuously. When paused, it holds the current frame and outputs silent audio.
4. Transport keys (the defaults; change any of them in **Settings… → Shortcuts**):
   - **Space:** play/pause
   - **← / →:** step one frame
   - **Shift-← / →:** jump 10 seconds
   - **Home:** go to the start
   - **⌘L:** go to *N* minutes behind live
   - **[ / ]:** previous or next marker
   - **⌘G:** jump to a typed time
   - **⇧M:** add a marker
   - **M:** audio monitor on or off. Hold **M** and press **1–8** to mute or unmute that channel.
5. **Go to a time:** Type in the field under the timecode and press Return. Colons separate time, and a period adds frames:
   - `1:23:45` is 1 hour, 23 minutes, 45 seconds.
   - `1:23` is 1 minute, 23 seconds.
   - `90` is 90 seconds.
   - `1:23.12` is 1 minute, 23 seconds, 12 frames.
   - `1:23:45.12` adds 12 frames to 1:23:45.
   - `0:01:23:12` is a full timecode, as shown on the display.
   - `10:15 AM` is a time of day. The **1 frame** buttons beside it step one frame back or forward.

Single-key shortcuts don't fire while you're typing in a text field.

### Changing shortcuts

Open **Settings…** (⌘,) in either app:
- **Shortcuts** lists every action and its key. Click one and press the new key, with ⇧ ⌥ ⌃ ⌘ if you like. If another action already uses that key, you're asked whether to swap them. The **×** button removes a shortcut, and **Restore Defaults** puts everything back.
- **Presets** gives each marker preset its own key. The first nine presets start as **1–9**.

Recorder defaults: **⇧M** adds a marker and **1–9** add preset markers (both while recording), **M** turns the audio monitor on or off (hold **M** and press **1–8** to mute a channel), and **⇧E** exports the latest recording. Export asks first, showing the recording's name and where it will be saved, with the option to choose another location.

Shortcuts are kept through updates.

## Starting from a cue

When you open a recording from the Recorder, the Player asks where to start: from the beginning, from a marker, from a typed time, or (while recording) from the live point. It downloads only from that point on and starts playback there. The choice is remembered for that recording. Use **Change Start…** to move it; moving it earlier downloads the earlier part.

## Playing from a folder

The Player doesn't need the Recorder running to play a recording. Click **Open Folder…** and choose the Recorder's `Timeshift Recordings` folder, or a single recording's folder, on this Mac, an external drive or a network share. The Player reads the segments in place without copying them. If the folder is on the same Mac as a recording in progress, the Player follows it as it grows.

In folder mode you can add and rename markers, edit captions and manage presets. Changes are saved straight into the recording's folder, and the Recorder picks them up the next time it uses that recording. A recording that's still in progress is read-only in folder mode, because the Recorder owns it. Connect to the Recorder to edit a recording in progress.

## Playing downloaded copies (record Saturday, play Sunday)

Every recording a Player plays from the Recorder is also kept on that Player Mac, in `~/Movies/Timeshift Player Cache`. To replay it later, even with the Recorder off or unreachable, click **Downloaded** on the Player.

- **Make sure the copy is complete.** On Saturday, keep the Player connected with the recording selected until **Downloaded** matches **Recorded**. If a copy is incomplete, the Player says so, and connecting to the Recorder again finishes it.
- **Read-only.** Markers and captions on a downloaded copy can't be edited, because the copy is refreshed from the Recorder on the next connection.

## Trimming a recording

To keep only part of a finished recording, for example from **Sermon start** to **Sermon end**, click **Trim…** next to it in the Recorder's **Recordings** list. Choose the markers to keep from and until (or the beginning or end), check what will be kept and deleted, and confirm. Everything outside that range is **permanently deleted** from both the 4K and 1080 copies. Video is stored in 4-second pieces, so up to 4 seconds beyond each marker may be kept.

To do this automatically, turn on **After each recording stops, keep only between two markers** under **Recordings**, and type the two marker names. When a recording stops, it's trimmed to the first start marker and the first end marker after it. If either marker is missing, nothing is deleted and the Recorder says so.

Timecodes, markers and captions don't move after trimming. Players remove the trimmed parts from their downloaded copies the next time they connect. An export of a trimmed recording starts at the first kept piece, and its marker EDL is lined up to match.

## When downloads start

In the Player's **Settings… › Downloads**, choose what happens when a new recording appears:

- **Download right away**, from the beginning.
- **Wait for a marker**, such as **Walk-in**, then download from a set time before it (30 seconds by default; 0 starts at the marker). Nothing downloads until that marker is added on the Recorder, a Player or Companion. If the marker appears more than once, the first one counts. **Start Now…** stops waiting and lets you pick a start.
- **Ask where to start each time** (the start chooser).

A recording this Player has already started keeps its start; use **Change Start…** to move it. A new recording that starts while one is open still just shows **New recording started — switch**.

To download only part of a recording, also turn on **Stop downloading at a marker** (for example **Sermon end**) and choose how long to keep after it (30 seconds by default). With **Wait for a marker** set to **Walk-in**, a Player downloads just Walk-in to Sermon end.

### Deleting unused video on a Player

Under **Settings… › Downloads › Deleting unused video**, a Player can delete on its own (every hour):

- **Video before the start and after the end** of each downloaded recording, for example what was downloaded before the start was moved later.
- **Recordings older than** a number of days (28 by default).

**Clean Up Now** in the Player's **Info** runs both straight away. The recording that's open is never deleted, and everything deleted is still on the Recorder.

## 4K or 1080 downloads

With 4K input, the Recorder also records a smaller **1080 copy** at the same time (turn this off under **Recording** on the Recorder). It's about a third of the 4K data rate, has the same audio and frame numbers, and sits in a `1080` folder inside each recording.

Each Player chooses which copy it downloads:

- **Venue default:** in the Player's **Settings… › Downloads**, choose **4K** or **1080**. New recordings download at that size automatically.
- **One recording:** use the **Size** switch next to the recording list. The choice is remembered for that recording only.

A Player playing the 1080 copy outputs 1080 at the recording's frame rate (for example 1080p29.97 for a 2160p29.97 recording), and the key output follows. The switcher input it feeds must accept 1080 (ATEM Constellation 4K inputs convert HD up to Ultra HD). Recordings without a 1080 copy (1080 input, or recorded with the copy turned off) always download at full size. **Downloaded** plays whichever copy the Player has.

## Info

The Player's **Info** tab shows:

- Free space on the drive it downloads to.
- The size of the current recording's downloaded copy, or of its folder in folder mode.
- The total size of all downloaded recordings.
- An estimate of how many more hours of video fit before the drive is full, based on the recording's actual data rate.
- A list of downloaded recordings, each with its size and a **Delete** button. Deleting removes the downloaded copy from that Mac permanently, so the space is freed right away. The original stays on the Recorder, and you can download it again.

## Markers

Anyone can add a marker:

- **On the Recorder:** markers go at the live point while recording.
- **On any Player:** markers go at the playhead.
- **From Companion:** see below.

Markers and presets are stored on the Recorder and appear on every Player within about a second. They show as colored ticks on the timeline and in the marker list, where you can jump to them or edit their name and cue time. In the Player, each marker also shows its distance from the playhead: **+** for markers still ahead (counting down) and **−** for ones already passed (counting up). The next and previous markers also count down and up under the main timecode, and clicking either one jumps to it. The edit window takes a typed time, or **Use playhead** in the Player (**Use live point** on the Recorder). **Only the Recorder can delete markers.** A marker can only be edited on the computer that added it, and the Recorder can also edit markers added from Companion.

- **Adding markers:** Click a preset button, press a preset's key (**1–9** for the first nine), press **⇧M** for a plain marker, or type a custom label.
- **Presets:** Use **Edit Presets…** to add or remove presets. The changes are shared by every app.
  - Presets are stored in the Recorder's recordings folder (`marker-presets.json`), not in the app, so updating the apps never removes them. Markers are stored with each recording, so updates don't affect them either.
  - On the Recorder, **Export…** and **Import…** in Edit Presets save the presets to a file and load them back. Use this for a backup, or to copy your presets to another Recorder Mac.
- **Offline:** If a Player can't reach the Recorder, its marker changes are kept and sent when the connection returns.
- **Export:** Exporting a recording also writes `name.markers.csv` (a list for people) and `name.markers.edl`. To use the EDL in DaVinci Resolve, choose Timeline › Import › Timeline Markers from EDL.

The Recorder adds a dark gray **Recording started** marker at the first frame of every recording and a **Recording ended** marker at the last. When live captioning starts, it adds a **Captions start** marker too.

### Controlling the Recorder with Bitfocus Companion

Add a **Generic HTTP** connection pointing at the Recorder Mac, then give a button a GET or POST action with one of these URLs. Replace `RECORDER-IP` with the Recorder's address. 

```
http://RECORDER-IP:8765/api/markers/add?preset=Sermon%20start
http://RECORDER-IP:8765/api/markers/add?preset=3
http://RECORDER-IP:8765/api/markers/add?label=Altar%20call&color=orange
http://RECORDER-IP:8765/api/markers/add?preset=Song&offset=-5
```

- `preset` accepts a preset's name or its number in the list.
- `color` can be red, orange, yellow, green, blue, purple or gray.
- `offset` moves the marker that many seconds earlier (negative) or later, to make up for a late button press.
- `author` sets the name shown on the marker. The default is "Companion".
- With no `frame`, the marker goes at the live point of the recording in progress.

#### Recorder status (for button feedback)

`GET http://RECORDER-IP:8765/api/status` returns whether it's recording, the elapsed time, the recording name, the input format, free space, how many Players are connected, and whether live captioning is on (`captioning`, `captionStatus`, `captionsAdded`). Starting and stopping recording can't be done from Companion, on purpose.

#### Recorder live captioning

```
http://RECORDER-IP:8765/api/captioning/start
http://RECORDER-IP:8765/api/captioning/stop
http://RECORDER-IP:8765/api/captioning/toggle
```

These need the header `X-Timeshift-Client` with any value, such as `Companion` (the Timeshift Companion module sends it). They answer with the status above. Starting only works while a recording is in progress; otherwise the answer is an error saying so. These never start or stop recording.

### Captioning the replay with Live Captions

If Live Captions runs on the same Mac as the Player, it can caption what the Player is playing out. In Live Captions, choose the input **Timeshift Player (this Mac)** and the channel the speech is on. The Player shares its audio only with apps on the same Mac (port 8762). Turn this off under **Settings… › Companion › Live Captions**. Nothing is sent while paused.

### Companion module

The Player includes a Timeshift module for Companion. In the Player's **Settings… › Companion**, click **Save Companion Module…**, then in Companion go to **Modules**, choose **Import module package** and pick the saved `.tgz` file. You can also use Companion's Generic HTTP module with the requests below.

### Controlling the Player from Companion

The Player listens on port **8764** (turn this off in the Player's **Settings…**). Each action needs the header `X-Timeshift-Client` with any value, such as `Companion "`{"X-Timeshift-Client": "Companion"}"; in Companion's Generic HTTP action, add it under headers. Replace `PLAYER-IP` with the Player Mac's address, or use `127.0.0.1` if Companion runs on the same Mac. Leave "Body" empty and "Content Type" - "application/json". 

Use the URI field with the following commands:

```
http://PLAYER-IP:8764/api/transport/play
http://PLAYER-IP:8764/api/transport/pause
http://PLAYER-IP:8764/api/transport/toggle
http://PLAYER-IP:8764/api/transport/next-marker
http://PLAYER-IP:8764/api/transport/previous-marker
http://PLAYER-IP:8764/api/transport/marker?name=Sermon%20start
http://PLAYER-IP:8764/api/transport/goto?time=1:23:45
http://PLAYER-IP:8764/api/transport/jump?seconds=-10
http://PLAYER-IP:8764/api/transport/behind-live?minutes=5
http://PLAYER-IP:8764/api/transport/start
http://PLAYER-IP:8764/api/captions/burn-in/toggle      (also /on and /off)
http://PLAYER-IP:8764/api/captions/key/toggle          (also /on and /off)
http://PLAYER-IP:8764/api/markers/add?preset=Sermon%20start
http://PLAYER-IP:8764/api/markers/add?label=Altar%20call&color=orange&offset=-5
```

- `marker?name=` goes to the next marker with that name after the playhead, or the latest one before it if there's none ahead.
- `goto?time=` takes the same times as the Go to field: `1:23:45`, `1:23.12` (with frames) or `10:15 AM`.
- `behind-live` with no `minutes` uses the Player's own setting.

Markers added from the Player go at its playhead (plus `offset` seconds) and are passed on to the Recorder like any marker added on the Player. `preset` takes a preset name, number or id. `GET http://PLAYER-IP:8764/api/presets` (no header needed) lists the presets.

`GET http://PLAYER-IP:8764/api/status` (no header needed) returns: whether it's playing, the timecode, how far behind live, the next and previous markers with a countdown such as `+0:01:23`, whether captions are on, and the caption showing. Every action also answers with this status. Use it with Companion's JSON feedback to light buttons or show the countdown.

### Triggering from the ATEM

Add Companion's Blackmagic ATEM connection, then create a Companion **Trigger** that runs the HTTP action above. For example:

- When the program input changes to the pastor camera (watch the ATEM program-input variable), add a "Sermon start" marker.
- When an ATEM macro runs, add a marker with that macro's name.
- Put the HTTP action on the same Companion button that fires a macro, so the cut and the marker happen together.

## Notes

- Segments are copied to `~/Movies/Timeshift Player Cache` on the Player Mac. Delete old recordings there when you're done.
- After a recording, **Export…** in the Recorder joins a recording's segments into one .mov without re-encoding.
- If the input format changes during a recording, the recording stops so it can't produce a broken file. Press Record again to start a new recording.
- Storage: quality-based encoding uses fewer bits on static shots, so the size depends on the content. The worst case on the High setting (70 Mbps ceiling plus 8 channels of 24-bit audio) is about 36 GB per hour, and typical stage content should come in well under that. While recording, the Recorder shows the actual average data rate and how many hours of free space are left.
- Making files smaller: the **Recording** section has seven quality settings, from Compact (up to 20 Mbps) to Very high (up to 90 Mbps), with two fixed rates. These figures are for video. Audio adds about 9.2 Mbps for 8 channels at 24-bit, or as little as 1.5 Mbps for 2 channels at 16-bit; choose these under **Audio channels** and **Audio bit depth**. The Player plays any of these and sends the recorded channels out on the matching SDI channels, with the rest silent.
- Encoding: HEVC Main10 with B-frames and a keyframe every 2 seconds, plus one at the start of each 4-second segment so every segment plays on its own.

## Audio monitoring

Both apps have 8 channel meters with a monitor. The Recorder's is under its preview and plays the incoming SDI audio live. The Player's is under the transport controls and plays the program audio in sync with the picture. **Monitor** plays the program audio on the Mac's current sound output (speakers, headphones or whatever is selected in System Settings).

- Click a channel number to mute or unmute it **in the monitor only**. Option-click to hear just that channel.
- Keyboard: **M** turns the monitor on or off. Hold **M** and press **1–8** to mute or unmute that channel.
- Odd channels play on the left and even on the right. Turn on **Mono** to hear every channel in both ears.
- Muting never affects the recording or the SDI output.

## Captions

Captions are a track on the recording. Like markers, they're stored on the Recorder and shared with every Player. They're edited in the Player's **Captions** tab.

- **Import SRT:** Choose what the SRT's 00:00:00 lines up with: the start of the recording, the playhead, a time of day (for example, when Live Captions started) or the **Captions start** marker. You can also shift everything by a number of seconds. With **Replace existing captions** on, the captions already on the recording are removed, including any the Recorder is adding live.
- **Live editing:**
  - Click a caption's text to change it.
  - The ⇥ and ⇤ buttons set its start or end to the playhead.
  - Add new captions at the playhead.
  - Shift all captions by half a second at a time.
  - Edits reach every Player within about a second, so you can fix captions before that part plays out.
- **Export SRT** saves the corrected captions.
- **Preview:** The Player's preview shows the current caption, drawn on the screen only. Click **Preview CC** at the top left of the preview to hide or show it. This never changes what goes out the DeckLink: captions are on air only when **Burn captions in** or key and fill is turned on.

### Live captioning on the Recorder

The Recorder can caption the recording itself as people speak, using the speech engine built into macOS 26. It runs on the Mac, so nothing is sent over the internet. The first time, macOS downloads the speech model.

- In the Recorder's **Captions** section, choose the SDI channel the speech is on and the language, then press **Start Captioning** while recording. Companion can start and stop it too (see above). Stopping the recording stops captioning.
- Each finished phrase becomes a caption on the recording, timed to when the words were spoken rather than when they were recognized. Players get new captions within about a second, so a Player a few minutes behind live has them well before that part plays. They can be edited on a Player like any other caption.
- A **Captions start** marker goes at the first frame the speech engine hears. To line up an SRT that started at the same moment (for example, Live Captions started from the same Companion button), import it with **The “Captions start” marker** as its 00:00:00.
- On a Mac mini M4, captioning uses about half of one CPU core.

### Caption outputs

- **Burn into the program output:** The caption is drawn onto the 10-bit picture that goes out the program DeckLink, in the classic lower-third style. Size, position and box opacity are under **Look**.
- **Key + fill:** The caption is sent on a second DeckLink output as fill and key, for the ATEM to key over the program. The program output stays clean.
  - **Device:** Choose a device other than the program output. In Blackmagic Desktop Video Setup, give it a profile that pairs a fill and key connector.
  - **Format:** It uses the recording's format when the device supports keying in that format. Otherwise it falls back to 1080p at the same frame rate, and the ATEM Constellation's inputs convert HD up.
  - **In the ATEM:** Turn on **Pre Multiplied Key** for that keyer.
  - **Cards:** A DeckLink 8K Pro can do both the 4K program and the key. A Duo 2 or Quad 2 can carry the key at 1080p but can't play the 4K program.

Embedded closed captions (CEA-608/708) aren't supported. SDI-to-HDMI converters and TVs drop them, so they wouldn't reach the screens.

## License

Timeshift is released under the MIT License. Copyright (c) 2026 North Coast Church. See [LICENSE](LICENSE).

The DeckLink SDK files in `Sources/DeckLinkBridge/sdk/` belong to Blackmagic Design and are covered by their own license, not the MIT License. See LICENSE for details.

Blackmagic Design, DeckLink, UltraStudio, ATEM and Desktop Video are trademarks of Blackmagic Design. Bitfocus Companion is a product of Bitfocus AS. This project isn't affiliated with or endorsed by either company.
