# Releasing magnet-slime

A release is a GitHub release of <https://github.com/MocchiKon/magnet-slime> with an offline
Windows installer that installs the fork on any PC: one without SlimeVR, one with an old SlimeVR
of any age, or one with a newer one. Tracker firmware is released from the ESP firmware fork
(see [Firmware releases](#firmware-releases)).

## Versions and tags

- Tag `v<upstream version>-mag.<n>` on the `magnet-slime` commit to release: the upstream release
  the branch is based on, then the fork's release number on it. The first one is
  `v22.0.0-rc.6-mag.1`; after a rebase onto upstream `v22.0.0` the next is `v22.0.0-mag.1`.
- Releases are normal releases (not pre-releases) and the latest release: the app's update check
  looks for this tag scheme on `MocchiKon/magnet-slime`.
- The build takes the version from the tag on the built commit (the GUI's `vite.config.ts`, the
  server's `build.gradle.kts`), so the tag must exist before building, and the checkout must be
  clean or the version gets `-dirty`.

## Cutting a release

Needs Windows with Node.js, JDK 25, Visual Studio (Build Tools) 2022 or newer with "Desktop
development with C++" (includes CMake) and the submodules (`git submodule update --init
--recursive`). Downloads (pnpm, Electron, NSIS, the components) go to the `tools` folder next to
the checkout.

1. Commit everything on `magnet-slime`, then tag and do a dry run:

   ```powershell
   git tag -a v22.0.0-rc.6-mag.1 -m "magnet-slime v22.0.0-rc.6-mag.1"
   powershell -ExecutionPolicy Bypass -File tools\release.ps1
   ```

   It runs the checks (spotless, server tests, GUI lint; `-SkipChecks` skips them), builds
   everything and writes the assets to `build\release\<tag>\` and the release notes to
   `build\release\<tag>-release-notes.md`. Nothing leaves the PC.
2. Try `build\release\<tag>\magnet-slime-setup.exe` on a PC (or VM) you can spare, at least once
   per release: see [What is not tested automatically](#what-is-not-tested-automatically).
3. Publish, either way:
   - push the branch and the tag: `git push origin magnet-slime v22.0.0-rc.6-mag.1`. GitHub
     Actions (`.github/workflows/release.yml`) builds the same on `windows-latest` and creates the
     release. A run can also be started by hand (Actions, "magnet-slime release", with the tag;
     without "publish" it only keeps the assets as a workflow artifact for 7 days).
   - or locally, after pushing the tag: `tools\release.ps1 -SkipBuild -Publish` (gh logged in
     with `gh auth login`, or `GH_TOKEN` set). It refuses an existing release.

`tools\release.ps1` refuses to build a tag that is not on HEAD or a dirty checkout, unless
`-AllowUntagged` (dry runs only).

### Release assets

| Asset | What |
|---|---|
| `magnet-slime-setup.exe` | The offline installer (what users download) |
| `magnet-slime-win64.zip` | The app without installing: Electron app, server jar, bindings provider, Java runtime, licenses. Unzip and run `slimevr.exe`; no SteamVR driver, USB drivers or firewall rules |
| `slimevr.jar` | The server alone, as upstream attaches it |
| `OpenJDK25U-jre_x64_windows_hotspot_25.0.4_7.zip`, `slimevr-openvr-driver-win64.zip`, `vc_redist.x64.exe`, `slimevr-usb-drivers.zip` | Copies of the pinned components inside the installer, as published by their authors |
| `release-manifest.json` | Tag, commit, Electron version, every asset, every component (version, source URL, SHA-256) and every app file with its SHA-256 |
| `SHA256SUMS.txt` | SHA-256 of every asset |

The names are fixed, so `https://github.com/MocchiKon/magnet-slime/releases/latest/download/magnet-slime-setup.exe`
always points at the newest installer.

## How the release is built

1. `tools\release-app.ps1`: the bindings provider (`bindings-provider\`, CMake with the Visual
   Studio C++ tools; linked with the static C runtime, see below) into
   `bindings-provider\build\win-x64`, where `gui\electron\electron-builder.yml` expects it; then
   `tools\build-fork.ps1` (server jar, GUI, unpacked Electron app, as upstream's CI packages
   Windows); then the app folder `build\release\app\magnet-slime` = the unpacked app + `jre\`
   (the pinned Temurin JRE, where the app looks for Java first and where the official installer
   puts it) + `licenses\` (SlimeVR's original `LICENSE-MIT` and `LICENSE-APACHE`, which upstream's
   README requires to ship, `TRADEMARK.md`, the OpenVR license, `installer\NOTICE.txt`), the
   portable zip and `app-manifest.json`.
2. `installer\build-installer.ps1 -Version <tag without v>`: fetches NSIS and the components
   (checked by SHA-256), stages the payload (`build\release\installer\payload`: SteamVR driver,
   USB drivers, Visual C++ Redistributable, the installer's PowerShell steps, the list of
   installed files, the license text) and runs `makensis` on `installer\magnet-slime.nsi`.
3. `tools\release.ps1`: the two above, then the assets, manifest, checksums, notes and `gh
   release create`.

Upstream's workflows: `build.yml` no longer runs on `v*-mag.*` tags (it would draft a release
with upstream's assets) and `generate-update-manifest.yml` only runs in upstream's repository.

## The installer

`installer\magnet-slime.nsi`, an NSIS script ported from the official web installer
(<https://github.com/SlimeVR/SlimeVR-Installer>, branch `server-rewrite`, MIT License, Copyright
(c) 2021 SlimeVR; `installer\scripts\steamvr.ps1` and `steamcleanexternaldrivers.ps1` are its
scripts with small changes). Everything is inside the installer: it downloads nothing.

### What it installs

| | Where | As the official installer? |
|---|---|---|
| The app: Electron app, `slimevr.jar`, `SlimeVR-Bindings-Provider.exe`, firewall scripts, licenses | `C:\Program Files (x86)\SlimeVR Server` (or where SlimeVR already is) | Same folder |
| Java runtime (Temurin JRE 25) | `<install>\jre` | Same |
| SlimeVR SteamVR driver | `<SteamVR>\drivers\slimevr`, SteamVR found through Steam's registry entry and `libraryfolders.vdf` (any library) | Same; if SteamVR is not found the installer asks for the folder or goes on without the driver (the official one aborts) |
| Visual C++ Redistributable | system | Same, together with the driver |
| USB drivers CP210x, CH340 (on), CH9102x (off) | `pnputil` | Same defaults; off when replacing an installation |
| Firewall rules (UDP 6969, TCP 21110, TCP 8266, the bundled Java) | `firewall.bat` from the app, after `firewall_uninstall.bat` | Same |
| Uninstall entry | `HKLM\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\SlimeVR` | Same key; `DisplayName` "SlimeVR Server (magnet-slime, unofficial fork)", `DisplayVersion`, `MagnetSlimeVersion`, the fork's URLs |
| Shortcuts | Start menu folder `SlimeVR Server` and desktop, named "SlimeVR Server (magnet-slime)" | The official installer's `SlimeVR Server` shortcuts are removed (same program) |
| Folder permissions | Users may write to the install folder (`icacls`) | Same (so any local account can change the program files; kept for compatibility) |
| `install.log`, `uninstall.exe`, `steamvr.ps1`, `magnet-slime-files.txt` | install folder | `magnet-slime-files.txt` is new: the list of installed files |

It does not install the SlimeVR Feeder App: upstream dropped it with v20 (the bindings provider
in the app took over SteamVR input) and the official installer removes it, as this one does.

Same folder and uninstall key as upstream on purpose: the fork replaces SlimeVR instead of being
installed next to it. Two installations would share the SteamVR driver, the ports, the firewall
rule names and the settings folder anyway, and the official installer, run later, finds this
installation and offers to update it.

The installer shows the fork's name and URL and that it is not affiliated with SlimeVR B.V.
(first page, license page, finish page, file properties, Programs and Features), and uses NSIS's
default icons rather than SlimeVR's logo.

### Existing installations

First the installer looks for an installation: the uninstall key's `InstallLocation`, or
`InstallPath` (written with quotes by the official installer's first version in 2021), else the
default folder. A folder counts as SlimeVR when it has `magnet-slime-files.txt`, `SlimeVR.exe`,
`slimevr.jar`, `slimevr-ui.exe` or `run.bat`. An existing installation is always replaced in its
folder (no folder page).

Before anything changes:

- **SteamVR running**: the first page waits (Next is disabled) until SteamVR is closed; a silent
  install exits with code 14 unless `/NOSTEAMVRDRIVER`.
- **SlimeVR running** (the app, an old feeder or bindings provider, a Java server from the
  folder, or any process running `slimevr.jar` from it): the first page says it will be closed and
  asks on Next. Then `stop-processes.ps1` asks their windows to close, waits, and terminates
  what is left. If something cannot be stopped, the installer stops.
- **Newer SlimeVR** (file version of `SlimeVR.exe` above the version the release is based on):
  `%APPDATA%\dev.slimevr.SlimeVR` is copied to `%APPDATA%\dev.slimevr.SlimeVR-backup-<date>-<time>`
  (without the Electron cache and logs) before the older server can rewrite the settings.

Then the earlier installation's files are removed and the new ones written:

| Found | Removed | Kept |
|---|---|---|
| This fork | every file in its `magnet-slime-files.txt` (lines pointing outside the folder are ignored) | |
| Official Electron app (v22 and earlier Electron releases) | `jre`, `resources`, `locales`, `swiftshader`, `licenses`, the app's `.exe`, `.dll`, `.pak`, `.bin`, `.dat` files, licenses, firewall scripts, `steamvr.ps1`, `install.log`, `uninstall.exe`, `*.lck` | anything else in the folder |
| Official Tauri app | the same (`slimevr.exe`, `slimevr-ui.exe`, `WebView2Loader.dll`...) | |
| SlimeVR Feeder App (installations before v20) | unregistered from SteamVR (`--uninstall`) and deleted | |
| Oldest Java version (`run.bat`, `MagnetoLib.dll`, `driver\`) | the same, plus `driver\` after its registration as SteamVR external driver is removed | `vrconfig.yml`, `logs`, `Recordings`; `vrconfig.yml` is also copied to `%APPDATA%\dev.slimevr.SlimeVR` if no copy is there, where the server imports it when it has no newer settings |

If the old program files cannot be removed (still in use), the installer stops before writing
anything. As the official installer does on updates, it deletes the user interface caches
`%LOCALAPPDATA%\dev.slimevr.SlimeVR` (Tauri) and `%APPDATA%\dev.slimevr.SlimeVR\electron`. The
settings, tracker configuration and calibrations in `%APPDATA%\dev.slimevr.SlimeVR` stay.

SteamVR: SlimeVR drivers registered as "external drivers" in `%LOCALAPPDATA%\openvr\openvrpaths.vrpath`
(very old installations) are unregistered, the old driver folder in SteamVR is deleted and the
pinned driver copied. Without Steam the driver is skipped and the installer says so on the first
and last page; with Steam but no SteamVR it asks for the SteamVR folder (or skips). The rest is
installed in both cases; run the installer again after installing SteamVR.

Problems that do not stop the installation (no SteamVR, a driver that could not be copied, a
failed Visual C++ or USB driver installation, firewall rules) are listed on the last page and in
`install.log`. A failed fresh installation removes its folder (as the official installer); the
log is then in `%TEMP%\magnet-slime-install.log`.

### Silent installation

`magnet-slime-setup.exe /S` installs with the defaults, closing SlimeVR without asking.
`/NOSTEAMVRDRIVER`, `/NOUSBDRIVERS`, `/NOSHORTCUTS` turn components off, `/D=<folder>` (last)
sets the folder of a fresh installation. Exit codes: 0 done (also with problems, see
`install.log`), 2 aborted, 12 another installer running, 13 not 64-bit Windows 10 or newer,
14 SteamVR running.

### Uninstaller

`uninstall.exe` (Programs and Features, the start menu): closes SlimeVR, removes the SteamVR
driver and SlimeVR's trackers and driver settings from `steamvr.vrsettings` (as the official
uninstaller), the firewall rules, the shortcuts (also the official ones), the UI caches, every
file of `magnet-slime-files.txt`, and the uninstall key if it points at this folder. The folder
stays when it holds files that were not installed (`vrconfig.yml`, recordings...). Kept: the
settings folder, the USB drivers and the Visual C++ Redistributable.

To go back to official SlimeVR: uninstall magnet-slime (settings are kept), then run the official
installer from <https://slimevr.dev/download>. Running the official installer over magnet-slime
also works (it updates in place), but leaves this fork's name in Programs and Features.

### Differences from the official installer, and why

- Offline, with pinned components (`installer\components.json`), instead of downloading the
  latest of each at install time: a release installs exactly what was tested, and works without
  GitHub.
- Replaces installations of every age itself instead of relying on the user's choice of
  "Update"/"Repair", and keeps the user's files in the program folder.
- Missing SteamVR, a failed Visual C++ Redistributable or a failed USB driver no longer abort
  the whole installation.
- `SlimeVR-Bindings-Provider.exe` is linked with the static C runtime (upstream's needs the
  Visual C++ Redistributable, which the official installer only installs with the SteamVR driver).
- The Java runtime is in the app folder (and the portable zip) instead of a separate download.

## Testing

`installer\test-installer.ps1` builds a test variant of the installer (`TESTBUILD`: no
administrator rights, refuses folders outside its test root, "registry" in an ini file, user
folders, Steam, start menu and desktop inside the test root, firewall, USB drivers, Visual C++
and permissions only logged) and runs it silently against fake installations in
`build\release\installer-test\runs`: a fresh PC without Steam, the official v22 layout with an
old driver in SteamVR (in a second Steam library) and an external driver registration, the
oldest Java layout (registered with `InstallPath`), the Tauri layout with the Feeder App and a
running `slimevr.exe`, a newer SlimeVR (settings backup), a reinstall over this fork (including
file-list lines that point outside the folder), and SteamVR running. It checks every installed
file against the build's SHA-256, what is kept and removed, the SteamVR files, the registration,
the shortcuts and the uninstaller. It needs the app build of `tools\release-app.ps1`.

### What is not tested automatically

The real installer's system steps need a real or virtual Windows: elevation, the actual
registry key, `firewall.bat`, `pnputil`, `vc_redist.x64.exe`, `icacls`, Explorer starting the
app unelevated, the pages (texts, the running-process timer, the SteamVR folder dialog), and
SteamVR loading the copied driver. Try each release on a spare PC or a VM (Windows Sandbox needs
Windows Pro): fresh, over the official installer's SlimeVR, and over the previous magnet-slime.

## Pinned components

| Component | Version | Source |
|---|---|---|
| Eclipse Temurin JRE x64 | 25.0.4+7 | `adoptium/temurin25-binaries` release asset |
| SlimeVR OpenVR Driver | v7.0.0-rc.3 | `SlimeVR/SlimeVR-OpenVR-Driver` release asset (and its license files at that commit) |
| Visual C++ Redistributable x64 | 14.52.37029.0 | the versioned download `https://aka.ms/vc14/vc_redist.x64.exe` pointed to |
| USB drivers CP210x 10.1.10.103, CH341SER 3.4.2014.08, CH343SER 1.5.2021.8 | SlimeVR-Installer `f8dbfd2` | raw files of that commit |
| NSIS (build only) | 3.13 | SourceForge |

These are the versions the official installer used for v22.0.0-rc.6 (its `server-rewrite`
branch, commit "update for rc6"). Every file has its size and SHA-256 in
`installer\components.json`; downloads go to `<tools>\release-cache\<id>\` and are checked before
use, so a changed file at the source fails the build instead of shipping.

To update one (for example when rebasing onto a newer upstream release, check the official
installer's branch for the JRE and driver it pins):

1. In `installer\components.json`, change `version`, `url`, `size` and `sha256` (GitHub shows a
   release asset's SHA-256 as its digest; otherwise download it and run `Get-FileHash`). For the
   JRE also `javaRuntimeVersion` (the `JAVA_RUNTIME_VERSION` in the JRE's `release` file); for the
   Visual C++ Redistributable resolve `https://aka.ms/vc14/vc_redist.x64.exe` to its versioned URL
   (`curl -sI`); for the USB drivers use the raw URLs of a newer SlimeVR-Installer commit.
2. Update the table above and, for the JRE, the asset name in the assets table.
3. `tools\release.ps1` (dry run) and `installer\test-installer.ps1`.

A file can list `mirrors` (extra URLs tried in order), for example the copy attached to an earlier
magnet-slime release, if a source disappears.

## Firmware releases

The ESP firmware fork (<https://github.com/MocchiKon/magnet-slime-tracker-esp>, branch
`raw-magnetometer`) is released the same way: tag `v<upstream firmware version>-mag.<n>` (first:
`v0.7.4-mag.1`) and push it. Its workflow (`.github/workflows/actions.yml`, job `release`) builds
every board, checks that the firmware reports `<upstream version>-mag.<n>` and publishes a release
with upstream's asset names (`BOARD_SLIMEVR-firmware.bin`, `BOARD_SLIMEVR_V1_2-firmware.bin`,
`<env>-firmware.bin`, `SHA256SUMS.txt`), which this app's firmware update downloads.

Until the firmware has been tested on real hardware, these are **pre-releases**: the app skips
pre-releases when it offers firmware updates, so no tracker is offered untested firmware, while the
images stay downloadable for flashing by hand. Once it is tested:

- new tags as full releases: set the repository variable `FIRMWARE_FULL_RELEASE` to `true`
  (Settings, Secrets and variables, Actions, Variables) in the firmware repository;
- an existing tested pre-release: `gh release edit v0.7.4-mag.1 --prerelease=false --latest
  --repo MocchiKon/magnet-slime-tracker-esp`.

Details in that repository's README ("Releases and versions").
