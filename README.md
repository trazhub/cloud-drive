# Cloud Drive

A small Windows tray app that mounts cloud storage as a real drive letter, tuned for speed.
It supports **Google Drive**, **Google Cloud Storage** buckets and **Cloudflare R2**.

**Website and docs:** https://trazhub.github.io/cloud-drive/
Every program can then use the drive like a normal disk: Explorer, video players, editors, games.

It is a friendly front end for [rclone](https://rclone.org) (the engine) and
[WinFsp](https://winfsp.dev) (the Windows file-system driver). The app picks rclone settings that
make files open quickly and stream well. It also handles sign-in, the tray icon, starting with
Windows and showing upload status.

- No installer, no admin rights for the app itself, one PowerShell script.
- Your credentials stay on your PC. The app talks only to your storage provider, through rclone.
- Free and open source ([MIT](LICENSE)).

## Requirements

- Windows 10 or 11 (uses the built-in Windows PowerShell 5.1)
- [rclone](https://rclone.org/downloads/) and [WinFsp](https://winfsp.dev/rel/). The app can install
  both for you with `winget`.

## Install

Open **PowerShell** (no admin needed) and run:

```powershell
irm https://raw.githubusercontent.com/trazhub/cloud-drive/main/install.ps1 | iex
```

This installs the app to `%LOCALAPPDATA%\CloudDrive` and installs rclone and WinFsp with winget if
they are missing (WinFsp shows one admin prompt). It also adds **Cloud Drive** to the Start Menu
and starts the app. Run the same command again to **update**: your settings, sign-in and cache
are kept. You can read [install.ps1](install.ps1) before you run it.

**Manual install:** download this repository (**Code, then Download ZIP**), unzip it anywhere and
double-click **`Cloud Drive.vbs`**. The app is portable: its settings, sign-in and cache live in a
`data\` folder next to it.

**Uninstall:** untick *Start with Windows*, exit the app from the tray, then delete
`%LOCALAPPDATA%\CloudDrive` (or your unzipped folder) and the Start Menu shortcut.

## First-time setup

1. **Required software:** click *Install missing*. This installs rclone and WinFsp with winget.
2. **Storage account:** pick your storage and connect it.
   - **Google Drive:** you need your own Google client ID (free, about 5 minutes), then click
     *Connect account* and sign in in the browser. rclone's built-in ID is shared by every rclone
     user: Google often refuses sign-ins with it ("This app has reached its sign-in rate limit",
     `Error 403: rate_limit_exceeded`) and throttles it so much that folder listings hang File
     Explorer, so the app no longer uses it. To make your own:
     1. Go to [console.cloud.google.com](https://console.cloud.google.com) and create a project.
     2. *APIs & Services, then Library:* enable the **Google Drive API**.
     3. *OAuth consent screen:* choose **External** and add your own Google account as a **test user**.
        Leaving the app in *Testing* is fine. Publishing it needs a home page and privacy policy.
        The only downside of Testing is that Google asks you to sign in again about every 7 days:
        click *Connect account* again when the drive stops working.
     4. *Credentials, then Create credentials, then OAuth client ID:* choose **Desktop app**.
     5. Paste the client ID and secret into the app, then click *Connect account*.
   - **Google Cloud Storage:** enter the bucket name and your own client ID (made the same way,
     with the Cloud Storage API enabled), then click *Connect account*.
   - **Cloudflare R2:** in the Cloudflare dashboard, open R2 and create a bucket. Then open
     *Manage R2 API Tokens* and create a token with *Object Read & Write* for that bucket.
     Paste the bucket name, your **Account ID**, the **Access Key ID** and the
     **Secret Access Key**, then click *Connect R2*.
3. **Drive settings:** choose a letter, a cache folder (an SSD is best) and a cache size, then click
   *Mount drive*.

Closing the window keeps the app running in the tray. To quit, right-click the tray icon and choose
**Exit**. Pending uploads are kept and finish the next time you mount.

## More than one drive

Each **profile** is an independent drive with its own account, letter, settings and cache.
`Cloud Drive R2.vbs` is an example: it runs the profile `r2` (folder `data-r2\`, drive `R:`)
next to the main drive. To make another one, copy a launcher, rename it and change the
`PROFILE = "..."` line. Use letters, digits, `-` and `_` only.

## Why it's fast

| Storage | How it reads |
|---|---|
| Google Drive with your own ID, or GCS | 4 parallel streams of 8 MB pieces, 128 MB read-ahead |
| Cloudflare R2 | 8 parallel streams of 8 MB pieces, 128 MB read-ahead (R2 has no rate limit) |

- **Small pieces:** a parallel stream returns nothing until its whole piece has arrived, so large
  pieces make every file open wait. With 64 MB pieces, the first 4 KB of a zip took 30 s.
  With 8 MB pieces it takes about 2 s.
- **Network-drive mode:** the drive appears under *Network locations* in This PC. This stops
  Windows Defender from holding every file open while it downloads and scans it, so opens drop
  from 3–16 s to under 1 s. Deleted files skip the Windows Recycle Bin, but they still go to the
  cloud's own trash (for example Google Drive trash).
- **Full local cache:** a file you have opened once reads from your disk at full speed after that.
- **Write-back:** saves finish instantly and upload in the background. The Status box shows
  pending uploads.
- **Modest read-ahead:** after a seek, a huge read-ahead keeps downloading the old position, so
  jumping around in videos stays responsive.

Real-world numbers on a 250 Mbps line with Google Drive and your own client ID: files open
instantly, the first data of a new file arrives in 1–3 s, and video streams at about 11–13 MB/s.
Google limits each file download, so more parallel streams don't help there. R2 and GCS can go
faster.

## Files

| Path | What it is |
|---|---|
| `CloudDrive.ps1` | The app |
| `Cloud Drive.vbs`, `Cloud Drive R2.vbs` | Launchers (start the app without a console window) |
| `data*\settings.json` | App settings, including the client secret and R2 keys |
| `data*\rclone.conf` | Sign-in tokens and keys |
| `data*\cache\` | Local file cache (default location) |
| `data*\mount.log`, `data*\connect.log` | Logs (*View log* in the app) |
| `bin\rclone.exe` | Optional: put an rclone.exe here to use it instead of the installed one |

**Keep the `data*` folders private.** They hold your sign-in tokens and keys in plain text, like
rclone's own config. They are listed in `.gitignore`, so they are never committed.

## Troubleshooting

- **"This app has reached its sign-in rate limit" / `Error 403: rate_limit_exceeded` when
  signing in:** the sign-in used rclone's shared client ID. Update Cloud Drive (run the install
  command again), create your own client ID (see above), paste it in and click *Connect account*.
- **Explorer hangs or "Quota exceeded" in the log:** you are on the shared Google client ID. Add
  your own client ID (see above) and click *Connect account*.
- **The drive stopped working after about a week:** your OAuth app is in Testing mode. Click
  *Connect account* to sign in again.
- **One file is always slow:** Google throttles some individual files. Check by downloading the
  file in the browser.
- **Drive letter in use:** pick another letter in *Drive settings*.
- **A leftover drive icon in This PC:** press F5 in Explorer, or sign out and back in.

## Contributing

Issues and pull requests are welcome. The whole app is `CloudDrive.ps1`: WinForms in Windows
PowerShell 5.1, no build step. Please keep it working on a stock Windows 10/11 install with no
extra modules. Before opening a PR, check that it still parses:

```powershell
$null = [System.Management.Automation.Language.Parser]::ParseFile("$PWD\CloudDrive.ps1", [ref]$null, [ref]$e); $e
```

## License

MIT. See [LICENSE](LICENSE). rclone and WinFsp are separate projects with their own licenses.
They are installed separately and not bundled.
