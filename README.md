# Mool

Mool is a free macOS menu-bar recorder built by [Qais](https://qaishweidi.com).
Record locally without an account and optionally upload to your YouTube channel.

- Screen or window capture with an optional draggable camera bubble.
- Configurable resolution and frame rate, microphone and system audio.
- A 3–2–1 countdown and floating controls for pause, resume, restart, and delete.
- Local HEVC recordings in a folder you choose.
- Optional YouTube uploads with a shareable link when processing finishes.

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

## Mac downloads and updates

Run `./make.sh dmg` to create Apple silicon and Intel disk images in
`build/downloads/`. Each contains Mool and an Applications shortcut.
The DMGs omit local OAuth settings. The personal build and install commands
continue to use your configured Desktop client.

The default DMGs use the self-signed MoolDev certificate and can be shared
without a paid Apple membership. On first launch, macOS may block the app.
After attempting to open a trusted download, use **System Settings → Privacy &
Security → Open Anyway** if macOS offers it. Managed Macs may require an administrator.
Maintainers with a Developer ID Application certificate can optionally set
`MOOL_IDENTITY` and `MOOL_NOTARY_PROFILE` to sign and notarize the release.

For each release, bump the three-part version in `Resources/Info.plist`, build
both DMGs, and attach them to a public GitHub Release tagged `vX.Y.Z`. The
website lives in the `mool/` folder of the my-site repo: update its download
links, copy the DMGs into `mool/downloads/`, and deploy that folder. **Settings → Check for Updates…** queries the
latest public GitHub release on demand and offers the matching DMG for manual
installation. Private and draft releases are invisible to the app.

## Project layout

- `Sources/Mool`: app, recording, controls, and YouTube integration.
- `Sources/MoolKeychainService` and `Sources/MoolKeychainProtocol`: authenticated
  Keychain helper and its interface.
- `Tests`: recording, upload, and Keychain integration checks.
- `Resources`: app metadata and icon.
- `SPEC.md`: design and implementation notes.
- `docs/youtube-internals.md`: how YouTube uploads, sign-in and Keychain storage work.

Local build output, recordings, deployment metadata, and review app binaries are
excluded from version control.

## License

Mool is licensed under the [GNU Affero General Public License, version 3](LICENSE) (AGPL-3.0-only).
