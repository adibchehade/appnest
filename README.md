# AppNest

A card-style app installer for the Windows Package Manager. Pick a category, tick the apps you
want, and install, update or remove them in one click, without memorising package IDs.

- **Category cards** - hover a card (Browsers, Development, Media, Downloads...) to show its apps
- **Live status** on every app: installed, update available or not installed
- **Install / update / uninstall** the ticked apps, or update everything on the PC
- **Live log** of what winget is doing, and five colour themes (or Auto to follow Windows)
- **Windows tools**: restore point, allow PowerShell scripts, classic RDP warning, optional
  desktop shortcut that opens AppNest with admin rights and no UAC prompt

On Windows without a graphical framework (Server Core) it opens the original text menu instead:

```
  AppNest 1.0.0 - winget app manager
  ============================================================

    1. Install an app
    2. Update all apps
    3. Uninstall an app
    4. List apps and status
    5. Quit
```

## Run it

Open PowerShell and paste:

```powershell
irm https://adibchehade.github.io/appnest/t | iex
```

The launcher is a two-line script: it points at `apps/install.ps1` in this repository, which
AppNest downloads and runs. Nothing is installed until you pick an app from the menu.

### Read it before you run it

`irm ... | iex` executes whatever the URL returns, with your permissions. The script is short
and open source, so read it first:

```powershell
irm https://adibchehade.github.io/appnest/t                      # shows the launcher, runs nothing
irm https://raw.githubusercontent.com/adibchehade/appnest/main/apps/gui.ps1         # shows the card GUI
irm https://raw.githubusercontent.com/adibchehade/appnest/main/apps/install.ps1     # shows the text menu
```

You can also run it from a clone, no piping involved:

```powershell
git clone https://github.com/adibchehade/appnest appnest
powershell -ExecutionPolicy RemoteSigned -File .\appnest\apps\install.ps1
```

## What it does

- **Install an app** from a catalog of ~100 apps, grouped into 14 categories
- **Update all apps** with one `winget upgrade --all`
- **Uninstall an app** from the same catalog
- **Show status** for every app in the catalog: installed, not installed, or update available
- **Bootstraps winget** if the machine does not have it yet (including Windows Server and LTSC,
  where the App Installer package is not distributed through the Store)
- Uses **only the official `winget` source**, so a broken Microsoft Store source does not block
  anything

Most apps install through winget. A few are not in winget at all — those are downloaded from the
vendor or from a GitHub release, run, and then cleaned up. AppNest does not bundle, mirror or
re-host any installer.

## Requirements

- Windows 10 1809 or newer
- Windows PowerShell 5.1 or PowerShell 7+
- `winget` is installed automatically if missing

## Add an app

The catalog is [`apps/apps.json`](apps/apps.json) — one JSON object per app:

```json
{ "name": "VLC", "id": "VideoLAN.VLC", "category": "Media", "homepage": "https://www.videolan.org/vlc/" }
```

| Field            | Meaning                                                                       |
| ---------------- | ----------------------------------------------------------------------------- |
| `name`           | Shown in the menu                                                              |
| `category`       | Heading the app is listed under                                                |
| `id`             | The winget package ID                                                          |
| `ids`            | Several winget package IDs, all installed by one entry                         |
| `githubinstaller` | `owner/repo` to install from the latest GitHub release                        |
| `asset`          | Regex matching the release asset to download (needed with `githubinstaller`)   |
| `exe`            | The executable to run inside a downloaded `.zip`                               |
| `installer`      | A direct download URL                                                          |
| `mirrors`        | Alternative URLs to try if the first download fails                            |
| `args`           | Arguments passed to the installer                                              |
| `store`          | A Microsoft Store product ID                                                   |
| `web`            | A web app — opens the URL, nothing to install                                  |
| `detect`         | Text to match in the installed-app list, for apps outside winget               |
| `homepage`       | Vendor page, opened when an install fails                                      |

An entry needs at least one install source. Examples:

```json
{ "name": "Visual C++ 2015-2022 (x64 + x86)",
  "ids": ["Microsoft.VCRedist.2015+.x64", "Microsoft.VCRedist.2015+.x86"],
  "category": "Visual C++ Runtimes" }

{ "name": "RustDesk", "githubinstaller": "rustdesk/rustdesk",
  "asset": "^rustdesk-[\\d.]+-x86_64\\.exe$", "args": "--silent-install",
  "detect": "RustDesk", "category": "Remote Desktop" }

{ "name": "Epic Privacy Browser", "installer": "https://cdn.epicbrowser.com/winsetup/EpicSetup.exe",
  "args": "/silent /install", "detect": "Epic Privacy Browser", "category": "Browsers" }
```

To find a winget ID:

```powershell
winget search <name> --source winget
```

Push the change and the catalog updates by itself — `install.ps1` fetches `apps.json` from GitHub
at run time and caches nothing.

### A note on the catalog

Every winget ID in the catalog is checked against the live winget index, and every GitHub asset
pattern is checked against the real release assets. Two entries that upstream carried were dropped
because they could not work: a repository that no longer exists, and one whose release ships a
Python package rather than the Windows installer its pattern was looking for.

## How the one-liner works

```
irm https://adibchehade.github.io/appnest/t | iex
       |
       v
  GET /t/                     <- this repository, served by GitHub Pages
       |
       v
  irm <raw github url>/apps/install.ps1 | iex
       |
       v
  install.ps1                 <- the menu
       |
       v
  GET <raw github url>/apps/apps.json   <- the catalog
```

Files:

| Path                     | What it is                                                      |
| ------------------------ | --------------------------------------------------------------- |
| `t/index.html`           | The launcher served at `/t`. It is a script, not a page           |
| `apps/install.ps1`       | The installer and menu                                           |
| `apps/apps.json`         | The app catalog                                                  |
| `index.html`             | The landing page at the domain root                             |
| `test/smoke.ps1`         | Checks the catalog, detection and menu flows                    |

The site is published by GitHub Pages straight from the `main` branch, so
everything in the repository is served as it is.

## Use your own domain

1. Create a `CNAME` file in the repository root containing your domain, e.g. `myapp.dev`
2. Point the domain at GitHub Pages — for a `.dev` or apex domain:

   ```
   myapp.dev.       3600  IN  A     185.199.108.153
   myapp.dev.       3600  IN  A     185.199.109.153
   myapp.dev.       3600  IN  A     185.199.110.153
   myapp.dev.       3600  IN  A     185.199.111.153
   ```

   For a subdomain such as `apps.myapp.dev`, add a `CNAME` record pointing at
   `<owner>.github.io` instead.
3. In **Settings → Pages**, set the source to **Deploy from a branch**, branch
   `main`, folder `/ (root)`
4. Update the domain in `t/index.html`, `index.html` and this README

Because the site is served straight from the repository, a `CNAME` file in the
repository root is picked up automatically.

## License

MIT
