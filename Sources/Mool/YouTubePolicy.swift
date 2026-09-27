import Foundation

enum YouTubePolicy {
    static let version = "2026-09-10"
    static var hasConsent: Bool { UserDefaults.standard.string(forKey: "youtubePolicyConsent") == version }
    static func accept() { UserDefaults.standard.set(version, forKey: "youtubePolicyConsent") }

    static let text = """
    Mool is a macOS recorder. Project information and contact: [Mool repository](https://github.com/Qais-Hweidi/mool).

    **Recordings and local data**
    Mool records the screen, camera and audio sources you select, subject to macOS permissions. Recordings, app preferences and diagnostic logs remain on your Mac. Logs may contain capture settings, source names and recording paths. Mool does not automatically send recordings or logs to its developer and has no advertising or analytics service.

    **Optional YouTube uploads**
    Mool uses YouTube API Services. Google asks you to authorize uploads and read access. Mool uses this to identify your selected channel and check its uploads’ processing and visibility. Mool receives authorization tokens, your channel ID/name, upload-session information and uploaded-video IDs/status. It never receives your Google password.

    When you enable automatic upload before recording, Mool sends the completed recording, title, description and selected visibility directly from your Mac to Google. No Mool server handles it. Unlisted videos are viewable by anyone with the link; public videos are discoverable; private videos have access restrictions controlled by YouTube. You decide who receives a link.

    Refresh credentials and pending upload details are stored in macOS Keychain. Access tokens stay in memory. The most recent completed link and label are saved in local preferences with a 30-day retention period. Pending-upload tracking also expires after 30 days; cleanup runs periodically. Channel information is refreshed at least daily when connected and online. Mool periodically checks authorization while running and clears local YouTube data when Google reports the grant invalid. Expired data is cleaned when Mool next runs if the app was closed. Network failures are retried when possible.

    **Control and deletion**
    Turn off automatic upload to record locally. Pause stops a transfer; Dismiss removes its tracking. Disconnect revokes Google access and removes local account credentials, pending-upload data and the saved link. If offline, retry or revoke access in [Google account permissions](https://security.google.com/settings/security/permissions). Mool checks for external revocation when it next runs online and periodically while running.

    These actions keep your local recordings and uploaded YouTube videos. Delete local recordings in Finder and uploaded videos in YouTube Studio. Mool does not sell your Google user data or use it for advertising.

    **Terms**
    By using Mool’s YouTube integration, you agree to the [YouTube Terms of Service](https://www.youtube.com/t/terms). You are responsible for permissions to record and upload content and for choosing its visibility and audience settings. YouTube controls processing, quotas, restrictions and availability.

    Google processes sign-in and uploads under the [Google Privacy Policy](https://policies.google.com/privacy). Google pages opened in your browser may use cookies described there. Mool does not embed ads or a YouTube player. Material changes to these data practices require an updated policy and renewed consent.
    """
}
