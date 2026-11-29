# Gaffer API contract (v1)

The iPhone app and the server are built against this file. Change it here first.

- Base URL: `https://gaffer.example.ts.net:8451` (tailnet only, `tailscale serve` → `127.0.0.1:4196`).
- Auth: no tokens. `tailscale serve` adds `Tailscale-User-Login`; the server answers `/v1/*` only to the owner login (configurable list) or to a loopback caller with no `X-Forwarded-For`.
- All bodies are JSON (`application/json`) except media upload. Field names are camelCase. Unknown fields are ignored; missing optional fields are omitted, not `null`.
- Errors: non-2xx with `{"error": {"code": "snake_case", "message": "human text"}}`. Codes: 400 `invalid_json` / `invalid_request`, 403 `forbidden`, 404 `not_found` / `unknown_session` / `unknown_media` / `unknown_light`, 405 `method_not_allowed`, 409 `no_media` / `no_plan` / `too_many_media` / `busy`, 413 `too_large`, 415 `unsupported_media` / `unsupported_media_type`, 422 `unreadable_media`, 500 `internal`, 502 `model_unavailable`, 504 `guide_timeout`.
- Plan and refine calls usually take about a minute, but the server allows itself up to 240 s (one retry included); clients wait at least 250 s. The server keeps results in the session, so a client that lost the response can `GET` the session. One model call per session at a time: a second plan, refine or guide while one is running gets 409 `busy`.

## Types

```
Light            { id, name, model, kind: "panel"|"cob"|"tube"|"other",
                   rgb: bool, gm: bool, cctMinK: int, cctMaxK: int }
                 # id = app-local stable UUID; name = the user's label ("Big panel"); model = e.g. "RGB660 PRO"

LightSetting     { lightId, power: bool, mode: "cct"|"hsi", brightness: 0..100,
                   cctK?: int, gm?: -50..50,            # mode "cct" (gm only if Light.gm)
                   hue?: 0..360, saturation?: 0..100 }  # mode "hsi" (only if Light.rgb)

Placement        { lightId, role: "key"|"fill"|"back"|"hair"|"background"|"practical"|"accent"|"unused",
                   position: string,      # instruction a person can follow: side, angle, distance, height, aim
                   modifier?: string,     # softbox, diffusion, bounce, flag, grid…
                   lookFor?: string,      # what the frame shows when THIS light alone is placed right
                                          # ("far cheek lit, near cheek in shadow, small triangle under the eye")
                   map?: { x: -1..1, y: -1..1, aimDeg: 0..360 },
                                          # top-down sketch: subject at (0,0), camera at (0,-1), +x = camera-right,
                                          # aimDeg = direction the light points, 0 = toward +y, clockwise
                   setting: LightSetting }

CameraSettings   { iso?: int, shutterAngle?: number, whiteBalanceK?: int, tint?: int, aperture?: string, nd?: string }

Plan             { id, createdAt, lookTitle, summary,
                   placements: Placement[],        # exactly one per Light in the request, in the order to set them
                                                   # (key first, then the lights judged against it; unused last)
                   steps: string[],                # ordered setup steps
                   camera?: CameraSettings, cameraNote?: string,
                   alternatives: { title, description }[],   # 2-3 other looks that suit this location
                   warnings: string[] }            # mixed colour temperature, windows, not enough output…

Refinement       { id, createdAt, assessment: string,
                   adjustments: LightSetting[],    # only lights that should change; complete settings, not deltas
                   physical: string[],             # moves a person must make ("raise the key 1 ft")
                   camera?: CameraSettings,
                   done: bool }                    # true when the frame matches the look

GuideTick        { status: "move"|"good"|"cant_tell",
                   say: string,                    # spoken aloud to someone holding a light stand: 12 words max,
                                                   # one action, in his terms ("Raise it a foot", "Good. Hold there.")
                   detail?: string,                # one sentence shown on screen: what the frame shows and why
                   adjustments: LightSetting[] }   # value changes the app applies at once; complete settings

FrameMeasure     { face: bool,                     # a face was found (the largest one is measured)
                   left?: 0..1, right?: 0..1,      # mean linear luminance of the camera-left / camera-right half of
                   top?: 0..1, bottom?: 0..1,      #   the face box, and of its upper / lower half. Image-left IS camera-left.
                   lightLeft?: 0..1, lightRight?: 0..1, lightTop?: 0..1, lightBottom?: 0..1,
                                                   # the same four numbers for (frame - baseline), floored at 0:
                                                   #   the solo'd light's own contribution. Only with a baseline.
                   clipped?: 0..1,                 # share of face pixels at or above 98 % signal
                   faceBox?: { x, y, w, h } }      # 0..1 of the frame, origin top-left

Media            { id, kind: "photo"|"video"|"frame", createdAt, frames: int }

Session          { id, createdAt, name?, look?, lights: Light[], media: Media[],
                   plan?: Plan, refinements: Refinement[] }
```

## Endpoints

| Method | Path | Body | Returns |
|---|---|---|---|
| GET | `/health` | | `{ ok: true, version }` (no auth) |
| POST | `/v1/sessions` | `{ name?, look?, lights: Light[] }` | `Session` (201) |
| GET | `/v1/sessions` | | `{ sessions: {id, createdAt, name?, look?}[] }` newest first, max 50 |
| GET | `/v1/sessions/{id}` | | `Session` |
| POST | `/v1/sessions/{id}/media?kind=photo\|video\|frame&source=phone\|camera` | raw bytes; `Content-Type` one of `image/jpeg`, `image/png`, `image/heic`, `video/mp4`, `video/quicktime` | `Media` (201) |
| GET | `/v1/sessions/{id}/media/{mediaId}` | | a JPEG (the photo, or the first extracted frame) |
| POST | `/v1/sessions/{id}/plan` | `{ look?, lights: Light[], notes? }` | `Plan` |
| POST | `/v1/sessions/{id}/guide` | `{ step: "position"\|"balance", lightId?, frameJpegBase64, baselineJpegBase64?, measured?: FrameMeasure, lightStates: LightSetting[], history?: {status, say}[], feedback? }` | `GuideTick` |
| POST | `/v1/sessions/{id}/refine` | `{ frameMediaId, lightStates: LightSetting[], camera?: CameraSettings, feedback? }` | `Refinement` |

Rules:

- Upload limits: photo/frame 25 MB, video 400 MB, enforced while streaming (413 `too_large`). A video is reduced to at most 8 evenly spaced frames; `kind=photo` media are the scout material, `kind=frame` media are what refine looks at.
- `POST plan` uses every `photo`/`video` in the session. With no `look` (neither in the body nor on the session) the server picks the look it recommends for the location and lists the others in `alternatives`; the app re-plans with an alternative's `title + description` as `look`. `lights` replaces the session's inventory. 409 `no_media` when the session has no scout media; a plan with an empty `lights` list is allowed (advice only).
- `POST refine` needs an existing plan (409 `no_plan`) and a `frame` media id from the same session (404 `unknown_media`). `lightStates` is what the lights are doing now; `feedback` is the user's words ("too flat", "warmer").
- Every `LightSetting` the server returns is clamped to the light's own limits: `cctK` inside `cctMinK..cctMaxK`, `mode: "hsi"` only when `rgb`, `gm` only when `gm`. A setting for an unknown `lightId` is dropped.

## Live guide

`POST guide` is the live loop: the app holds a live picture from the camera, and every few seconds sends the current frame and gets back one spoken instruction. It must answer fast (target under 5 s, hard limit 20 s then 504 `guide_timeout`), so it uses a faster model than plan/refine, sends one small frame, and stores nothing: ticks are not kept in the session and the frames are not saved.

- Needs an existing plan (409 `no_plan`). `frameJpegBase64` is a JPEG, long edge 768 px or less, at most 300 KB decoded (413 `too_large`); the same limits apply to `baselineJpegBase64`.
- `step: "position"` with `lightId` (required, must be a light in the plan, else 404 `unknown_light`): the app has turned every other light off and this one on at the plan's setting. The frame shows that light's contribution alone; `baselineJpegBase64`, when sent, is the same shot with it off. The server judges the frame against that placement's `position` and `lookFor` and answers which way to move the light. `good` means leave it there. `adjustments` may change only this light's values (for example dim it if it clips) and is usually empty; the server forces `power: true` on them, so the light being placed is never switched off.
- `step: "balance"`: every placed light is on (a placed light whose `lightStates` entry has `power: false` is named to the model as off). The app does not finish balance while a set light failed to switch on; it retries it and, if it never comes on, ends with a reason that names it. The server compares the frame to the look and returns value changes in `adjustments` for any lights; the app applies them without asking. `good` with no adjustments means the setup matches the look. `move` is allowed here when a value change cannot fix it.
- `history` is the last ticks of this step, oldest first, at most 6, so the server does not repeat itself or reverse an instruction it just gave. `feedback` is something the user said or typed ("I can't go any higher").
- `cant_tell` when the frame is unusable (subject missing, motion blur, someone walking through); `say` then says what is needed.
- The model's reply is clamped like every other `LightSetting`. One call per session at a time: a second concurrent `guide` gets 409 `busy`.

### Measured side (why `measured` exists)

Vision models misjudge camera-left versus camera-right on softly lit faces (measured on this server: a portrait and its mirror image got the same answer). So the app measures the frame on the phone and sends numbers, and the server treats them as fact:

- The lit side is `lightLeft` vs `lightRight` when present, else `left` vs `right`. It is conclusive when the brighter half is at least 1.25 times the other and at least 0.02. Otherwise the side is unknown and the model judges alone, as before.
- The intended side of a placement is the sign of `map.x` (negative = camera-left) when `|map.x| >= 0.2`; a placement without `map`, or nearer the lens axis than that, has no intended side.
- `step: "position"`, role `key` or `fill`, a conclusive `lightLeft`/`lightRight` side opposite to the intended side: the server answers by itself, without the model: `status: "move"`, `say` naming the side to bring the light to. It never returns `good` for that frame. When that request carries `feedback` (he answered back, for example "no room on that side"), the answer is still `move` but `say` names the way out: accept the light where it is with the app's "Looks good, next".
- Only the light's own contribution can force that answer. Without it (no baseline, or the app dropped it, see below) `left`/`right` include room light such as a window or a practical, so the server tells the model which half of the whole face is brighter, says that this does not show which side the light is on, and lets the model decide.
- In every other case with a conclusive side, the model is told the measured side and ratio as a fact it must not contradict, and a `good` from the model stands.
- The app sends `lightLeft`..`lightBottom` only when the baseline still matches the frame: the same face found in both (overlap of the boxes at least 0.5, when the baseline has a detectable face), the frame not darker than the baseline over the face (the summed decrease at most a quarter of the summed increase; a subject who moved or an exposure drop fails this), and, when those numbers would name a side, that side favoured at least 1.25 times more than the baseline already favours it (baseline halves below 0.003 count as 0.003). The last check is for an exposure rise: it brightens every pixel by the same factor, so frame minus baseline is the room's light scaled up, brighter on whichever side the room already lit, and it only brightens, so the first two checks pass it. A light added on the side the room already favours, and no more lopsided than the room, is withheld the same way: the model judges it and nothing is forced. The check compares the two halves only, so an exposure rise together with other changes can still get through, and a camera in auto exposure stays a risk. It takes a new baseline every time it starts or resumes on a light.
- The app follows one subject: the face that overlaps the previous tick's face box. With several faces and none of them clearly that subject (or, on the first tick, two faces of similar size), it sends no `measured` at all, so nothing is forced on the wrong person.
- `clipped` above 0.05 is passed to the model as a fact too, on position ticks (this light is too hot or too close) and on balance ticks (a light on the face is too hot).
- `measured` is optional. Without it, or with `face: false`, the server behaves as before.
