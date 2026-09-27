# YouTube uploads

Mool can upload a completed screen or camera recording directly from the Mac to
the user's YouTube channel. Select **Upload to YouTube · Unlisted** before starting
(including when starting with the hotkey). Set a title, optional description and visibility before recording; Unlisted is the default. These choices are captured at start; upload
begins only after a successful recording has been finalized.

The original `.mov` remains in Downloads. Mool shows progress and waits for YouTube
processing and the selected visibility before offering **Copy link**. Private videos are labeled as access-limited. A previous
successful link is labeled separately with its recording title.

## One-time Google project setup

1. Create a project in [Google Cloud Console](https://console.cloud.google.com/projectcreate).
   No paid backend or Cloud billing account is needed for this integration.
2. Enable **YouTube Data API v3** for that project.
3. In **Google Auth Platform**, configure branding, audience, and contact details.
   Use External for users outside your own Workspace organization. During testing,
   add your Google account under test users.
4. Add these data access scopes:
   - `https://www.googleapis.com/auth/youtube.upload`: upload the recording.
   - `https://www.googleapis.com/auth/youtube.readonly`: identify the selected
     channel and verify processing and privacy before returning the link.
5. Under **Clients**, create a **Desktop app** OAuth client and download its JSON.
   A web client, API key, service account, or IAP OAuth client will not work.
6. In Mool, enable the upload toggle → **Set up YouTube…** → **Import OAuth JSON…**.
   Then click **Connect YouTube** and grant both permissions in your browser.

Google documents Desktop client creation in the
[Cloud Console](https://support.google.com/cloud/answer/15549257).
The CLI can create the project and enable the API, but the Desktop OAuth client,
consent configuration, and account consent require the console/browser:

```sh
gcloud auth login
gcloud projects create YOUR_UNIQUE_PROJECT_ID --name=Mool
gcloud services enable youtube.googleapis.com --project=YOUR_UNIQUE_PROJECT_ID
```

Do not substitute `gcloud iam oauth-clients` or `gcloud iap oauth-clients`:
those manage different client types. Mool uses the native-app loopback flow with
PKCE, not application-default credentials from gcloud.

## Distributing Mool

Bundle your app's Desktop OAuth client configuration at build time so users only
need **Connect YouTube**; each user does not need their own Cloud project:

```sh
MOOL_YOUTUBE_OAUTH_JSON=/absolute/path/to/downloaded-desktop-client.json ./make.sh
```

`make.sh` automatically includes a local configuration, if present, saved
at `~/Library/Application Support/Mool/YouTubeOAuth.json`. The environment variable
above overrides it. This file remains outside the repository. Ordinary app users
see **Connect YouTube**, with no JSON import or Google Cloud setup.

Desktop OAuth clients are public clients: their embedded client secret is not a
server secret. Mool protects the authorization code with PKCE. Personal refresh
tokens and resumable upload URLs are kept in the Mac's Keychain, never the bundle,
source code, diagnostics, or UserDefaults. Keep the source JSON outside the repo.
Google sign-in opens in the system browser and the callback binds only to
`127.0.0.1` on a random port. **Disconnect** revokes the Google grant and removes local credentials, pending-upload data and saved link; it keeps local and YouTube videos. If offline, retry or revoke under [Google account connections](https://myaccount.google.com/connections).

Before general distribution, complete applicable Google OAuth verification and
YouTube API compliance requirements. External OAuth apps in Testing can have
short-lived refresh tokens; reconnect if Google expires the grant.

**Unlisted uploads require a YouTube API audit.** For unverified API projects
created after July 28, 2020, YouTube restricts API uploads to private viewing.
OAuth consent verification and the YouTube API audit are separate. Mool detects
non-unlisted results and offers Studio/check-again, never a falsely ready link.
The audit requires Google's approval and cannot be completed by a CLI command.

Keep audit submissions, reviewer correspondence, account details and evidence
outside this repository.

## Privacy and consent

Users review Mool’s in-app privacy policy and YouTube terms before connecting or uploading. Disconnect revokes access and clears local YouTube account, upload and saved-link data. Background checks detect revoked grants; upload/link tracking has a 30-day retention period with periodic cleanup while running and on next launch. Channel information refreshes daily while online. Public policy URLs and OAuth branding remain pending.

## Recovery and limitations

- Uploads use 8 MiB chunks and resumable sessions. Transient network/server failures
  retry three times with backoff; quota and permission errors remain actionable.
- **Pause** preserves the upload. After reopening Mool, choose **Resume upload**.
  Mool probes the existing session, including when the final response was lost,
  so it does not insert another video. Google may eventually expire the session;
  in that case check Studio and use the retained local file.
- One upload can be pending at a time. Turn the upload toggle off to record locally
  while it runs. Reconnect to the original channel to resume an existing job.
- After 30 minutes of processing checks, use **Check again** to continue checking
  the same video. An unlisted processed video can still have viewer-specific
  restrictions imposed by YouTube; full-resolution playback may appear later.
- **Dismiss** forgets the pending job; it does not delete any local or YouTube video.
  **Quit** stops transfer/checking; resume after opening Mool again.
- The user's channel limits and the app project's shared API quota still apply.
  Audience settings such as made-for-kids follow YouTube's channel defaults and
  can be reviewed in Studio; Mool does not infer them from the recording.

## Validation

`./test.sh` covers unlisted readiness, failure/private/public handling, resumable
offsets and final-response recovery, token refresh, destination validation, PKCE,
callback state validation, form encoding, and Desktop credential validation.

For a live check after supplying an audited project's credentials: connect your
channel, record a short non-sensitive clip with upload selected, stop, wait for
**Unlisted link ready to share**, and open the copied link while signed out. Also
pause/resume an upload and verify that Studio contains only one video. Live uploads
are not exercised by the automated tests.

References: [native OAuth](https://developers.google.com/identity/protocols/oauth2/native-app),
[resumable uploads](https://developers.google.com/youtube/v3/guides/using_resumable_upload_protocol),
[upload restrictions](https://developers.google.com/youtube/v3/docs/videos/insert),
[quota and audits](https://developers.google.com/youtube/v3/guides/quota_and_compliance_audits).

## Keychain access across local app updates

Mool's YouTube Keychain operations run in the embedded `com.hweidiqais.mool.keychain`
XPC service. With a locally issued signing certificate, macOS Keychain partitions
use executable CDHashes even when the app's designated signing requirement is
stable. Rebuilding the main app used to change the authorized partition on every
update. The helper has a fixed Info.plist and is signed separately, so ordinary
Mool updates preserve its CDHash.

Both sides require the peer's bundle identifier and the same signing authority.
The helper also checks the caller's user ID and accepts only the `credentials`,
`client`, and `upload` accounts under `com.hweidiqais.mool.youtube`. It never
accepts arbitrary Keychain services. No credentials are moved into preferences
or plain files, and no Keychain ACL is changed programmatically.

Existing users may receive a one-time macOS Keychain prompt for **Mool YouTube
Login** / **MoolKeychainService**. Authorize it in the system dialog with **Always
Allow** to retain access. Changes to the helper itself, its compiler, or its
signing certificate can require reauthorization; normal UI/recording changes
should not. Run the bundled app, not the bare SwiftPM executable, for YouTube.

`./make.sh` requires the configured signing identity and refuses ad-hoc fallback.
After building, run `python3 Tests/KeychainIntegration/run.py` to verify signed
Mool access and rejection of unsigned/wrong-identifier clients. This test uses
an invalid account and never accesses saved tokens.
