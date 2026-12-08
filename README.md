# Update-TeamViewer

A PowerShell script that updates an existing TeamViewer installation in place. It supports the **full client** and **TeamViewer Host**, for both **EXE** and **MSI** installs.
Works as a standalone script and with RMM platforms (tested with Datto RMM. See instructions below)

It runs on stock Windows PowerShell 5.1 and needs no extra modules.

## Features

- **Detects the install folder** from the TeamViewer service, registry keys, Uninstall entries and the default `Program Files` locations, so it works with `Program Files`, `Program Files (x86)` and custom paths.
- **Detects the edition** (Full or Host) from the Uninstall entries, with a fallback to the file description of `TeamViewer.exe`.
- **Detects the architecture** (x86 or x64) from the installed `TeamViewer.exe` and downloads the matching installer.
- **Detects the install type** (EXE or MSI). An MSI install is updated with the MSI package, because the EXE installer aborts with exit code 2 over an MSI install.
- **Verifies downloads.** The installer or MSI must have a valid Authenticode signature from TeamViewer.
- **Judges success by the file version on disk**, not only by the installer exit code.
- **Update only.** If TeamViewer isn't installed, it exits with code 0 and changes nothing.
- **Keeps the service running.** The `finally` block restarts the `TeamViewer` service if it was left stopped.

## Requirements

- Windows with PowerShell 5.1 or later
- Administrator rights (Datto RMM runs components as SYSTEM)
- Outbound HTTPS access to `download.teamviewer.com`

## RMM setup

1. Create a new component of type **Script** and set the language to **PowerShell**.
2. Paste the contents of `Update-TeamViewer.ps1` into the script field.
3. Optionally add the input variables below. RMM passes component variables to the script as environment variables.
4. Run the component as a job or add it to a schedule.

### Component variables

All variables are optional.

| Name | Type | Description |
|---|---|---|
| `InstallLocation` | String | Forces a specific install folder, for example `C:\Program Files\TeamViewer`. Normally not needed, because the folder is detected. |
| `TVEdition` | String | `Auto` (default), `Full` or `Host`. Overrides edition detection. |
| `ForceUpdate` | Boolean | `true` reinstalls even if the installed version looks current. |
| `NoInstallDir` | Boolean | EXE installs only. `true` runs the installer with `/S` and without `/D=<folder>`. Leave it at `false` unless the default update fails. Without `/D=` the installer picks its own folder, so check for a duplicate install afterwards. |
| `MsiZipUrl` | String | MSI installs only. Link to your own copy of `TeamViewer_MSI64.zip` or `TeamViewer_MSI32.zip`. Use it if the built-in link fails. |
| `CustomConfigId` | String | MSI installs only. Adds `CUSTOMCONFIGID=<id>` to the `msiexec` command, for custom Host modules. |

### Exit codes

| Code | Meaning |
|---|---|
| `0` | Success, already up to date, or TeamViewer isn't installed |
| `1` | The update failed. See the StdOut for details. |

## How it works

1. Finds `TeamViewer.exe` and reads its version and architecture.
2. Detects the edition and install type (EXE or MSI).
3. Downloads the matching package and verifies its signature.
   - **EXE:** `TeamViewer_Setup(_x64).exe` for Full, `TeamViewer_Host_Setup(_x64).exe` for Host.
   - **MSI:** downloads the MSI zip and uses `TeamViewer_Host.msi` or `TeamViewer_Full.msi`.
4. Compares the package version with the installed version. It skips the update if the installed version is the same or newer, unless `ForceUpdate` is `true`.
5. Installs silently.
   - **EXE:** stops the TeamViewer service and processes, then runs `<setup>.exe /S /D=<install folder>`.
   - **MSI:** runs `msiexec /i <msi> /qn /norestart /L*v <log>`.
6. Waits up to 90 seconds for the new version to appear on disk and checks that the service is running.

Example output:

```text
[11:33:48] Detected install folder: C:\Program Files\TeamViewer (via TeamViewer service)
[11:33:48] Detected edition: Host (via Uninstall entry)
[11:33:48] Installed version: 15.73.3.0, architecture: x64
[11:33:48] Install type: MSI
...
[11:35:10] Update completed: 15.73.3.0 -> 15.84.7.0
```

## Limitations and notes

- **MSI download link.** The built-in `TeamViewer_MSI64.zip` and `TeamViewer_MSI32.zip` links are not officially documented by TeamViewer and may stop working. TeamViewer provides the MSI package in the Management Console under **Design & Deploy**. If the built-in link fails, host that zip yourself and set `MsiZipUrl`.
- **Custom or branded Host modules.** The generic MSI may not carry your custom module's branding or settings. After the first update, confirm that the TeamViewer ID, account assignment, unattended access and branding are intact. If branding is lost, set `CustomConfigId`.
- **EXE fallback links.** The Host EXE fallback links use the `version_15x` path, which may go stale when TeamViewer moves to a newer major version.
- **Not supported:**
  - ARM64 machines. The script stops with an error.
  - TeamViewer QuickSupport. It has no install and no update mechanism, so the script ignores it and exits with code 0.
  - Fresh installs. The script only updates existing installs.
- **Test first.** Run the component on one machine of each type (Full EXE, Host EXE, Host MSI) before wider rollout. Afterwards, check Programs and Features for duplicate TeamViewer entries.

## Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| `Installer exit code: 2` on an EXE update | The Host was installed from an MSI. The script detects this and uses the MSI path. If it still fails, read the `Diagnostics` lines in the output. |
| `No valid MSI could be obtained` | The built-in MSI zip link failed. Set `MsiZipUrl` to your own copy. |
| `Could not determine whether this is TeamViewer Host or the full client` | Set `TVEdition` to `Full` or `Host`. |
| `Both a TeamViewer and a TeamViewer Host uninstall entry were found` | Set `TVEdition` to the edition you want to update. |
| `TeamViewer.exe was not found. Nothing to update.` | TeamViewer isn't installed, or the folder wasn't detected. Set `InstallLocation`. |
| Version didn't change and the MSI log shows an error | The last error lines from the MSI log are printed to StdOut. Check them. |

## Disclaimer

There might be a possibility that this scripts removes settings from the Host version, however from my own testing this has not been the case. 
This script is not affiliated with or endorsed by TeamViewer. It is provided as is, without warranty. Test it in your own environment before deploying it.
