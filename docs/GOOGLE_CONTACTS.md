# Google Contacts (optional)

With your own Google OAuth client built in, Relay can save numbers to Google
Contacts and use all your contacts for names and New Message suggestions.
Without one the app works normally and Settings says Google Contacts isn't set
up in this build.

## Create the OAuth client

In the [Google Cloud console](https://console.cloud.google.com/), in a project
you own:

1. APIs & Services → Library → **Google People API** → Enable.
2. Google Auth Platform → Branding: app name `Relay`, your email as support
   and developer contact. Leave the logo empty (a logo triggers brand
   verification).
3. Audience: user type **External**, then **Publish app**. In Testing mode
   refresh tokens expire after 7 days.
4. Data Access (optional): add `.../auth/contacts`, `openid`,
   `.../auth/userinfo.email`.
5. Clients → Create client → **Desktop app** → Create → **Download JSON**
   (the secret is shown in full only now).
6. Save it as `.secrets/google-oauth.json` in the repo root (gitignored).

## Build

`mac/scripts/build-app.sh` embeds `.secrets/google-oauth.json` if it exists
(other path: `RELAY_GOOGLE_OAUTH_FILE=...`). Dev builds never embed it; point a
dev run at a file with `RELAY_GOOGLE_OAUTH=/path/to/google-oauth.json`.

## Connect

Settings → Google Contacts → **Connect Google Contacts…**. On "Google hasn't
verified this app", click Advanced → Go to Relay (unsafe), and leave the
contacts box ticked. Tokens are kept in the Keychain; Sign Out revokes them.

| Error | Fix |
|---|---|
| `redirect_uri_mismatch` | The client must be a **Desktop app** client |
| `invalid_grant` after a week | App is still in Testing; publish it and reconnect |
| `org_internal` | Audience must be External |
