# Mool

A native macOS menu-bar recorder for screen and camera recordings, with optional
YouTube uploads.

- Screen or window capture with an optional draggable camera bubble.
- Configurable resolution and frame rate, microphone and system audio.
- A 3–2–1 countdown and floating controls for pause, resume, restart, and delete.
- Local HEVC recordings in a folder you choose.
- Optional YouTube uploads that open the finished video in your browser.

## Development

Requires macOS 15.2 or later and a Swift 6 toolchain. Install Apple's Command Line
Tools with `xcode-select --install` if needed.

```sh
./test.sh       # Run tests
./make.sh       # Build and sign build/Mool.app
```

The app build requires a code-signing identity named `MoolDev`, or an existing
identity selected with `MOOL_IDENTITY`. See the signing instructions in
[`make.sh`](make.sh). Keep the same signing identity for subsequent updates.

For YouTube configuration, see [YOUTUBE_SETUP.md](YOUTUBE_SETUP.md). OAuth
configuration and account credentials stay outside this repository.

## Project layout

- `Sources/Mool`: app, recording, controls, and YouTube integration.
- `Sources/MoolKeychainService` and `Sources/MoolKeychainProtocol`: authenticated
  Keychain helper and its interface.
- `Tests`: recording, upload, and Keychain integration checks.
- `Resources`: app metadata and icon.
- `website/dist`: static website, privacy policy, and terms.
- `SPEC.md`: design and implementation notes.

Local build output, recordings, deployment metadata, and review app binaries are
excluded from version control.
