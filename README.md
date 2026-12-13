# This is being archived, never actually used it.
# Fladder Cleanup Script

A Windows PowerShell script that removes watched episodes from your local Fladder sync folder, freeing up disk space and keeping your downloads in sync with what you've actually watched. Supports multiple Fladder users on the same machine, with secure per-user credential storage via Windows Credential Manager.

## How it works

For each configured user, the script:

1. Authenticates to Jellyfin using a saved per-user access token (no admin API keys, no stored passwords)
2. Queries that user's played episodes from the Jellyfin server
3. Looks for matching folders under `Fladder\Synced\<userId>\...`
4. For any episode folder that holds a real video file (>50MB), removes the video, subtitle sidecars, and the `TrickPlay/`/`Chapters/` subdirectories — leaving the folder and its metadata (`data.json`, `overlay.json`, images) in place

Fladder handles this gracefully: the episode entry stays in its UI without playable content, and a re-sync restores the video. (We previously tested even full-folder deletion mid-session — Fladder simply listed the episode as available to re-sync. The new content-only approach is gentler still.)

## Authentication model

The script does **not** use Jellyfin admin API keys. Those are server-wide and equivalent to admin access — too much privilege for a cleanup tool.

Instead, each user logs in once with their normal Jellyfin username and password. Jellyfin returns an **access token scoped to that user's permissions**. The script stores only the token (in Windows Credential Manager, encrypted per Windows user account). The password is never written to disk.

If a token ever stops working (server restart, password change, manual revoke from Jellyfin Dashboard → Devices), refresh it with `-RefreshToken -UserName <name> -ServerName <server>`. For brand-new users or servers, use `-AddUser`. `-SetupCredential` is retained for legacy/scripted use but is no longer the recommended path.

## Setup

### 1. Place files in `C:\scripts\fladdersync\`

```
C:\scripts\fladdersync\
├── Invoke-FladderCleanup.ps1
├── fladder-cleanup.config.json          (your live config — gitignored)
├── fladder-cleanup.config.sample.json   (template; copy to live config)
├── README.md
└── LICENSE
```

### 2. Find each user's Jellyfin user ID

Easiest way: it's the top-level folder name under your Fladder sync root. For example, if you see:

```
C:\Fladder\Synced\1113b909fede44ad89c1fd974b0d51de\
```

then `1113b909fede44ad89c1fd974b0d51de` is that user's Jellyfin user ID. If multiple Fladder profiles have synced on this machine, you'll see multiple top-level GUID folders — one per user.

Alternative: in the Jellyfin web UI, go to your profile and check the URL — it contains `userId=...`.

### 3. Set up your config

Copy the sample to a live config:

```powershell
copy fladder-cleanup.config.sample.json fladder-cleanup.config.json
```

Open `fladder-cleanup.config.json` in any text editor. Top-level fields:

- `fladderSyncRoot` — usually `C:\\Fladder\\Synced` (note: double backslashes in JSON)
- `servers` — at least one entry. Each server has its own `jellyfinUrl`, optional `allowSelfSignedCert`, and a `users` list.

Optional:

- `logPath` — where to write the log file. Defaults to `cleanup.log` next to the script.
- `connectionTimeoutSec` — how long to wait for HTTP calls before failing. Default 15 seconds. Increase if your server is slow.
- `abortIfFladderRunning` — when true, abort real runs immediately if Fladder is detected running (instead of prompting).

The sample file has commented examples for both single-server and multi-server setups.

#### Multiple Jellyfin servers

If you sync from more than one Jellyfin server (e.g., a home server and a cabin server), list them as separate entries under `servers`. Each server has its own users:

```json
{
    "fladderSyncRoot": "C:\\Fladder\\Synced",
    "servers": [
        {
            "name": "home",
            "jellyfinUrl": "https://jellyfin.home.lan:8920",
            "allowSelfSignedCert": true,
            "users": [
                { "name": "matt", "userId": "...", "tagFilter": [] }
            ]
        },
        {
            "name": "cabin",
            "jellyfinUrl": "https://jellyfin.cabin.example.com",
            "users": [
                { "name": "matt", "userId": "...", "tagFilter": [] }
            ]
        }
    ]
}
```

The `name` field is a friendly identifier used in credential keys (`FladderCleanup:<user>@<server>`) and log prefixes (`[matt@home]`). It only needs to be unique within this config; it doesn't have to match anything on the server itself. User names need to be unique within a single server (across servers is fine — `matt@home` and `matt@cabin` are independent credentials).

#### Self-signed certificates

If your Jellyfin uses HTTPS with a self-signed certificate (or any cert that isn't trusted by Windows), you'll see TLS errors during setup. To allow these, set `"allowSelfSignedCert": true` on the relevant server entry.

This **disables all TLS certificate validation** for the script's run. Only enable it if you trust the network path between this machine and your Jellyfin server (e.g., a home LAN). On untrusted networks an attacker could intercept the authentication.

> **Multi-server caveat**: the .NET cert validation callback is process-wide, so if **any** targeted server has `allowSelfSignedCert: true`, validation is disabled for **all** HTTPS calls during this run — including to other targeted servers whose own setting is `false`. If you mix trusted and self-signed servers, run them in separate invocations with `-ServerName`.

If you have a real cert (Let's Encrypt, etc., perhaps via a reverse proxy), leave this `false`.

### 4. Allow script execution (one-time)

Open PowerShell as a regular user and run:

```powershell
Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned
```

This allows local scripts to run while still requiring downloaded scripts to be signed.

### 5. Save credentials for each user

This is the one-time interactive setup. The script prompts for each configured user's Jellyfin username and password, authenticates, and stores the resulting access token securely.

```powershell
cd C:\scripts\fladdersync
.\Invoke-FladderCleanup.ps1 -SetupCredential
```

Output:

```
Reached Jellyfin: My Jellyfin Server (Version 10.11.0)

Setting up credentials for 2 (server, user) pair(s) defined in config.

[1/2] matt@home (configured userId: 1113b909...)
  Enter Jellyfin username for 'matt@home': matt
  Enter Jellyfin password for 'matt@home': ********
  Authenticating to https://jellyfin.local:8920...
  Saved access token to Windows Credential Manager (FladderCleanup:matt@home).

[2/2] wife@home (configured userId: abc123...)
  ...
```

To set up just one (server, user) pair:

```powershell
.\Invoke-FladderCleanup.ps1 -SetupCredential -ServerName home -UserName matt
```

The script never asks for passwords during normal cleanup runs. Tokens persist across reboots until invalidated by Jellyfin.

### Adding more users or a new server (`-AddUser`)

Once your initial config and first credential are in place, the easiest way to add more users or servers is `-AddUser`:

```powershell
.\Invoke-FladderCleanup.ps1 -AddUser
```

You'll be prompted to choose between:

- **Add a user to an existing server** — pick from your configured servers, then enter the friendly user name and Jellyfin credentials.
- **Add a new server (with a first user)** — enter the new server's name, URL, and self-signed-cert preference, then the friendly user name and Jellyfin credentials.

The script:

1. Authenticates against Jellyfin (with up to two retries on bad password)
2. Saves the access token to Credential Manager (`FladderCleanup:<user>@<server>`)
3. Backs up the existing config to `fladder-cleanup.config.json.bak`
4. Writes the updated config and re-validates it (rolls back from the backup if validation fails)

If the friendly user name you enter already exists on the chosen server, you'll get a sub-menu to refresh that user's token instead, choose a different name, or cancel.

`-AddUser` is the recommended path for adding entries. The manual config-edit + `-SetupCredential` workflow still works but is more error-prone.

### Refreshing a token (`-RefreshToken`)

If a token stops working (server-side device revoke, password change, server reset), refresh it without touching the config:

```powershell
# Interactive picker — choose any configured user@server
.\Invoke-FladderCleanup.ps1 -RefreshToken

# Or target a specific entry directly
.\Invoke-FladderCleanup.ps1 -RefreshToken -ServerName home -UserName matt
```

`-RefreshToken` re-authenticates and overwrites the credential entry. It does not write to the config. If the authenticated user GUID no longer matches the one in your config, you'll be warned (this typically means the Jellyfin user account was recreated server-side; abort if you didn't expect it).

> Both `-UserName` and `-ServerName` must be supplied together, or neither (for the picker). Passing only one is an error.

## Usage

### Help

```powershell
.\Invoke-FladderCleanup.ps1 -Help
# or, equivalently:
Get-Help .\Invoke-FladderCleanup.ps1 -Detailed
```

### Always run dry-run first

```powershell
.\Invoke-FladderCleanup.ps1 -DryRun
```

The script processes every configured user and shows what it would delete, without actually deleting anything.

### Run for real

```powershell
.\Invoke-FladderCleanup.ps1
```

If Fladder is running, you'll be prompted to confirm before any deletion happens — see "Safety" below for details.

### Targeting a specific server or user

Filters can be combined or used independently:

```powershell
.\Invoke-FladderCleanup.ps1 -ServerName home                # all users on 'home'
.\Invoke-FladderCleanup.ps1 -UserName matt                  # all 'matt' across servers
.\Invoke-FladderCleanup.ps1 -ServerName home -UserName matt # exactly matt@home
.\Invoke-FladderCleanup.ps1 -DryRun -ServerName home        # any of the above with dry-run
```

### Verbose output

Add `-VerboseLog` to see DEBUG-level messages on the console:

```powershell
.\Invoke-FladderCleanup.ps1 -DryRun -VerboseLog
```

## What gets deleted

For each episode that meets all of the conditions below, the script removes the heavy content and leaves the folder shell + metadata in place. The kept files are small enough that the folder no longer trips the >50MB heuristic, so the same episode isn't re-picked on a later run.

Conditions:

1. **Folder name is a 32-character hex GUID** — Jellyfin item IDs follow this format
2. **Episode is marked played on the Jellyfin server** for that user
3. **Folder contains a video file** larger than 50MB — skips metadata-only stubs Fladder uses to track season episode lists
4. **If `tagFilter` is configured for the user** — the parent series must have at least one matching tag

Per matching episode, removed:

- Video file (`.mkv`, `.mp4`, `.avi`, `.m4v`, `.mov`, `.ts`, `.webm`) — usually the largest file
- Subtitle sidecars (`.srt`, `.vtt`, `.ass`, `.ssa`, `.sub`) — pointless without the video
- `TrickPlay/` subdirectory (scrubbing thumbnails)
- `Chapters/` subdirectory (chapter art)

Kept (so Fladder's UI doesn't glitch on a missing folder):

- The episode folder itself
- `data.json`, `overlay.json`
- Image files at the folder root (`primary.jpg`, `logo.jpg`, `backdrop-*.jpg`, etc.)
- Anything else the script doesn't explicitly target — it's conservative by default

## What does NOT get deleted

- Unwatched episodes
- Watched episodes that aren't actually downloaded (metadata stubs)
- The episode folder shell (`data.json`, `overlay.json`, images) for cleaned episodes — these are preserved so Fladder still shows the entry
- Series and season parent folders (small artwork/metadata only)
- Anything outside `<fladderSyncRoot>\<userId>\` — the script is scoped per user

## Pre-flight check

Before any cleanup work, the script makes a quick unauthenticated call to `<jellyfinUrl>/System/Info/Public` to verify the server is reachable. This catches misconfigured URLs, wrong protocols (http vs https), unreachable hosts, and certificate issues in seconds — instead of letting the script hang on the auth call later. If the pre-flight fails, you'll see a friendly error explaining the most likely cause.

## Credential management

Credentials are stored in Windows Credential Manager under names like:

```
FladderCleanup:matt@home
FladderCleanup:matt@cabin
FladderCleanup:wife@home
```

You can view, edit, or delete them via:

- **Control Panel** → **Credential Manager** → **Windows Credentials**, or
- Run `control /name Microsoft.CredentialManager`

Each credential is encrypted with the Windows user account's keys and is **not** accessible to other Windows users on the same machine.

To remove a saved credential, delete it from Credential Manager directly. To rotate a token, prefer `-RefreshToken -ServerName <server> -UserName <user>` over re-running `-SetupCredential`.

#### Comment loss on `-AddUser` writes

`-AddUser` writes the live config back to disk via `ConvertTo-Json`, which can't emit JSON comments. The standard managed-file header (three lines starting with `// Fladder Cleanup Configuration ...`) is always re-prepended, but any **inline comments** you've added below that header are stripped on each write. The previous file is preserved in `fladder-cleanup.config.json.bak` before every write. If you want to keep your own inline annotations in the live config, hand-edit it and skip `-AddUser` for adding entries.

## Safety

- Always run `-DryRun` first after changing config
- Fladder can be running during cleanup — the script removes only the video and its sidecars (plus `TrickPlay/` and `Chapters/`), leaving each episode's metadata in place. The episode entry stays visible in Fladder's UI; it may need to be re-synced before playback.
- If Fladder is detected running on a real run, the script warns and prompts before doing anything — press Enter (or type `N`) to abort, `y` to proceed. Dry-runs warn but don't prompt. Set `"abortIfFladderRunning": true` in config to skip the prompt and abort immediately whenever Fladder is running on a real run.
- The script never modifies anything on your Jellyfin server, only deletes local files
- Per-user scope: cleanup operates only on `<fladderSyncRoot>\<userId>\` for the authenticated user
- Detailed log file at `cleanup.log` records every action

## Future: auto-download

The script has a stub function `Add-FladderDownload` ready for extension. If you decide later you want it to also pull new unwatched episodes, the structure is in place. The cleanup half is independent and ships first.

## Troubleshooting

**"Cannot reach Jellyfin at ..."** — Pre-flight failed. The error message names the likely cause: protocol mismatch (http vs https), wrong port, DNS, or certificate issue. Common fixes:

- If you see "TLS/certificate validation failed" and your server uses a self-signed cert, set `"allowSelfSignedCert": true` in config.
- If you see "Protocol mismatch likely", check whether `jellyfinUrl` should be `http://` vs `https://` for the port you're using.
- If you see "Connection refused", verify the URL/port in a browser first.

**"Config file not found"** — Make sure `fladder-cleanup.config.json` is in the same directory as the script, or pass `-ConfigPath` explicitly.

**"No saved credential. Run: ..."** — You haven't set up that user's credential yet. Run with `-SetupCredential -UserName <name>`.

**"Token rejected (401)"** — The stored token is no longer valid. Possible causes: password changed, session revoked from Jellyfin Dashboard → Devices, or server reset its database. Refresh it with `-RefreshToken -UserName <user> -ServerName <server>`.

**"Authentication rejected (401): wrong username or password"** — The password you entered didn't match what Jellyfin has. Try logging into the Jellyfin web UI manually with the same credentials to confirm.

**"fladderSyncRoot path does not exist"** — Verify the path in config matches your actual Fladder download location.

**"No Fladder sync folder for this user at ..."** — That user hasn't synced anything yet to this machine. The script just skips them and continues.

**Nothing gets deleted on a fresh run** — Make sure you've actually marked episodes played in Jellyfin and that they have video files (not just metadata). Run with `-VerboseLog` to see what's being skipped and why.

## License

MIT — see `LICENSE`.
