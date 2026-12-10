# YouTube uploads: developer notes

How Mool's YouTube integration works under the hood. For setting it up, see
[YOUTUBE_SETUP.md](../YOUTUBE_SETUP.md).

## How an upload runs

Turning on **Upload to YouTube** reveals the title, optional description and
visibility (Unlisted by default) once an account is connected. These choices
are captured when recording starts, including from the hotkey; the upload
begins only after the recording is finalized. The original `.mov` stays in the
recording folder. Mool shows progress and waits for YouTube processing and the
selected visibility before offering **Copy link**. Private results are labeled
as access-limited; a previous link is labeled with its recording title.

## Creating the project from the CLI

The CLI can create the project and enable the API, but the Desktop OAuth
client, consent configuration and account consent need the console and browser
([Google's Desktop client docs](https://support.google.com/cloud/answer/15549257)):

```sh
gcloud auth login
gcloud projects create YOUR_UNIQUE_PROJECT_ID --name=Mool
gcloud services enable youtube.googleapis.com --project=YOUR_UNIQUE_PROJECT_ID
```

Do not substitute `gcloud iam oauth-clients` or `gcloud iap oauth-clients`:
those manage different client types. Mool uses the native-app loopback flow with
PKCE, not application-default credentials from gcloud.

## Downloaded apps and personal builds

The downloadable DMGs ship without Google credentials. For automatic uploads,
users import their own project's Desktop OAuth JSON in Settings and connect.
While disconnected, **Change OAuth client…** replaces an imported client.

Personal builds can include your own Desktop client:

```sh
MOOL_YOUTUBE_OAUTH_JSON=/absolute/path/to/downloaded-desktop-client.json ./make.sh
```

`make.sh` automatically includes a local configuration, if present, saved at
`~/Library/Application Support/Mool/YouTubeOAuth.json`. The environment variable
overrides it. The DMG packaging command skips this step.

## Security

Desktop OAuth clients are public clients: their embedded client secret is not a
server secret. Mool protects the authorization code with PKCE. Refresh tokens
and resumable upload URLs are kept in the Mac's Keychain, never the bundle,
source code, diagnostics or UserDefaults. Keep the source JSON outside the repo.
Google sign-in opens in the system browser and the callback binds only to
`127.0.0.1` on a random port. **Disconnect** revokes the Google grant and removes
local credentials, pending-upload data and the saved link; it keeps local and
YouTube videos. If offline, retry or revoke under
[Google account connections](https://myaccount.google.com/connections).

Each user's own Google Cloud project controls its OAuth audience and publishing
status. The setup guide has users publish it (In production) without submitting
it for verification: Google then shows an unverified-app warning at sign-in and
caps the project at 100 accounts, but refresh tokens don't expire after a week.
An External project left in Testing issues refresh tokens that expire after
seven days, and reinstalling Mool does not extend that period.

**Unlisted uploads require a YouTube API audit.** For unverified API projects
created after July 28, 2020, YouTube restricts API uploads to private viewing.
OAuth consent verification and the YouTube API audit are separate. Mool detects
non-unlisted results and offers Studio/check-again, never a falsely ready link.
The audit requires Google's approval and cannot be completed by a CLI command.
Each user applies for their own project; Mool has no shared, audited project.

## Privacy and consent

Mool's policy, including the YouTube Terms of Service and Google Privacy Policy
links, is under **Privacy & terms** in Settings and at
<https://mool.qaishweidi.com/privacy/>. Disconnect revokes access and clears
local YouTube account, upload and saved-link data. Background checks detect
revoked grants; upload/link tracking has a 30-day retention period with periodic
cleanup while running and on next launch. Channel information refreshes daily
while online.

## Recovery and limitations

- Uploads use 8 MiB chunks and resumable sessions. Transient network/server
  failures retry three times with backoff; quota and permission errors remain
  actionable.
- **Pause** preserves the upload. After reopening Mool, choose **Resume upload**.
  Mool probes the existing session, including when the final response was lost,
  so it does not insert another video. Google may eventually expire the session;
  then check **YouTube Studio** for the video and use **Show file** to upload the
  local recording manually if needed. Mool never starts a new upload on its own,
  because the previous one may have completed. **Dismiss** removes the expired
  tracking.
- One upload can be pending at a time. Turn the upload toggle off to record
  locally while it runs. Reconnect to the original channel to resume a job.
- After 30 minutes of processing checks, use **Check again** to keep checking
  the same video. A processed unlisted video can still carry viewer-specific
  restrictions from YouTube; full-resolution playback may appear later.
- **Dismiss** forgets the pending job; it does not delete any local or YouTube
  video. **Quit** stops transfer/checking; resume after opening Mool again.
- Your channel limits and your project's YouTube API quota apply. Audience
  settings such as made-for-kids follow the channel defaults and can be reviewed
  in Studio; Mool does not infer them from the recording.

## Validation

`./test.sh` covers unlisted readiness, failure/private/public handling, resumable
offsets and final-response recovery, token refresh, destination validation, PKCE,
callback state validation, form encoding, and Desktop credential validation.

For a live check with an audited project's credentials: connect your channel,
record a short non-sensitive clip with upload selected, stop, wait for
**Unlisted link ready to share**, and open the copied link while signed out. Also
pause/resume an upload and verify that Studio contains only one video. Live
uploads are not exercised by the automated tests.

References: [native OAuth](https://developers.google.com/identity/protocols/oauth2/native-app),
[resumable uploads](https://developers.google.com/youtube/v3/guides/using_resumable_upload_protocol),
[upload restrictions](https://developers.google.com/youtube/v3/docs/videos/insert),
[quota and audits](https://developers.google.com/youtube/v3/guides/quota_and_compliance_audits).

## Keychain access across local app updates

Mool's YouTube Keychain operations run in the embedded
`com.hweidiqais.mool.keychain` XPC service. With a locally issued signing
certificate, macOS Keychain partitions use executable CDHashes even when the
app's designated signing requirement is stable, so rebuilding the main app used
to change the authorized partition on every update. The helper has a fixed
Info.plist and is signed separately, so ordinary Mool updates preserve its CDHash.

Both sides require the peer's bundle identifier and the same signing authority.
The helper also checks the caller's user ID and accepts only the `credentials`,
`client` and `upload` accounts under `com.hweidiqais.mool.youtube`. It never
accepts arbitrary Keychain services. No credentials are moved into preferences
or plain files, and no Keychain ACL is changed programmatically.

Existing users may get a one-time macOS Keychain prompt for **Mool YouTube
Login** / **MoolKeychainService**. Authorize it with **Always Allow** to keep
access. Changes to the helper itself, its compiler or its signing certificate can
require reauthorization; normal UI/recording changes should not. Run the bundled
app, not the bare SwiftPM executable, for YouTube.

`./make.sh` requires the configured signing identity and refuses ad-hoc fallback.
After building, run `python3 Tests/KeychainIntegration/run.py` to verify signed
Mool access and rejection of unsigned/wrong-identifier clients. This test uses
an invalid account and never accesses saved tokens.

The helper uses the macOS login keychain and its access controls. Its legacy
`kSecAttrAccessibleWhenUnlockedThisDeviceOnly` attribute does not provide the
Data Protection keychain's device-only accessibility guarantees. Migrating
stores requires a separate credentials migration and is not part of ordinary
app updates.
