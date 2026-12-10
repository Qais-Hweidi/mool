# Set up YouTube uploads

Mool uploads straight to your YouTube channel through your own Google Cloud
project. It's free and you only do it once. Recording and saving to your Mac
work without it.

> **Using an AI agent?** Give it this page and ask it to walk you through the
> steps. You'll still sign in to Google yourself.

## Steps

1. [Create a Google Cloud project](https://console.cloud.google.com/projectcreate).
   No billing account needed.
2. [Enable the YouTube Data API v3](https://console.cloud.google.com/apis/library/youtube.googleapis.com)
   for that project.
3. Open [Google Auth Platform](https://console.cloud.google.com/auth/overview)
   and click **Get started**. Enter an app name and your email, and choose
   **External** as the audience.
4. Under **Audience**, click **Publish app** and confirm, so the status shows
   **In production**. Don't leave it in Testing: Google signs you out of test
   projects every 7 days. You don't need to submit it for verification.
5. Under **Data Access**, click **Add or remove scopes** and add:
   - `https://www.googleapis.com/auth/youtube.upload`
   - `https://www.googleapis.com/auth/youtube.readonly`
6. Under **Clients**, create a client with application type **Desktop app**,
   then download its JSON file.
7. In Mool, open **Settings → Set up YouTube… → Import OAuth JSON…** and pick
   that file. Click **Connect YouTube**. Google warns that it hasn't verified
   the app, because it's your own project: click **Advanced → Go to (your app
   name)**, then allow both permissions.

## Good to know

- **Uploads are private at first.** Until Google audits your project, YouTube
  makes every upload Private, even if you pick Unlisted. That's fine for
  yourself. To share links with others,
  [apply for an audit](https://developers.google.com/youtube/v3/guides/quota_and_compliance_audits).
- **It's your own Google project.** You control it, and Google's limits for
  unverified projects (such as 100 connected accounts) only apply to you.
- **Only a Desktop app client works.** Web clients, API keys and service
  accounts don't.
- **Your recording stays on your Mac**, even if an upload fails. If an upload is
  interrupted, open Mool and click **Resume upload**.
- **Disconnect** in Settings removes Mool's access to your account. Your videos
  stay where they are.

Developer details: [docs/youtube-internals.md](docs/youtube-internals.md).
