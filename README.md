<img src="assets/icon.svg" width="64" height="64" alt="">

# Gaffer

A digital gaffer for small shoots. An iPhone app looks at your location, proposes a lighting
plan for the look you want, and then guides you live: it watches the camera's picture, tells you
out loud where to move each light, says when a light is in the right place, and sets the lights'
brightness and colour itself over Bluetooth.

**Status: early and not yet proven on real hardware.** The code builds, the tests pass, and the
whole loop runs against a simulated camera and simulated lights. It has not yet been run with
real Neewer lights, a real Blackmagic camera, or on a real phone. Expect rough edges there.

<p>
<img src="docs/screens/plan-sketch.png" width="200" alt="Lighting plan as a top-down sketch">
<img src="docs/screens/live-guide-measured.png" width="200" alt="Live guide telling you to move a light">
<img src="docs/screens/live-guide-locked.png" width="200" alt="Live guide: a light is set">
<img src="docs/screens/live-guide-balance.png" width="200" alt="Live guide changing a light's brightness">
</p>

## How it works

1. **Scout.** Photograph or film the location with the phone.
2. **Look.** Say what you want ("moody interview, warm key") or let it suggest looks.
3. **Plan.** The server sends the scout pictures and your list of lights to a vision model and
   returns a plan: a role, position and setting for each light, drawn as a top-down sketch.
4. **Live.** The app receives the camera's RTMP stream itself, turns on one light at a time,
   checks a frame every couple of seconds, and speaks one instruction at a time. Two good checks
   in a row lock the light. When every light is placed it balances their values on its own.

Which side of the face is lit is measured on the phone (face detection plus luminance), because
vision models are unreliable at telling camera-left from camera-right on softly lit faces. The
server treats that measurement as fact.

## What is in here

| Path | What |
|---|---|
| `docs/api.md` | The contract between the app and the server. Change it here first. |
| `server/` | The server: Node 26, TypeScript run directly, no dependencies. Talks to an Anthropic-compatible Messages API. |
| `ios/GafferKit/` | Swift package: Neewer Bluetooth protocol, API client, Blackmagic camera REST client, live guide engine, frame measurement, RTMP receiver with H.264 decode. |
| `ios/Gaffer/` | The SwiftUI app (iPhone, iOS 17 or later). |

## Supported gear

- **Lights:** Neewer Bluetooth lights (RGB panels and RGB COB lights are the focus). Protocol
  details come from the NeewerLite projects credited below. Newer "Infinity" lights need their
  MAC address typed in, because iOS hides it.
- **Camera:** written for the Blackmagic Cinema Camera 6K streaming RTMP to the phone. The
  phone's own camera works as a fallback picture source.

## Running the server

The server is meant to sit on a private network (it was written for a Tailscale tailnet) and
trusts the `Tailscale-User-Login` header that `tailscale serve` adds. Do not expose it to the
internet.

```sh
cd server
node --test test/*.test.ts        # tests; needs Node 26 and ffmpeg
GAFFER_LLM_API_KEY=... GAFFER_OWNER_LOGINS=you@example.com node src/main.ts
```

`server/deploy/install.sh` installs it as a systemd service and publishes it with
`tailscale serve`; its settings are described at the top of the script and in
`server/deploy/local.env.example`.

## Building the app

Open `ios/Gaffer.xcodeproj` in Xcode, pick your team for the Gaffer target, and run it on an
iPhone. To bake in your server's address, copy `ios/Config/Local.xcconfig.example` to
`ios/Config/Local.xcconfig`; otherwise type the address in the app's Settings. In the Simulator
the app runs in demo mode with simulated lights and a simulated camera.

```sh
cd ios/GafferKit
swift test                        # runs on macOS
```

The Xcode project is generated from `ios/project.yml` with XcodeGen.

## Credits

The Neewer light table and command layouts are adapted from
[NeewerLite](https://github.com/keefo/NeewerLite) and
[NeewerLite-Python](https://github.com/taburineagle/NeewerLite-Python), both MIT licensed. The
test photographs and the demo portrait are from Wikimedia Commons. Full notices and licences are
in `ios/THIRD_PARTY_NOTICES`.

No licence has been chosen for this project's own code yet.
