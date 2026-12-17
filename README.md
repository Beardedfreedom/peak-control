# Peak Control

Control a Puffco Peak Pro from your Apple Watch: set the temperature, start or stop a heat, watch the session count down, and turn its lights off or pick any colour. The watch talks to the Peak directly over Bluetooth, with no iPhone or Puffco app in between.

There is also a [web version](web/) for Chrome or Edge on a computer or Android phone.

<p>
  <img src="docs/dial.png" width="208" alt="The temperature dial at 495° with the Heat button">
  <img src="docs/session.png" width="208" alt="A session counting down from 0:39 with a Stop button">
</p>

> Not made by or affiliated with Puffco. Use it at your own risk. A Puffco firmware update could stop it working.

## What it does

- **Temperature dial** from 400° to 620°F. Turn the Digital Crown in 5° steps. A second after you stop, the target is saved on the Peak, so the Peak's own button heats to it too.
- **Session length** from 15 to 180 s, and four presets: Terp 475°/45 s, Daily 495°/50 s, Cloud 525°/55 s, Peak 555°/60 s.
- **Heat and Stop.** While the Peak heats, the ring fills as the chamber warms. During the session it counts down. This also works when the heat was started from the Peak's own button or another app.
- **Lights.** Off (stealth), or any colour from a colour wheel (drag, or turn the crown), as Solid, Pulse, Orbit or Disco. The colour shows on the idle Peak straight away and is used during the session. The watch remembers your last choice and applies it again when the Peak connects.
- **Peak details:** battery, chamber temperature, firmware, and a connection log for when something goes wrong.

## Install it on your watch

You need a Mac with Xcode, an Apple Watch on watchOS 10 or later, and an Apple ID.

1. Clone this repository and open `PeakControl.xcodeproj` in Xcode.
2. Select the **PeakControl** target, then **Signing & Capabilities**:
   - Pick your team (your Apple ID works).
   - Change the **Bundle Identifier** from `com.example.peakcontrol` to one of your own, for example `com.yourname.peakcontrol`.
3. Turn on Developer Mode on the watch (Settings → Privacy & Security → Developer Mode). Then choose your watch as the run destination and press Run.

With a free Apple ID the app stops opening after 7 days; run it from Xcode again to renew it. A paid Apple Developer membership makes it last a year.

If you change `project.yml`, regenerate the Xcode project with [XcodeGen](https://github.com/yonaskolb/XcodeGen): `xcodegen generate`.

## First connection

1. Close the Puffco app on your phone, so nothing else is connected to the Peak.
2. Wake the Peak, open Peak Control and tap **Find Peak**.
3. If it says **Waiting for blue**, hold the Peak's button about 7 seconds until it flashes blue. When the watch asks to pair, tap **Pair**.

After that the watch remembers the Peak and connects to it each time the app opens.

## How it works

The Peak Pro uses Puffco's "Lorax" protocol over Bluetooth LE:

- Commands go to characteristic `60133d5c…` and replies come back on `8dc5ec05…`, both in service `e276967f-ea8a-478a-a92e-d78f5dd15dd5`.
- The app asks for a 16-byte access seed. It answers with the first 16 bytes of SHA-256(key + seed), which unlocks the Peak.
- After that it reads and writes short "paths", for example `/p/app/htr/temp` (chamber temperature), `/u/app/hc/0/temp` (target), `/p/app/mc` (7 starts a heat, 8 stops it), `/u/app/ui/stlm` (lights off).
- Light colours are small CBOR "lamp" documents, sent in 80-byte pieces.

All of it is in [`Sources/PeakProtocol.swift`](Sources/PeakProtocol.swift). The Bluetooth steps, including the wait for pairing, are in [`Sources/PeakLink.swift`](Sources/PeakLink.swift).

## Tested

- The Peak code was used with a real Peak Pro (firmware 33) from an Apple Watch on watchOS 27. Connecting, pairing, setting the temperature, heating, stopping, lights off and the colour wheel all worked.
- This open-source build compiles the same files, without a video clip that played during sessions. It was built for the watch and the simulator, and its screens were checked in the simulator.
- The web page's protocol code is checked byte for byte against the Swift code (`web/test/check.mjs`). Its Bluetooth flow is checked against a pretend Peak (`web/test/fake-peak.mjs`). It has not yet been tried with a real Peak in a browser.

Debug builds have a demo mode for the simulator:

```bash
xcrun simctl spawn booted defaults write com.example.peakcontrol demo session
```

The values are `idle`, `heating` and `session`. Delete the setting to go back to Bluetooth.

## Credits

The unlock keys and the light format were first published by [PuffcoBLE](https://github.com/Fr0st3h/PuffcoBLE) by Fr0st3h (MIT licence). This project would not exist without that work.

## Licence

MIT. See [LICENSE](LICENSE).
