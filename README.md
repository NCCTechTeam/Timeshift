# Timeshift

Two Mac apps for time-shifted 4K SDI playback, made by North Coast Church. They record an SDI feed and play it back on another Mac while it's still being recorded, anywhere from about a minute to hours behind live, with shared cue markers.

- **Timeshift Recorder** captures SDI from an UltraStudio or DeckLink (auto-detects the format), encodes 10-bit HEVC with the Mac's hardware encoder (quality-based by default, with a data-rate ceiling), keeps SDI audio channels 1–8 as uncompressed 24-bit PCM, and writes 4-second segment files. It shares them on the network.
- **Timeshift Player** finds the Recorder, copies segments to local disk as they're written, and plays them out SDI through a DeckLink, with a preview and transport controls on the Mac's screen.

## Requirements

- An Apple Silicon Mac running macOS 13 or later.
- Blackmagic Desktop Video installed on every Mac that captures or plays out.
- A 4K-capable DeckLink or UltraStudio device, such as an UltraStudio 4K Mini or a DeckLink 8K Pro, on the Recorder and on any Player with SDI output. A Player can also run with only the on-screen preview.
- Xcode, to build from source.

## Download

Ready-to-run apps are on the [Releases](../../releases) page. The first time you open each app, right-click it and choose **Open**.

## Build

The Mac needs Xcode installed and opened once.

From the folder you cloned or downloaded:

```
bash build.sh
```

The apps are written to `Build/`, as `.app` bundles and `.zip` copies. Use the zips to move the apps to other Macs.

The first time each app is opened on a Mac, right-click it and choose **Open**. The apps are signed only for local use. Allow **Local Network** access when macOS asks.

Both Macs need Blackmagic Desktop Video installed.

## Use

1. **Recorder Mac:** Open Timeshift Recorder and choose the input. When the format badge shows the signal, press **Record** (⌘R). Recordings go to `~/Movies/Timeshift Recordings` unless you change the folder.
2. **Player Mac:** Open Timeshift Player. It connects to the first Recorder it finds. You can also type the Recorder's IP address. The newest recording is selected automatically.
3. Choose the DeckLink output and press **Start Output**. The SDI output runs continuously. When paused, it holds the current frame and outputs silent audio.
4. Transport keys:
   - **Space:** play/pause
   - **← / →:** step one frame
   - **Shift-← / →:** jump 10 seconds
   - **Home:** go to the start
   - **⌘L:** go to *N* minutes behind live
   - **[ / ]:** previous or next marker

Single-key shortcuts don't fire while you're typing in a text field.

## Markers

Anyone can add a marker:

- **On the Recorder:** markers go at the live point while recording.
- **On any Player:** markers go at the playhead.
- **From Companion:** see below.

Markers and presets are stored on the Recorder and appear on every Player within about a second. They show as colored ticks on the timeline and in the marker list, where you can jump to, rename or delete them.

- **Adding markers:** Click a preset button, press **1–9** for the first nine presets, press **M** for a plain marker, or type a custom label.
- **Presets:** Use **Edit Presets…** to add or remove presets. The changes are shared by every app.
- **Offline:** If a Player can't reach the Recorder, its marker changes are kept and sent when the connection returns.
- **Export:** Exporting a recording also writes `name.markers.csv` (a list for people) and `name.markers.edl`. To use the EDL in DaVinci Resolve, choose Timeline › Import › Timeline Markers from EDL.

### Bitfocus Companion

Add a **Generic HTTP** connection pointing at the Recorder Mac, then give a button a GET or POST action with one of these URLs. Replace `RECORDER-IP` with the Recorder's address.

```
http://RECORDER-IP:8765/api/markers/add?preset=Sermon%20start
http://RECORDER-IP:8765/api/markers/add?preset=3
http://RECORDER-IP:8765/api/markers/add?label=Altar%20call&color=orange
http://RECORDER-IP:8765/api/markers/add?preset=Song&offset=-5
```

- `preset` accepts a preset's name or its number in the list.
- `color` can be red, orange, yellow, green, blue or purple.
- `offset` moves the marker that many seconds earlier (negative) or later, to make up for a late button press.
- `author` sets the name shown on the marker. The default is "Companion".
- With no `frame`, the marker goes at the live point of the recording in progress.

### Triggering from the ATEM

Add Companion's Blackmagic ATEM connection, then create a Companion **Trigger** that runs the HTTP action above. For example:

- When the program input changes to the pastor camera (watch the ATEM program-input variable), add a "Sermon start" marker.
- When an ATEM macro runs, add a marker with that macro's name.
- Put the HTTP action on the same Companion button that fires a macro, so the cut and the marker happen together.

## Notes

- Segments are copied to `~/Movies/Timeshift Player Cache` on the Player Mac. Delete old recordings there when you're done.
- After a show, **Export…** in the Recorder joins a recording's segments into one .mov without re-encoding.
- If the input format changes during a recording, the recording stops so it can't produce a broken file. Press Record again to start a new recording.
- Storage: quality-based encoding uses fewer bits on static shots, so the size depends on the content. The worst case on the High setting (70 Mbps ceiling plus 8 channels of 24-bit audio) is about 36 GB per hour, and typical stage content should come in well under that. While recording, the Recorder shows the actual average data rate and how many hours of free space are left.

## License

Timeshift is released under the MIT License. Copyright (c) 2026 North Coast Church. See [LICENSE](LICENSE).

The DeckLink SDK files in `Sources/DeckLinkBridge/sdk/` belong to Blackmagic Design and are covered by their own license, not the MIT License. See LICENSE for details.

Blackmagic Design, DeckLink, UltraStudio, ATEM and Desktop Video are trademarks of Blackmagic Design. Bitfocus Companion is a product of Bitfocus AS. This project isn't affiliated with or endorsed by either company.
