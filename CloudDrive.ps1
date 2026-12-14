#requires -Version 5.1
<#
  Cloud Drive - mount Google Drive, a Google Cloud Storage bucket or Cloudflare R2
  as a real Windows drive letter, tuned for speed. Uses rclone (engine) + WinFsp (driver).
  Start it with "Cloud Drive.vbs" (no console window).
  MIT License - see LICENSE.
#>
param([switch]$AutoStart, [string]$DriveProfile = '')

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---------------------------------------------------------------- paths/state
# A profile is an independent drive (own settings, account, letter, cache).
# Default profile -> data\ ; profile "r2" -> data-r2\ (see "Cloud Drive R2.vbs").
$ProfileName  = ($DriveProfile -replace '[^A-Za-z0-9_-]', '').ToLower()
$AppDir       = $PSScriptRoot
$DataDir      = if ($ProfileName) { Join-Path $AppDir "data-$ProfileName" } else { Join-Path $AppDir 'data' }
$Launcher     = if ($ProfileName) { Join-Path $AppDir "Cloud Drive $ProfileName.vbs" } else { Join-Path $AppDir 'Cloud Drive.vbs' }
$AppTitle     = if ($ProfileName) { "Cloud Drive $($ProfileName.ToUpper())" } else { 'Cloud Drive' }
if (-not (Test-Path $DataDir)) { New-Item -ItemType Directory -Path $DataDir | Out-Null }
$SettingsPath = Join-Path $DataDir 'settings.json'
$RcloneConf   = Join-Path $DataDir 'rclone.conf'
$MountLog     = Join-Path $DataDir 'mount.log'
$ConnectLog   = Join-Path $DataDir 'connect.log'
$RemoteName   = 'clouddrive'
$RcPort       = if ($ProfileName) { 55721 + ((($ProfileName.ToCharArray() | ForEach-Object { [int]$_ }) | Measure-Object -Sum).Sum % 200) } else { 55720 }
$RcUser       = 'clouddrive'
$HelpUrl      = 'https://trazhub.github.io/cloud-drive/google-drive.html#create-your-client-id'
$R2HelpUrl    = 'https://developers.cloudflare.com/r2/api/tokens/'

$createdNew = $false
$script:Mutex = New-Object System.Threading.Mutex($true, "Local\CloudDriveMounter-$ProfileName", [ref]$createdNew)
if (-not $createdNew) {
    [System.Windows.Forms.MessageBox]::Show("$AppTitle is already running. Look for its icon in the system tray.", $AppTitle) | Out-Null
    return
}

$script:State        = 'stopped'   # stopped | starting | mounted | stopping
$script:MountProc    = $null
$script:ConnectProc  = $null
$script:ConnectKind  = ''
$script:InstallProc  = $null
$script:StartDeadline = $null
$script:StopDeadline  = $null
$script:ReallyExit   = $false
$script:Rclone       = $null
$script:LastStats    = $null

# ---------------------------------------------------------------- settings
function Read-AppSettings {
    $s = [ordered]@{
        Backend = 'drive'; Bucket = ''; ClientId = ''; ClientSecret = ''
        R2AccountId = ''; R2AccessKey = ''; R2SecretKey = ''
        ConnectedBackend = ''
        DriveLetter = 'G'; VolumeName = 'Google Drive'
        CacheDir = (Join-Path $DataDir 'cache'); CacheSizeGB = 50
        AutoMount = $true; RunAtStartup = $false
        RcPass = ''
    }
    if ($ProfileName -eq 'r2') { $s.Backend = 'r2'; $s.DriveLetter = 'R'; $s.VolumeName = 'Cloudflare R2' }
    if (Test-Path $SettingsPath) {
        try {
            $saved = Get-Content $SettingsPath -Raw | ConvertFrom-Json
            foreach ($p in $saved.PSObject.Properties) { if ($s.Contains($p.Name)) { $s[$p.Name] = $p.Value } }
        } catch {}
    }
    if (-not $s.RcPass) { $s.RcPass = [guid]::NewGuid().ToString('N') }
    return $s
}
function Save-AppSettings { $script:S | ConvertTo-Json | Set-Content -Path $SettingsPath -Encoding UTF8 }
$script:S = Read-AppSettings
Save-AppSettings

# ---------------------------------------------------------------- helpers
function Format-Bytes([double]$b) {
    if ($b -ge 1TB) { return '{0:N2} TB' -f ($b / 1TB) }
    if ($b -ge 1GB) { return '{0:N2} GB' -f ($b / 1GB) }
    if ($b -ge 1MB) { return '{0:N1} MB' -f ($b / 1MB) }
    if ($b -ge 1KB) { return '{0:N0} KB' -f ($b / 1KB) }
    return '{0:N0} B' -f $b
}

function Show-Error([string]$Msg) {
    [System.Windows.Forms.MessageBox]::Show($Msg, 'Cloud Drive', 'OK', 'Warning') | Out-Null
}

function Get-LogTail([string]$Path, [int]$Lines = 8) {
    if (Test-Path $Path) { return ((Get-Content $Path -Tail $Lines -ErrorAction SilentlyContinue) -join "`r`n") }
    return '(no log)'
}

function ConvertTo-ArgString([string[]]$List) {
    ($List | ForEach-Object {
        if ($_ -eq '') { '""' }
        elseif ($_ -match '[\s"]') { '"' + (($_ -replace '"', '\"') -replace '(\\+)$', '$1$1') + '"' }
        else { $_ }
    }) -join ' '
}

function Start-HiddenProcess([string]$Exe, [string[]]$ArgList) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = ConvertTo-ArgString $ArgList
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = $DataDir
    return [System.Diagnostics.Process]::Start($psi)
}

function Find-Rclone {
    $candidates = @(
        (Join-Path $AppDir 'bin\rclone.exe'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links\rclone.exe')
    )
    foreach ($c in $candidates) { if (Test-Path $c) { return $c } }
    $cmd = Get-Command rclone.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    $pkgRoot = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
    if (Test-Path $pkgRoot) {
        $f = Get-ChildItem $pkgRoot -Directory -Filter 'Rclone.Rclone*' -ErrorAction SilentlyContinue |
             Get-ChildItem -Recurse -Filter rclone.exe -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($f) { return $f.FullName }
    }
    return $null
}

function Test-WinFsp {
    foreach ($p in @("${env:ProgramFiles(x86)}\WinFsp\bin\winfsp-x64.dll", "$env:ProgramFiles\WinFsp\bin\winfsp-x64.dll")) {
        if (Test-Path $p) { return $true }
    }
    return $false
}

function Test-RemoteConfigured {
    return ((Test-Path $RcloneConf) -and
            (Select-String -Path $RcloneConf -Pattern "^\[$RemoteName\]" -Quiet) -and
            ($script:S.ConnectedBackend -eq $script:S.Backend))
}

# The client ID the current sign-in was actually made with (from rclone.conf).
# A client ID typed into settings only takes effect after "Connect account".
function Get-ConnectedClientId {
    if (-not (Test-Path $RcloneConf)) { return '' }
    $m = Select-String -Path $RcloneConf -Pattern '^client_id\s*=\s*(\S+)' | Select-Object -First 1
    if ($m) { return $m.Matches[0].Groups[1].Value }
    return ''
}

function Invoke-Rc([string]$Cmd) {
    $auth = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("${RcUser}:$($script:S.RcPass)"))
    Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$RcPort/$Cmd" -Headers @{ Authorization = "Basic $auth" } `
        -ContentType 'application/json' -Body '{}' -TimeoutSec 2
}

function Get-FreeLetters {
    $used = [System.IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1).ToUpper() }
    68..90 | ForEach-Object { [string][char]$_ } | Where-Object { ($used -notcontains $_) -or ($_ -eq $script:S.DriveLetter) }
}

function New-CloudIcon([System.Drawing.Color]$Color) {
    $bmp = New-Object System.Drawing.Bitmap 32, 32
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $b = New-Object System.Drawing.SolidBrush $Color
    $g.FillEllipse($b, 2, 13, 14, 14)
    $g.FillEllipse($b, 8, 5, 17, 17)
    $g.FillEllipse($b, 16, 11, 14, 14)
    $g.FillRectangle($b, 9, 18, 14, 9)
    $g.Dispose()
    return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}
$IconOn  = New-CloudIcon ([System.Drawing.Color]::FromArgb(26, 115, 232))
$IconOff = New-CloudIcon ([System.Drawing.Color]::FromArgb(140, 140, 140))

function Set-RunAtStartup([bool]$On) {
    $lnk = Join-Path ([Environment]::GetFolderPath('Startup')) "$AppTitle.lnk"
    if ($On) {
        $sh = New-Object -ComObject WScript.Shell
        $sc = $sh.CreateShortcut($lnk)
        $sc.TargetPath = Join-Path $env:SystemRoot 'System32\wscript.exe'
        $sc.Arguments = '"' + $Launcher + '" /autostart'
        $sc.WorkingDirectory = $AppDir
        $sc.Save()
    } elseif (Test-Path $lnk) {
        Remove-Item $lnk -Force
    }
}

# ---------------------------------------------------------------- mount args
# Tuned for home broadband (100+ Mbps): full VFS cache (local-SSD speed for anything
# already cached, instant saves with background upload), parallel chunked
# reads, large read-ahead and long-lived directory cache.
function Get-MountArgs {
    $S = $script:S
    $remote = if ($S.Backend -eq 'drive') { "${RemoteName}:" } else { "${RemoteName}:$($S.Bucket)" }
    $a = @(
        'mount', $remote, "$($S.DriveLetter):",
        # Network-drive mode: Windows Defender no longer holds every file open
        # until it has scanned (downloaded) it, and Explorer copes better with a
        # slow drive. Measured: file opens went from 3-16 s to under 1 s.
        '--network-mode',
        '--config', $RcloneConf,
        '--volname', $S.VolumeName,
        '--cache-dir', $S.CacheDir,
        '--vfs-cache-mode', 'full',
        '--vfs-cache-max-size', "$($S.CacheSizeGB)G",
        '--vfs-cache-max-age', '8760h',
        '--vfs-cache-min-free-space', '10G',
        '--vfs-write-back', '5s',
        '--buffer-size', '32M',
        '--vfs-fast-fingerprint',
        '--attr-timeout', '10s',
        '--transfers', '4',
        '--checkers', '16',
        '--rc', '--rc-addr', "127.0.0.1:$RcPort", '--rc-user', $RcUser, '--rc-pass', $S.RcPass,
        '--log-file', $MountLog, '--log-level', 'NOTICE'
    )
    # Reading strategy. rclone's shared Google client ID is rate limited by
    # Google (403 rateLimitExceeded): parallel chunk streams make it worse, so
    # without an own client ID read with ONE growing stream (few API requests)
    # and a small read-ahead so seeking in videos responds fast. With an own
    # client ID (or GCS) use parallel streams for full line speed.
    # Read-ahead stays modest: after a seek, a large read-ahead keeps
    # downloading the old position and starves the new one.
    $ownId = [bool](Get-ConnectedClientId)
    $fast = ($S.Backend -ne 'drive') -or $ownId
    # Parallel streams hand back NO data until a whole chunk has arrived, so
    # chunks must stay small or every file open waits for e.g. 64 MB first
    # (measured: 30 s for the first 4 KB of a zip with 64M chunks; 4 x 8M gave
    # ~2 s to first data and the best throughput, 13 MB/s, on Google Drive).
    if ($S.Backend -eq 'r2') {
        # R2: no API rate limits and requests are cheap -> more parallel streams.
        $a += @('--vfs-read-chunk-size', '8M', '--vfs-read-chunk-streams', '8', '--vfs-read-ahead', '128M')
    } elseif ($fast) {
        $a += @('--vfs-read-chunk-size', '8M', '--vfs-read-chunk-streams', '4', '--vfs-read-ahead', '128M')
    } else {
        $a += @('--vfs-read-chunk-size', '32M', '--vfs-read-chunk-size-limit', 'off', '--vfs-read-chunk-streams', '0', '--vfs-read-ahead', '64M')
    }
    if ($S.Backend -eq 'r2') {
        # S3 has no change notifications, so re-check listings every minute.
        $a += @('--dir-cache-time', '1m', '--s3-chunk-size', '64M', '--s3-upload-concurrency', '4', '--s3-no-check-bucket')
    } elseif ($S.Backend -eq 'gcs') {
        $a += @('--dir-cache-time', '5m')
    } else {
        $a += @('--dir-cache-time', '1000h', '--poll-interval', '15s', '--drive-chunk-size', '64M')
        if ($ownId) { $a += @('--vfs-refresh', '--drive-pacer-min-sleep', '10ms', '--drive-pacer-burst', '200') }
        # Shared client ID: Google answers most requests with 403 quota errors.
        # Default is 10 retries with growing back-off (over a minute), which
        # freezes File Explorer. Fail fast instead so Explorer stays usable.
        else { $a += @('--low-level-retries', '2') }
    }
    return , $a
}

# ---------------------------------------------------------------- UI
$font = New-Object System.Drawing.Font('Segoe UI', 9)
$form = New-Object System.Windows.Forms.Form
$form.Text = $AppTitle
$form.ClientSize = New-Object System.Drawing.Size(500, 690)
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.StartPosition = 'CenterScreen'
$form.Font = $font
$form.Icon = $IconOff

function Add-Ctl($Parent, $Type, [int]$X, [int]$Y, [int]$W = 0, [int]$H = 0, [string]$Text = '') {
    $c = New-Object "System.Windows.Forms.$Type"
    $c.Location = New-Object System.Drawing.Point($X, $Y)
    if ($W -gt 0) { $c.Width = $W }
    if ($H -gt 0) { $c.Height = $H }
    if ($Text) { $c.Text = $Text }
    if ($Type -in @('Label', 'CheckBox', 'RadioButton', 'LinkLabel') -and $W -eq 0) { $c.AutoSize = $true }
    $Parent.Controls.Add($c)
    return $c
}

$lblTitle = Add-Ctl $form 'Label' 12 10 -Text $AppTitle
$lblTitle.Font = New-Object System.Drawing.Font('Segoe UI', 15, [System.Drawing.FontStyle]::Bold)
$null = Add-Ctl $form 'Label' 14 44 -Text 'Use your cloud storage as a normal Windows drive.'

# 1. software
$grpDeps = Add-Ctl $form 'GroupBox' 10 70 480 78 '1. Required software'
$lblRclone = Add-Ctl $grpDeps 'Label' 12 24 300 -Text 'rclone: checking...'
$lblWinFsp = Add-Ctl $grpDeps 'Label' 12 48 300 -Text 'WinFsp: checking...'
$btnInstall = Add-Ctl $grpDeps 'Button' 320 26 148 30 'Install missing'

# 2. account
$grpAcct = Add-Ctl $form 'GroupBox' 10 156 480 226 '2. Storage account'
$rbDrive = Add-Ctl $grpAcct 'RadioButton' 12 22 -Text 'Google Drive'
$rbGcs   = Add-Ctl $grpAcct 'RadioButton' 150 22 -Text 'Google Cloud Storage'
$rbR2    = Add-Ctl $grpAcct 'RadioButton' 330 22 -Text 'Cloudflare R2'
$null    = Add-Ctl $grpAcct 'Label' 12 54 -Text 'Bucket name:'
$txtBucket = Add-Ctl $grpAcct 'TextBox' 140 51 328
# Google fields
$lblCid  = Add-Ctl $grpAcct 'Label' 12 82 -Text 'Client ID:'
$txtCid  = Add-Ctl $grpAcct 'TextBox' 140 79 328
$lblCs   = Add-Ctl $grpAcct 'Label' 12 110 -Text 'Client secret:'
$txtCs   = Add-Ctl $grpAcct 'TextBox' 140 107 328
$txtCs.UseSystemPasswordChar = $true
# R2 fields
$lblAcct = Add-Ctl $grpAcct 'Label' 12 82 -Text 'Account ID:'
$txtAcct = Add-Ctl $grpAcct 'TextBox' 140 79 328
$lblAk   = Add-Ctl $grpAcct 'Label' 12 110 -Text 'Access key ID:'
$txtAk   = Add-Ctl $grpAcct 'TextBox' 140 107 328
$lblSk   = Add-Ctl $grpAcct 'Label' 12 138 -Text 'Secret access key:'
$txtSk   = Add-Ctl $grpAcct 'TextBox' 140 135 328
$txtSk.UseSystemPasswordChar = $true
$lnkHelp = Add-Ctl $grpAcct 'LinkLabel' 12 174 -Text 'How to create your client ID (required)'
$btnConnect = Add-Ctl $grpAcct 'Button' 320 168 148 30 'Connect account'
$lblConn = Add-Ctl $grpAcct 'Label' 12 202 456 -Text ''

# 3. drive settings
$grpDrive = Add-Ctl $form 'GroupBox' 10 390 480 150 '3. Drive settings'
$null     = Add-Ctl $grpDrive 'Label' 12 26 -Text 'Drive letter:'
$cmbLetter = Add-Ctl $grpDrive 'ComboBox' 140 22 60
$cmbLetter.DropDownStyle = 'DropDownList'
$null     = Add-Ctl $grpDrive 'Label' 220 26 -Text 'Name:'
$txtVol   = Add-Ctl $grpDrive 'TextBox' 268 22 200
$null     = Add-Ctl $grpDrive 'Label' 12 56 -Text 'Cache folder:'
$txtCache = Add-Ctl $grpDrive 'TextBox' 140 52 248
$btnBrowse = Add-Ctl $grpDrive 'Button' 394 50 74 26 'Browse...'
$null     = Add-Ctl $grpDrive 'Label' 12 86 -Text 'Cache size (GB):'
$numCache = Add-Ctl $grpDrive 'NumericUpDown' 140 82 80
$numCache.Minimum = 5; $numCache.Maximum = 4000
$lblFree  = Add-Ctl $grpDrive 'Label' 230 86 -Text ''
$chkStartup = Add-Ctl $grpDrive 'CheckBox' 12 116 -Text 'Start with Windows'
$chkAuto    = Add-Ctl $grpDrive 'CheckBox' 180 116 -Text 'Mount automatically when app opens'

# status
$grpStatus = Add-Ctl $form 'GroupBox' 10 548 480 92 'Status'
$lblState   = Add-Ctl $grpStatus 'Label' 12 22 456 -Text 'Not mounted'
$lblState.Font = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
$lblSpeed   = Add-Ctl $grpStatus 'Label' 12 44 456 -Text ''
$lblUploads = Add-Ctl $grpStatus 'Label' 12 66 456 -Text ''

$btnMount = Add-Ctl $form 'Button' 10 648 160 34 'Mount drive'
$btnOpen  = Add-Ctl $form 'Button' 176 648 150 34 'Open drive'
$btnLog   = Add-Ctl $form 'Button' 332 648 158 34 'View log'

# tray
$tray = New-Object System.Windows.Forms.NotifyIcon
$tray.Icon = $IconOff
$tray.Text = "$AppTitle - not mounted"
$tray.Visible = $true
$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miShow  = $menu.Items.Add("Show $AppTitle")
$miOpen  = $menu.Items.Add('Open drive')
$miMount = $menu.Items.Add('Mount')
$null    = $menu.Items.Add('-')
$miExit  = $menu.Items.Add('Exit')
$tray.ContextMenuStrip = $menu

# ---------------------------------------------------------------- UI <-> settings
function Write-SettingsToUi {
    $S = $script:S
    $rbDrive.Checked = ($S.Backend -eq 'drive'); $rbGcs.Checked = ($S.Backend -eq 'gcs'); $rbR2.Checked = ($S.Backend -eq 'r2')
    $txtBucket.Text = $S.Bucket; $txtCid.Text = $S.ClientId; $txtCs.Text = $S.ClientSecret
    $txtAcct.Text = $S.R2AccountId; $txtAk.Text = $S.R2AccessKey; $txtSk.Text = $S.R2SecretKey
    $cmbLetter.Items.Clear()
    foreach ($l in (Get-FreeLetters)) { [void]$cmbLetter.Items.Add($l) }
    if ($cmbLetter.Items.Contains($S.DriveLetter)) { $cmbLetter.SelectedItem = $S.DriveLetter }
    elseif ($cmbLetter.Items.Count -gt 0) { $cmbLetter.SelectedIndex = 0 }
    $txtVol.Text = $S.VolumeName; $txtCache.Text = $S.CacheDir
    $numCache.Value = [decimal][Math]::Min([Math]::Max([int]$S.CacheSizeGB, 5), 4000)
    $chkStartup.Checked = [bool]$S.RunAtStartup; $chkAuto.Checked = [bool]$S.AutoMount
}

function Read-SettingsFromUi {
    $S = $script:S
    $S.Backend = if ($rbR2.Checked) { 'r2' } elseif ($rbGcs.Checked) { 'gcs' } else { 'drive' }
    $S.Bucket = $txtBucket.Text.Trim(); $S.ClientId = $txtCid.Text.Trim(); $S.ClientSecret = $txtCs.Text.Trim()
    $S.R2AccountId = $txtAcct.Text.Trim(); $S.R2AccessKey = $txtAk.Text.Trim(); $S.R2SecretKey = $txtSk.Text.Trim()
    if ($cmbLetter.SelectedItem) { $S.DriveLetter = [string]$cmbLetter.SelectedItem }
    $S.VolumeName = if ($txtVol.Text.Trim()) { $txtVol.Text.Trim() } elseif ($S.Backend -eq 'r2') { 'Cloudflare R2' } else { 'Google Drive' }
    $S.CacheDir = $txtCache.Text.Trim(); $S.CacheSizeGB = [int]$numCache.Value
    $S.AutoMount = $chkAuto.Checked
    Save-AppSettings
}

function Update-FreeSpace {
    try {
        $root = [System.IO.Path]::GetPathRoot($txtCache.Text)
        $d = New-Object System.IO.DriveInfo($root)
        $lblFree.Text = "($(Format-Bytes $d.AvailableFreeSpace) free on $($root.TrimEnd('\')))"
    } catch { $lblFree.Text = '' }
}

function Update-Deps {
    $script:Rclone = Find-Rclone
    $wf = Test-WinFsp
    $lblRclone.Text = if ($script:Rclone) { 'rclone: installed' } else { 'rclone: MISSING' }
    $lblRclone.ForeColor = if ($script:Rclone) { 'DarkGreen' } else { 'Firebrick' }
    $lblWinFsp.Text = if ($wf) { 'WinFsp: installed' } else { 'WinFsp: MISSING' }
    $lblWinFsp.ForeColor = if ($wf) { 'DarkGreen' } else { 'Firebrick' }
    $btnInstall.Enabled = (-not ($script:Rclone -and $wf)) -and (-not $script:InstallProc)
}

function Update-Ui {
    $busy = $script:State -ne 'stopped'
    $isR2 = $rbR2.Checked
    $txtBucket.Enabled = $rbGcs.Checked -or $isR2
    foreach ($c in @($lblCid, $txtCid, $lblCs, $txtCs)) { $c.Visible = -not $isR2 }
    foreach ($c in @($lblAcct, $txtAcct, $lblAk, $txtAk, $lblSk, $txtSk)) { $c.Visible = $isR2 }
    $lnkHelp.Text = if ($isR2) { 'How to create an R2 API token' } else { 'How to create your client ID (required)' }
    $btnConnect.Text = if ($isR2) { 'Connect R2' } else { 'Connect account' }
    $grpAcct.Enabled = -not $busy -and -not $script:ConnectProc
    $grpDrive.Enabled = -not $busy
    $btnMount.Text = switch ($script:State) { 'mounted' { 'Unmount drive' } 'starting' { 'Mounting...' } 'stopping' { 'Unmounting...' } default { 'Mount drive' } }
    $btnMount.Enabled = $script:State -in @('stopped', 'mounted')
    $btnOpen.Enabled = $script:State -eq 'mounted'
    $miOpen.Enabled = $btnOpen.Enabled
    $miMount.Text = if ($script:State -eq 'mounted') { 'Unmount' } else { 'Mount' }
    $miMount.Enabled = $btnMount.Enabled
    if (-not $script:ConnectProc) {
        $connId = Get-ConnectedClientId
        if ((Test-RemoteConfigured) -and $script:S.Backend -eq 'drive' -and $script:S.ClientId -and ($script:S.ClientId -ne $connId)) {
            $lblConn.Text = 'New client ID not active yet: unmount, then click Connect account.'
            $lblConn.ForeColor = 'DarkOrange'
        }
        elseif ((Test-RemoteConfigured) -and $script:S.Backend -eq 'drive' -and -not $connId) {
            $lblConn.Text = 'Connected, but Google is blocking the shared ID. Add your own client ID.'
            $lblConn.ForeColor = 'Firebrick'
        }
        elseif (Test-RemoteConfigured) { $lblConn.Text = 'Connected.'; $lblConn.ForeColor = 'DarkGreen' }
        else { $lblConn.Text = 'Not connected yet.'; $lblConn.ForeColor = 'Firebrick' }
    }
    $on = $script:State -eq 'mounted'
    $tray.Icon = if ($on) { $IconOn } else { $IconOff }
    $form.Icon = $tray.Icon
    $letter = "$($script:S.DriveLetter):"
    $lblState.Text = switch ($script:State) {
        'mounted'  { "Mounted as $letter" }
        'starting' { "Mounting $letter ..." }
        'stopping' { 'Unmounting (finishing up)...' }
        default    { 'Not mounted' }
    }
    $tray.Text = if ($on) { "$AppTitle - $letter mounted" } else { "$AppTitle - not mounted" }
    if (-not $on) { $lblSpeed.Text = ''; $lblUploads.Text = '' }
}

# ---------------------------------------------------------------- actions
function Start-Install {
    $cmd = @(
        'Write-Host ''Installing rclone and WinFsp with winget. Approve any prompts that appear.'' -ForegroundColor Cyan'
        'winget install --id Rclone.Rclone -e'
        'winget install --id WinFsp.WinFsp -e'
        'Write-Host ''''; Read-Host ''Finished. Press Enter to close this window'''
    ) -join '; '
    $script:InstallProc = Start-Process powershell.exe -ArgumentList @('-NoProfile', '-Command', $cmd) -PassThru
    Update-Deps
}

function Start-Connect {
    Read-SettingsFromUi
    $S = $script:S
    if (-not $script:Rclone) { Show-Error 'Install rclone first (step 1).'; return }
    if ($S.Backend -ne 'drive' -and -not $S.Bucket) { Show-Error 'Enter the name of your bucket.'; return }
    # rclone's built-in Google client ID is shared by every rclone user. Google
    # now often refuses sign-ins with it ("Error 403: rate_limit_exceeded",
    # "This app has reached its sign-in rate limit"), and when sign-in works its
    # API quota is throttled. So an own client ID is required for Google.
    if ($S.Backend -ne 'r2' -and -not $S.ClientId) {
        $r = [System.Windows.Forms.MessageBox]::Show(
            "Google needs your own client ID and client secret.`n`nrclone's built-in one is shared by everyone, so Google blocks its sign-ins (`"Error 403: rate_limit_exceeded`") and throttles it.`n`nCreating your own takes about 5 minutes and is free. Open the guide now?",
            'Cloud Drive', 'YesNo', 'Information')
        if ($r -eq 'Yes') { Start-Process $HelpUrl }
        return
    }
    if ($S.Backend -ne 'r2' -and -not $S.ClientSecret) { Show-Error 'Enter the client secret that goes with your client ID.'; return }
    if ($S.Backend -eq 'r2') {
        # Accept either the bare account ID or the full S3 endpoint URL.
        if ($S.R2AccountId -match '([0-9a-fA-F]{32})') { $S.R2AccountId = $Matches[1].ToLower(); $txtAcct.Text = $S.R2AccountId }
        if (-not ($S.R2AccountId -and $S.R2AccessKey -and $S.R2SecretKey)) { Show-Error 'Enter the R2 account ID, access key ID and secret access key.'; return }
    }

    if (Test-Path $RcloneConf) {
        $p = Start-HiddenProcess $script:Rclone @('config', 'delete', $RemoteName, '--config', $RcloneConf)
        [void]$p.WaitForExit(15000)
    }
    if (Test-Path $ConnectLog) { Remove-Item $ConnectLog -Force }
    $S.ConnectedBackend = ''
    Save-AppSettings

    if ($S.Backend -eq 'r2') {
        # No browser sign-in: write the config, then check the keys by listing the bucket.
        $create = @('config', 'create', $RemoteName, 's3', 'provider=Cloudflare',
            "access_key_id=$($S.R2AccessKey)", "secret_access_key=$($S.R2SecretKey)",
            "endpoint=https://$($S.R2AccountId).r2.cloudflarestorage.com",
            'acl=private', 'no_check_bucket=true',
            '--non-interactive', '--config', $RcloneConf, '--log-file', $ConnectLog, '--log-level', 'NOTICE')
        $p = Start-HiddenProcess $script:Rclone $create
        [void]$p.WaitForExit(15000)
        if ($p.ExitCode -ne 0) { Show-Error ("Could not save the R2 settings.`n`n" + (Get-LogTail $ConnectLog)); return }
        $script:ConnectKind = 'r2'
        $script:ConnectProc = Start-HiddenProcess $script:Rclone @('lsf', "${RemoteName}:$($S.Bucket)", '--max-depth', '1',
            '--low-level-retries', '1', '--retries', '1', '--config', $RcloneConf, '--log-file', $ConnectLog, '--log-level', 'NOTICE')
        $lblConn.Text = 'Checking your R2 keys and bucket...'
        $lblConn.ForeColor = 'DarkOrange'
        Update-Ui
        return
    }
    $type = if ($S.Backend -eq 'gcs') { 'google cloud storage' } else { 'drive' }
    $a = @('config', 'create', $RemoteName, $type)
    if ($S.Backend -eq 'gcs') { $a += 'bucket_policy_only=true' } else { $a += 'scope=drive' }
    if ($S.ClientId) { $a += @("client_id=$($S.ClientId)", "client_secret=$($S.ClientSecret)") }
    $a += @('--config', $RcloneConf, '--log-file', $ConnectLog, '--log-level', 'NOTICE')
    $script:ConnectKind = 'oauth'
    $script:ConnectProc = Start-HiddenProcess $script:Rclone $a
    $lblConn.Text = 'A browser window opened. Sign in with Google and click Allow...'
    $lblConn.ForeColor = 'DarkOrange'
    Update-Ui
}

function Start-Mount {
    Read-SettingsFromUi
    $S = $script:S
    if (-not $script:Rclone) { Show-Error 'rclone is not installed (step 1).'; return }
    if (-not (Test-WinFsp)) { Show-Error 'WinFsp is not installed (step 1).'; return }
    if (-not (Test-RemoteConfigured)) { Show-Error 'Connect your storage account first (step 2).'; return }
    if (Test-Path "$($S.DriveLetter):\") { Show-Error "Drive $($S.DriveLetter): is already in use. Pick another letter."; return }
    if (-not $S.CacheDir) { Show-Error 'Choose a cache folder.'; return }
    if (-not (Test-Path $S.CacheDir)) { New-Item -ItemType Directory -Path $S.CacheDir -Force | Out-Null }
    if ((Test-Path $MountLog) -and (Get-Item $MountLog).Length -gt 10MB) { Remove-Item $MountLog -Force }

    $script:MountProc = Start-HiddenProcess $script:Rclone (Get-MountArgs)
    $script:State = 'starting'
    $script:StartDeadline = (Get-Date).AddSeconds(45)
    Update-Ui
}

function Stop-Mount([switch]$NoPrompt) {
    if ($script:State -notin @('mounted', 'starting')) { return }
    if (-not $NoPrompt -and $script:LastStats) {
        $pending = [int]$script:LastStats.InProgress + [int]$script:LastStats.Queued
        if ($pending -gt 0) {
            $r = [System.Windows.Forms.MessageBox]::Show(
                "$pending file(s) are still uploading.`n`nThey are safe in the local cache and will finish uploading the next time you mount. Unmount now?",
                'Cloud Drive', 'YesNo', 'Question')
            if ($r -ne 'Yes') { return }
        }
    }
    try { Invoke-Rc 'core/quit' | Out-Null } catch {}
    $script:State = 'stopping'
    $script:StopDeadline = (Get-Date).AddSeconds(20)
    Update-Ui
}

function Exit-App {
    if ($script:State -in @('mounted', 'starting')) {
        Stop-Mount
        if ($script:State -ne 'stopping') { return }   # user cancelled
    }
    $deadline = (Get-Date).AddSeconds(20)
    while ($script:MountProc -and -not $script:MountProc.HasExited -and (Get-Date) -lt $deadline) {
        [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 200
    }
    if ($script:MountProc -and -not $script:MountProc.HasExited) { try { $script:MountProc.Kill() } catch {} }
    $script:ReallyExit = $true
    $tray.Visible = $false
    $tray.Dispose()
    $form.Close()
    [System.Windows.Forms.Application]::Exit()
}

function Show-Window {
    $form.Show(); $form.WindowState = 'Normal'; $form.Activate()
}

# Re-attach to a mount left running by a previous session of this app.
function Connect-ExistingMount {
    try {
        $r = Invoke-Rc 'core/pid'
        if ($r.pid) {
            $script:MountProc = Get-Process -Id $r.pid -ErrorAction Stop
            $script:State = 'mounted'
            return $true
        }
    } catch {}
    return $false
}

# ---------------------------------------------------------------- timer
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 1500
$timer.Add_Tick({
    try {
        if ($script:InstallProc -and $script:InstallProc.HasExited) { $script:InstallProc = $null; Update-Deps }

        if ($script:ConnectProc -and $script:ConnectProc.HasExited) {
            $code = $script:ConnectProc.ExitCode
            $script:ConnectProc = $null
            $ok = if ($script:ConnectKind -eq 'r2') { $code -eq 0 }
                  else { ($code -eq 0) -and (Test-Path $RcloneConf) -and (Select-String -Path $RcloneConf -Pattern 'token\s*=' -Quiet) }
            if ($ok) {
                $script:S.ConnectedBackend = $script:S.Backend; Save-AppSettings
            } else {
                $hint = if ($script:ConnectKind -eq 'r2') { "Check the account ID, keys and bucket name, and that the API token has access to this bucket.`n`n" } else { '' }
                Show-Error ("Connecting the account failed. $hint" + "`n`n" + (Get-LogTail $ConnectLog))
            }
            Update-Ui
        }

        $exited = (-not $script:MountProc) -or $script:MountProc.HasExited
        switch ($script:State) {
            'starting' {
                if ($exited) {
                    $script:State = 'stopped'; Update-Ui
                    Show-Error ("The drive could not be mounted.`n`n" + (Get-LogTail $MountLog))
                } elseif (Test-Path "$($script:S.DriveLetter):\") {
                    $script:State = 'mounted'; Update-Ui
                    $tray.ShowBalloonTip(3000, 'Cloud Drive', "Mounted as $($script:S.DriveLetter):", 'Info')
                } elseif ((Get-Date) -gt $script:StartDeadline) {
                    try { $script:MountProc.Kill() } catch {}
                    $script:State = 'stopped'; Update-Ui
                    Show-Error ("Mounting timed out.`n`n" + (Get-LogTail $MountLog))
                }
            }
            'mounted' {
                if ($exited) {
                    $script:State = 'stopped'; $script:LastStats = $null; Update-Ui
                    $tray.ShowBalloonTip(5000, 'Cloud Drive', 'The drive stopped unexpectedly. See the log.', 'Warning')
                } else {
                    try {
                        $st = Invoke-Rc 'core/stats'
                        $vs = Invoke-Rc 'vfs/stats'
                        $dc = $vs.diskCache
                        $script:LastStats = @{ InProgress = $dc.uploadsInProgress; Queued = $dc.uploadsQueued }
                        $lblSpeed.Text = "Transfer speed: $(Format-Bytes $st.speed)/s   ($([Math]::Round($st.speed * 8 / 1MB)) Mbps)    Cache used: $(Format-Bytes $dc.bytesUsed)"
                        $up = [int]$dc.uploadsInProgress + [int]$dc.uploadsQueued
                        $lblUploads.Text = if ($up -gt 0) { "Uploading: $($dc.uploadsInProgress) in progress, $($dc.uploadsQueued) queued" } else { 'All changes uploaded.' }
                        if ($dc.erroredFiles -gt 0) { $lblUploads.Text += "   ($($dc.erroredFiles) upload errors - see log)" }
                    } catch { $lblSpeed.Text = 'Waiting for stats...' }
                }
            }
            'stopping' {
                if ($exited -or -not (Test-Path "$($script:S.DriveLetter):\")) {
                    if (-not $exited -and (Get-Date) -gt $script:StopDeadline) { try { $script:MountProc.Kill() } catch {} }
                    if ($exited) { $script:State = 'stopped'; $script:LastStats = $null; Update-Ui }
                } elseif ((Get-Date) -gt $script:StopDeadline) {
                    try { $script:MountProc.Kill() } catch {}
                }
            }
        }
    } catch {}
})

# ---------------------------------------------------------------- events
$btnInstall.Add_Click({ Start-Install })
$btnConnect.Add_Click({ try { Start-Connect } catch { Show-Error $_.Exception.Message } })
$rbDrive.Add_CheckedChanged({ Update-Ui })
$rbGcs.Add_CheckedChanged({ Update-Ui })
$lnkHelp.Add_LinkClicked({ if ($rbR2.Checked) { Start-Process $R2HelpUrl } else { Start-Process $HelpUrl } })
$rbR2.Add_CheckedChanged({ Update-Ui })
$btnBrowse.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = 'Choose where to keep the local cache (an SSD is best).'
    $dlg.SelectedPath = $txtCache.Text
    if ($dlg.ShowDialog() -eq 'OK') { $txtCache.Text = $dlg.SelectedPath; Update-FreeSpace }
})
$txtCache.Add_Leave({ Update-FreeSpace })
$chkStartup.Add_Click({
    try { Set-RunAtStartup $chkStartup.Checked; $script:S.RunAtStartup = $chkStartup.Checked; Save-AppSettings }
    catch { Show-Error $_.Exception.Message }
})
$btnMount.Add_Click({
    try { if ($script:State -eq 'mounted') { Stop-Mount } else { Start-Mount } } catch { Show-Error $_.Exception.Message }
})
$btnOpen.Add_Click({ Start-Process explorer.exe "$($script:S.DriveLetter):\" })
$btnLog.Add_Click({
    $p = if ($script:ConnectProc -or -not (Test-Path $MountLog)) { $ConnectLog } else { $MountLog }
    if (Test-Path $p) { Start-Process notepad.exe $p } else { Show-Error 'No log yet.' }
})

$miShow.Add_Click({ Show-Window })
$miOpen.Add_Click({ Start-Process explorer.exe "$($script:S.DriveLetter):\" })
$miMount.Add_Click({ try { if ($script:State -eq 'mounted') { Stop-Mount } else { Start-Mount } } catch { Show-Error $_.Exception.Message } })
$miExit.Add_Click({ Exit-App })
$tray.Add_DoubleClick({ Show-Window })

$form.Add_FormClosing({
    param($sender, $e)
    if (-not $script:ReallyExit -and $e.CloseReason -eq 'UserClosing') {
        $e.Cancel = $true
        $form.Hide()
        $tray.ShowBalloonTip(2500, 'Cloud Drive', 'Still running in the tray. Right-click the icon to exit.', 'Info')
    }
})
$form.Add_Activated({ Update-Deps })
$form.Add_Shown({
    if ($AutoStart) { $form.Hide(); $form.Opacity = 1 }
    $timer.Start()
    $attached = Connect-ExistingMount
    Update-Ui
    if (-not $attached -and $script:S.AutoMount -and (Test-RemoteConfigured) -and $script:Rclone -and (Test-WinFsp)) {
        try { Start-Mount } catch {}
    }
})

# ---------------------------------------------------------------- go
Write-SettingsToUi
Update-FreeSpace
Update-Deps
Update-Ui
if ($AutoStart) { $form.Opacity = 0; $form.ShowInTaskbar = $true }
[System.Windows.Forms.Application]::Run($form)
$script:Mutex.ReleaseMutex()
