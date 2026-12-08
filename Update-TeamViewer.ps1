<#
    Update TeamViewer (full client AND TeamViewer Host, EXE and MSI installs) - Datto RMM component
    - Runs on Windows PowerShell 5.1, no extra modules needed
    - Auto-detects install folder, edition (Host / Full), architecture (x86 / x64) and install type (EXE / MSI)
    - Update-only: does nothing if TeamViewer is not installed
    - Success is judged by the file version on disk, not only by the installer exit code

    Optional Datto component variables (they arrive as environment variables):
      InstallLocation  (String)  : force a specific folder, e.g. C:\Program Files\TeamViewer
      TVEdition        (String)  : Auto (default) | Full | Host
      ForceUpdate      (Boolean) : "true" = reinstall even if the version looks current
      NoInstallDir     (Boolean) : "true" = EXE installs only: run /S without /D=<folder>
      MsiZipUrl        (String)  : MSI installs only: your own link to TeamViewer_MSI64.zip / _MSI32.zip
      CustomConfigId   (String)  : MSI installs only: adds CUSTOMCONFIGID=<id> (custom Host module)
#>

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ---------------------------------------------------------------------------
# Download sources (tried in order until one works and has a valid TeamViewer signature)
# ---------------------------------------------------------------------------
$Installers = @{
    'Full' = @{
        'x64' = @('https://download.teamviewer.com/download/TeamViewer_Setup_x64.exe')
        'x86' = @('https://download.teamviewer.com/download/TeamViewer_Setup.exe')
    }
    'Host' = @{
        'x64' = @('https://download.teamviewer.com/download/TeamViewer_Host_Setup_x64.exe',
                  'https://download.teamviewer.com/download/version_15x/TeamViewer_Host_Setup_x64.exe')
        'x86' = @('https://download.teamviewer.com/download/TeamViewer_Host_Setup.exe',
                  'https://download.teamviewer.com/download/version_15x/TeamViewer_Host_Setup.exe')
    }
}

# MSI packages: the zip contains TeamViewer_Host.msi and TeamViewer_Full.msi. Override with $env:MsiZipUrl
$MsiZips = @{
    'x64' = @('https://download.teamviewer.com/download/version_15x/TeamViewer_MSI64.zip')
    'x86' = @('https://download.teamviewer.com/download/version_15x/TeamViewer_MSI32.zip')
}
if (-not [string]::IsNullOrWhiteSpace($env:MsiZipUrl)) {
    $MsiZips = @{ 'x64' = @($env:MsiZipUrl.Trim()); 'x86' = @($env:MsiZipUrl.Trim()) }
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Write-Log { param([string]$Message) Write-Host ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $Message) }

function Get-ExeArchitecture {
    param([string]$Path)
    $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
    try {
        $br = New-Object IO.BinaryReader($fs)
        [void]$fs.Seek(0x3C, 'Begin')
        $peOffset = $br.ReadInt32()
        [void]$fs.Seek($peOffset + 4, 'Begin')
        $machine = $br.ReadUInt16()
    }
    finally { $fs.Dispose() }
    switch ($machine) {
        0x014C  { 'x86'; break }
        0x8664  { 'x64'; break }
        0xAA64  { 'arm64'; break }
        default { 'unknown' }
    }
}

function Get-FileVer {
    param([string]$Path)
    $vi = (Get-Item -LiteralPath $Path).VersionInfo
    $v  = New-Object Version($vi.FileMajorPart, $vi.FileMinorPart, $vi.FileBuildPart, $vi.FilePrivatePart)
    if ($v.Major -eq 0 -and $v.Minor -eq 0) { return $null }
    $v
}

function ConvertTo-Ver4 {
    param([string]$Text)
    try { $v = [version]$Text } catch { return $null }
    New-Object Version($v.Major, $v.Minor, [Math]::Max($v.Build, 0), [Math]::Max($v.Revision, 0))
}

function Get-ExePathFromCommand {
    param([string]$Command)
    if ([string]::IsNullOrWhiteSpace($Command)) { return $null }
    $c = $Command.Trim()
    if     ($c -match '^"([^"]+\.exe)"') { $Matches[1] }
    elseif ($c -match '^(.+?\.exe)')     { $Matches[1] }
    else                                 { $null }
}

function Get-RegistryViews {
    foreach ($view in 'Registry64', 'Registry32') {
        try { [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine', $view) } catch { }
    }
}

function Get-UninstallEntries {
    foreach ($base in Get-RegistryViews) {
        $key = $base.OpenSubKey('SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall')
        if (-not $key) { continue }
        foreach ($name in $key.GetSubKeyNames()) {
            $sub = $key.OpenSubKey($name)
            if (-not $sub) { continue }
            [pscustomobject]@{
                DisplayName     = [string]$sub.GetValue('DisplayName')
                InstallLocation = [string]$sub.GetValue('InstallLocation')
                UninstallString = [string]$sub.GetValue('UninstallString')
            }
            $sub.Close()
        }
    }
}

function Find-TeamViewerDir {
    $candidates = New-Object 'System.Collections.Generic.List[object]'

    # 0. Manual override from a Datto variable
    if (-not [string]::IsNullOrWhiteSpace($env:InstallLocation)) {
        $candidates.Add([pscustomobject]@{ Source = 'InstallLocation variable'; Dir = $env:InstallLocation.Trim().Trim('"') })
    }

    # 1. Service image path
    $svc = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\TeamViewer' -ErrorAction SilentlyContinue
    if ($svc -and $svc.ImagePath) {
        $exe = Get-ExePathFromCommand $svc.ImagePath
        if ($exe) { $candidates.Add([pscustomobject]@{ Source = 'TeamViewer service'; Dir = (Split-Path $exe -Parent) }) }
    }

    # 2. TeamViewer registry keys (both registry views)
    foreach ($base in Get-RegistryViews) {
        $key = $base.OpenSubKey('SOFTWARE\TeamViewer')
        if (-not $key) { continue }
        $dir = $key.GetValue('InstallationDirectory')
        if ($dir) { $candidates.Add([pscustomobject]@{ Source = 'TeamViewer registry key'; Dir = [string]$dir }) }
        foreach ($sk in $key.GetSubKeyNames() | Where-Object { $_ -like 'Version*' }) {
            $dir = $key.OpenSubKey($sk).GetValue('InstallationDirectory')
            if ($dir) { $candidates.Add([pscustomobject]@{ Source = "TeamViewer registry key ($sk)"; Dir = [string]$dir }) }
        }
    }

    # 3. Uninstall entries (Full and Host)
    foreach ($e in Get-UninstallEntries | Where-Object { $_.DisplayName -like 'TeamViewer*' }) {
        if ($e.InstallLocation) { $candidates.Add([pscustomobject]@{ Source = 'Uninstall entry (InstallLocation)'; Dir = $e.InstallLocation }) }
        $exe = Get-ExePathFromCommand $e.UninstallString
        if ($exe) { $candidates.Add([pscustomobject]@{ Source = 'Uninstall entry (UninstallString)'; Dir = (Split-Path $exe -Parent) }) }
    }

    # 4. Well-known folders
    foreach ($root in @(${env:ProgramFiles(x86)}, $env:ProgramW6432, $env:ProgramFiles) | Where-Object { $_ } | Select-Object -Unique) {
        $candidates.Add([pscustomobject]@{ Source = 'Default folder'; Dir = (Join-Path $root 'TeamViewer') })
    }

    foreach ($c in $candidates) {
        $dir = $c.Dir.Trim().Trim('"').TrimEnd('\')
        if (Test-Path -LiteralPath (Join-Path $dir 'TeamViewer.exe')) {
            return [pscustomobject]@{ Source = $c.Source; Dir = $dir }
        }
    }
    $null
}

function Get-TeamViewerEdition {
    param([string]$ExePath)

    # Manual override
    $override = "$env:TVEdition".Trim()
    if ($override -in @('Full', 'Host')) { return [pscustomobject]@{ Edition = $override; Source = 'TVEdition variable' } }

    # 1. Uninstall entries
    $entries = @(Get-UninstallEntries | Where-Object { $_.DisplayName -like 'TeamViewer*' })
    $isHost  = @($entries | Where-Object { $_.DisplayName -like 'TeamViewer Host*' }).Count -gt 0
    $isFull  = @($entries | Where-Object { $_.DisplayName -notlike 'TeamViewer Host*' }).Count -gt 0
    if ($isHost -and -not $isFull) { return [pscustomobject]@{ Edition = 'Host'; Source = 'Uninstall entry' } }
    if ($isFull -and -not $isHost) { return [pscustomobject]@{ Edition = 'Full'; Source = 'Uninstall entry' } }
    if ($isHost -and $isFull) {
        throw 'Both a TeamViewer and a TeamViewer Host uninstall entry were found. Set the TVEdition variable to Full or Host.'
    }

    # 2. Fallback: file description of TeamViewer.exe
    $desc = (Get-Item -LiteralPath $ExePath).VersionInfo.FileDescription
    if ($desc -match 'Host')       { return [pscustomobject]@{ Edition = 'Host'; Source = "file description '$desc'" } }
    if ($desc -match 'TeamViewer') { return [pscustomobject]@{ Edition = 'Full'; Source = "file description '$desc'" } }

    throw 'Could not determine whether this is TeamViewer Host or the full client. Set the TVEdition variable to Full or Host.'
}

function Test-MsiInstall {
    foreach ($e in Get-UninstallEntries | Where-Object { $_.DisplayName -like 'TeamViewer*' }) {
        if ($e.UninstallString -match 'msiexec') { return $true }
    }
    foreach ($base in Get-RegistryViews) {
        $key = $base.OpenSubKey('SOFTWARE\TeamViewer')
        if ($key -and "$($key.GetValue('MsiInstallation'))" -eq '1') { return $true }
    }
    $false
}

function Write-InstallDiagnostics {
    Write-Log 'Diagnostics: TeamViewer Uninstall entries:'
    foreach ($e in Get-UninstallEntries | Where-Object { $_.DisplayName -like 'TeamViewer*' }) {
        Write-Log "  $($e.DisplayName) | $($e.UninstallString)"
    }
    foreach ($base in Get-RegistryViews) {
        $key = $base.OpenSubKey('SOFTWARE\TeamViewer')
        if ($key) { Write-Log "  Registry view $($base.View): MsiInstallation = '$($key.GetValue('MsiInstallation'))'" }
    }
}

function Stop-TeamViewer {
    Write-Log 'Stopping TeamViewer service and processes...'
    $svc = Get-Service -Name 'TeamViewer' -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -ne 'Stopped') { Stop-Service -Name 'TeamViewer' -Force -ErrorAction SilentlyContinue }
    foreach ($n in 'TeamViewer', 'TeamViewer_Desktop') {
        Get-Process -Name $n -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Seconds 3
}

function Get-VerifiedInstaller {
    param([string[]]$Urls, [string]$Folder)
    foreach ($u in $Urls) {
        $file = Join-Path $Folder (Split-Path $u -Leaf)
        try {
            Write-Log "Downloading $u"
            Invoke-WebRequest -Uri $u -OutFile $file -UseBasicParsing
            $sig = Get-AuthenticodeSignature -FilePath $file
            if ($sig.Status -eq 'Valid' -and $sig.SignerCertificate.Subject -match 'TeamViewer') {
                Write-Log "Installer signature OK: $($sig.SignerCertificate.Subject)"
                return $file
            }
            Write-Log "Signature check failed for $u (status: $($sig.Status)). Trying next source."
        }
        catch { Write-Log "Download failed for ${u}: $($_.Exception.Message)" }
    }
    throw 'No valid installer could be downloaded from any configured URL.'
}

function Get-MsiProperty {
    param([string]$Path, [string]$Property)
    try {
        $inst = New-Object -ComObject WindowsInstaller.Installer
        $db   = $inst.GetType().InvokeMember('OpenDatabase', 'InvokeMethod', $null, $inst, @($Path, 0))
        $view = $db.GetType().InvokeMember('OpenView', 'InvokeMethod', $null, $db, @("SELECT Value FROM Property WHERE Property='$Property'"))
        [void]$view.GetType().InvokeMember('Execute', 'InvokeMethod', $null, $view, $null)
        $rec  = $view.GetType().InvokeMember('Fetch', 'InvokeMethod', $null, $view, $null)
        $val  = if ($rec) { $rec.GetType().InvokeMember('StringData', 'GetProperty', $null, $rec, 1) } else { $null }
        [void]$view.GetType().InvokeMember('Close', 'InvokeMethod', $null, $view, $null)
        $val
    }
    catch { $null }
}

function Get-MsiFromZip {
    param([string[]]$Urls, [string]$Edition, [string]$Folder)
    $pattern = if ($Edition -eq 'Host') { '*Host.msi' } else { '*Full.msi' }
    foreach ($u in $Urls) {
        try {
            $zip  = Join-Path $Folder (Split-Path $u -Leaf)
            $dest = Join-Path $Folder 'msi'
            Write-Log "Downloading $u"
            Invoke-WebRequest -Uri $u -OutFile $zip -UseBasicParsing
            Expand-Archive -LiteralPath $zip -DestinationPath $dest -Force
            $msi = Get-ChildItem -LiteralPath $dest -Recurse -Filter $pattern | Select-Object -First 1
            if (-not $msi) { Write-Log "No file matching $pattern in the zip. Trying next source."; continue }
            $sig = Get-AuthenticodeSignature -FilePath $msi.FullName
            if ($sig.Status -eq 'Valid' -and $sig.SignerCertificate.Subject -match 'TeamViewer') {
                Write-Log "MSI found: $($msi.Name), signature OK: $($sig.SignerCertificate.Subject)"
                return $msi.FullName
            }
            Write-Log "Signature check failed for $($msi.Name) (status: $($sig.Status)). Trying next source."
        }
        catch { Write-Log "MSI download/extract failed for ${u}: $($_.Exception.Message)" }
    }
    throw 'No valid MSI could be obtained. Set the MsiZipUrl variable to a working link.'
}

# ---------------------------------------------------------------------------
# Main routine
# ---------------------------------------------------------------------------
function Invoke-TeamViewerUpdate {
    $work        = $null
    $stoppedByUs = $false
    $isMsi       = $false
    try {
        $found = Find-TeamViewerDir
        if (-not $found) {
            Write-Log 'TeamViewer.exe was not found. Nothing to update.'
            return 0
        }
        $installDir = $found.Dir
        $exePath    = Join-Path $installDir 'TeamViewer.exe'
        Write-Log "Detected install folder: $installDir (via $($found.Source))"

        $ed = Get-TeamViewerEdition -ExePath $exePath
        Write-Log "Detected edition: $($ed.Edition) (via $($ed.Source))"

        $oldVer = Get-FileVer $exePath
        $arch   = Get-ExeArchitecture $exePath
        Write-Log "Installed version: $oldVer, architecture: $arch"
        if ($arch -notin @('x86', 'x64')) {
            throw "Unsupported or unknown architecture '$arch'. No installer URL configured."
        }

        $isMsi = Test-MsiInstall
        Write-Log "Install type: $(if ($isMsi) { 'MSI' } else { 'EXE' })"
        Write-InstallDiagnostics

        $work = Join-Path $env:TEMP ('TeamViewerUpdate_' + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $work)

        if ($isMsi) {
            $setup  = Get-MsiFromZip -Urls $MsiZips[$arch] -Edition $ed.Edition -Folder $work
            $newVer = ConvertTo-Ver4 (Get-MsiProperty -Path $setup -Property 'ProductVersion')
        }
        else {
            $setup  = Get-VerifiedInstaller -Urls $Installers[$ed.Edition][$arch] -Folder $work
            $newVer = Get-FileVer $setup
        }
        Write-Log "Package version: $newVer"

        $force = ($env:ForceUpdate -eq 'true')
        if (-not $force -and $oldVer -and $newVer -and ($oldVer -ge $newVer)) {
            Write-Log 'TeamViewer is already up to date. Nothing to do.'
            return 0
        }
        if (-not $newVer) { Write-Log 'Could not read the package version. Installing anyway.' }

        $msiLog = Join-Path $work 'msi-install.log'
        if ($isMsi) {
            $installArgs = "/i `"$setup`" /qn /norestart /L*v `"$msiLog`""
            if (-not [string]::IsNullOrWhiteSpace($env:CustomConfigId)) {
                $installArgs += " CUSTOMCONFIGID=$($env:CustomConfigId.Trim())"
            }
            Write-Log "Running: msiexec.exe $installArgs"
            $p = Start-Process -FilePath 'msiexec.exe' -ArgumentList $installArgs -Wait -PassThru
        }
        else {
            Stop-TeamViewer
            $stoppedByUs = $true
            # /D must be the last switch and must not be quoted
            $installArgs = if ($env:NoInstallDir -eq 'true') { '/S' } else { "/S /D=$installDir" }
            Write-Log "Running: $setup $installArgs"
            $p = Start-Process -FilePath $setup -ArgumentList $installArgs -Wait -PassThru
        }
        $exit = $p.ExitCode
        Write-Log "Installer exit code: $exit"
        if ($isMsi -and $exit -in @(1641, 3010)) { Write-Log 'Installer asks for a reboot (not forced).' }

        # Judge success by the version on disk, not only by the exit code
        $okExit   = ($exit -in @(0, 1641, 3010))
        $waitSec  = if ($okExit) { 90 } else { 10 }
        $deadline = (Get-Date).AddSeconds($waitSec)
        do {
            Start-Sleep -Seconds 3
            $curVer  = if (Test-Path -LiteralPath $exePath) { Get-FileVer $exePath } else { $null }
            $changed = $curVer -and (($newVer -and $curVer -ge $newVer) -or (-not $newVer -and $curVer -ne $oldVer))
        } until ($changed -or (Get-Date) -gt $deadline)

        Write-Log "Version after install: $curVer"
        if (-not $changed) {
            if ($isMsi -and (Test-Path -LiteralPath $msiLog)) {
                Write-Log 'MSI log (error lines):'
                Select-String -Path $msiLog -Pattern 'Return value 3', 'Error \d{4}', 'CustomAction .* returned actual error' |
                    Select-Object -Last 10 | ForEach-Object { Write-Log "  $($_.Line.Trim())" }
            }
            throw "Installer exit code $exit and the installed version did not change (still $curVer)."
        }
        if (-not $okExit) { Write-Log "WARNING: installer exit code was $exit, but the version was updated." }

        Write-Log "Update completed: $oldVer -> $curVer"
        return 0
    }
    catch {
        Write-Log "ERROR: $($_.Exception.Message)"
        return 1
    }
    finally {
        $svc = Get-Service -Name 'TeamViewer' -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -ne 'Running' -and ($stoppedByUs -or $isMsi)) {
            Write-Log 'Restarting TeamViewer service...'
            Start-Service -Name 'TeamViewer' -ErrorAction SilentlyContinue
        }
        $svc = Get-Service -Name 'TeamViewer' -ErrorAction SilentlyContinue
        if ($svc) { Write-Log "TeamViewer service status: $($svc.Status)" }
        if ($work -and (Test-Path -LiteralPath $work)) {
            Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

$result = Invoke-TeamViewerUpdate
exit ([int]($result | Select-Object -Last 1))
