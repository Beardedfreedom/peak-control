# Peak Control for the web

A web page that controls a Puffco Peak Pro over Bluetooth, from a browser instead of an app:

- **Temperature dial** from 400° to 620°F. Drag it, scroll on it, use the arrow keys or the − and + buttons. A second after you stop, the target is saved on the Peak, so the Peak's own button heats to it too.
- **Session length** from 15 to 180 s, plus the four presets Terp, Daily, Cloud and Peak.
- **Heat** and **Stop**. While heating, the dial fills as the chamber warms. During the session it counts down.
- **Lights**: Off (stealth) or a colour from a full colour wheel, with Solid, Pulse, Orbit or Disco. It can keep glowing for 2 hours while idle. Your last choice is remembered in the browser and re-applied each time the Peak connects.
- **Demo mode** (the "Try the demo" link, or `?demo` on the address) with made-up readings, for trying the page without a Peak.

The page does the same steps as the Peak Control watch app, which was tested with a real Peak Pro. Nothing is sent to a server: the page talks to the Peak directly from the browser.

## Which browsers work

| Device | Works? |
| --- | --- |
| Mac, Windows, ChromeOS, Linux | Chrome or Edge |
| Android | Chrome |
| iPhone, iPad | Only inside a Bluetooth browser app such as Bluefy (Safari can't use Bluetooth) |
| Apple Watch | No |
| Firefox, Safari on Mac | No |

Browsers only allow Bluetooth on `https://` pages or on `localhost`.

## Run it on your computer

```bash
cd web && python3 -m http.server 8642 --bind 127.0.0.1
```

Then open <http://127.0.0.1:8642> in Chrome.

## First connection

1. Close Peak Control on the watch and the Puffco app on any phone, so nothing else is connected to the Peak.
2. On a Mac, the first time: System Settings → Privacy & Security → Bluetooth, and make sure Chrome is allowed.
3. Wake the Peak, then press **Find Peak** and pick it in Chrome's list.
4. If it says **Waiting for blue**, hold the Peak's button about 7 seconds until it flashes blue. If the Mac asks to pair, accept.
5. Once it says **Connected**, the readings fill in: battery, chamber temperature, the saved profile and the lights setting.

If the Peak isn't in Chrome's list, try **Show all devices**: that lists every nearby device, for a Peak that has been renamed.

The **Connection log** at the bottom shows each step. **Copy log** copies it if something goes wrong.

## What has been checked

- `node test/check.mjs`: 572 byte-for-byte checks of the page's protocol code against the watch app's Swift code. They cover the unlock answer for both keys, command packets, all four light patterns and their 80-byte pieces, colour-wheel RGB, every temperature from 400° to 620°F, and chamber readings.
- `node test/fake-peak.mjs`: 23 checks that run the page's Bluetooth code against a pretend Peak. They cover pairing refusals before the unlock, the older key, first readings, Heat (profile before start), the countdown, Stop, a colour sent to both the glow and the session colour, Lights off, a dropped link and Reconnect (which re-applies the lights choice), Disconnect and a cancelled device list.
- The page itself in demo mode, at desktop and phone widths.

**Not yet tried with a real Peak in a browser.** On hardware, the unknowns are how Chrome on a Mac handles the Peak's pairing request, and whether the Peak needs pairing again for the Mac after it has paired with the watch.

`test/vectors.json` was made from the watch app's code (`../Sources/PeakProtocol.swift`) by `test/make-vectors.swift`. The JSON file is kept, so the check runs without Swift.

## Files

| File | What it does |
| --- | --- |
| `index.html`, `style.css` | The page |
| `app.js` | The dial, buttons, colour wheel and drawing |
| `link.js` | Bluetooth: find, pair, unlock, then read and write, one command at a time (the same order as the watch app) |
| `protocol.js` | The Peak's byte format with no Bluetooth: packets, the unlock answer, light colour documents |
| `test/` | The checks above |

## Before hosting it

The page needs `https://` hosting, such as GitHub Pages or Cloudflare Pages. Anyone can read the unlock key in the page's code; PuffcoBLE published the same key before this project did.

## Credits

The unlock steps and light format come from [PuffcoBLE](https://github.com/Fr0st3h/PuffcoBLE) by Fr0st3h (MIT licence). Not made by or affiliated with Puffco.
