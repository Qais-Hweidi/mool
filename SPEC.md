# Mool — minimal Loom alternative for macOS

Personal screen recorder. Menubar app, screen + camera bubble with replaceable
background, records locally at full quality, no account required for local
recording, no time limit. Optional unlisted YouTube upload uses Google sign-in;
see [YouTube setup](YOUTUBE_SETUP.md).

---

## 1. Decisions

| Area | Decision | Why |
|---|---|---|
| Stack | Native Swift 6 + SwiftUI/AppKit, SwiftPM, **no Xcode** | All frameworks present in CLT SDK 26.5. ~2 MB app, zero deps, direct access to SCK/Vision/VideoToolbox |
| Recording backend | `SCRecordingOutput` (macOS 15+) | SCK writes the file itself: A/V sync, muxing, mic, system audio all handled. ~40 LOC vs ~300 |
| Camera compositing | **Burn-in** — camera lives in an always-on-top `NSPanel`, SCK captures it as part of the display | One output file, WYSIWYG, no export step |
| Capture scope | Any display **or** single window, chosen in the system picker (`SCContentSharingPicker`, Meet/FaceTime-style thumbnails) | We take only the display/window ID from the picker and build the filter ourselves — bubble burn-in and `sourceRect` crop stay ours. Default with nothing picked: display under the mouse |
| Background engine | **macOS Video Effects** (Portrait / Background) when the user turns them on; own Vision segmentation (`VNGeneratePersonSegmentationRequest`) otherwise | Apple's matting is better and costs us nothing; the Vision path covers cameras that don't support it |
| Background modes | Custom image, blur, none | Image is the must-have; blur hides mask edge errors |
| Audio | Mic + system audio, mixed | Both from SCK — no loopback driver needed |
| Output | HEVC `.mov`; Native (default), 1080p, 1440p, or 4K; 30/60 fps (default 60) | Resolution caps preserve aspect ratio and never upscale |
| Destination | User-selected folder (default `~/Downloads`), reveal in Finder on stop | Saved in Settings |
| Optional sharing | Pre-recording YouTube unlisted upload toggle; keep local file, show progress, verify processing/privacy, return copyable link | Desktop OAuth + PKCE; resumable upload session and account tokens in Keychain; Google setup/audit required |
| Controls | Menubar popover, global hotkey, 3–2–1 countdown, draggable recording toolbar that follows the cursor between displays | Elapsed timer, pause/resume, stop, confirmed restart/delete; toolbar and confirmations excluded from capture |
| Launch at login | Optional toggle in the controls, backed by `SMAppService.mainApp` | Reads macOS status; offers System Settings when approval is needed |
| Bubble | Circular, draggable, S/M/L, snap to corners | |
| Extra mode | Camera-only: centered 16:9 preview; 720p, 1080p (default), or 4K; 30/60 fps (default 30) | Only combinations supported by the camera are selectable |

---

## 2. Verified API facts

Checked directly against `/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk`
(Swift 6.3.3, SDK 26.5) — not from memory.

**`SCRecordingOutputConfiguration`** exposes exactly:
`outputURL`, `videoCodecType`, `outputFileType`, `availableVideoCodecTypes`,
`availableOutputFileTypes`.
→ Codec + container are trivial to change. **There is no bitrate or quality
knob.** Apple chooses the bitrate. If that ever proves insufficient, the only
escape is rewriting this layer on `AVAssetWriter`.

**`SCStreamConfiguration`** provides:
- `capturesAudio` (macOS 13+) — system audio, no BlackHole/Loom driver
- `captureMicrophone` (macOS 15+) — **SCK captures the mic itself**
- `excludesCurrentProcessAudio` — prevents feedback from our own UI sounds
- `sourceRect`, `scalesToFit`, `width`/`height`, `minimumFrameInterval`, `showsCursor`

**`SCContentFilter`** initializers available:
- `init(display:excludingWindows:)` — full-screen mode, exclude our own chrome
- `init(display:includingWindows:)` — window mode, include target + bubble
- `init(desktopIndependentWindow:)` — audio source in camera-only mode

**`SCContentSharingPicker`** (macOS 14+) — the system Screens / Windows panel.
`didUpdateWith filter:` hands back an `SCContentFilter`; its `style` plus
`includedDisplays` / `includedWindows` (**macOS 15.2+**, hence the deployment
target) give us the ID we persist. `excludedWindowIDs` keeps our own chrome out
of the Windows tab. `SCScreenshotManager.captureImage` makes the popover thumbnail.

**Vision** ships `VNGeneratePersonSegmentationRequest` and
`VNGeneratePersonInstanceMaskRequest`.

**System background replacement** (macOS 15+, Control Center → Video Effects)
composites **out-of-process, before frames reach us**, and has **no API to set the image**.
Not used — but see Risk R4.

---

## 3. Hardware considerations

Use a supported macOS device with screen-recording, camera and microphone
permissions. Bluetooth headset microphones may switch to a lower-quality
hands-free profile; prefer a built-in or USB microphone for higher-quality audio.

---

## 4. Architecture

```
mool/
  Package.swift              // .macOS("15.2"), app + Keychain helper targets
  make.sh                    // swift build → .app bundle → codesign
  Resources/Info.plist
  Sources/Mool/
    MoolApp.swift            // NSStatusItem, popover, app lifecycle
    RecordingController.swift// state machine, orchestrates the rest
    ScreenRecorder.swift     // SCStream + SCRecordingOutput + filter building
    CameraRecorder.swift     // direct camera recording + SCK audio
    CameraMovieWriter.swift  // HEVC writer and optional audio mix
    ContentPicker.swift      // SCContentSharingPicker → display/window choice
    CameraEngine.swift       // AVCaptureSession → CVPixelBuffer stream
    Segmenter.swift          // Vision mask + CIBlendWithMask compositing
    BubbleWindow.swift       // NSPanel: circular, draggable, snapping, sizes
    RecordingToolbar.swift   // draggable controls and confirmations
    RecordingSession.swift   // paused segments joined without gaps
    RecordingBackend.swift   // capture interface shared by screen/camera
    Hotkey.swift             // Carbon RegisterEventHotKey
    Settings.swift           // UserDefaults: bg image path, size, mic, mode
    RecordingCountdown.swift // excluded countdown overlay
    RecordingQuality*.swift  // profiles, supported sizes and quality controls
    PopoverView.swift         // recording/settings controls
    ControlsAppearance.swift // shared control styles
    YouTubeAPI.swift          // metadata, resumable protocol and readiness
    YouTubeAuth.swift         // OAuth, loopback callback and Keychain client
    YouTubeUpload.swift       // durable upload lifecycle
    YouTubeView.swift         // upload settings and actions
    YouTubePolicy.swift       // consent and privacy text
    Diagnostics.swift        // local diagnostics
    LaunchAtLogin.swift      // login-item preference
    MenubarIcon.swift        // status icon
    main.swift               // entry point
  Sources/MoolKeychainProtocol/ // authenticated XPC interface
  Sources/MoolKeychainService/  // stable, separately signed login-keychain helper
  Tests/MoolTests/              // Swift Testing suites
```

### Pipeline

```
AVCaptureSession (screen bubble: 720p30; camera-only: selected profile)
   └─ CVPixelBuffer
        └─ Segmenter  ── Vision(.balanced) ─→ grayscale mask
        │                                        │
        └────────────── CIBlendWithMask(person, background, mask)
                              └─ circular crop → CALayer in BubbleWindow (NSPanel)
                                                        │
                                    ┌───────────────────┘  (on screen, always on top)
                                    ▼
SCStream ── SCContentFilter ── captures display INCLUDING bubble panel
   ├─ capturesAudio = true          (system audio)
   ├─ captureMicrophone = true      (mic)
   └─ SCRecordingOutput ─→ session folder ─→ chosen folder/Mool-YYYY-MM-DD-HHmmss.mov (HEVC)
```

### Content filters per mode

| Mode · source | Filter | sourceRect |
|---|---|---|
| Screen · display under cursor (default) or a picked display | `init(display:excludingApplications: [Mool], exceptingWindows: [bubble])` | full display |
| Screen · picked window | `init(display:includingWindows: [target, bubble])` — `display` = the one containing the window's centre | target window frame |
| Camera only | `CameraMovieWriter` writes processed camera frames; SCK captures optional audio only | n/a |

Persisted as `source` (`kind` + `id`) and `sourceLabel` in `UserDefaults`. Window
IDs survive a Mool relaunch as long as the window stays open; a closed window
resets the pick to the default.

The bubble panel is deliberately **not** excluded — that is the burn-in.

---

## 5. Known constraints & risks

**R1 — Mirroring is impossible as specified.** You asked for "mirror the preview,
save unmirrored." With burn-in, the preview *is* the recording — they cannot
differ. Loom can only do this because it composites separately.
→ **Default: unmirrored.** Text behind you reads correctly in the recording;
you see yourself non-mirrored, which feels slightly odd for ~a day. A `Mirror`
toggle will exist and will flip *both*. Revisit only if it bothers you enough to
justify the separate-track export path.

**R2 — Window mode geometry.** `sourceRect` is fixed at stream start. Moving or
resizing the target window mid-recording desyncs the crop. On resume, the crop is refreshed but output dimensions stay fixed for the take.
→ Observe the window frame via AX/`SCShareableContent` polling and call
`stream.updateConfiguration`, or simply lock the crop and note it in the UI.
Ship the locked version first. The bubble currently snaps to display corners, not window bounds; place it inside the selected window before recording. Automatic window-bound placement remains unimplemented.

**R3 — Camera-only resolution.** Camera-only uses a centered 640×360 pt rectangular
preview and writes the full 16:9 camera feed directly through `AVAssetWriter`,
independent of preview size or display density. Settings offer 720p, 1080p, and
4K at 30/60 fps where the camera supports that combination; defaults are 1080p/30.
The screen-mode bubble remains 720p/30, and its size and position are restored
when switching back. Camera startup failure blocks camera-only recording. Camera working files stay inside the recording session folder; mixing microphone and system audio still requires an export at stop.
Screen resolution and FPS are configured separately, defaulting to Native/60.
Quality choices persist and cannot change during a recording, including pauses.

**R4 — System Video Effects.** macOS Portrait / Background composite *before*
frames reach us. Stacking our Vision pass on top is visibly wrong — and pointless,
since Apple's matting is better and free.
→ Observe `isPortraitEffectActive` / `isBackgroundReplacementActive` (both KVO).
While either is on, Mool's own background is forced to `.none` and the popover
shows "Background by macOS Video Effects" instead of the picker; the picker comes
back when they're off. Effects are per-app and remembered by macOS. There is no
API to set the image or toggle them — only
`AVCaptureDevice.showSystemUserInterface(.videoEffects)` to open the panel, which
the "System…" / "Change…" buttons do.

**R5 — Presenter Overlay auto-activation.** A live camera session plus SCK causes
macOS to enable Presenter Overlay options automatically, with no documented opt
out. Reported to break `AVAssetWriter` with `-11800 / OSStatus -16364`.
→ `SCRecordingOutput` sidesteps the AVAssetWriter failure mode entirely. Verify
early at M1 that no overlay is baked into the output.

**R6 — Segmentation cost.** Budget 4–8 ms/frame at `.balanced`.
→ Create the `VNGeneratePersonSegmentationRequest` **once** and reuse it — it is
stateful across a frame sequence, and per-frame construction is the documented
cause of the lag people report. Run on a dedicated serial queue, use a Metal
-backed `CIContext`, and pre-scale the mask once rather than per-frame. Fall back
to `.fast` or 2:1 frame skipping if needed. Instrument with `os_signpost`
(no Instruments GUI without Xcode).

**R7 — No bitrate control.** See §2. Accepted for v1.

---

## 6. Build & permissions setup

`./test.sh` runs the Swift Testing suites for framing, recording sessions and controls, quality, destinations, and stubbed YouTube/OAuth behavior. The script supplies the Swift Testing search paths needed by CLT. Hardware capture and live Google flows require manual verification.

**One-time: stable signing identity** (avoids re-granting Screen Recording on
every rebuild — ad-hoc signatures change hash each build and TCC re-prompts):

> Keychain Access → Certificate Assistant → Create a Certificate…
> Name `MoolDev`, Identity Type *Self Signed Root*, Certificate Type *Code Signing*

`make.sh` signs the helper first, then the app with hardened runtime and camera/audio-input entitlements. It verifies the complete bundle without changing Keychain entries.

**Info.plist keys:**
- `NSCameraUsageDescription` — required, app crashes without it
- `NSMicrophoneUsageDescription` — required
- `LSUIElement = true` — menubar only, no Dock icon
- `CFBundleIdentifier` — must stay stable or TCC grants reset
- Screen Recording needs no key; macOS prompts automatically on first `SCStream`

**Global hotkey:** use Carbon `RegisterEventHotKey`. It still works on macOS 26
and needs **no Accessibility permission**, unlike
`NSEvent.addGlobalMonitorForEvents`.

**Excluding our own windows:** match `NSWindow.windowNumber` (a `CGWindowID`)
against `SCWindow.windowID`.

### Debugging

- `./make.sh logs` streams Mool's log. `./make.sh diag [minutes]` identifies
  the running build and includes Control Center's status-item decisions.
- Click **Copy Diagnostics** in the popover, or right-click the icon or camera bubble → **Copy Diagnostics**, to save app state
  and recent logs to the clipboard and `~/Library/Logs/Mool/`.
  `./make.sh snap` saves the same report without needing the icon.
- If the icon is missing, check **System Settings → Menu Bar → Allow in the
  Menu Bar → Mool**. `NSStatusItem.isVisible` and its proxy window's position
  do not prove that Control Center is displaying the icon.
- Control Center can incorrectly associate an app with another app's disabled
  menu-bar entry. Inspect its logs for `Moving host to blocked list` when the
  app's own entry is allowed. A matching report:
  https://github.com/steipete/CodexBar/issues/1945.
- Build/install commands reveal the app in Finder. Open it there (Command-Down)
  rather than launching its executable from a terminal. This avoids inheriting
  the terminal's menu bar visibility and recording-permission attribution.
- Reopening Mool from Finder/Spotlight opens a
  normal controls window, so controls remain accessible if the icon is hidden.
  Clicking the icon or camera bubble toggles the native popover anchored to the status button.
  Right-click → Controls… opens that same menu bar popover.
  Both controls close when you click outside Mool or switch to another app.
- Opening Mool from Finder or Spotlight shows the controls window immediately,
  including the first launch. Launch at login starts only the menu bar item,
  with controls closed and the camera off. **Hide Camera Bubble** hides the idle
  preview even if controls are reopened. Starting a screen recording follows the
  **Camera bubble** checkbox. Camera-only recording always opens its preview.
  YouTube state and Keychain access are deferred until controls are opened or
  recording with automatic upload is requested.
  The controls’ × and the window’s close button hide both controls and the bubble, stopping the camera without
  changing the saved camera setting. Opening controls again restores the preview.
  The × is disabled while preparing, recording, or saving.

---

## 7. Milestones

- **M0** — `Package.swift`, `make.sh`, Info.plist, self-signed cert, menubar icon + empty popover
- **M1** — Full-screen record → `~/Downloads`, HEVC/.mov/60fps, reveal in Finder. *Verify R5 here.*
- **M2** — Mic (default to built-in 48 kHz) + system audio, `excludesCurrentProcessAudio`
- **M3** — `BubbleWindow`: live camera, circular, draggable, S/M/L, corner snapping. Confirm burn-in appears in output
- **M4** — `Segmenter`: none / blur / custom image, picker + `UserDefaults` persistence. *Perf budget R6.*
- **M5** — Window mode: picker, `includingWindows:` + `sourceRect` crop, bubble constrained to window bounds (placement still pending; see R2)
- **M6** — Global hotkey, 3-2-1 countdown, camera-only mode, stop control in menubar

M1–M2 alone already beat Loom for your use case (no 5-min limit, retina, real
system audio). M4 is the reason this project exists.

---

## 8. Reference implementations

- [voom](https://github.com/aritropaul/voom) — closest prior art: Swift, SCK + AVFoundation, HEVC/VideoToolbox, draggable PiP, local-first, macOS 15+. No background replacement
- [better-shot](https://github.com/KartikLabhshetwar/better-shot) — native Swift, face cam bubble, NSPanel chrome patterns
- [Cap](https://github.com/CapSoftware/Cap) — Rust/Tauri, cross-platform, GPU pipeline. Read for ideas, don't copy the architecture (its complexity is the cross-platform tax)
- [beam](https://github.com/andrescala/beam) — Electron/FFmpeg, easiest to read, worst quality ceiling
- [LiveKit Swift SDK `BackgroundBlurVideoProcessor`](https://github.com/livekit/client-sdk-swift) — production real-time Vision segmentation; study its frame-throttling
- [Recording to disk with ScreenCaptureKit — Nonstrict](https://nonstrict.eu/blog/2023/recording-to-disk-with-screencapturekit/) — the AVAssetWriter fallback path, if R7 ever forces it

### Recording toolbar and pause/resume

Recording starts after a centered 3–2–1 countdown, shown for one second per number and hidden before capture begins. Restart repeats the countdown; resume does not. The draggable toolbar follows the cursor between displays, retaining its relative position and waiting for any mouse drag to finish before moving. It shows elapsed recorded time from 00:00 and freezes while paused. Pause closes a recording section; resume starts another section using the original source and audio choices. Stop joins sections with passthrough video/audio into one timestamp-named MOV, then optionally uploads it. Session files remain in a hidden folder inside the selected destination until saving succeeds, or until a confirmed Delete/Restart. Failed saves preserve the recorded sections for recovery. Restart and Delete confirmations stay inside the toolbar window, excluded from capture along with other Mool controls.

Automatic YouTube uploads run without reopening Mool’s controls. When processing finishes, the video opens in the browser. Upload errors may reopen the controls for attention.
