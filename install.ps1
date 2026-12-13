# Cloud Drive installer / updater.
#   irm https://raw.githubusercontent.com/trazhub/cloud-drive/main/install.ps1 | iex
#
# Installs the app to %LOCALAPPDATA%\CloudDrive (override with $env:CLOUDDRIVE_DIR),
# installs rclone and WinFsp with winget if they are missing, adds a Start Menu
# shortcut and starts the app. Running it again updates the app and keeps your
# settings, sign-in and cache (the data* folders are never touched).
& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    $repo = 'trazhub/cloud-drive'
    $dir  = if ($env:CLOUDDRIVE_DIR) { $env:CLOUDDRIVE_DIR } else { Join-Path $env:LOCALAPPDATA 'CloudDrive' }
    $update = Test-Path (Join-Path $dir 'CloudDrive.ps1')

    Write-Host ''
    Write-Host '  Cloud Drive' -ForegroundColor Cyan
    Write-Host "  $(if ($update) { 'Updating' } else { 'Installing' }) to $dir"
    Write-Host ''

    # 1. Download the latest version
    Write-Host '  [1/4] Downloading...'
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('clouddrive-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        $zip = Join-Path $tmp 'src.zip'
        Invoke-WebRequest "https://github.com/$repo/archive/refs/heads/main.zip" -OutFile $zip -UseBasicParsing
        Expand-Archive -Path $zip -DestinationPath $tmp -Force
        $src = Get-ChildItem $tmp -Directory | Select-Object -First 1
        if (-not $src -or -not (Test-Path (Join-Path $src.FullName 'CloudDrive.ps1'))) { throw 'The download did not contain CloudDrive.ps1.' }
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        # Copy only the app's files; data*, cache and logs stay as they are.
        Get-ChildItem $src.FullName -File | Copy-Item -Destination $dir -Force
        Get-ChildItem $dir -File | Unblock-File
    } finally {
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    # 2. rclone + WinFsp
    Write-Host '  [2/4] Checking rclone and WinFsp...'
    $hasRclone = [bool](Get-Command rclone.exe -ErrorAction SilentlyContinue)
    if (-not $hasRclone) {
        $pkg = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
        $hasRclone = (Test-Path $pkg) -and [bool](Get-ChildItem $pkg -Directory -Filter 'Rclone.Rclone*' -ErrorAction SilentlyContinue)
    }
    $hasWinFsp = (Test-Path "${env:ProgramFiles(x86)}\WinFsp\bin\winfsp-x64.dll") -or (Test-Path "$env:ProgramFiles\WinFsp\bin\winfsp-x64.dll")
    $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
    foreach ($d in @(@{ Ok = $hasRclone; Id = 'Rclone.Rclone'; Name = 'rclone' }, @{ Ok = $hasWinFsp; Id = 'WinFsp.WinFsp'; Name = 'WinFsp' })) {
        if ($d.Ok) { Write-Host "        $($d.Name): installed" -ForegroundColor DarkGreen; continue }
        if (-not $winget) { Write-Host "        $($d.Name): missing. Click 'Install missing' in the app, or install it by hand." -ForegroundColor Yellow; continue }
        Write-Host "        $($d.Name): installing with winget (approve the prompt if one appears)..."
        & winget install --id $d.Id -e --source winget --accept-source-agreements --accept-package-agreements | Out-Host
    }

    # 3. Start Menu shortcut
    Write-Host '  [3/4] Adding Start Menu shortcut...'
    $vbs = Join-Path $dir 'Cloud Drive.vbs'
    $lnk = Join-Path ([Environment]::GetFolderPath('Programs')) 'Cloud Drive.lnk'
    $sc = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk)
    $sc.TargetPath = Join-Path $env:SystemRoot 'System32\wscript.exe'
    $sc.Arguments = '"' + $vbs + '"'
    $sc.WorkingDirectory = $dir
    $sc.IconLocation = (Join-Path $env:SystemRoot 'System32\imageres.dll') + ',231'
    $sc.Description = 'Mount cloud storage as a Windows drive'
    $sc.Save()

    # 4. Start (or tell the user to restart a running copy)
    $running = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine -like "*$dir\CloudDrive.ps1*" }
    if ($running) {
        Write-Host '  [4/4] Cloud Drive is running: exit it from the tray and open it again to use the new version.' -ForegroundColor Yellow
    } elseif ($env:CLOUDDRIVE_NOLAUNCH) {
        Write-Host '  [4/4] Done (not started).'
    } else {
        Write-Host '  [4/4] Starting Cloud Drive...'
        Start-Process (Join-Path $env:SystemRoot 'System32\wscript.exe') -ArgumentList ('"' + $vbs + '"')
    }

    Write-Host ''
    Write-Host '  Done. Open it any time from the Start Menu: Cloud Drive' -ForegroundColor Green
    Write-Host ''
}
