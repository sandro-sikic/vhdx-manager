#Requires -Version 5.1
<#
.SYNOPSIS
    VHDX Manager - a point-and-click GUI for running several bare-metal
    Windows environments from VHDX files (Windows "native VHD boot").

.DESCRIPTION
    Every step of the native-boot workflow has its own page in the sidebar:
      1. Check system      - edition, UEFI, BitLocker, disk space
      2. Create base       - ISO -> new VHDX -> Windows applied -> boot menu entry
      3. Environments      - create / snapshot / restore / reset / copy / delete
      4. Boot menu         - default, rename, delete, restart-into, wait time
      5. Backup / restore  - timestamped boot-config backups, restore any earlier state

    Hover over any button to see what it does in the description panel.

.NOTES
    Run it with either of these:
      * Right-click the file > "Run with PowerShell"
      * powershell.exe -ExecutionPolicy Bypass -File .\manager.ps1
    If you downloaded it, first run:  Unblock-File .\manager.ps1
    The script asks for administrator rights (needed for diskpart, dism and bcdedit).
    Before every change to the boot menu it saves a timestamped backup of the
    boot configuration into <VHD folder>\bcd-backups (restore it on page 5).
#>
# Test-only switches: -NoElevate skips the elevate/relaunch block; -AutoCloseSeconds N closes the window after N s;
# -ScreenshotDir <dir> saves page1..page5.png of the window and closes.
# -VhdFolder <dir> uses that folder as a temporary location for this run only (config.json is neither read nor written).
param([switch]$NoElevate, [int]$AutoCloseSeconds = 0, [string]$ScreenshotDir = '', [string]$VhdFolder = '')

# --------------------------------------------------------------------------
#  Relaunch elevated, 64-bit, in Windows PowerShell 5.1 (WinForms + DISM)
# --------------------------------------------------------------------------
$isAdmin =([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$is32on64 = [Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess
$isCore = $PSVersionTable.PSEdition -eq 'Core'
if (-not $NoElevate -and (-not $isAdmin -or $is32on64 -or $isCore)) {
  $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  if ($is32on64) { $exe = Join-Path $env:SystemRoot 'SysNative\WindowsPowerShell\v1.0\powershell.exe' }
  Start-Process -FilePath $exe -Verb RunAs -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-STA', '-File', "`"$PSCommandPath`"")
  exit
}

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName Microsoft.VisualBasic
[System.Windows.Forms.Application]::EnableVisualStyles()

$Sys32 = Join-Path $env:SystemRoot 'System32'
$BcdEdit = Join-Path $Sys32 'bcdedit.exe'
$DiskPart = Join-Path $Sys32 'diskpart.exe'
$Dism = Join-Path $Sys32 'dism.exe'
$RegExe = Join-Path $Sys32 'reg.exe'
$CmdExe = Join-Path $Sys32 'cmd.exe'
$PsExe = Join-Path $Sys32 'WindowsPowerShell\v1.0\powershell.exe'
$OemEnc = [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)
$GuidRx = '\{[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\}'
$SysprepCmd = 'C:\Windows\System32\Sysprep\sysprep.exe /generalize /oobe /shutdown'

$script:Help = @{}
$script:HelpCounter = 0
$script:MountedIso = $null
$script:CurrentAction = ''      # name of the button action running (used as backup reason)
$script:BackedUpThisAction = $false  # at most one automatic boot-config backup per action
$script:LastBcdText = $null   # boot config text at the time of the last backup (skip identical backups)
$script:LastBackupFile = $null
$script:KeepBackups = 100     # newest automatic backups to keep (manual ones are never pruned)
$script:HasHyperV = [bool](Get-Command Get-VHD -ErrorAction SilentlyContinue)

# ==========================================================================
#  Logging, dialogs, busy state
# ==========================================================================
function Write-Log([string]$Message) {
  $line = '[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message
  if ($script:LogBox) { $script:LogBox.AppendText($line + "`r`n") }
  try {
    $f = $script:TxtFolder.Text.Trim().TrimEnd('\')
    if ($f -and (Test-Path -LiteralPath $f)) { Add-Content -LiteralPath (Join-Path $f 'vhd-manager.log') -Value $line }
  }
  catch {}
  [System.Windows.Forms.Application]::DoEvents()
}

function Set-Status([string]$Text) {
  if ($script:StatusLbl) { $script:StatusLbl.Text = $Text }
  [System.Windows.Forms.Application]::DoEvents()
}

# ---- progress bar in the status row (bottom card) ----
$script:ProgLast = -1
function Show-Progress([string]$Text = '') {
  $script:ProgLast = -1
  if ($script:ProgBar) { $script:ProgBar.Indeterminate = $true; $script:ProgBar.Value = 0; $script:ProgBar.Visible = $true }
  if ($Text) { Set-Status $Text } else { [System.Windows.Forms.Application]::DoEvents() }
}
# Determinate value; never goes backwards until the next Show-Progress / Hide-Progress.
function Set-Progress([int]$Percent, [string]$Text = '') {
  if ($Percent -gt 100) { $Percent = 100 }
  if ($Percent -lt 0) { $Percent = 0 }
  if ($script:ProgBar) {
    if ($Percent -gt $script:ProgLast) {
      $script:ProgLast = $Percent
      $script:ProgBar.Indeterminate = $false; $script:ProgBar.Value = $Percent
    }
    if (-not $script:ProgBar.Visible) { $script:ProgBar.Visible = $true }
  }
  if ($Text) { Set-Status $Text } else { [System.Windows.Forms.Application]::DoEvents() }
}
function Hide-Progress {
  $script:ProgLast = -1
  if ($script:ProgBar) { $script:ProgBar.Visible = $false; $script:ProgBar.Indeterminate = $false; $script:ProgBar.Value = 0 }
}

function Confirm-Action([string]$Text, [string]$Title = 'Please confirm') {
  $r = [System.Windows.Forms.MessageBox]::Show($script:Form, $Text, $Title, [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
  return ($r -eq [System.Windows.Forms.DialogResult]::Yes)
}

function Show-Info([string]$Text, [string]$Title = 'VHDX Manager') {
  [void][System.Windows.Forms.MessageBox]::Show($script:Form, $Text, $Title, [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
}

function Read-Text([string]$Prompt, [string]$Title, [string]$Default = '') {
  return [Microsoft.VisualBasic.Interaction]::InputBox($Prompt, $Title, $Default).Trim()
}

function Set-Busy([bool]$Busy) {
  $script:Tabs.Enabled = -not $Busy
  $script:Nav.Enabled = -not $Busy     # sidebar: page items and the VHD locations list
  if ($Busy) { $script:Form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor }
  else { $script:Form.Cursor = [System.Windows.Forms.Cursors]::Default; Hide-Progress }
  [System.Windows.Forms.Application]::DoEvents()
}

function Invoke-Action([string]$Name, [scriptblock]$Action) {
  Set-Busy $true
  Write-Log "=== $Name ==="
  $script:CurrentAction = $Name
  $script:BackedUpThisAction = $false
  try {
    & $Action
    Write-Log "--- finished: $Name"
  }
  catch {
    $msg = $_.Exception.Message
    Write-Log "ERROR: $msg"
    [void][System.Windows.Forms.MessageBox]::Show($script:Form, $msg, $Name, [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
  }
  finally {
    Hide-Progress
    Set-Busy $false
    Set-Status ''
  }
}

function Show-HelpText([string]$Title, [string]$Text) {
  $script:DescTitle.Text = $Title
  $script:DescText.Text = $Text
}

function Add-Help($Control, [string]$Title, [string]$Text) {
  if (-not $Control.Name) { $script:HelpCounter++; $Control.Name = "ctl$($script:HelpCounter)" }
  $script:Help[$Control.Name] = @($Title, $Text)
  $Control.Add_MouseEnter({ $h = $script:Help[$this.Name]; if ($h) { Show-HelpText $h[0] $h[1] } })
  $Control.Add_Enter({ $h = $script:Help[$this.Name]; if ($h) { Show-HelpText $h[0] $h[1] } })
}

# ==========================================================================
#  Running external tools without freezing the window
# ==========================================================================
function Read-NewOutput([string]$Path, $State, [bool]$Silent) {
  $buf = $null; $n = 0
  try {
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
      if ($fs.Length -le $State.Pos) { return }
      [void]$fs.Seek($State.Pos, [IO.SeekOrigin]::Begin)
      $buf = New-Object byte[] ([int]($fs.Length - $State.Pos))
      $n = $fs.Read($buf, 0, $buf.Length)
      $State.Pos += $n
    }
    finally { $fs.Dispose() }
  }
  catch { return }
  if ($n -le 0) { return }

  $chunk = $OemEnc.GetString($buf, 0, $n)
  [void]$State.All.Append($chunk)
  $parts = ($State.Partial + $chunk) -split "`n"
  $State.Partial = $parts[-1]
  for ($i = 0; $i -lt $parts.Count - 1; $i++) {
    $seg = ($parts[$i] -split "`r") | Where-Object { $_.Trim() } | Select-Object -Last 1
    if (-not $seg) { continue }
    if ($seg -match '^\s*\[.*%') { Set-Status $seg.Trim(); Update-ProgressFromLine $seg }       # DISM progress bar
    elseif ($seg -match '^\s*(\d{1,3})\s+percent') { Update-ProgressFromLine $seg }            # diskpart: "NN percent completed" (not logged)
    elseif (-not $Silent) { Write-Log ('    ' + $seg.Trim()) }
  }
  $last = ($State.Partial -split "`r") | Where-Object { $_.Trim() } | Select-Object -Last 1
  if ($last -and $last -match '^\s*\[.*%') { Set-Status $last.Trim(); Update-ProgressFromLine $last }
  elseif ($last -and $last -match '^\s*(\d{1,3})\s+percent') { Update-ProgressFromLine $last }
}

# Feeds the progress bar from a tool output line: "[====  50.0%  ]" (DISM) or "50 percent completed" (diskpart).
function Update-ProgressFromLine([string]$Line) {
  if ($Line -match '(\d{1,3}(?:\.\d+)?)\s*(%|percent)') { Set-Progress ([int][math]::Floor([double]$Matches[1])) }
}

function Invoke-External {
  param([Parameter(Mandatory = $true)][string]$CommandLine, [switch]$Silent, [switch]$NoThrow,
    [string]$ProgressFile = '', [long]$ProgressTotalBytes = 0)
  $out = [IO.Path]::GetTempFileName()
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $CmdExe
  $psi.Arguments = '/d /s /c "' + $CommandLine + ' > "' + $out + '" 2>&1"'
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $proc = [System.Diagnostics.Process]::Start($psi)
  $state = @{ Pos = [long]0; Partial = ''; All = (New-Object System.Text.StringBuilder) }
  $watch = [Diagnostics.Stopwatch]::StartNew(); $nextPoll = 0
  try {
    while (-not $proc.HasExited) {
      Start-Sleep -Milliseconds 150
      Read-NewOutput $out $state ([bool]$Silent)
      if ($ProgressFile -and $ProgressTotalBytes -gt 0 -and $watch.ElapsedMilliseconds -ge $nextPoll) {
        $nextPoll = $watch.ElapsedMilliseconds + 400
        $len = -1
        try {
          $pf = [IO.File]::Open($ProgressFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
          try { $len = $pf.Length } finally { $pf.Dispose() }
        }
        catch { $len = -1 }      # not created yet / locked
        if ($len -ge 0) { Set-Progress ([int][math]::Min(99, [math]::Floor($len * 100.0 / $ProgressTotalBytes))) }
      }
      [System.Windows.Forms.Application]::DoEvents()
    }
    $proc.WaitForExit()
    Read-NewOutput $out $state ([bool]$Silent)
    if ($state.Partial.Trim() -and -not $Silent -and $state.Partial -notmatch '^\s*\[.*%' -and $state.Partial -notmatch '^\s*\d{1,3}\s+percent') { Write-Log ('    ' + $state.Partial.Trim()) }
    $code = $proc.ExitCode
    if ($code -eq 0 -and $script:ProgBar -and $script:ProgBar.Visible) { Set-Progress 100 }
  }
  finally {
    Hide-Progress
    Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
  }
  Set-Status ''
  if ($code -ne 0 -and -not $NoThrow) { throw "Command failed (exit code $code). See the log for details.`r`n$CommandLine" }
  return [pscustomobject]@{ ExitCode = $code; Output = $state.All.ToString() }
}

function Invoke-Diskpart([string[]]$Lines, [string]$ProgressFile = '', [long]$ProgressTotalBytes = 0) {
  $f = [IO.Path]::GetTempFileName()
  Set-Content -LiteralPath $f -Value $Lines -Encoding ASCII
  Write-Log ('diskpart: ' + ($Lines -join '  |  '))
  try {
    $r = Invoke-External -CommandLine ('"' + $DiskPart + '" /s "' + $f + '"') -Silent -NoThrow -ProgressFile $ProgressFile -ProgressTotalBytes $ProgressTotalBytes
    $useful = ($r.Output -split "`r?`n") | Where-Object { $_.Trim() -and $_ -notmatch 'Microsoft DiskPart|Copyright|On computer|^\s*DISKPART>' }
    foreach ($u in $useful) { Write-Log ('    ' + $u.Trim()) }
    if ($r.ExitCode -ne 0) { throw "diskpart failed (exit code $($r.ExitCode)). See the log for details." }
  }
  finally { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
}

$script:BcdChangingVerbs = @('/copy', '/delete', '/deletevalue', '/set', '/default', '/timeout', '/import', '/displayorder', '/bootsequence', '/create')
function Invoke-Bcd([string[]]$A) {
  # Every command that changes the boot configuration is preceded by an automatic backup
  # (once per action; skipped when nothing changed since the last backup).
  if ($script:BcdChangingVerbs -contains $A[0]) { Backup-Bcd }
  $ErrorActionPreference = 'Continue'
  $o = & $BcdEdit @A 2>&1 | Out-String
  if ($LASTEXITCODE -ne 0) { throw ("bcdedit {0} failed: {1}" -f ($A -join ' '), $o.Trim()) }
  return $o
}

# ==========================================================================
#  Paths, drive letters, metadata
# ==========================================================================
function Assert-VhdFolderPath([string]$f) {
  if ($f -notmatch '^[A-Za-z]:\\.+') { throw 'The VHD folder must be a full local folder path, for example C:\VHD (not a drive root).' }
  if ($f -match "[^\x20-\x7E]|['`"]") { throw 'Please use a VHD folder path with plain English letters only (no accents or quotes) - diskpart and bcdedit need that.' }
}

# $script:TxtFolder (a hidden TextBox, never added to the form) holds the active folder; empty = no location active.
function Get-VhdFolder {
  $f = $script:TxtFolder.Text.Trim().TrimEnd('\')
  if (-not $f) { throw 'Pick a folder first (Browse in the VHD locations section).' }
  Assert-VhdFolderPath $f
  if (-not (Test-Path -LiteralPath $f)) {
    New-Item -ItemType Directory -Path $f -Force | Out-Null
    Write-Log "Created folder $f"
  }
  return $f
}

function ConvertTo-BcdVhd([string]$Path) {
  return 'vhd=[' + $Path.Substring(0, 2).ToUpper() + ']' + $Path.Substring(2)
}

function Get-FreeLetter {
  $used = @()
  $used += [IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1).ToUpper() }
  $used += Get-PSDrive -PSProvider FileSystem | ForEach-Object { $_.Name.ToUpper() }
  foreach ($l in 'V', 'W', 'X', 'Y', 'Z', 'U', 'T', 'S', 'R', 'Q', 'P', 'O', 'N', 'M', 'L', 'K', 'J') {
    if ($used -notcontains $l) { return $l }
  }
  throw 'No free drive letter available.'
}

function Get-MetaFile { return (Join-Path (Get-VhdFolder) 'vhd-manager.json') }

function Read-Meta {
  $h = @{}
  $f = Get-MetaFile
  if (Test-Path -LiteralPath $f) {
    try {
      $j = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json
      foreach ($p in $j.PSObject.Properties) { $h[$p.Name] = @{ parent = [string]$p.Value.parent; maxGB = [int]$p.Value.maxGB } }
    }
    catch { Write-Log "Could not read vhd-manager.json: $($_.Exception.Message)" }
  }
  return $h
}

function Save-Meta($h) { ($h | ConvertTo-Json -Depth 4) | Set-Content -LiteralPath (Get-MetaFile) -Encoding UTF8 }

function Set-MetaEntry([string]$Leaf, [string]$Parent, [int]$MaxGB) {
  $h = Read-Meta
  $h[$Leaf.ToLower()] = @{ parent = $Parent; maxGB = $MaxGB }
  Save-Meta $h
}

function Remove-MetaEntry([string]$Leaf) {
  $h = Read-Meta
  if ($h.ContainsKey($Leaf.ToLower())) { $h.Remove($Leaf.ToLower()); Save-Meta $h }
}

# Reads the parent file name straight from the VHDX header (no Hyper-V needed).
# Returns '' = not a differencing disk, '?' = differencing but unknown parent, $null = could not read.
function Get-VhdxParentFromHeader([string]$Path) {
  $buf = $null; $len = 0
  try {
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
      $len = [int][math]::Min($fs.Length, 8MB)
      $buf = New-Object byte[] $len
      $len = $fs.Read($buf, 0, $len)
    }
    finally { $fs.Dispose() }
  }
  catch { return $null }
  foreach ($off in 0, 1) {
    $t = [Text.Encoding]::Unicode.GetString($buf, $off, $len - $off)
    $i = $t.IndexOf('parent_linkage')
    if ($i -ge 0) {
      $m = [regex]::Match($t.Substring($i), '\\([^\\\x00-\x1F]{1,200}?\.vhdx)', 'IgnoreCase')
      if ($m.Success) { return $m.Groups[1].Value }
      return '?'
    }
  }
  return ''
}

# ==========================================================================
#  Boot configuration (BCD)
# ==========================================================================
function Get-BootEntries([string]$Which = 'osloader', [string]$Store = '') {
  $ErrorActionPreference = 'Continue'
  if ($Store) { $o = & $BcdEdit /store $Store /enum $Which /v 2>&1 | Out-String }
  else { $o = & $BcdEdit /enum $Which /v 2>&1 | Out-String }
  $list = @()
  foreach ($block in ($o -split '\r?\n\s*\r?\n')) {
    $kv = @()
    foreach ($l in ($block -split '\r?\n')) {
      if ($l -match '^(\S+)\s{2,}(\S.*)$') { $kv += , @($Matches[1], $Matches[2].Trim()) }
    }
    if ($kv.Count -lt 2) { continue }
    $id = [regex]::Match($kv[0][1], $GuidRx)
    if (-not $id.Success) { continue }
    $desc = $null
    foreach ($p in $kv) { if ($p[0] -match '^(description|beschreibung|opis|descripci|popis|omschrijving|descrizione)') { $desc = $p[1]; break } }
    if (-not $desc -and $kv.Count -ge 4) { $desc = $kv[3][1] }
    $vhd = $null; $dev = $kv[1][1]
    foreach ($p in $kv) {
      $m = [regex]::Match($p[1], 'vhd=\[([A-Za-z]:)\]([^,]+)')
      if ($m.Success) { $vhd = $m.Groups[1].Value.ToUpper() + $m.Groups[2].Value.Trim(); $dev = $p[1]; break }
    }
    $list += [pscustomobject]@{ Id = $id.Value; Description = $desc; Device = $dev; VhdPath = $vhd }
  }
  return , $list
}

function Get-RunningVhd {
  $c = Get-BootEntries '{current}'
  if ($c.Count) { return $c[0].VhdPath }
  return $null
}

# ---- boot configuration backups -------------------------------------------
# Files: <VHD folder>\bcd-backups\bcd-YYYYMMDD-HHMMSS_<reason>   (the time is read from the name)
function Get-BackupDir {
  $d = Join-Path (Get-VhdFolder) 'bcd-backups'
  New-Item -ItemType Directory -Path $d -Force | Out-Null
  return $d
}

function ConvertTo-Slug([string]$Text, [int]$Max = 40) {
  $s = ($Text.ToLower() -replace '[^a-z0-9]+', '-').Trim('-')
  if ($s.Length -gt $Max) { $s = $s.Substring(0, $Max).Trim('-') }
  return $s
}

function Get-BcdText {
  $ErrorActionPreference = 'Continue'
  return (& $BcdEdit /enum all /v 2>&1 | Out-String)
}

# Automatic calls (no -Force): at most one backup per action, and none if nothing changed since the last one.
function Backup-Bcd([string]$Reason = '', [switch]$Force) {
  if (-not $Force -and $script:BackedUpThisAction) { return }
  $text = Get-BcdText
  if (-not $Force -and $script:LastBackupFile -and $text -eq $script:LastBcdText -and (Test-Path -LiteralPath $script:LastBackupFile)) {
    $script:BackedUpThisAction = $true
    return
  }
  if (-not $Reason) { $Reason = $script:CurrentAction }
  $slug = ConvertTo-Slug $Reason
  $dir = Get-BackupDir
  $base = 'bcd-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
  if ($slug) { $base += "_$slug" }
  $file = Join-Path $dir $base; $n = 2
  while (Test-Path -LiteralPath $file) { $file = Join-Path $dir "$base-$n"; $n++ }
  Invoke-Bcd @('/export', $file) | Out-Null
  $script:BackedUpThisAction = $true
  $script:LastBcdText = $text
  $script:LastBackupFile = $file
  Write-Log "Boot configuration backed up: $(Split-Path $file -Leaf)"
  Remove-OldBackups
}

function Get-BcdBackups {
  $list = @()
  $dir = Join-Path (Get-VhdFolder) 'bcd-backups'
  if (-not (Test-Path -LiteralPath $dir)) { return , $list }
  foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue)) {
    $m = [regex]::Match($f.Name, '^bcd-(\d{8})-(\d{6})(?:_(.*))?$')
    if (-not $m.Success) { continue }
    try { $t = [datetime]::ParseExact($m.Groups[1].Value + $m.Groups[2].Value, 'yyyyMMddHHmmss', $null) } catch { continue }
    $list += [pscustomobject]@{ Path = $f.FullName; Name = $f.Name; Time = $t; Reason = $m.Groups[3].Value; SizeKB = [math]::Round($f.Length / 1KB) }
  }
  return , @($list | Sort-Object Time -Descending)
}

function Remove-OldBackups {
  try {
    $auto = @(Get-BcdBackups | Where-Object { $_.Reason -notmatch '^manual' })
    if ($auto.Count -gt $script:KeepBackups) {
      foreach ($b in ($auto | Select-Object -Skip $script:KeepBackups)) { Remove-Item -LiteralPath $b.Path -Force -ErrorAction SilentlyContinue }
      Write-Log "Removed $($auto.Count - $script:KeepBackups) old automatic backup(s) (keeping the newest $($script:KeepBackups))."
    }
  }
  catch {}
}

function Get-BackupInfo($b) {
  $old = Get-BootEntries 'osloader' $b.Path
  $cur = Get-BootEntries
  $def = Get-BootEntries '{default}' $b.Path
  $lines = @("Backup of $($b.Time.ToString('yyyy-MM-dd HH:mm:ss'))  -  $(if ($b.Reason) { $b.Reason } else { 'older backup' })")
  $defName = '?'; if ($def.Count) { $defName = $def[0].Description }
  $lines += "Default at that time: $defName"
  $to = & $BcdEdit /store $b.Path /enum '{bootmgr}' 2>$null | Out-String
  $m = [regex]::Match($to, '(?im)^timeout\s+(\d+)')
  if ($m.Success) { $lines += "Boot menu wait: $($m.Groups[1].Value) s" }
  $lines += ''
  $lines += "Entries in this backup ($($old.Count)):"
  foreach ($e in $old) {
    $w = ''
    if ($e.VhdPath -and -not (Test-Path -LiteralPath $e.VhdPath)) { $w = '   [FILE MISSING]' }
    $lines += "  - $($e.Description)   $(if ($e.VhdPath) { $e.VhdPath } else { '(physical disk)' })$w"
  }
  $oldIds = @($old | ForEach-Object { $_.Id }); $curIds = @($cur | ForEach-Object { $_.Id })
  $gain = @($old | Where-Object { $curIds -notcontains $_.Id }); $lose = @($cur | Where-Object { $oldIds -notcontains $_.Id })
  $lines += ''
  $lines += 'Restoring it would:'
  if (-not $gain.Count -and -not $lose.Count) { $lines += '  - keep the same set of entries (names, default or wait time may change)' }
  foreach ($e in $gain) { $lines += "  + bring back entry '$($e.Description)'" }
  foreach ($e in $lose) { $lines += "  - remove entry '$($e.Description)'" }
  return ($lines -join "`r`n")
}

function Get-SelectedBackups {
  if ($script:BackupList.SelectedItems.Count -eq 0) { throw 'Select a backup in the list first.' }
  return @($script:BackupList.SelectedItems | ForEach-Object { $_.Tag })
}

function Update-BackupList {
  $script:BackupList.BeginUpdate()
  $script:BackupList.Items.Clear()
  try {
    foreach ($b in (Get-BcdBackups)) {
      $it = New-Object System.Windows.Forms.ListViewItem($b.Time.ToString('yyyy-MM-dd HH:mm:ss'))
      $r = $b.Reason; if (-not $r) { $r = '(older backup)' }
      [void]$it.SubItems.Add($r)
      [void]$it.SubItems.Add("$($b.SizeKB) KB")
      $it.Tag = $b
      if ($b.Reason -match '^manual') { $it.ForeColor = [System.Drawing.Color]::DarkBlue }
      [void]$script:BackupList.Items.Add($it)
    }
  }
  finally { $script:BackupList.EndUpdate() }
  $script:BackupInfo.Text = ''
  if ($script:BackupList.Items.Count) { $script:BackupList.Items[0].Selected = $true }
}

function Restore-BcdBackup {
  $sel = Get-SelectedBackups
  if ($sel.Count -ne 1) { throw 'Select exactly one backup to restore.' }
  $b = $sel[0]
  $info = Get-BackupInfo $b
  if (-not (Confirm-Action "Replace the ENTIRE boot menu configuration with the backup from $($b.Time.ToString('yyyy-MM-dd HH:mm:ss'))?`r`n`r`n$info`r`n`r`nVHDX files are not touched. A backup of the current state is made first, so you can undo this." 'Restore boot configuration')) { return }
  Backup-Bcd -Reason 'before-restore' -Force
  Invoke-Bcd @('/import', $b.Path) | Out-Null
  $script:LastBcdText = $null
  Write-Log "Boot configuration restored from $($b.Name)"
  Update-All
  Show-Info 'Boot configuration restored. The previous state was saved as a "before-restore" backup.' 'Restore'
}

function New-BootEntry([string]$VhdPath, [string]$Label) {
  if (-not $Label) { $Label = 'Win - ' + [IO.Path]::GetFileNameWithoutExtension($VhdPath) }
  $o = Invoke-Bcd @('/copy', '{current}', '/d', $Label)
  $m = [regex]::Match($o, $GuidRx)
  if (-not $m.Success) { throw "Could not read the new boot entry id from bcdedit: $o" }
  $g = $m.Value
  $dev = ConvertTo-BcdVhd $VhdPath
  Invoke-Bcd @('/set', $g, 'device', $dev)   | Out-Null
  Invoke-Bcd @('/set', $g, 'osdevice', $dev) | Out-Null
  try { Invoke-Bcd @('/set', $g, 'recoveryenabled', 'No')       | Out-Null } catch {}
  try { Invoke-Bcd @('/deletevalue', $g, 'recoverysequence')    | Out-Null } catch {}
  try { Invoke-Bcd @('/deletevalue', $g, 'resumeobject')        | Out-Null } catch {}
  try { Invoke-Bcd @('/displayorder', $g, '/addlast')           | Out-Null } catch {}
  Write-Log "Boot menu entry '$Label' $g -> $VhdPath"
  return $g
}

function Start-RestartInto([string]$Id, [string]$Label) {
  Invoke-Bcd @('/bootsequence', $Id) | Out-Null
  Write-Log "Next restart (one time only) will boot '$Label'."
  if (Confirm-Action "The next restart will boot into '$Label' (one time only; afterwards the normal default is used again).`r`n`r`nRestart now? Save your work first." 'Restart') {
    Write-Log 'Restarting in 5 seconds...'
    & (Join-Path $Sys32 'shutdown.exe') /r /t 5
  }
}

# Desktop shortcut that restarts into one environment (asks for confirmation in a Windows
# dialog with "Restart now" / "Cancel", then bcdedit /bootsequence + restart). It runs a small
# .ps1 kept in <VHD folder>\shortcuts with a hidden console, and is flagged "Run as
# administrator" because bcdedit needs elevation.
function New-RestartShortcut([string]$Id, [string]$Label, [string]$EnvName) {
  $dir = Join-Path (Get-VhdFolder) 'shortcuts'
  New-Item -ItemType Directory -Path $dir -Force | Out-Null
  $safe = ($EnvName -replace '[\\/:*?"<>|%^&!]', '_').Trim()
  if (-not $safe) { $safe = 'environment' }
  $q = { param($s) "'" + ($s -replace "'", "''") + "'" }   # PowerShell single-quoted literal
  $ps1Path = Join-Path $dir "Restart into $safe.ps1"
  $oldCmd = Join-Path $dir "Restart into $safe.cmd"         # shortcuts made by older versions
  if (Test-Path -LiteralPath $oldCmd) { Remove-Item -LiteralPath $oldCmd -Force -ErrorAction SilentlyContinue }
  $script = @"
# Generated by VHDX Manager: restarts the PC into '$($Label -replace "[\r\n]", ' ')' once.
`$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()
`$label   = $(& $q $Label)
`$bootId  = $(& $q $Id)
`$bcdedit = $(& $q $BcdEdit)
`$shutdwn = $(& $q (Join-Path $Sys32 'shutdown.exe'))

`$f = New-Object System.Windows.Forms.Form
`$f.Text = "Restart into `$label"
`$f.FormBorderStyle = 'FixedDialog'; `$f.MaximizeBox = `$false; `$f.MinimizeBox = `$false
`$f.StartPosition = 'CenterScreen'; `$f.TopMost = `$true; `$f.ShowInTaskbar = `$true
`$f.AutoScaleMode = 'Font'; `$f.Font = New-Object System.Drawing.Font('Segoe UI', 9)
`$f.AutoSize = `$true; `$f.AutoSizeMode = 'GrowAndShrink'; `$f.Padding = New-Object System.Windows.Forms.Padding(12)
`$f.Icon = [System.Drawing.SystemIcons]::Question

`$t = New-Object System.Windows.Forms.TableLayoutPanel
`$t.AutoSize = `$true; `$t.ColumnCount = 2; `$t.RowCount = 2
`$pic = New-Object System.Windows.Forms.PictureBox
`$pic.Image = [System.Drawing.SystemIcons]::Warning.ToBitmap(); `$pic.SizeMode = 'AutoSize'
`$pic.Margin = New-Object System.Windows.Forms.Padding(0, 0, 12, 0)
`$msg = New-Object System.Windows.Forms.Label
`$msg.AutoSize = `$true; `$msg.UseMnemonic = `$false; `$msg.MaximumSize = New-Object System.Drawing.Size(420, 0)
`$msg.Text = "The PC will restart into:`r`n`r`n    `$label`r`n`r`nThis is for one restart only; the normal default boot is not changed.`r`nSave your work first."
`$msg.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 16)
`$btns = New-Object System.Windows.Forms.FlowLayoutPanel
`$btns.FlowDirection = 'RightToLeft'; `$btns.AutoSize = `$true; `$btns.Dock = 'Fill'; `$btns.Margin = New-Object System.Windows.Forms.Padding(0)
`$cancel = New-Object System.Windows.Forms.Button
`$cancel.Text = 'Cancel'; `$cancel.DialogResult = 'Cancel'; `$cancel.AutoSize = `$true; `$cancel.MinimumSize = New-Object System.Drawing.Size(90, 28)
`$ok = New-Object System.Windows.Forms.Button
`$ok.Text = 'Restart now'; `$ok.DialogResult = 'OK'; `$ok.AutoSize = `$true; `$ok.MinimumSize = New-Object System.Drawing.Size(100, 28)
`$btns.Controls.AddRange(@(`$cancel, `$ok))
`$t.Controls.Add(`$pic, 0, 0); `$t.Controls.Add(`$msg, 1, 0); `$t.Controls.Add(`$btns, 0, 1); `$t.SetColumnSpan(`$btns, 2)
`$f.Controls.Add(`$t)
`$f.AcceptButton = `$ok; `$f.CancelButton = `$cancel
`$f.Add_Shown({ `$f.Activate(); `$ok.Focus() })
if (`$f.ShowDialog() -ne 'OK') { exit 1 }

& `$bcdedit /bootsequence `$bootId | Out-Null
if (`$LASTEXITCODE -ne 0) {
  [void][System.Windows.Forms.MessageBox]::Show("Could not set the boot sequence. The boot menu entry for '`$label' may have been removed.`r`n`r`nOpen VHDX Manager and create the shortcut again.", 'Restart into environment', 'OK', 'Error')
  exit 1
}
& `$shutdwn /r /t 5
"@
  # UTF-8 with BOM so Windows PowerShell 5.1 reads non-ASCII names correctly
  [IO.File]::WriteAllText($ps1Path, $script, (New-Object System.Text.UTF8Encoding($true)))

  $lnkPath = Join-Path ([Environment]::GetFolderPath('Desktop')) "Restart into $safe.lnk"
  $sh = New-Object -ComObject WScript.Shell
  $lnk = $sh.CreateShortcut($lnkPath)
  $lnk.TargetPath = $PsExe
  $lnk.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ps1Path`""
  $lnk.WindowStyle = 7   # start minimized so the console does not flash
  $lnk.WorkingDirectory = $Sys32
  $lnk.IconLocation = (Join-Path $Sys32 'shell32.dll') + ',27'
  $lnk.Description = "Restart into $shown (one time)"
  $lnk.Save()
  [void][Runtime.InteropServices.Marshal]::ReleaseComObject($sh)

  # set the "Run as administrator" flag (bit 0x20 of the byte at offset 0x15)
  $bytes = [IO.File]::ReadAllBytes($lnkPath)
  $bytes[0x15] = $bytes[0x15] -bor 0x20
  [IO.File]::WriteAllBytes($lnkPath, $bytes)
  Write-Log "Desktop shortcut created: $lnkPath"
  return $lnkPath
}

# ==========================================================================
#  Registry tweak: stop dynamic VHDX expanding to full size at boot
# ==========================================================================
function Set-NoExpandOffline([string]$WinRoot) {
  $hive = Join-Path $WinRoot 'Windows\System32\config\SYSTEM'
  if (-not (Test-Path -LiteralPath $hive)) { throw "No Windows registry found at $hive" }
  $ErrorActionPreference = 'Continue'
  $key = 'HKLM\VHDMGR_OFFLINE'
  & $RegExe load $key $hive 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) { throw 'Could not load the offline registry of that Windows.' }
  try {
    $sets = & $RegExe query $key 2>$null | Where-Object { $_ -match '\\ControlSet\d{3}\s*$' }
    foreach ($s in $sets) {
      & $RegExe add ($s.Trim() + '\Services\FsDepends\Parameters') /v VirtualDiskExpandOnMount /t REG_DWORD /d 4 /f 2>&1 | Out-Null
      Write-Log "    VirtualDiskExpandOnMount = 4 in $($s.Trim())"
    }
  }
  finally {
    [gc]::Collect(); Start-Sleep -Milliseconds 700
    & $RegExe unload $key 2>&1 | Out-Null
  }
}

function Set-NoExpandOnline {
  $ErrorActionPreference = 'Continue'
  & $RegExe add 'HKLM\SYSTEM\CurrentControlSet\Services\FsDepends\Parameters' /v VirtualDiskExpandOnMount /t REG_DWORD /d 4 /f 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) { throw 'Could not write the registry value.' }
  Write-Log 'VirtualDiskExpandOnMount = 4 set in the running Windows.'
}

function Mount-Vhdx([string]$Path) {
  Write-Log "Attaching $Path"
  $img = Mount-DiskImage -ImagePath $Path -PassThru
  Start-Sleep -Seconds 1
  $disk = $img | Get-Disk
  $part = Get-Partition -DiskNumber $disk.Number | Sort-Object Size -Descending | Select-Object -First 1
  if ("$($part.DriveLetter)" -notmatch '^[A-Za-z]$') {
    $part | Add-PartitionAccessPath -AssignDriveLetter | Out-Null
    Start-Sleep -Seconds 1
    $part = Get-Partition -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber
  }
  if ("$($part.DriveLetter)" -notmatch '^[A-Za-z]$') { throw 'Could not give the VHDX a drive letter.' }
  return "$($part.DriveLetter):\"
}

function Dismount-Vhdx([string]$Path) {
  Write-Log "Detaching $Path"
  Dismount-DiskImage -ImagePath $Path | Out-Null
}

# ==========================================================================
#  System checks
# ==========================================================================
function Get-EncryptionStatus([string]$DriveLetter) {
  # returns $true = encrypted, $false = not encrypted, $null = unknown
  try {
    $vol = Get-CimInstance -Namespace 'root\cimv2\Security\MicrosoftVolumeEncryption' -ClassName Win32_EncryptableVolume -Filter "DriveLetter='$DriveLetter'" -ErrorAction Stop
    if (-not $vol) { return $false }
    $c = Invoke-CimMethod -InputObject $vol -MethodName GetConversionStatus -ErrorAction Stop
    return ($c.ConversionStatus -ne 0)
  }
  catch { return $null }
}

function Invoke-SystemCheck {
  # one list row per check: status (OK / WARN / FAIL / INFO), short title, detail text
  $rows = New-Object 'System.Collections.Generic.List[CheckItem]'
  $add = { param($s, $t, $m) $rows.Add([CheckItem]::new($s, $t, $m)) }

  if ($isAdmin) { & $add 'OK' 'Administrator rights' 'Running as administrator.' }
  else { & $add 'WARN' 'Administrator rights' 'Not running as administrator. Most actions will fail; start the tool with Start VHDX Manager.cmd and accept the UAC prompt.' }
  $os = Get-CimInstance Win32_OperatingSystem
  $osMsg = "This Windows: {0} (build {1})" -f $os.Caption, $os.BuildNumber
  if ($os.Caption -match 'Home') {
    & $add 'WARN' 'Windows edition' ($osMsg + ' Home edition. The Windows you put INSIDE the VHDX must be Pro, Enterprise or Education (pick that edition on the Create base page).')
  }
  else { & $add 'OK' 'Windows edition' $osMsg }

  if ($env:firmware_type -eq 'UEFI') { & $add 'OK' 'Firmware' 'Firmware: UEFI.' }
  else { & $add 'WARN' 'Firmware' "Firmware: $($env:firmware_type). This tool assumes UEFI." }

  $running = Get-RunningVhd
  if ($running) { & $add 'INFO' 'Boot source' "You are currently booted from a VHDX: $running" }
  else { & $add 'INFO' 'Boot source' 'You are currently booted from a normal (physical) Windows install.' }

  $folder = Get-VhdFolder
  $drive = New-Object IO.DriveInfo($folder.Substring(0, 1))
  if ($drive.DriveFormat -eq 'NTFS') { & $add 'OK' 'VHD folder drive' "VHD folder $folder is on an NTFS drive." }
  else { & $add 'FAIL' 'VHD folder drive' "VHD folder drive is $($drive.DriveFormat). It must be NTFS." }
  $freeGB = [math]::Round($drive.AvailableFreeSpace / 1GB, 1)
  if ($freeGB -ge 150) { & $add 'OK' 'Free space' "Free space on $($drive.Name): $freeGB GB." }
  else { & $add 'WARN' 'Free space' "Free space on $($drive.Name): $freeGB GB. A dynamic VHDX can grow to its full size while booted - keep plenty free." }

  $enc = Get-EncryptionStatus $folder.Substring(0, 2)
  if ($enc -eq $true) { & $add 'FAIL' 'Drive encryption' "Drive $($folder.Substring(0,2)) is BitLocker / Device Encryption encrypted. Native VHDX boot does not work from an encrypted drive: use another (unencrypted) NTFS drive or turn encryption off." }
  elseif ($enc -eq $false) { & $add 'OK' 'Drive encryption' "Drive $($folder.Substring(0,2)) is not encrypted." }
  else { & $add 'WARN' 'Drive encryption' 'Could not read the BitLocker status. Check it with: manage-bde -status' }

  if ($script:HasHyperV) { & $add 'OK' 'Hyper-V module' 'Hyper-V PowerShell module found (used for exact disk info and standalone copies).' }
  else { & $add 'INFO' 'Hyper-V module' 'Hyper-V module not installed - not required, the tool works around it.' }

  $entries = Get-BootEntries
  $def = Get-BootEntries '{default}'
  & $add 'INFO' 'Boot menu' ("Boot menu has {0} Windows entr{1}. Default: {2}" -f $entries.Count, $(if ($entries.Count -eq 1) { 'y' } else { 'ies' }), $(if ($def.Count) { $def[0].Description } else { '?' }))

  $vhdx = @(Get-ChildItem -LiteralPath $folder -Filter *.vhdx -File -ErrorAction SilentlyContinue)
  & $add 'INFO' 'VHDX files in folder' "VHDX files in ${folder}: $($vhdx.Count)"

  $note = 'Hibernation and BitLocker do not work inside a VHDX-booted Windows, and Windows version upgrades (e.g. 24H2 -> 25H2) cannot be installed in place: build a new base from the new ISO instead. Monthly updates work normally.'
  $script:CheckList.SetResults($rows.ToArray(), $note)
  Write-Log 'System check complete (see the Check system page).'
}

# ==========================================================================
#  Step 2: create the base
# ==========================================================================
function Mount-Iso {
  $iso = $script:TxtIso.Text.Trim()
  if (-not $iso -or -not (Test-Path -LiteralPath $iso)) { throw 'Choose a Windows ISO file first (Browse...).' }
  $iso = (Resolve-Path -LiteralPath $iso).Path
  $img = Get-DiskImage -ImagePath $iso
  if (-not $img.Attached) {
    Write-Log "Mounting ISO $iso"
    Mount-DiskImage -ImagePath $iso | Out-Null
    $script:MountedIso = $iso
    Start-Sleep -Seconds 2
  }
  $vol = Get-DiskImage -ImagePath $iso | Get-Volume
  if ("$($vol.DriveLetter)" -notmatch '^[A-Za-z]$') { throw 'The ISO is mounted but has no drive letter.' }
  return "$($vol.DriveLetter):\"
}

function Dismount-Iso {
  if ($script:MountedIso) {
    try { Dismount-DiskImage -ImagePath $script:MountedIso | Out-Null; Write-Log 'ISO unmounted.' } catch {}
    $script:MountedIso = $null
  }
}

function Get-InstallImage([string]$Root) {
  foreach ($n in 'install.wim', 'install.esd') {
    $p = Join-Path $Root "sources\$n"
    if (Test-Path -LiteralPath $p) { return $p }
  }
  throw 'This ISO has no sources\install.wim or install.esd. Use an official Windows ISO from Microsoft.'
}

function Read-Editions {
  $root = Mount-Iso
  $wim = Get-InstallImage $root
  Write-Log "Reading editions from $wim"
  $imgs = @(Get-WindowsImage -ImagePath $wim)
  $script:CmbEdition.Items.Clear()
  foreach ($i in $imgs) { [void]$script:CmbEdition.Items.Add(('{0} - {1}' -f $i.ImageIndex, $i.ImageName)) }
  $pick = 0
  for ($k = 0; $k -lt $script:CmbEdition.Items.Count; $k++) {
    if ($script:CmbEdition.Items[$k] -match ' Pro$') { $pick = $k; break }
  }
  if ($script:CmbEdition.Items.Count) { $script:CmbEdition.SelectedIndex = $pick }
  Write-Log "Found $($imgs.Count) edition(s)."
  Update-IsoAnswerOption $root
}

# ---- answer file (autounattend.xml) support ----
# DISM /Apply-Image does not run Windows Setup, so autounattend.xml is never read by itself.
# We copy it to Windows\Panther\unattend.xml in the new image: Windows then processes the
# specialize / oobeSystem / offlineServicing passes on first boot (windowsPE-pass settings cannot apply).
function Get-IsoAnswerPath([string]$Root) {
  $p = Join-Path $Root 'autounattend.xml'
  if (Test-Path -LiteralPath $p) { return $p }
  return $null
}

function Update-IsoAnswerOption([string]$Root) {
  $p = Get-IsoAnswerPath $Root
  if ($p) {
    $script:ChkIsoAnswer.Enabled = $true
    $script:ChkIsoAnswer.Checked = $true
    $script:ChkIsoAnswer.Text = 'Use the autounattend.xml found in the ISO (and its $OEM$ folder, if any)'
    Write-Log 'This ISO contains an autounattend.xml - it will be applied unless you choose another answer file.'
  }
  else {
    $script:ChkIsoAnswer.Checked = $false
    $script:ChkIsoAnswer.Enabled = $false
    $script:ChkIsoAnswer.Text = 'No autounattend.xml found in the ISO'
  }
}

# Returns $null (no answer file) or @{ Path; Source; Passes; Ignored }. Throws if the file is unusable.
function Resolve-AnswerFile([string]$Root) {
  $ext = $script:TxtAnswer.Text.Trim().Trim('"')
  $path = $null; $source = ''
  if ($ext) {
    if (-not (Test-Path -LiteralPath $ext -PathType Leaf)) { throw "Answer file not found: $ext" }
    $path = (Resolve-Path -LiteralPath $ext).Path; $source = 'chosen file'
  }
  elseif ($script:ChkIsoAnswer.Checked) {
    $path = Get-IsoAnswerPath $Root; $source = 'ISO'
  }
  if (-not $path) { return $null }
  try { $xml = New-Object System.Xml.XmlDocument; $xml.Load($path) }
  catch { throw "The answer file is not valid XML: $($_.Exception.Message)" }
  $passes = @(); $ignored = @()
  foreach ($s in @($xml.DocumentElement.ChildNodes | Where-Object { $_.LocalName -eq 'settings' })) {
    $pass = $s.GetAttribute('pass')
    if ($passes -notcontains $pass) { $passes += $pass }
    if ($pass -eq 'windowsPE') {
      foreach ($c in @($s.ChildNodes | Where-Object { $_.LocalName -eq 'component' })) { $ignored += $c.GetAttribute('name') }
    }
  }
  if ($xml.DocumentElement.LocalName -ne 'unattend' -or -not $passes.Count) { throw 'This file is not a Windows answer file (no <unattend> / <settings> found).' }
  return @{ Path = $path; Source = $source; Passes = $passes; Ignored = $ignored }
}

function Install-AnswerFile($Answer, [string]$Root, [string]$Drive) {
  $panther = Join-Path $Drive 'Windows\Panther'
  New-Item -ItemType Directory -Force -Path $panther | Out-Null
  $dst = Join-Path $panther 'unattend.xml'
  Copy-Item -LiteralPath $Answer.Path -Destination $dst -Force
  (Get-Item -LiteralPath $dst).Attributes = 'Normal'
  Write-Log "Answer file ($($Answer.Source)) copied to $dst"
  if ($Answer.Source -eq 'ISO') {
    $oem = Join-Path $Root 'sources\$OEM$'
    foreach ($m in @(@('$$', (Join-Path $Drive 'Windows')), @('$1', $Drive))) {
      $src = Join-Path $oem $m[0]
      if (Test-Path -LiteralPath $src) {
        Write-Log "Copying `$OEM`$ folder $($m[0]) -> $($m[1])"
        Copy-Item -Path (Join-Path $src '*') -Destination $m[1] -Recurse -Force
      }
    }
  }
}

function New-BaseVhdx {
  $folder = Get-VhdFolder
  $name = $script:TxtBaseName.Text.Trim()
  if ($name -notmatch '^[A-Za-z0-9_-]{1,40}$') { throw 'File name: use only letters, numbers, - or _ (max 40).' }
  $path = Join-Path $folder "$name.vhdx"
  if (Test-Path -LiteralPath $path) { throw "$path already exists. Pick another file name." }
  $sel = [string]$script:CmbEdition.SelectedItem
  if ($sel -notmatch '^(\d+) - (.+)$') { throw 'Pick the Windows ISO, click "Read editions", then choose an edition.' }
  $index = $Matches[1]; $edition = $Matches[2]
  if ($edition -match 'Home') {
    if (-not (Confirm-Action "'$edition' does not support booting from a VHDX. Use Pro, Enterprise or Education.`r`n`r`nContinue anyway?")) { return }
  }
  $gb = [int]$script:NumSize.Value
  $label = $script:TxtBootLabel.Text.Trim()
  if (-not $label) { $label = "Win - $name" }

  $enc = Get-EncryptionStatus $folder.Substring(0, 2)
  if ($enc -eq $true) {
    if (-not (Confirm-Action "Drive $($folder.Substring(0,2)) is encrypted (BitLocker / Device Encryption). Booting from a VHDX stored there will FAIL.`r`n`r`nContinue anyway?")) { return }
  }
  $free = [math]::Round((New-Object IO.DriveInfo($folder.Substring(0, 1))).AvailableFreeSpace / 1GB, 1)
  if ($free -lt 25) { throw "Only $free GB free on $($folder.Substring(0,2)). You need at least about 25 GB." }
  if ($free -lt $gb -and -not $script:ChkNoExpand.Checked) {
    if (-not (Confirm-Action "Only $free GB is free, but a $gb GB dynamic VHDX expands to its full size while booted (it will fail to boot if the space is missing).`r`n`r`nTick the 'Don't expand' option or choose a smaller size. Continue anyway?")) { return }
  }

  $root = Mount-Iso
  $wim = Get-InstallImage $root
  $answer = Resolve-AnswerFile $root
  $answerText = 'none'
  if ($answer) {
    $answerText = "$($answer.Source) ($(Split-Path $answer.Path -Leaf)), passes: $($answer.Passes -join ', ')"
    if ($answer.Ignored.Count) { $answerText += "`r`n  NOTE: windowsPE-pass settings cannot apply (Setup is not run): $($answer.Ignored -join ', ')" }
  }
  $summary = "Create $path`r`n  Edition: $edition`r`n  Max size: $gb GB (file grows as needed)`r`n  Boot menu: $(if ($script:ChkAddBoot.Checked) { $label } else { 'not added' })`r`n  Answer file: $answerText`r`n`r`nThis takes about 5-15 minutes. Continue?"
  if (-not (Confirm-Action $summary 'Create base VHDX')) { return }

  $letter = Get-FreeLetter
  $volName = $name.Substring(0, [Math]::Min(32, $name.Length))
  Invoke-Diskpart @(
    "create vdisk file=`"$path`" maximum=$($gb * 1024) type=expandable",
    'attach vdisk',
    'create partition primary',
    "format fs=ntfs quick label=`"$volName`"",
    "assign letter=$letter"
  )
  $ok = $false
  try {
    Write-Log "Applying '$edition' into the VHDX (5-15 minutes, progress is shown above the log)..."
    Invoke-External -CommandLine ('"' + $Dism + '" /Apply-Image /ImageFile:"' + $wim + '" /Index:' + $index + ' /ApplyDir:' + $letter + ':\') | Out-Null
    if ($answer) { Install-AnswerFile $answer $root ($letter + ':\') }
    if ($script:ChkNoExpand.Checked) { Set-NoExpandOffline ($letter + ':\') }
    $ok = $true
  }
  finally {
    try { Invoke-Diskpart @("select vdisk file=`"$path`"", 'detach vdisk') } catch { Write-Log "Detach failed: $($_.Exception.Message)" }
    if (-not $ok -and (Test-Path -LiteralPath $path)) {
      if (Confirm-Action "Creating the base failed. Delete the incomplete file $path ?") {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        Write-Log 'Incomplete VHDX deleted.'
      }
    }
  }
  Set-MetaEntry "$name.vhdx" '' $gb
  $g = $null
  if ($script:ChkAddBoot.Checked) { $g = New-BootEntry $path $label }
  Dismount-Iso
  Update-EnvList; Update-BootList

  $setupHint = 'Finish Windows setup,'
  if ($answer) { $setupHint = 'Windows setup runs using your answer file (check it completes),' }
  $next = "Base created: $path`r`n`r`nNext steps:`r`n 1. Restart and choose '$label' in the boot menu.`r`n 2. $setupHint install drivers, Windows Update and the apps EVERY environment should have.`r`n 3. (Optional) run sysprep - see 'Copy sysprep command'.`r`n 4. Shut down, start your normal Windows, open this tool, go to the Environments page, select the base and click 'New environment from selected'."
  Show-Info $next 'Base created'
  if ($g) { Start-RestartInto $g $label }
}

# ==========================================================================
#  Step 3: environments
# ==========================================================================
function Get-Environments {
  $folder = Get-VhdFolder
  $meta = Read-Meta
  $entries = Get-BootEntries
  $running = Get-RunningVhd
  $envs = @()
  foreach ($f in @(Get-ChildItem -LiteralPath $folder -Filter *.vhdx -File -ErrorAction SilentlyContinue)) {
    $parent = $null; $maxGB = 0
    if ($script:HasHyperV) {
      try {
        $v = Get-VHD -Path $f.FullName -ErrorAction Stop
        if ($v.ParentPath) { $parent = Split-Path $v.ParentPath -Leaf } else { $parent = '' }
        $maxGB = [int][math]::Ceiling($v.Size / 1GB)
      }
      catch {}
    }
    if ($null -eq $parent) { $parent = Get-VhdxParentFromHeader $f.FullName }
    $m = $meta[$f.Name.ToLower()]
    if (($null -eq $parent -or $parent -eq '?') -and $m) { $parent = $m.parent }
    if (-not $maxGB -and $m) { $maxGB = $m.maxGB }
    $boot = @($entries | Where-Object { $_.VhdPath -and ($_.VhdPath -ieq $f.FullName) })
    $isRunning = [bool]($running -and ($running -ieq $f.FullName))
    $envs += [pscustomobject]@{
      Name = $f.BaseName; Leaf = $f.Name; Path = $f.FullName; Parent = $parent
      SizeGB = [math]::Round($f.Length / 1GB, 2); MaxGB = $maxGB; Boot = $boot
      IsRunning = $isRunning; ReadOnly = $f.IsReadOnly; Children = @(); Type = ''
    }
  }
  foreach ($e in $envs) {
    $e.Children = @($envs | Where-Object { $_.Parent -and ($_.Parent -ieq $e.Leaf) } | ForEach-Object { $_.Name })
    if ($e.Parent) { $e.Type = 'Child' }
    elseif ($e.Children.Count) { $e.Type = 'Base' }
    else { $e.Type = 'Standalone' }
  }
  return , $envs
}

function Update-EnvList {
  $script:EnvList.BeginUpdate()
  $script:EnvList.Items.Clear()
  try {
    foreach ($e in (Get-Environments)) {
      $it = New-Object System.Windows.Forms.ListViewItem($e.Name)
      $parentName = '-'
      if ($e.Parent) { $parentName = [IO.Path]::GetFileNameWithoutExtension($e.Parent) }
      $bootName = '(none)'
      if ($e.Boot.Count) { $bootName = ($e.Boot | ForEach-Object { $_.Description }) -join ', ' }
      $status = ''
      if ($e.IsRunning) { $status = 'RUNNING' } elseif ($e.ReadOnly) { $status = 'locked' }
      [void]$it.SubItems.Add($e.Type)
      [void]$it.SubItems.Add($parentName)
      [void]$it.SubItems.Add(('{0:N2} GB' -f $e.SizeGB))
      $maxText = '-'; if ($e.MaxGB) { $maxText = "$($e.MaxGB) GB" }
      [void]$it.SubItems.Add($maxText)
      [void]$it.SubItems.Add($bootName)
      [void]$it.SubItems.Add($status)
      $it.Tag = $e
      if ($e.IsRunning) { $it.ForeColor = [System.Drawing.Color]::DarkGreen }
      elseif ($e.Type -eq 'Base') { $it.ForeColor = [System.Drawing.Color]::DarkBlue }
      [void]$script:EnvList.Items.Add($it)
    }
  }
  finally { $script:EnvList.EndUpdate() }
}

function Get-SelectedEnv {
  if ($script:EnvList.SelectedItems.Count -eq 0) { throw 'Select an environment in the list first.' }
  $name = $script:EnvList.SelectedItems[0].Tag.Name
  $e = (Get-Environments) | Where-Object { $_.Name -eq $name } | Select-Object -First 1
  if (-not $e) { throw "'$name' no longer exists. Click the active folder in the VHD locations list to refresh." }
  return $e
}

function Assert-NotRunning($e) {
  if ($e.IsRunning) { throw "'$($e.Name)' is the Windows you are running right now. Start a different Windows (e.g. your normal one) to do this." }
}

function Assert-NoChildren($e) {
  if ($e.Children.Count) { throw "'$($e.Name)' is the base (parent) of: $($e.Children -join ', '). Changing it would corrupt those environments." }
}

function Get-EnvSummary($e) {
  $lines = @()
  switch ($e.Type) {
    'Base' { $lines += "BASE image - parent of: $($e.Children -join ', '). Never boot or change it." }
    'Child' { $lines += "Environment built on '$([IO.Path]::GetFileNameWithoutExtension($e.Parent))'. Stores only its own changes ($($e.SizeGB) GB)." }
    'Standalone' { $lines += "Standalone disk (no parent). Size on disk: $($e.SizeGB) GB." }
  }
  if ($e.Boot.Count) { $lines += 'Boot menu: ' + (($e.Boot | ForEach-Object { $_.Description }) -join ', ') }
  else { $lines += 'Not in the boot menu.' }
  if ($e.IsRunning) { $lines += 'This is the Windows you are running now.' }
  if ($e.ReadOnly) { $lines += 'File is locked (read-only).' }
  $lines += $e.Path
  return ($lines -join "`r`n")
}

function Lock-Env($e) {
  foreach ($b in $e.Boot) { Invoke-Bcd @('/delete', $b.Id) | Out-Null; Write-Log "Removed boot entry '$($b.Description)'" }
  Set-ItemProperty -LiteralPath $e.Path -Name IsReadOnly -Value $true
  Write-Log "'$($e.Name)' is now read-only and hidden from the boot menu."
}

function New-ChildEnv {
  $p = Get-SelectedEnv
  Assert-NotRunning $p
  if ($p.Type -eq 'Child') {
    if (-not (Confirm-Action "'$($p.Name)' is itself built on another disk. Building a new environment on top of it FREEZES '$($p.Name)': you must never boot or change it again.`r`n`r`nUsually you want to select the BASE instead. Continue anyway?")) { return }
  }
  $folder = Get-VhdFolder
  $name = Read-Text "Name for the new environment (letters, numbers, - or _), e.g. work, gaming, sandbox:" 'New environment' ''
  if (-not $name) { return }
  if ($name -notmatch '^[A-Za-z0-9_-]{1,40}$') { throw 'Use only letters, numbers, - or _.' }
  $path = Join-Path $folder "$name.vhdx"
  if (Test-Path -LiteralPath $path) { throw "$path already exists." }
  $label = Read-Text 'Name to show in the boot menu:' 'Boot menu name' "Win - $name"
  if (-not $label) { $label = "Win - $name" }

  Invoke-Diskpart @("create vdisk file=`"$path`" parent=`"$($p.Path)`"")
  Set-MetaEntry "$name.vhdx" $p.Leaf $p.MaxGB
  New-BootEntry $path $label | Out-Null
  Write-Log "Environment '$name' created on top of '$($p.Name)'."

  if ($p.Boot.Count -or -not $p.ReadOnly) {
    if (Confirm-Action "Lock '$($p.Name)' now? (recommended)`r`n`r`nIt becomes read-only and is removed from the boot menu, so it can't be booted or changed by accident - that would corrupt '$name'.") {
      $pName = $p.Name
      $p = (Get-Environments) | Where-Object { $_.Name -eq $pName } | Select-Object -First 1
      Lock-Env $p
    }
  }
}

function Save-Snapshot {
  $e = Get-SelectedEnv
  Assert-NotRunning $e
  $dir = Join-Path (Get-VhdFolder) 'snapshots'
  New-Item -ItemType Directory -Path $dir -Force | Out-Null
  $note = Read-Text 'Optional short note for this snapshot (e.g. before-driver-update). Leave empty for none:' 'Snapshot' ''
  $note = ($note -replace '[^A-Za-z0-9_-]', '-').Trim('-')
  $file = '{0}__{1}' -f $e.Name, (Get-Date -Format 'yyyyMMdd-HHmmss')
  if ($note) { $file += "_$note" }
  $dest = Join-Path $dir "$file.vhdx"
  Write-Log "Copying $($e.SizeGB) GB to $dest ..."
  Invoke-External -CommandLine ('copy /y "' + $e.Path + '" "' + $dest + '"') -Silent | Out-Null
  Set-ItemProperty -LiteralPath $dest -Name IsReadOnly -Value $false
  Write-Log "Snapshot saved: $dest"
}

function Restore-Snapshot {
  $e = Get-SelectedEnv
  Assert-NotRunning $e
  Assert-NoChildren $e
  $dir = Join-Path (Get-VhdFolder) 'snapshots'
  if (-not (Test-Path -LiteralPath $dir)) { throw "No snapshots yet ($dir does not exist)." }
  $dlg = New-Object System.Windows.Forms.OpenFileDialog
  $dlg.InitialDirectory = $dir
  $dlg.Filter = "Snapshots of $($e.Name)|$($e.Name)__*.vhdx|All VHDX files|*.vhdx"
  $dlg.Title = "Choose a snapshot to restore into '$($e.Name)'"
  if ($dlg.ShowDialog($script:Form) -ne [System.Windows.Forms.DialogResult]::OK) { return }
  if (-not (Confirm-Action "Replace '$($e.Name)' with:`r`n$([IO.Path]::GetFileName($dlg.FileName))`r`n`r`nEverything changed in '$($e.Name)' since that snapshot will be lost.")) { return }
  if ($e.ReadOnly) { Set-ItemProperty -LiteralPath $e.Path -Name IsReadOnly -Value $false }
  Invoke-External -CommandLine ('copy /y "' + $dlg.FileName + '" "' + $e.Path + '"') -Silent | Out-Null
  Set-ItemProperty -LiteralPath $e.Path -Name IsReadOnly -Value $false
  Write-Log "'$($e.Name)' restored from $($dlg.FileName)"
}

function Reset-Env {
  $e = Get-SelectedEnv
  Assert-NotRunning $e
  Assert-NoChildren $e
  if ($e.Type -ne 'Child' -or $e.Parent -eq '?') { throw "Reset only works for environments built on a base. '$($e.Name)' has no known parent." }
  $parentPath = Join-Path (Get-VhdFolder) $e.Parent
  if (-not (Test-Path -LiteralPath $parentPath)) { throw "The parent $parentPath is missing." }
  if (-not (Confirm-Action "Reset '$($e.Name)' to a fresh copy of '$([IO.Path]::GetFileNameWithoutExtension($e.Parent))'?`r`n`r`nEVERYTHING installed or saved inside '$($e.Name)' will be erased. (Take a snapshot first if unsure.)" 'Reset environment')) { return }
  Remove-Item -LiteralPath $e.Path -Force
  Invoke-Diskpart @("create vdisk file=`"$($e.Path)`" parent=`"$parentPath`"")
  Write-Log "'$($e.Name)' reset. Its boot menu entry still works."
}

# Estimated size of the merged disk: file sizes of an environment and its whole parent chain.
# Returns 0 (= unknown, bar stays indeterminate) when a parent file cannot be found.
function Get-ChainBytes($e) {
  try {
    $dir = Split-Path $e.Path -Parent
    $total = [long](Get-Item -LiteralPath $e.Path -ErrorAction Stop).Length
    $parent = $e.Parent
    for ($i = 0; $i -lt 12 -and $parent; $i++) {
      if ($parent -eq '?') { return [long]0 }
      $pp = Join-Path $dir (Split-Path $parent -Leaf)
      if (-not (Test-Path -LiteralPath $pp)) { return [long]0 }
      $total += [long](Get-Item -LiteralPath $pp -ErrorAction Stop).Length
      $parent = Get-VhdxParentFromHeader $pp
      if ($null -eq $parent) { return [long]0 }
    }
    return $total
  }
  catch { return [long]0 }
}

function New-StandaloneCopy {
  $e = Get-SelectedEnv
  Assert-NotRunning $e
  $folder = Get-VhdFolder
  $name = Read-Text "Name for the independent copy of '$($e.Name)':" 'Standalone copy' "$($e.Name)-standalone"
  if (-not $name) { return }
  if ($name -notmatch '^[A-Za-z0-9_-]{1,40}$') { throw 'Use only letters, numbers, - or _.' }
  $path = Join-Path $folder "$name.vhdx"
  if (Test-Path -LiteralPath $path) { throw "$path already exists." }
  $gb = $e.MaxGB

  if ($e.Type -ne 'Child') {
    Write-Log "'$($e.Name)' has no parent - making a plain copy."
    Show-Progress 'Creating standalone copy...'
    $srcLen = 0; try { $srcLen = (Get-Item -LiteralPath $e.Path -ErrorAction Stop).Length } catch {}
    Invoke-External -CommandLine ('copy /y "' + $e.Path + '" "' + $path + '"') -Silent -ProgressFile $path -ProgressTotalBytes $srcLen | Out-Null
    Set-ItemProperty -LiteralPath $path -Name IsReadOnly -Value $false
  }
  elseif ($script:HasHyperV) {
    Write-Log 'Merging the environment and its base into one file with Convert-VHD...'
    $cmd = '"' + $PsExe + '" -NoProfile -Command "Convert-VHD -Path ''' + $e.Path + ''' -DestinationPath ''' + $path + ''' -VHDType Dynamic"'
    Show-Progress 'Creating standalone copy...'
    Invoke-External -CommandLine $cmd -ProgressFile $path -ProgressTotalBytes (Get-ChainBytes $e) | Out-Null
  }
  else {
    if (-not $gb) {
      $t = Read-Text "Maximum size of the base disk in GB (the new disk must be at least this big):" 'Size' '100'
      if (-not ($t -as [int])) { return }
      $gb = [int]$t
    }
    Write-Log 'Merging the environment and its base into one file with diskpart...'
    Show-Progress 'Creating standalone copy...'
    Invoke-Diskpart @("create vdisk file=`"$path`" source=`"$($e.Path)`" type=expandable maximum=$($gb * 1024)") -ProgressFile $path -ProgressTotalBytes (Get-ChainBytes $e)
  }
  Set-MetaEntry "$name.vhdx" '' $gb
  Write-Log "Standalone copy created: $path"
  if (Confirm-Action "Add '$name' to the boot menu?") { New-BootEntry $path "Win - $name" | Out-Null }
}

function Remove-Env {
  $e = Get-SelectedEnv
  Assert-NotRunning $e
  Assert-NoChildren $e
  if (-not (Confirm-Action "Permanently DELETE '$($e.Name)' ($($e.SizeGB) GB) and its boot menu entries?`r`n`r`n$($e.Path)" 'Delete environment')) { return }
  foreach ($b in $e.Boot) { Invoke-Bcd @('/delete', $b.Id) | Out-Null; Write-Log "Removed boot entry '$($b.Description)'" }
  Remove-Item -LiteralPath $e.Path -Force
  Remove-MetaEntry $e.Leaf
  Write-Log "Deleted $($e.Path)"
  $snapDir = Join-Path (Get-VhdFolder) 'snapshots'
  $snaps = @(Get-ChildItem -LiteralPath $snapDir -Filter "$($e.Name)__*.vhdx" -File -ErrorAction SilentlyContinue)
  if ($snaps.Count -and (Confirm-Action "Also delete its $($snaps.Count) snapshot(s)?")) {
    $snaps | Remove-Item -Force
    Write-Log "Deleted $($snaps.Count) snapshot(s)."
  }
}

function Get-EnvBootEntry($e, [switch]$OfferToAdd) {
  if ($e.Boot.Count) { return $e.Boot[0] }
  if ($OfferToAdd -and (Confirm-Action "'$($e.Name)' is not in the boot menu. Add it now?")) {
    Assert-NoChildren $e
    $g = New-BootEntry $e.Path "Win - $($e.Name)"
    return [pscustomobject]@{ Id = $g; Description = "Win - $($e.Name)" }
  }
  throw "'$($e.Name)' is not in the boot menu."
}

function Switch-EnvLock {
  $e = Get-SelectedEnv
  if ($e.ReadOnly) {
    Assert-NoChildren $e
    Set-ItemProperty -LiteralPath $e.Path -Name IsReadOnly -Value $false
    Write-Log "'$($e.Name)' unlocked (writable)."
  }
  else {
    Assert-NotRunning $e
    if (-not (Confirm-Action "Lock '$($e.Name)'? It becomes read-only and its boot menu entries are removed.")) { return }
    Lock-Env $e
  }
}

function Disable-EnvExpand {
  $e = Get-SelectedEnv
  Assert-NoChildren $e
  if (-not (Confirm-Action "Stop '$($e.Name)' from growing to its full maximum size while booted?`r`n`r`nSaves disk space, but if the physical drive ever fills up, that Windows will crash. Keep free space.")) { return }
  if ($e.IsRunning) { Set-NoExpandOnline; return }
  $root = Mount-Vhdx $e.Path
  try { Set-NoExpandOffline $root } finally { Dismount-Vhdx $e.Path }
  Write-Log "Done for '$($e.Name)'."
}

# ---- change the maximum size of a disk ----
# Half of the free space, in whole GB (floor). Callers clamp it to their own limits.
function Get-HalfFreeGB([double]$FreeBytes) {
  return [int][math]::Min(1000000, [math]::Floor($FreeBytes / 1GB / 2))
}

# Suggested new max size for an existing disk: 50% of the free space (max 4000), but only if it is bigger than the current size; else 0.
function Get-SuggestedMaxGB([double]$FreeBytes, [int]$CurrentGB) {
  $s = [int][math]::Min(4000, (Get-HalfFreeGB $FreeBytes))
  if ($s -gt $CurrentGB) { return $s }
  return 0
}

# Parses the size typed by the user: integer 40..4000, otherwise throws.
function Convert-MaxGBInput([string]$Text) {
  if ($Text -notmatch '^\d{1,5}$') { throw 'Please enter the size as a whole number of GB (digits only), between 40 and 4000.' }
  $n = [int]$Text
  if ($n -lt 40 -or $n -gt 4000) { throw 'The size must be between 40 and 4000 GB.' }
  return $n
}

function Set-EnvMaxSize {
  $e = Get-SelectedEnv
  Assert-NotRunning $e
  if ($e.Type -eq 'Child') {
    throw "'$($e.Name)' is a differencing disk built on '$([IO.Path]::GetFileNameWithoutExtension($e.Parent))'. Differencing disks cannot be resized.`r`n`r`nUse 'Make standalone copy' first, then change the size of the copy."
  }
  if ($e.Children.Count) {
    throw "'$($e.Name)' is the base of: $($e.Children -join ', '). A base with environments built on it cannot be resized (that would corrupt them).`r`n`r`nUse 'Make standalone copy' on one of those environments, then change the size of the copy."
  }
  if ($e.ReadOnly) { throw "'$($e.Name)' is locked (read-only). Use 'Lock / unlock' to unlock it first, then try again." }
  $img = $null
  try { $img = Get-DiskImage -ImagePath $e.Path -ErrorAction Stop } catch {}
  if ($img -and $img.Attached) { throw "'$($e.Name)' is currently attached (mounted) in Windows. Detach it (Disk Management > Detach VHD) and try again." }

  $cur = [int]$e.MaxGB
  if ($cur -le 0) {
    try { $cur = [int][math]::Ceiling($img.Size / 1GB) } catch {}
  }
  if ($cur -le 0) { throw "Could not determine the current maximum size of '$($e.Name)'." }

  $drv = $e.Path.Substring(0, 2).ToUpper()
  $freeBytes = (New-Object IO.DriveInfo($e.Path.Substring(0, 1))).AvailableFreeSpace
  $freeGB = [math]::Round($freeBytes / 1GB, 1)
  $sug = Get-SuggestedMaxGB $freeBytes $cur
  $prompt = "New maximum size for '$($e.Name)' in GB (40-4000).`r`nCurrent: $cur GB.   Free space on ${drv}: $freeGB GB."
  $def = "$cur"
  if ($sug) { $prompt += "`r`n`r`nSuggested: $sug GB (50% of the free space on $drv)"; $def = "$sug" }
  $t = Read-Text $prompt 'Change max size' $def
  if (-not $t) { return }
  $new = Convert-MaxGBInput $t
  if ($new -eq $cur) { Show-Info "'$($e.Name)' already has a maximum size of $cur GB. Nothing to do." 'Change max size'; return }

  $grow = ($new -gt $cur)
  $summary = "Change the maximum size of '$($e.Name)':`r`n  $cur GB  ->  $new GB`r`n  Free space on ${drv}: $freeGB GB`r`n`r`nThe disk must not be in use (do not boot it or open files from it meanwhile)."
  if ($grow) {
    $summary += "`r`n`r`nThe virtual disk is enlarged and the Windows partition inside it is extended to use the new space."
    if ($new -gt $freeGB) { $summary += "`r`nNote: $new GB is more than the free space on $drv. The file only grows as data is added, but keep enough space free." }
  }
  else {
    if (-not $script:HasHyperV) { throw "Shrinking a disk needs the Hyper-V PowerShell module (Resize-VHD); diskpart cannot shrink a virtual disk. Install the Hyper-V PowerShell module, or choose a size larger than $cur GB." }
    $summary += "`r`n`r`nWARNING: SHRINKING. The partition inside is shrunk first; this only works if your data fits into $new GB. Make a snapshot or copy first if the data matters."
  }
  if (-not (Confirm-Action ($summary + "`r`n`r`nContinue?") 'Change max size')) { return }

  $path = $e.Path
  if ($grow) {
    # diskpart can only expand a DETACHED vdisk: expand first, then attach and extend the partition.
    Invoke-Diskpart @("select vdisk file=`"$path`"", "expand vdisk maximum=$($new * 1024)")
    Set-MetaEntry $e.Leaf $e.Parent $new
    Write-Log "'$($e.Name)' virtual disk enlarged from $cur GB to $new GB."
    $attached = $false
    try {
      $root = Mount-Vhdx $path; $attached = $true
      $letter = $root.Substring(0, 1)
      try { Update-HostStorageCache } catch {}
      $part = Get-Partition -DriveLetter $letter
      $max = (Get-PartitionSupportedSize -DriveLetter $letter).SizeMax
      if ($max -gt ($part.Size + 1MB)) {
        try { Resize-Partition -DriveLetter $letter -Size $max }
        catch {
          Write-Log "Resize-Partition failed ($($_.Exception.Message)); trying diskpart extend..."
          Invoke-Diskpart @("select volume $letter", 'extend')
        }
        Write-Log "Partition extended to use the new space."
      }
      else { Write-Log 'The partition cannot grow any further (another partition follows it). The extra space stays unallocated.' }
    }
    catch {
      Write-Log "The virtual disk WAS enlarged to $new GB, but the partition inside could not be extended: $($_.Exception.Message) Extend it later in Disk Management (or boot it and extend there)."
      throw
    }
    finally { if ($attached) { try { Dismount-Vhdx $path } catch { Write-Log "Detach failed: $($_.Exception.Message)" } } }
  }
  else {
    $newBytes = [int64]$new * 1GB
    $attached = $false
    try {
      $root = Mount-Vhdx $path; $attached = $true
      $letter = $root.Substring(0, 1)
      try { Update-HostStorageCache } catch {}
      $part = Get-Partition -DriveLetter $letter
      $others = [int64]0
      foreach ($op in @(Get-Partition -DiskNumber $part.DiskNumber)) { if ($op.PartitionNumber -ne $part.PartitionNumber) { $others += [int64]$op.Size } }
      $slack = 32MB   # GPT headers, alignment
      $target = [int64]([math]::Floor(($newBytes - $others - $slack) / 1MB) * 1MB)
      $min = [int64](Get-PartitionSupportedSize -DriveLetter $letter).SizeMin
      if ($target -lt $min) {
        $needGB = [int][math]::Ceiling(($min + $others + $slack) / 1GB)
        throw "Not possible: the data inside '$($e.Name)' needs about $needGB GB at least (partition minimum $([math]::Round($min / 1GB, 1)) GB plus system partitions). Choose $needGB GB or more, or free up space inside it first."
      }
      if ($target -lt $part.Size) {
        Write-Log "Shrinking the partition to $([math]::Round($target / 1GB, 2)) GB..."
        Resize-Partition -DriveLetter $letter -Size $target
      }
    }
    catch {
      Write-Log "Shrink stopped before the virtual disk was changed: $($_.Exception.Message)"
      throw
    }
    finally { if ($attached) { try { Dismount-Vhdx $path } catch { Write-Log "Detach failed: $($_.Exception.Message)" } } }
    try {
      $minDisk = [int64](Get-VHD -Path $path).MinimumSize
      if ($newBytes -lt $minDisk) { throw "The virtual disk cannot be smaller than $([math]::Ceiling($minDisk / 1GB)) GB (data at the end of the disk cannot be moved)." }
      Resize-VHD -Path $path -SizeBytes $newBytes
    }
    catch {
      Write-Log "Virtual disk NOT shrunk (still $cur GB). The partition inside may already be smaller, which is safe: $($_.Exception.Message)"
      throw
    }
    Set-MetaEntry $e.Leaf $e.Parent $new
    Write-Log "'$($e.Name)' virtual disk shrunk from $cur GB to $new GB."
  }
  Write-Log "Max size of '$($e.Name)' is now $new GB."
}

# ==========================================================================
#  Step 4: boot menu
# ==========================================================================
function Update-BootList {
  $entries = Get-BootEntries
  $def = Get-BootEntries '{default}'; $defId = $null; if ($def.Count) { $defId = $def[0].Id }
  $cur = Get-BootEntries '{current}'; $curId = $null; if ($cur.Count) { $curId = $cur[0].Id }
  $script:BootList.BeginUpdate()
  $script:BootList.Items.Clear()
  foreach ($b in $entries) {
    $it = New-Object System.Windows.Forms.ListViewItem([string]$b.Description)
    $from = $b.Device; if ($b.VhdPath) { $from = $b.VhdPath }
    $st = @(); if ($b.Id -eq $defId) { $st += 'default' }; if ($b.Id -eq $curId) { $st += 'running' }
    [void]$it.SubItems.Add([string]$from)
    [void]$it.SubItems.Add(($st -join ', '))
    [void]$it.SubItems.Add($b.Id)
    $it.Tag = $b
    if ($b.Id -eq $defId) { $it.Font = New-Object System.Drawing.Font($script:BootList.Font, [System.Drawing.FontStyle]::Bold) }
    [void]$script:BootList.Items.Add($it)
  }
  $script:BootList.EndUpdate()
}

function Get-SelectedBoot {
  if ($script:BootList.SelectedItems.Count -eq 0) { throw 'Select a boot menu entry first.' }
  return $script:BootList.SelectedItems[0].Tag
}

function Assert-BootableEntry($b) {
  if ($b.VhdPath) {
    $e = (Get-Environments) | Where-Object { $_.Path -ieq $b.VhdPath } | Select-Object -First 1
    if ($e -and $e.Children.Count) { throw "'$($b.Description)' boots the base disk '$($e.Name)', which other environments are built on. Booting it would corrupt them." }
  }
}

# Free bytes on the drive of the VHD folder text (works even if the folder does not exist yet); $null if unknown.
function Get-FolderFreeBytes([string]$Folder) {
  try {
    $f = $Folder.Trim()
    if ($f -notmatch '^([A-Za-z]):') { return $null }
    $d = New-Object IO.DriveInfo($Matches[1])
    if (-not $d.IsReady) { return $null }
    return [double]$d.AvailableFreeSpace
  }
  catch { return $null }
}

# Create base: default max size = 50% of the free space on the VHD folder's drive (40..4000), until the user picks a value by hand.
function Update-DefaultBaseSize {
  if ($script:SizeTouched -or -not $script:NumSize -or -not $script:TxtFolder) { return }
  $free = Get-FolderFreeBytes $script:TxtFolder.Text
  if ($null -eq $free) { return }
  $gb = [math]::Max(40, [math]::Min(4000, (Get-HalfFreeGB $free)))
  if ([int]$script:NumSize.Value -ne $gb) {
    $script:SettingSize = $true
    try { $script:NumSize.Value = $gb } finally { $script:SettingSize = $false }
  }
}

function Update-All {
  Sync-LocationsUi
  try { Update-DefaultBaseSize } catch {}
  if (-not $script:TxtFolder.Text.Trim()) {
    # empty state: no active location - the folder-based lists are empty (the boot menu does not need a folder)
    $script:EnvList.Items.Clear(); $script:BackupList.Items.Clear(); $script:BackupInfo.Text = ''
    Update-BootList
    return
  }
  Update-EnvList
  Update-BootList
  Update-BackupList
}

# ==========================================================================
#  GUI  (minimal rounded sidebar style)
# ==========================================================================
$cs = @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public static class Gfx {
    public static Color C(string h) { return ColorTranslator.FromHtml(h); }
    public static GraphicsPath Round(Rectangle r, int rad) {
        GraphicsPath p = new GraphicsPath();
        rad = Math.Min(rad, Math.Min(r.Width, r.Height) / 2);
        if (rad < 1) { p.AddRectangle(r); return p; }
        int d = rad * 2;
        p.AddArc(r.X, r.Y, d, d, 180, 90); p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90); p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure(); return p;
    }
    [DllImport("uxtheme.dll", CharSet = CharSet.Unicode)]
    static extern int SetWindowTheme(IntPtr h, string app, string idl);
    // thin modern scrollbars for native controls
    public static void Explorer(Control c) {
        try {
            if (c.IsHandleCreated) SetWindowTheme(c.Handle, "Explorer", null);
            c.HandleCreated += delegate { try { SetWindowTheme(c.Handle, "Explorer", null); } catch { } };
        } catch { }
    }
}

// 16px line icons for buttons (GDI+ vector, same visual language as the NavRail icons)
public static class BtnIcons {
    public const int Size = 16, Gap = 8;
    static PointF P(float x, float y) { return new PointF(x, y); }
    static void Arrow(Graphics g, Pen p, float x, float y, float dx, float dy, float len) {
        float l = (float)Math.Sqrt(dx * dx + dy * dy); dx /= l; dy /= l;
        double a = 0.75; // ~43 degrees
        for (int s = -1; s <= 1; s += 2) {
            double c = Math.Cos(a * s), n = Math.Sin(a * s);
            float bx = (float)(-dx * c + dy * n), by = (float)(-dx * n - dy * c);
            g.DrawLine(p, x, y, x + bx * len, y + by * len);
        }
    }
    // small filled arrowhead whose base sits at (x,y), pointing along (dx,dy)
    static void Head(Graphics g, Color c, float x, float y, float dx, float dy) {
        float nx = -dy, ny = dx;
        using (SolidBrush b = new SolidBrush(c))
            g.FillPolygon(b, new PointF[] { P(x + dx * 2.6f, y + dy * 2.6f), P(x - dx * 1.4f + nx * 2.8f, y - dy * 1.4f + ny * 2.8f), P(x - dx * 1.4f - nx * 2.8f, y - dy * 1.4f - ny * 2.8f) });
    }
    public static void Draw(Graphics g, string name, float cx, float cy, Color c) {
        GraphicsState st = g.Save();
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TranslateTransform(cx - 8f, cy - 8f);
        using (Pen p = new Pen(c, 1.5f)) {
            p.StartCap = LineCap.Round; p.EndCap = LineCap.Round; p.LineJoin = LineJoin.Round;
            switch (name) {
                case "folder":
                    g.DrawPolygon(p, new PointF[] { P(1.5f,3.5f), P(6f,3.5f), P(7.5f,5.2f), P(14.5f,5.2f), P(14.5f,13f), P(1.5f,13f) }); break;
                case "folder-open":
                    g.DrawLines(p, new PointF[] { P(13f,6.5f), P(13f,4.8f), P(7.5f,4.8f), P(6f,3f), P(1.5f,3f), P(1.5f,13f) });
                    g.DrawPolygon(p, new PointF[] { P(1.5f,13f), P(3.6f,7.2f), P(15f,7.2f), P(12.9f,13f) }); break;
                case "refresh": {
                    g.DrawArc(p, 2.5f, 2.5f, 11f, 11f, 300f, 260f);
                    Head(g, c, 2.83f, 6.12f, 0.342f, -0.94f); break; }
                case "restore": {
                    g.DrawArc(p, 2.5f, 2.5f, 11f, 11f, 50f, -270f);
                    Head(g, c, 3.79f, 11.54f, 0.643f, 0.766f);
                    g.DrawLines(p, new PointF[] { P(8f,5f), P(8f,8f), P(10.2f,9.4f) }); break; }
                case "clock":
                    g.DrawEllipse(p, 2f, 2f, 12f, 12f);
                    g.DrawLines(p, new PointF[] { P(8f,4.8f), P(8f,8f), P(10.4f,9.6f) }); break;
                case "search": case "check":
                    g.DrawEllipse(p, 2f, 2f, 8.5f, 8.5f); g.DrawLine(p, 9f, 9f, 14f, 14f); break;
                case "shield":
                    using (GraphicsPath sp = new GraphicsPath()) {
                        sp.AddLine(8f, 1.8f, 13.5f, 3.8f); sp.AddLine(13.5f, 3.8f, 13.5f, 7.5f);
                        sp.AddBezier(13.5f, 7.5f, 13.5f, 11f, 10.5f, 13.5f, 8f, 14.5f);
                        sp.AddBezier(8f, 14.5f, 5.5f, 13.5f, 2.5f, 11f, 2.5f, 7.5f);
                        sp.AddLine(2.5f, 7.5f, 2.5f, 3.8f); sp.CloseFigure(); g.DrawPath(p, sp);
                    }
                    g.DrawLines(p, new PointF[] { P(5.3f,8f), P(7.2f,10f), P(10.7f,6f) }); break;
                case "plus":
                    g.DrawLine(p, 8f, 2.8f, 8f, 13.2f); g.DrawLine(p, 2.8f, 8f, 13.2f, 8f); break;
                case "minus":
                    g.DrawLine(p, 2.8f, 8f, 13.2f, 8f); break;
                case "x":
                    g.DrawLine(p, 3.5f, 3.5f, 12.5f, 12.5f); g.DrawLine(p, 12.5f, 3.5f, 3.5f, 12.5f); break;
                case "copy":
                    g.DrawRectangle(p, 2f, 5.5f, 8.5f, 8.5f);
                    g.DrawLines(p, new PointF[] { P(5f,5.5f), P(5f,2f), P(14f,2f), P(14f,10.5f), P(10.5f,10.5f) }); break;
                case "camera":
                    g.DrawRectangle(p, 1.5f, 4.5f, 13f, 9f);
                    g.DrawLines(p, new PointF[] { P(5.2f,4.5f), P(6.4f,2.5f), P(9.6f,2.5f), P(10.8f,4.5f) });
                    g.DrawEllipse(p, 5.5f, 6.5f, 5f, 5f); break;
                case "play":
                    g.DrawPolygon(p, new PointF[] { P(4.5f,2.5f), P(13f,8f), P(4.5f,13.5f) }); break;
                case "power":
                    g.DrawArc(p, 2.5f, 2.5f, 11f, 11f, 310f, 280f); g.DrawLine(p, 8f, 1.5f, 8f, 7.5f); break;
                case "star": {
                    PointF[] s = new PointF[10];
                    for (int i = 0; i < 10; i++) {
                        double a = -Math.PI / 2 + i * Math.PI / 5; float r = (i % 2 == 0) ? 6.6f : 2.9f;
                        s[i] = P(8f + r * (float)Math.Cos(a), 8.6f + r * (float)Math.Sin(a));
                    }
                    g.DrawPolygon(p, s); break; }
                case "pencil":
                    g.DrawPolygon(p, new PointF[] { P(2.5f,13.5f), P(3.2f,10f), P(10.8f,2.4f), P(13.6f,5.2f), P(6f,12.8f) });
                    g.DrawLine(p, 9f, 4.2f, 11.8f, 7f); break;
                case "trash":
                    g.DrawLine(p, 2.5f, 4.5f, 13.5f, 4.5f);
                    g.DrawLines(p, new PointF[] { P(6f,4.5f), P(6f,2.3f), P(10f,2.3f), P(10f,4.5f) });
                    g.DrawLines(p, new PointF[] { P(3.8f,4.5f), P(4.6f,14f), P(11.4f,14f), P(12.2f,4.5f) });
                    g.DrawLine(p, 6.6f, 7.2f, 6.6f, 11.6f); g.DrawLine(p, 9.4f, 7.2f, 9.4f, 11.6f); break;
                case "lock": case "unlock": {
                    using (GraphicsPath bp = Gfx.Round(new Rectangle(3, 7, 10, 7), 2)) g.DrawPath(p, bp);
                    g.DrawLine(p, 8f, 9.6f, 8f, 11.4f);
                    if (name == "lock") {
                        g.DrawLine(p, 5.2f, 7f, 5.2f, 5f); g.DrawArc(p, 5.2f, 1.5f, 5.6f, 7f, 180f, 180f); g.DrawLine(p, 10.8f, 5f, 10.8f, 7f);
                    } else {
                        g.DrawLine(p, 5.2f, 7f, 5.2f, 5f); g.DrawArc(p, 5.2f, 1.5f, 5.6f, 7f, 180f, 180f);
                    }
                    break; }
                case "resize":
                    g.DrawLine(p, 3.5f, 12.5f, 12.5f, 3.5f);
                    Arrow(g, p, 12.9f, 3.1f, 1f, -1f, 4.4f); Arrow(g, p, 3.1f, 12.9f, -1f, 1f, 4.4f); break;
                case "disk":
                    g.DrawEllipse(p, 2.5f, 1.8f, 11f, 4.4f);
                    g.DrawLine(p, 2.5f, 4f, 2.5f, 11.8f); g.DrawLine(p, 13.5f, 4f, 13.5f, 11.8f);
                    g.DrawArc(p, 2.5f, 9.6f, 11f, 4.4f, 0f, 180f);
                    g.DrawArc(p, 2.5f, 5.7f, 11f, 4.4f, 0f, 180f); break;
                case "clipboard":
                    g.DrawLines(p, new PointF[] { P(5.5f,3.2f), P(3f,3.2f), P(3f,14.2f), P(13f,14.2f), P(13f,3.2f), P(10.5f,3.2f) });
                    g.DrawRectangle(p, 5.5f, 1.5f, 5f, 3.2f);
                    g.DrawLine(p, 5.5f, 8f, 10.5f, 8f); g.DrawLine(p, 5.5f, 11f, 10.5f, 11f); break;
                case "list":
                    g.DrawLine(p, 6f, 4f, 14f, 4f); g.DrawLine(p, 6f, 8f, 14f, 8f); g.DrawLine(p, 6f, 12f, 14f, 12f);
                    using (SolidBrush lb = new SolidBrush(c)) { g.FillEllipse(lb, 1.2f, 3.2f, 1.8f, 1.8f); g.FillEllipse(lb, 1.2f, 7.2f, 1.8f, 1.8f); g.FillEllipse(lb, 1.2f, 11.2f, 1.8f, 1.8f); }
                    break;
                case "download":
                    g.DrawLine(p, 8f, 2f, 8f, 10f); g.DrawLines(p, new PointF[] { P(4.5f,6.8f), P(8f,10.2f), P(11.5f,6.8f) });
                    g.DrawLines(p, new PointF[] { P(2f,11f), P(2f,14f), P(14f,14f), P(14f,11f) }); break;
                case "save":
                    g.DrawPolygon(p, new PointF[] { P(2.5f,2f), P(11.8f,2f), P(14f,4.2f), P(14f,14f), P(2.5f,14f) });
                    g.DrawLines(p, new PointF[] { P(5f,2f), P(5f,5.5f), P(10.5f,5.5f), P(10.5f,2f) });
                    g.DrawLines(p, new PointF[] { P(4.8f,14f), P(4.8f,9.5f), P(11.7f,9.5f), P(11.7f,14f) }); break;
            }
        }
        g.Restore(st);
    }
}

public class RBtn : Button {
    public string Kind = "ghost";
    public int Radius = 8;
    public string Icon = "";
    bool hot, down;
    public RBtn() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw | ControlStyles.Selectable, true);
        Cursor = Cursors.Hand; FlatStyle = FlatStyle.Flat;
    }
    protected override void OnMouseEnter(EventArgs e) { hot = true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hot = false; down = false; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { down = true; Invalidate(); base.OnMouseDown(e); }
    protected override void OnMouseUp(MouseEventArgs e) { down = false; Invalidate(); base.OnMouseUp(e); }
    protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
    protected override void OnLostFocus(EventArgs e) { Invalidate(); base.OnLostFocus(e); }
    protected override void OnEnabledChanged(EventArgs e) { Invalidate(); base.OnEnabledChanged(e); }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias;
        g.Clear(Parent != null ? Parent.BackColor : Color.White);
        Color ink = Gfx.C("#111111");
        Color fill = Color.White, border, text; bool hasFill = false, dashed = false;
        if (!Enabled) {
            border = Gfx.C("#DDDDDD"); text = Gfx.C("#A6A6A6");
            if (Kind == "primary") { hasFill = true; fill = Gfx.C("#F7C2AA"); border = fill; text = Color.White; }
            else if (Kind == "danger") dashed = true;
        } else if (Kind == "primary") {
            hasFill = true; fill = down ? Gfx.C("#C73E00") : hot ? Gfx.C("#E04500") : Gfx.C("#FF4F00"); border = fill; text = Color.White;
        } else if (Kind == "danger") {
            dashed = true; border = ink; text = ink;
            if (hot || down) { hasFill = true; fill = down ? Gfx.C("#333333") : ink; text = Color.White; }
        } else {
            border = hot ? ink : Gfx.C("#BDBDBD"); text = ink;
            if (down) { hasFill = true; fill = Gfx.C("#EFEFEF"); } else if (hot) { hasFill = true; fill = Gfx.C("#F7F7F7"); }
        }
        Rectangle r = new Rectangle(0, 0, Width - 1, Height - 1);
        using (GraphicsPath p = Gfx.Round(r, Radius)) {
            if (hasFill) using (SolidBrush b = new SolidBrush(fill)) g.FillPath(b, p);
            using (Pen pen = new Pen(border, 1f)) { if (dashed) pen.DashStyle = DashStyle.Dash; g.DrawPath(pen, p); }
        }
        if (!string.IsNullOrEmpty(Icon)) {
            TextFormatFlags tf = TextFormatFlags.NoPadding | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix;
            int tw = TextRenderer.MeasureText(g, Text, Font, new Size(int.MaxValue, 100), tf).Width;
            int gap = BtnIcons.Gap, avail = Width - 12;
            if (BtnIcons.Size + gap + tw > avail) gap = 5;
            int gw = Math.Min(BtnIcons.Size + gap + tw, avail);
            int x0 = (Width - gw) / 2;
            BtnIcons.Draw(g, Icon, x0 + BtnIcons.Size / 2f, Height / 2f, text);
            int tx = x0 + BtnIcons.Size + gap;
            TextRenderer.DrawText(g, Text, Font, new Rectangle(tx, 0, Math.Max(1, x0 + gw - tx + 2), Height), text,
                tf | TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis);
        } else
        TextRenderer.DrawText(g, Text, Font, ClientRectangle, text,
            TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix | TextFormatFlags.EndEllipsis);
        if (Focused && ShowFocusCues && Enabled) {
            using (GraphicsPath fp = Gfx.Round(new Rectangle(3, 3, Width - 7, Height - 7), Math.Max(2, Radius - 3)))
            using (Pen pen = new Pen(hasFill && Kind == "primary" ? Color.White : ink)) { pen.DashStyle = DashStyle.Dot; g.DrawPath(pen, fp); }
        }
    }
}

public class RCard : Panel {
    public int Radius = 12;
    public Color Edge = Gfx.C("#DDDDDD");
    public RCard() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        BackColor = Color.White;
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias;
        g.Clear(Parent != null ? Parent.BackColor : Color.White);
        using (GraphicsPath p = Gfx.Round(new Rectangle(0, 0, Width - 1, Height - 1), Radius))
        using (SolidBrush b = new SolidBrush(BackColor)) using (Pen pen = new Pen(Edge)) { g.FillPath(b, p); g.DrawPath(pen, p); }
    }
}

// slim rounded progress bar: Value 0-100 or Indeterminate (sliding segment, own timer)
public class RProgress : Control {
    int val; bool indet; int phase; Timer tm;
    public RProgress() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        BackColor = Color.White; TabStop = false; Font = new Font("Consolas", 8.5f);
        tm = new Timer(); tm.Interval = 30; tm.Tick += delegate { phase = (phase + 5) % 1000; Invalidate(); };
    }
    public int Value { get { return val; } set { int v = Math.Max(0, Math.Min(100, value)); if (v != val) { val = v; Invalidate(); } } }
    public bool Indeterminate { get { return indet; } set { if (indet != value) { indet = value; phase = 0; Sync(); Invalidate(); } } }
    void Sync() { if (indet && Visible) tm.Start(); else tm.Stop(); }
    protected override void OnVisibleChanged(EventArgs e) { Sync(); base.OnVisibleChanged(e); }
    protected override void Dispose(bool d) { if (d) tm.Dispose(); base.Dispose(d); }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias;
        g.Clear(Parent != null ? Parent.BackColor : Color.White);
        int tw = 0; string txt = indet ? "" : val + " %";
        if (txt.Length > 0) tw = TextRenderer.MeasureText(txt, Font, new Size(200, 30), TextFormatFlags.NoPadding).Width + 8;
        int bh = 8, y = (Height - bh) / 2, w = Width - tw - 1;
        if (w < 10) return;
        Rectangle tr = new Rectangle(0, y, w, bh);
        using (GraphicsPath p = Gfx.Round(tr, 4)) using (SolidBrush b = new SolidBrush(Gfx.C("#E6E6E6")))  using (Pen pen = new Pen(Gfx.C("#DDDDDD"))) { g.FillPath(b, p); g.DrawPath(pen, p); }
        Region old = g.Clip;
        using (GraphicsPath clip = Gfx.Round(tr, 4)) g.SetClip(clip, CombineMode.Intersect);
        using (SolidBrush fb = new SolidBrush(Gfx.C("#FF4F00"))) {
            if (indet) {
                int sw = w * 3 / 10, span = w + sw, x = (int)((long)span * phase / 1000) - sw;
                using (GraphicsPath sp = Gfx.Round(new Rectangle(x, y, sw, bh), 4)) g.FillPath(fb, sp);
            } else if (val > 0) {
                int fw = Math.Max(bh, (int)((long)w * val / 100));
                using (GraphicsPath fp = Gfx.Round(new Rectangle(0, y, fw, bh), 4)) g.FillPath(fb, fp);
            }
        }
        g.Clip = old;
        if (txt.Length > 0)
            TextRenderer.DrawText(g, txt, Font, new Rectangle(w + 8, 0, Width - w - 8, Height), Gfx.C("#6B6B6B"), TextFormatFlags.VerticalCenter | TextFormatFlags.Right | TextFormatFlags.NoPadding | TextFormatFlags.SingleLine);
    }
}

public class RCheck : CheckBox {
    public RCheck() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        Cursor = Cursors.Hand;
    }
    protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
    protected override void OnLostFocus(EventArgs e) { Invalidate(); base.OnLostFocus(e); }
    protected override void OnEnabledChanged(EventArgs e) { Invalidate(); base.OnEnabledChanged(e); }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias;
        g.Clear(Parent != null ? Parent.BackColor : Color.White);
        int s = 18, y = (Height - s) / 2;
        Rectangle rc = new Rectangle(1, y, s, s);
        Color ink = Gfx.C("#111111");
        Color boxFill = Enabled ? ink : Gfx.C("#C8C8C8");
        using (GraphicsPath p = Gfx.Round(rc, 5)) {
            if (Checked) {
                using (SolidBrush b = new SolidBrush(boxFill)) g.FillPath(b, p);
                using (Pen pen = new Pen(Color.White, 2f)) {
                    pen.StartCap = LineCap.Round; pen.EndCap = LineCap.Round; pen.LineJoin = LineJoin.Round;
                    g.DrawLines(pen, new PointF[] { new PointF(5.5f, y + 9.5f), new PointF(8.5f, y + 12.5f), new PointF(13.5f, y + 5.5f) });
                }
            } else {
                using (SolidBrush b = new SolidBrush(Color.White)) g.FillPath(b, p);
                using (Pen pen = new Pen(Enabled ? Gfx.C("#8A8A8A") : Gfx.C("#D0D0D0"), 1.2f)) g.DrawPath(pen, p);
            }
        }
        if (Focused && ShowFocusCues) using (GraphicsPath fp = Gfx.Round(new Rectangle(-1, y - 2, s + 4, s + 4), 6)) using (Pen pen = new Pen(ink)) { pen.DashStyle = DashStyle.Dot; g.DrawPath(pen, fp); }
        TextRenderer.DrawText(g, Text, Font, new Rectangle(s + 10, 0, Width - s - 10, Height), Enabled ? ForeColor : Gfx.C("#9A9A9A"),
            TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPadding | TextFormatFlags.NoPrefix | TextFormatFlags.SingleLine);
    }
}

public class SpinBtn : Control {
    NumericUpDown n; int zone;
    public SpinBtn(NumericUpDown num) {
        n = num; BackColor = Color.White; Cursor = Cursors.Hand; TabStop = false;
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias; g.Clear(BackColor);
        RField rf = Parent as RField;
        if (rf != null) using (GraphicsPath bp = Gfx.Round(new Rectangle(-Left, -Top, rf.Width - 1, rf.Height - 1), rf.Radius))
            using (Pen bpn = new Pen(rf.Foc ? Gfx.C("#111111") : Gfx.C("#CFCFCF"))) g.DrawPath(bpn, bp);
        float cx = (Width - 4) / 2f; float h = Height / 2f;
        for (int k = 0; k < 2; k++) {
            float cy = h * k + h / 2f; float d = (k == 0) ? 1.5f : -1.5f;
            using (Pen p = new Pen(zone == k + 1 ? Gfx.C("#111111") : Gfx.C("#6B6B6B"), 1.5f)) {
                p.StartCap = LineCap.Round; p.EndCap = LineCap.Round;
                g.DrawLines(p, new PointF[] { new PointF(cx - 4, cy + d * 1.2f), new PointF(cx, cy - d * 1.2f), new PointF(cx + 4, cy + d * 1.2f) });
            }
        }
    }
    protected override void OnMouseMove(MouseEventArgs e) { int z = e.Y < Height / 2 ? 1 : 2; if (z != zone) { zone = z; Invalidate(); } base.OnMouseMove(e); }
    protected override void OnMouseLeave(EventArgs e) { zone = 0; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { if (e.Y < Height / 2) n.UpButton(); else n.DownButton(); base.OnMouseDown(e); }
}

// rounded host for a native TextBox / NumericUpDown (native borders and spin buttons are hidden/clipped)
public class RField : Panel {
    public Control Inner; public int Mode; bool foc; public bool Foc { get { return foc; } }
    public int Radius = 8;
    public RField(Control c, int mode) {
        Inner = c; Mode = mode; BackColor = Color.White; Controls.Add(c);
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        c.Enter += delegate { foc = true; Invalidate(); foreach (Control k in Controls) k.Invalidate(); };
        c.Leave += delegate { foc = false; Invalidate(); foreach (Control k in Controls) k.Invalidate(); };
        if (mode == 2) { SpinBtn sp = new SpinBtn((NumericUpDown)c); sp.Name = "spin"; Controls.Add(sp); sp.BringToFront(); }
    }
    protected override void OnResize(EventArgs e) { base.OnResize(e); DoLayout(); }
    public void DoLayout() {
        if (Inner == null) return;
        if (Mode == 1) Inner.SetBounds(14, 10, Math.Max(10, Width - 28), Math.Max(10, Height - 20));
        else if (Mode == 2) {
            Inner.Left = 12; Inner.Width = Math.Max(10, Width - 12 + 24); Inner.Top = (Height - Inner.Height) / 2;
            Control sp = Controls["spin"]; if (sp != null) sp.SetBounds(Width - 30, 0, 30, Height);
        } else { Inner.Left = 12; Inner.Width = Math.Max(10, Width - 24); Inner.Top = (Height - Inner.Height) / 2; }
    }
    protected override void OnMouseDown(MouseEventArgs e) { Inner.Focus(); base.OnMouseDown(e); }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias;
        g.Clear(Parent != null ? Parent.BackColor : Color.White);
        using (GraphicsPath p = Gfx.Round(new Rectangle(0, 0, Width - 1, Height - 1), Radius))
        using (SolidBrush b = new SolidBrush(BackColor)) using (Pen pen = new Pen(foc ? Gfx.C("#111111") : Gfx.C("#CFCFCF"))) { g.FillPath(b, p); g.DrawPath(pen, p); }
    }
}

public class FlatRenderer : ToolStripProfessionalRenderer {
    protected override void OnRenderToolStripBorder(ToolStripRenderEventArgs e) { }
    protected override void OnRenderToolStripBackground(ToolStripRenderEventArgs e) { e.Graphics.Clear(Color.White); }
}

public class PopList : Control {
    RCombo owner; int hot = -1; public int RowH = 28;
    public PopList(RCombo o) {
        owner = o; Width = o.Width; Height = o.Items.Count * RowH + 8; Font = o.Font;
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        Cursor = Cursors.Hand;
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias; g.Clear(Color.White);
        using (GraphicsPath p = Gfx.Round(new Rectangle(0, 0, Width - 1, Height - 1), 8)) using (Pen pen = new Pen(Gfx.C("#CFCFCF"))) g.DrawPath(pen, p);
        using (Font bf = new Font("Segoe UI Semibold", Font.Size))
        for (int i = 0; i < owner.Items.Count; i++) {
            Rectangle r = new Rectangle(4, 4 + i * RowH, Width - 9, RowH);
            if (i == hot) using (GraphicsPath hp = Gfx.Round(r, 6)) using (SolidBrush b = new SolidBrush(Gfx.C("#F0F0F0"))) g.FillPath(b, hp);
            TextRenderer.DrawText(g, owner.Items[i], i == owner.SelectedIndex ? bf : Font, new Rectangle(r.X + 8, r.Y, r.Width - 12, r.Height), Gfx.C("#111111"),
                TextFormatFlags.VerticalCenter | TextFormatFlags.NoPadding | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
        }
    }
    int Hit(Point p) { int i = (p.Y - 4) / RowH; return (p.Y >= 4 && i >= 0 && i < owner.Items.Count) ? i : -1; }
    protected override void OnMouseMove(MouseEventArgs e) { int h = Hit(e.Location); if (h != hot) { hot = h; Invalidate(); } base.OnMouseMove(e); }
    protected override void OnMouseLeave(EventArgs e) { hot = -1; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnMouseUp(MouseEventArgs e) { int h = Hit(e.Location); if (h >= 0) owner.Choose(h); base.OnMouseUp(e); }
}

// Rounded drop-down list. Mirrors the members the app logic uses on a ComboBox:
// Items (Add / Clear / Count / indexer), SelectedIndex, SelectedItem.
public class RCombo : Control {
    public List<string> Items = new List<string>();
    public string Placeholder = "";
    int sel = -1; bool hot, open; DateTime closedAt = DateTime.MinValue; ToolStripDropDown dd;
    public event EventHandler SelectedChanged;
    public int SelectedIndex {
        get { return (sel >= 0 && sel < Items.Count) ? sel : -1; }
        set {
            int old = sel;
            if (value >= -1 && value < Items.Count) sel = value;
            Invalidate();
            if (old != sel && SelectedChanged != null) SelectedChanged(this, EventArgs.Empty);
        }
    }
    public string SelectedItem { get { int i = SelectedIndex; return i >= 0 ? Items[i] : null; } }
    public RCombo() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw | ControlStyles.Selectable, true);
        Cursor = Cursors.Hand; BackColor = Color.White;
    }
    public void Choose(int i) { SelectedIndex = i; if (dd != null) dd.Close(); }
    void Open() {
        if (open || Items.Count == 0 || (DateTime.Now - closedAt).TotalMilliseconds < 250) return;
        PopList pl = new PopList(this);
        dd = new ToolStripDropDown(); dd.Padding = Padding.Empty; dd.DropShadowEnabled = false; dd.AutoSize = false; dd.BackColor = Color.White; dd.Renderer = new FlatRenderer();
        ToolStripControlHost h = new ToolStripControlHost(pl); h.Margin = Padding.Empty; h.Padding = Padding.Empty; h.AutoSize = false; h.Size = pl.Size;
        dd.Items.Add(h); dd.Size = pl.Size;
        dd.Opened += delegate { try { using (GraphicsPath p = Gfx.Round(new Rectangle(0, 0, dd.Width, dd.Height), 8)) dd.Region = new Region(p); } catch { } };
        dd.Closed += delegate { open = false; closedAt = DateTime.Now; Invalidate(); };
        open = true; Invalidate(); dd.Show(this, new Point(0, Height + 2));
    }
    protected override void OnMouseEnter(EventArgs e) { hot = true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hot = false; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { Focus(); Open(); base.OnMouseDown(e); }
    protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
    protected override void OnLostFocus(EventArgs e) { Invalidate(); base.OnLostFocus(e); }
    protected override void OnEnabledChanged(EventArgs e) { Invalidate(); base.OnEnabledChanged(e); }
    protected override bool IsInputKey(Keys k) { return k == Keys.Up || k == Keys.Down || base.IsInputKey(k); }
    protected override void OnKeyDown(KeyEventArgs e) {
        if (e.KeyCode == Keys.Down) SelectedIndex = SelectedIndex + 1; else if (e.KeyCode == Keys.Up && SelectedIndex > 0) SelectedIndex = SelectedIndex - 1;
        else if (e.KeyCode == Keys.Space || e.KeyCode == Keys.F4) Open();
        base.OnKeyDown(e);
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias;
        g.Clear(Parent != null ? Parent.BackColor : Color.White);
        Color ink = Gfx.C("#111111");
        bool on = Enabled;
        using (GraphicsPath p = Gfx.Round(new Rectangle(0, 0, Width - 1, Height - 1), 8))
        using (SolidBrush b = new SolidBrush(Color.White)) using (Pen pen = new Pen(on && (Focused || open || hot) ? ink : Gfx.C("#CFCFCF"))) { g.FillPath(b, p); g.DrawPath(pen, p); }
        int i = SelectedIndex;
        string t = i >= 0 ? Items[i] : Placeholder;
        Color tc = !on ? Gfx.C("#A6A6A6") : (i >= 0 ? ink : Gfx.C("#8A8A8A"));
        TextRenderer.DrawText(g, t, Font, new Rectangle(12, 0, Width - 40, Height), tc, TextFormatFlags.VerticalCenter | TextFormatFlags.NoPadding | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
        float cx = Width - 20, cy = Height / 2f;
        using (Pen p = new Pen(Gfx.C("#6B6B6B"), 1.5f)) { p.StartCap = LineCap.Round; p.EndCap = LineCap.Round; g.DrawLines(p, new PointF[] { new PointF(cx - 4, cy - 2), new PointF(cx, cy + 2), new PointF(cx + 4, cy - 2) }); }
    }
}

// ListView that shows a hint when it has no rows
public class HList : ListView {
    public string Empty = "";
    public HList() { DoubleBuffered = true; }
    protected override void WndProc(ref Message m) {
        base.WndProc(ref m);
        if (m.Msg == 0x000F && Items.Count == 0 && Empty.Length > 0) {
            try {
                using (Graphics g = Graphics.FromHwnd(Handle)) {
                    Rectangle r = new Rectangle(24, 64, Math.Max(10, ClientSize.Width - 48), Math.Max(10, ClientSize.Height - 72));
                    TextRenderer.DrawText(g, Empty, Font, r, Gfx.C("#6B6B6B"), TextFormatFlags.HorizontalCenter | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
                }
            } catch { }
        }
    }
}

public class NavIdxArgs : EventArgs { public int Index; public NavIdxArgs(int i) { Index = i; } }

public class NavRail : Control {
    public string[] Items = new string[0];
    // ---- Locations section (between the app title and the page items) ----
    public string[] Locs = new string[0], LocTips = new string[0];
    public bool[] LocMissing = new bool[0];
    public int ActiveLoc = -1;
    public bool NeedLoc = false;   // true while no location is active: the section is highlighted
    public const int LocTop = 122, RowH = 28, MaxRows = 4;
    int scrollRow = 0, hotLoc = -1; bool hotTrash = false, hotBrowse = false, drag = false;
    ToolTip tt = new ToolTip();
    public event EventHandler<NavIdxArgs> LocClick, LocRemove, LocHover;   // LocHover: -2 = Browse button, -3 = trash icon, else row
    public event EventHandler BrowseClick;
    int AreaH { get { return Locs.Length == 0 ? 44 : Math.Min(Locs.Length, MaxRows) * RowH; } }
    bool Scrolls { get { return Locs.Length > MaxRows; } }
    Rectangle BrowseRect { get { return new Rectangle(Width - 17 - 26, 91, 26, 26); } }
    Rectangle RowRect(int i) { return new Rectangle(16, LocTop + (i - scrollRow) * RowH + 1, Width - 33 - (Scrolls ? 6 : 0), RowH - 2); }
    // call after changing Locs / ActiveLoc: keeps the active row in view and moves the page items below the list
    public void Relayout() {
        int max = Math.Max(0, Locs.Length - MaxRows);
        if (ActiveLoc >= 0) { if (ActiveLoc < scrollRow) scrollRow = ActiveLoc; else if (ActiveLoc >= scrollRow + MaxRows) scrollRow = ActiveLoc - MaxRows + 1; }
        scrollRow = Math.Max(0, Math.Min(max, scrollRow));
        Top0 = LocTop + AreaH + 14; hotLoc = -1; hotTrash = false;
        Invalidate();
    }
    void HitLoc(Point p, out int row, out bool trash, out bool browse) {
        row = -1; trash = false; browse = BrowseRect.Contains(p);
        if (browse || Locs.Length == 0 || p.Y < LocTop || p.Y >= LocTop + AreaH) return;
        int i = scrollRow + (p.Y - LocTop) / RowH;
        if (i < 0 || i >= Locs.Length) return;
        Rectangle r = RowRect(i);
        if (p.X < r.X || p.X >= r.Right) return;
        row = i; trash = p.X >= r.Right - 26;
    }
    void DragTo(int y) {
        int max = Math.Max(0, Locs.Length - MaxRows); if (max == 0) return;
        int th = Math.Max(16, AreaH * MaxRows / Locs.Length);
        double f = (double)(y - LocTop - th / 2) / Math.Max(1, AreaH - th);
        int s = (int)Math.Round(f * max); s = Math.Max(0, Math.Min(max, s));
        if (s != scrollRow) { scrollRow = s; Invalidate(); }
    }
    public string Sub = "", Footer = "";
    static Font Fit(string text, string face, float start, float min, int maxW) {
        float s = start;
        while (s > min && TextRenderer.MeasureText(text, new Font(face, s), new Size(int.MaxValue, 100), TextFormatFlags.NoPadding).Width > maxW) s -= 0.25f;
        return new Font(face, s);
    }
    public int Selected = 0; int hot = -1;
    public int Top0 = 180, ItemH = 46;
    public event EventHandler SelectedChanged;
    public void Pick(int i) { if (Selected != i) { Selected = i; Invalidate(); if (SelectedChanged != null) SelectedChanged(this, EventArgs.Empty); } }
    public NavRail() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        SetStyle(ControlStyles.Selectable, true); TabStop = false;
        BackColor = Gfx.C("#FAFAFA"); Cursor = Cursors.Hand;
    }
    void Icon(Graphics g, int i, float cx, float cy, Color c) {
        using (Pen p = new Pen(c, 1.6f)) {
            p.StartCap = LineCap.Round; p.EndCap = LineCap.Round; p.LineJoin = LineJoin.Round;
            switch (i) {
                case 0:
                    g.DrawEllipse(p, cx - 9, cy - 9, 18, 18);
                    g.DrawLines(p, new PointF[] { new PointF(cx - 4.5f, cy), new PointF(cx - 1, cy + 3.5f), new PointF(cx + 5, cy - 3.5f) }); break;
                case 1:
                    using (GraphicsPath rp = Gfx.Round(new Rectangle((int)cx - 9, (int)cy - 9, 18, 18), 4)) g.DrawPath(p, rp);
                    g.DrawLine(p, cx - 4.5f, cy, cx + 4.5f, cy); g.DrawLine(p, cx, cy - 4.5f, cx, cy + 4.5f); break;
                case 2:
                    g.DrawPolygon(p, new PointF[] { new PointF(cx, cy - 9), new PointF(cx + 9, cy - 4.5f), new PointF(cx, cy), new PointF(cx - 9, cy - 4.5f) });
                    g.DrawLines(p, new PointF[] { new PointF(cx - 9, cy), new PointF(cx, cy + 4.5f), new PointF(cx + 9, cy) });
                    g.DrawLines(p, new PointF[] { new PointF(cx - 9, cy + 4.5f), new PointF(cx, cy + 9), new PointF(cx + 9, cy + 4.5f) }); break;
                case 3:
                    g.DrawArc(p, cx - 8, cy - 7, 16, 16, -55, 290);
                    g.DrawLine(p, cx, cy - 10, cx, cy - 1); break;
                default:
                    g.DrawArc(p, cx - 8, cy - 8, 16, 16, 150, 300);
                    g.DrawLines(p, new PointF[] { new PointF(cx, cy - 4.5f), new PointF(cx, cy), new PointF(cx + 3.5f, cy + 2) });
                    g.DrawLines(p, new PointF[] { new PointF(cx - 11, cy - 1), new PointF(cx - 7.5f, cy + 3.5f), new PointF(cx - 4, cy - 1) }); break;
            }
        }
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias; g.Clear(BackColor);
        Color ink = Gfx.C("#111111"), grey = Gfx.C("#6B6B6B"), hair = Gfx.C("#DDDDDD");
        bool on = Enabled;
        if (!on) { ink = Gfx.C("#8A8A8A"); }
        using (Pen hp = new Pen(hair)) g.DrawLine(hp, Width - 1, 0, Width - 1, Height);
        using (GraphicsPath lp = Gfx.Round(new Rectangle(24, 28, 36, 36), 10)) using (SolidBrush lb = new SolidBrush(ink)) g.FillPath(lb, lp);
        using (SolidBrush wb = new SolidBrush(Color.White)) {
            for (int k = 0; k < 3; k++) using (GraphicsPath bp = Gfx.Round(new Rectangle(31, 36 + k * 8, 22, 4), 2)) g.FillPath(wb, bp);
        }
        int tw = Width - 70 - 12;
        using (Font f1 = Fit("VHDX Manager", "Segoe UI Semibold", 11f, 8.5f, tw)) TextRenderer.DrawText(g, "VHDX Manager", f1, new Rectangle(70, 28, tw, 20), ink, TextFormatFlags.NoPadding | TextFormatFlags.VerticalCenter);
        using (Font f2 = Fit(Sub, "Segoe UI Semilight", 9f, 7.5f, tw)) TextRenderer.DrawText(g, Sub, f2, new Rectangle(70, 48, tw, 16), grey, TextFormatFlags.NoPadding | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis);
        using (Pen hp = new Pen(hair)) g.DrawLine(hp, 20, 84, Width - 21, 84);
        PaintLocations(g, on, ink, grey, hair);
        using (Pen hp = new Pen(hair)) g.DrawLine(hp, 20, Top0 - 7, Width - 21, Top0 - 7);
        using (Font f = new Font("Segoe UI Semilight", 10.5f)) using (Font fs = new Font("Segoe UI Semibold", 10f)) {
            for (int i = 0; i < Items.Length; i++) {
                int y = Top0 + i * ItemH; bool sel = (i == Selected);
                Rectangle r = new Rectangle(16, y + 3, Width - 33, ItemH - 6);
                if (sel) using (GraphicsPath sp = Gfx.Round(r, 8)) { using (SolidBrush sb = new SolidBrush(Color.White)) g.FillPath(sb, sp); using (Pen sq = new Pen(hair)) g.DrawPath(sq, sp); }
                else if (i == hot && on) using (GraphicsPath hpth = Gfx.Round(r, 8)) using (SolidBrush hb = new SolidBrush(Gfx.C("#EFEFEF"))) g.FillPath(hb, hpth);
                if (sel) using (GraphicsPath ap = Gfx.Round(new Rectangle(5, y + ItemH / 2 - 10, 4, 20), 2)) using (SolidBrush ab = new SolidBrush(on ? Gfx.C("#FF4F00") : Gfx.C("#F7C2AA"))) g.FillPath(ab, ap);
                Color c = sel ? ink : (on ? Gfx.C("#555555") : Gfx.C("#A0A0A0"));
                Icon(g, i, 40, y + ItemH / 2f, sel ? ink : (on ? grey : Gfx.C("#A0A0A0")));
                TextRenderer.DrawText(g, Items[i], sel ? fs : f, new Rectangle(64, y, Width - 70, ItemH), c, TextFormatFlags.NoPadding | TextFormatFlags.NoPrefix | TextFormatFlags.VerticalCenter);
            }
        }
        using (Font f3 = new Font("Segoe UI Semilight", 8.5f)) TextRenderer.DrawText(g, Footer, f3, new Rectangle(24, Height - 36, Width - 40, 20), grey, TextFormatFlags.NoPadding | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis);
    }
    void PaintLocations(Graphics g, bool on, Color ink, Color grey, Color hair) {
        Color dim = Gfx.C("#A0A0A0");
        Color accent = Gfx.C("#E04500");
        bool need = NeedLoc && on;   // no location is active: highlight this whole section
        if (need) {
            using (GraphicsPath np = Gfx.Round(new Rectangle(10, 84, Width - 22, LocTop + AreaH + 2 - 84), 10)) {
                using (SolidBrush nb = new SolidBrush(Gfx.C("#FFF1EA"))) g.FillPath(nb, np);
                using (Pen npn = new Pen(Gfx.C("#FF4F00"), 1.5f)) g.DrawPath(npn, np);
            }
        }
        using (Font fh = new Font("Segoe UI Semibold", 8f)) TextRenderer.DrawText(g, "VHD LOCATIONS", fh, new Rectangle(24, 91, 120, 26), need ? accent : on ? grey : dim, TextFormatFlags.NoPadding | TextFormatFlags.NoPrefix | TextFormatFlags.VerticalCenter);
        Rectangle br = BrowseRect;
        using (GraphicsPath bp = Gfx.Round(new Rectangle(br.X, br.Y, br.Width - 1, br.Height - 1), 7)) {
            bool h = hotBrowse && on;
            if (need) using (SolidBrush ob = new SolidBrush(h ? Gfx.C("#E04500") : Gfx.C("#FF4F00"))) g.FillPath(ob, bp);
            else if (h) using (SolidBrush hb = new SolidBrush(Gfx.C("#F7F7F7"))) g.FillPath(hb, bp);
            using (Pen bpn = new Pen(need ? Gfx.C("#FF4F00") : h ? ink : Gfx.C("#BDBDBD"))) g.DrawPath(bpn, bp);
        }
        BtnIcons.Draw(g, "folder-open", br.X + br.Width / 2f, br.Y + br.Height / 2f, need ? Color.White : on ? ink : dim);
        if (Locs.Length == 0) {
            using (Font fe = new Font("Segoe UI Semibold", 8.75f))
                TextRenderer.DrawText(g, need ? "Not set - click Browse to pick the folder for your VHDX files" : "No folders yet - click Browse to pick one", fe, new Rectangle(24, LocTop, Width - 24 - 24, 44), need ? accent : on ? grey : dim, TextFormatFlags.NoPadding | TextFormatFlags.NoPrefix | TextFormatFlags.WordBreak);
            return;
        }
        g.SetClip(new Rectangle(0, LocTop, Width - 1, AreaH));
        using (Font f = new Font("Segoe UI Semilight", 9.5f)) using (Font fs = new Font("Segoe UI Semibold", 9.5f)) {
            for (int i = scrollRow; i < Locs.Length && i < scrollRow + MaxRows; i++) {
                Rectangle r = RowRect(i); bool sel = (i == ActiveLoc), miss = (i < LocMissing.Length && LocMissing[i]);
                if (sel) using (GraphicsPath sp = Gfx.Round(r, 7)) { using (SolidBrush sb = new SolidBrush(Color.White)) g.FillPath(sb, sp); using (Pen sq = new Pen(hair)) g.DrawPath(sq, sp); }
                else if (i == hotLoc && on) using (GraphicsPath hpth = Gfx.Round(r, 7)) using (SolidBrush hb = new SolidBrush(Gfx.C("#EFEFEF"))) g.FillPath(hb, hpth);
                if (sel) using (GraphicsPath ap = Gfx.Round(new Rectangle(5, r.Y + r.Height / 2 - 7, 4, 14), 2)) using (SolidBrush ab = new SolidBrush(on ? Gfx.C("#FF4F00") : Gfx.C("#F7C2AA"))) g.FillPath(ab, ap);
                Color c = !on ? dim : miss ? Gfx.C("#9A9A9A") : sel ? ink : Gfx.C("#555555");
                TextRenderer.DrawText(g, Locs[i], sel ? fs : f, new Rectangle(r.X + 12, r.Y, r.Width - 12 - 28, r.Height), c, TextFormatFlags.NoPadding | TextFormatFlags.NoPrefix | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis);
                bool th = (i == hotLoc && hotTrash && on);
                Rectangle tr = new Rectangle(r.Right - 26, r.Y + (r.Height - 22) / 2, 22, 22);
                if (th) using (GraphicsPath tp = Gfx.Round(tr, 6)) using (SolidBrush tb = new SolidBrush(Gfx.C("#E2E2E2"))) g.FillPath(tb, tp);
                BtnIcons.Draw(g, "trash", tr.X + tr.Width / 2f, tr.Y + tr.Height / 2f, !on ? dim : th ? ink : Gfx.C("#8A8A8A"));
            }
        }
        if (Scrolls) {
            int max = Locs.Length - MaxRows, th2 = Math.Max(16, AreaH * MaxRows / Locs.Length);
            int ty = LocTop + (AreaH - th2) * scrollRow / max;
            using (GraphicsPath tp = Gfx.Round(new Rectangle(Width - 10, ty, 4, th2), 2)) using (SolidBrush tb = new SolidBrush(Gfx.C("#C8C8C8"))) g.FillPath(tb, tp);
        }
        g.ResetClip();
    }
    int Hit(Point p) { int i = (p.Y - Top0) / ItemH; return (p.Y >= Top0 && i >= 0 && i < Items.Length) ? i : -1; }
    protected override void OnMouseMove(MouseEventArgs e) {
        if (drag) { DragTo(e.Y); return; }
        int h = Hit(e.Location); if (h != hot) { hot = h; Invalidate(); }
        int row; bool tr, br; HitLoc(e.Location, out row, out tr, out br);
        if (row != hotLoc || tr != hotTrash || br != hotBrowse) {
            hotLoc = row; hotTrash = tr; hotBrowse = br; Invalidate();
            string tip = null; int hv = -1;
            if (br) { tip = "Add a folder (Browse...)"; hv = -2; }
            else if (row >= 0) {
                if (tr) { tip = "Remove from the list (the folder and its files are not deleted)"; hv = -3; }
                else { tip = row < LocTips.Length ? LocTips[row] : Locs[row]; hv = row; }
            }
            if (tip != null) { tt.Show(tip, this, Math.Min(e.X + 14, Math.Max(0, Width - 40)), e.Y + 22, 6000); if (LocHover != null) LocHover(this, new NavIdxArgs(hv)); }
            else tt.Hide(this);
        }
        base.OnMouseMove(e);
    }
    protected override void OnMouseLeave(EventArgs e) { hot = -1; hotLoc = -1; hotTrash = false; hotBrowse = false; tt.Hide(this); Invalidate(); base.OnMouseLeave(e); }
    protected override void OnMouseUp(MouseEventArgs e) { drag = false; base.OnMouseUp(e); }
    protected override void OnMouseWheel(MouseEventArgs e) {
        if (Scrolls && e.Y >= LocTop && e.Y < LocTop + AreaH) {
            int max = Locs.Length - MaxRows, s = Math.Max(0, Math.Min(max, scrollRow + (e.Delta < 0 ? 1 : -1)));
            if (s != scrollRow) { scrollRow = s; hotLoc = -1; Invalidate(); }
        }
        base.OnMouseWheel(e);
    }
    protected override void OnMouseDown(MouseEventArgs e) {
        if (e.Button == MouseButtons.Left) {
            Focus();
            if (Scrolls && e.X >= Width - 15 && e.X < Width - 1 && e.Y >= LocTop && e.Y < LocTop + AreaH) { drag = true; DragTo(e.Y); return; }
            int row; bool tr, br; HitLoc(e.Location, out row, out tr, out br);
            tt.Hide(this);
            if (br) { if (BrowseClick != null) BrowseClick(this, EventArgs.Empty); return; }
            if (row >= 0) {
                if (tr) { if (LocRemove != null) LocRemove(this, new NavIdxArgs(row)); }
                else if (LocClick != null) LocClick(this, new NavIdxArgs(row));
                return;
            }
        }
        int h = Hit(e.Location); if (h >= 0) Pick(h); base.OnMouseDown(e);
    }
    protected override void OnEnabledChanged(EventArgs e) { Invalidate(); base.OnEnabledChanged(e); }
}

// ---- Check system page: status icons, result list (scrolls, double-buffered) and summary header ----
public class CheckItem {
    public string Status, Title, Detail;
    public CheckItem(string s, string t, string d) { Status = s; Title = t; Detail = d; }
}

// vector status icons: OK = check in a circle, WARN = triangle with !, FAIL = cross in a circle, INFO = i in a circle
public static class StatusIcons {
    public static Color Fg(string s) {
        switch (s) { case "OK": return Gfx.C("#2E7D32"); case "WARN": return Gfx.C("#E04500"); case "FAIL": return Gfx.C("#C62828"); }
        return Gfx.C("#6B6B6B");
    }
    public static Color Tint(string s) {
        switch (s) { case "OK": return Gfx.C("#E8F3E9"); case "WARN": return Gfx.C("#FFEEE5"); case "FAIL": return Gfx.C("#FBE9E9"); }
        return Gfx.C("#F1F1F1");
    }
    public static Color Edge(string s) {
        switch (s) { case "WARN": return Gfx.C("#F3C4AB"); case "FAIL": return Gfx.C("#EDBABA"); }
        return Gfx.C("#DDDDDD");
    }
    public static void Draw(Graphics g, string status, float cx, float cy, float d) {
        GraphicsState st = g.Save();
        g.SmoothingMode = SmoothingMode.AntiAlias; g.PixelOffsetMode = PixelOffsetMode.HighQuality;
        float r = d / 2f, u = d / 22f;
        Color fg = Fg(status);
        using (SolidBrush tb = new SolidBrush(Tint(status)))
        using (SolidBrush fb = new SolidBrush(fg))
        using (Pen ring = new Pen(Color.FromArgb(95, fg), Math.Max(1f, 1.2f * u)))
        using (Pen p = new Pen(fg, Math.Max(1.2f, 1.9f * u))) {
            p.StartCap = LineCap.Round; p.EndCap = LineCap.Round; p.LineJoin = LineJoin.Round;
            if (status == "WARN") {
                PointF[] t = new PointF[] { new PointF(cx, cy - r * 0.84f), new PointF(cx + r * 0.9f, cy + r * 0.72f), new PointF(cx - r * 0.9f, cy + r * 0.72f) };
                using (Pen tp = new Pen(fg, Math.Max(1.2f, 1.7f * u))) { tp.LineJoin = LineJoin.Round; g.FillPolygon(tb, t); g.DrawPolygon(tp, t); }
                g.DrawLine(p, cx, cy - r * 0.3f, cx, cy + r * 0.14f);
                g.FillEllipse(fb, cx - 1.15f * u, cy + r * 0.36f - 1.15f * u, 2.3f * u, 2.3f * u);
            } else {
                g.FillEllipse(tb, cx - r + 0.6f, cy - r + 0.6f, d - 1.2f, d - 1.2f);
                g.DrawEllipse(ring, cx - r + 0.6f, cy - r + 0.6f, d - 1.2f, d - 1.2f);
                if (status == "OK")
                    g.DrawLines(p, new PointF[] { new PointF(cx - r * 0.38f, cy + r * 0.02f), new PointF(cx - r * 0.08f, cy + r * 0.32f), new PointF(cx + r * 0.42f, cy - r * 0.3f) });
                else if (status == "FAIL") {
                    float k = r * 0.3f;
                    g.DrawLine(p, cx - k, cy - k, cx + k, cy + k); g.DrawLine(p, cx + k, cy - k, cx - k, cy + k);
                } else {
                    g.FillEllipse(fb, cx - 1.2f * u, cy - r * 0.42f - 1.2f * u, 2.4f * u, 2.4f * u);
                    g.DrawLine(p, cx, cy - r * 0.08f, cx, cy + r * 0.42f);
                }
            }
        }
        g.Restore(st);
    }
}

// scrolling list of check results (one rounded row per check) plus a note card; shows a placeholder when empty
public class CheckList : ScrollableControl {
    List<CheckItem> items = new List<CheckItem>();
    string note = "", kind = "none";
    int cardW = 100, noteH = 0; int[] rowH = new int[0]; bool wide = false;
    const int Gap = 8, TextX = 52, TitleW = 190, PadV = 14;
    static readonly Font fT = new Font("Segoe UI Semibold", 10f), fD = new Font("Segoe UI Semilight", 9.5f), fH = new Font("Segoe UI Semibold", 8f), fE = new Font("Segoe UI Semilight", 14f);
    const TextFormatFlags TF = TextFormatFlags.WordBreak | TextFormatFlags.NoPadding | TextFormatFlags.NoPrefix | TextFormatFlags.Left | TextFormatFlags.Top;
    const TextFormatFlags TF1 = TextFormatFlags.NoPadding | TextFormatFlags.NoPrefix | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.Left | TextFormatFlags.VerticalCenter;
    public event EventHandler Changed;
    public bool HasResults { get { return items.Count > 0; } }
    public string Kind { get { return kind; } }
    public CheckList() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw | ControlStyles.Selectable, true);
        AutoScroll = true; TabStop = false; BackColor = Color.White;
    }
    public int Count(string status) { int n = 0; foreach (CheckItem it in items) if (it.Status == status) n++; return n; }
    public void SetResults(CheckItem[] arr, string noteText) {
        items = new List<CheckItem>(arr); note = noteText ?? ""; kind = "results";
        AutoScrollPosition = new Point(0, 0); Relayout(); if (Changed != null) Changed(this, EventArgs.Empty);
    }
    public void SetEmpty(string k) {
        items = new List<CheckItem>(); note = ""; kind = k;
        AutoScrollPosition = new Point(0, 0); Relayout(); if (Changed != null) Changed(this, EventArgs.Empty);
    }
    static int MeasureH(string s, Font f, int w) {
        if (string.IsNullOrEmpty(s)) return f.Height;
        return TextRenderer.MeasureText(s, f, new Size(Math.Max(20, w), 100000), TF).Height;
    }
    int Measure(int w) {
        wide = w >= 600;
        rowH = new int[items.Count];
        int y = 0;
        for (int i = 0; i < items.Count; i++) {
            int h;
            if (wide) h = Math.Max(46, 2 * PadV + MeasureH(items[i].Detail, fD, w - TextX - TitleW - 16));
            else h = Math.Max(46, PadV + 18 + 2 + MeasureH(items[i].Detail, fD, w - TextX - 16) + PadV);
            rowH[i] = h; y += h + Gap;
        }
        noteH = 0;
        if (note.Length > 0) { noteH = 14 + 16 + 4 + MeasureH(note, fD, w - 32) + 14; y += 6 + noteH + 4; }
        return y;
    }
    void Relayout() {
        if (items.Count == 0) { AutoScrollMinSize = Size.Empty; Invalidate(); return; }
        int sbw = SystemInformation.VerticalScrollBarWidth;
        cardW = Math.Max(120, Width - 1);
        int h = Measure(cardW);
        if (h > Height) { cardW = Math.Max(120, Width - sbw - 8); h = Measure(cardW); AutoScrollMinSize = new Size(0, h); }
        else AutoScrollMinSize = Size.Empty;
        Invalidate();
    }
    protected override void OnResize(EventArgs e) { base.OnResize(e); Relayout(); }
    protected override void OnScroll(ScrollEventArgs se) { base.OnScroll(se); Invalidate(); }
    void ScrollBy(int dy) {
        int cur = -AutoScrollPosition.Y;
        AutoScrollPosition = new Point(0, Math.Max(0, cur + dy)); Invalidate();
    }
    protected override void OnMouseWheel(MouseEventArgs e) {
        HandledMouseEventArgs he = e as HandledMouseEventArgs; if (he != null) he.Handled = true;
        if (VScroll) ScrollBy(-e.Delta * 64 / 120);
    }
    protected override void OnMouseEnter(EventArgs e) { base.OnMouseEnter(e); if (!Focused) Focus(); }
    protected override void OnMouseDown(MouseEventArgs e) { base.OnMouseDown(e); Focus(); }
    protected override bool IsInputKey(Keys k) {
        switch (k & Keys.KeyCode) { case Keys.Up: case Keys.Down: case Keys.PageUp: case Keys.PageDown: case Keys.Home: case Keys.End: return true; }
        return base.IsInputKey(k);
    }
    protected override void OnKeyDown(KeyEventArgs e) {
        base.OnKeyDown(e);
        switch (e.KeyCode) {
            case Keys.Up: ScrollBy(-48); break; case Keys.Down: ScrollBy(48); break;
            case Keys.PageUp: ScrollBy(-Height + 40); break; case Keys.PageDown: ScrollBy(Height - 40); break;
            case Keys.Home: ScrollBy(-1000000); break; case Keys.End: ScrollBy(1000000); break;
        }
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias;
        g.Clear(Parent != null ? Parent.BackColor : Color.White);
        if (items.Count == 0) { PaintEmpty(g); return; }
        Color ink = Gfx.C("#111111"), grey = Gfx.C("#6B6B6B");
        int y = AutoScrollPosition.Y; Rectangle clip = e.ClipRectangle;
        for (int i = 0; i < items.Count; i++) {
            int h = rowH[i];
            if (y + h >= clip.Top && y <= clip.Bottom) {
                CheckItem it = items[i];
                Rectangle r = new Rectangle(0, y, cardW, h - 1);
                using (GraphicsPath p = Gfx.Round(r, 10))
                using (Pen pen = new Pen(StatusIcons.Edge(it.Status))) { g.FillPath(Brushes.White, p); g.DrawPath(pen, p); }
                StatusIcons.Draw(g, it.Status, 16 + 11, y + 23, 22f);
                bool hot = (it.Status == "WARN" || it.Status == "FAIL");
                Color dc = hot ? ink : grey;
                if (wide) {
                    TextRenderer.DrawText(g, it.Title, fT, new Rectangle(TextX, y + PadV, TitleW - 10, 18), ink, TF1);
                    TextRenderer.DrawText(g, it.Detail, fD, new Rectangle(TextX + TitleW, y + PadV + 1, cardW - TextX - TitleW - 14, h - PadV), dc, TF);
                } else {
                    TextRenderer.DrawText(g, it.Title, fT, new Rectangle(TextX, y + PadV, cardW - TextX - 14, 18), ink, TF1);
                    TextRenderer.DrawText(g, it.Detail, fD, new Rectangle(TextX, y + PadV + 20, cardW - TextX - 14, h - PadV - 20), dc, TF);
                }
            }
            y += h + Gap;
        }
        if (note.Length > 0) {
            y += 6;
            Rectangle r = new Rectangle(0, y, cardW, noteH - 1);
            using (GraphicsPath p = Gfx.Round(r, 10))
            using (SolidBrush b = new SolidBrush(Gfx.C("#F7F7F7"))) using (Pen pen = new Pen(Gfx.C("#EAEAEA"))) { g.FillPath(b, p); g.DrawPath(pen, p); }
            TextRenderer.DrawText(g, "REMINDERS", fH, new Rectangle(16, y + 14, cardW - 32, 16), grey, TF1);
            TextRenderer.DrawText(g, note, fD, new Rectangle(16, y + 14 + 16 + 4, cardW - 32, noteH - 14 - 20 - 8), Gfx.C("#444444"), TF);
        }
    }
    void PaintEmpty(Graphics g) {
        bool nl = (kind == "nolocation");
        string title = nl ? "Pick a VHD location first" : "No results yet";
        string text = nl ? "Choose or add a folder in the VHD LOCATIONS section of the sidebar. The system check then runs for that folder." : "Run the system check to see whether this PC is ready for native VHDX boot: Windows edition, UEFI, the drive for your VHD folder, BitLocker and the boot menu.";
        int w = Math.Max(120, Width - 1), h = Math.Min(Height - 1, 250);
        Rectangle card = new Rectangle(0, 0, w, h);
        using (GraphicsPath p = Gfx.Round(card, 12))
        using (Pen pen = new Pen(Gfx.C("#DDDDDD"))) { pen.DashStyle = DashStyle.Dash; g.FillPath(Brushes.White, p); g.DrawPath(pen, p); }
        int tw = Math.Min(w - 48, 440), th = MeasureH(text, fD, tw);
        int block = 56 + 14 + 28 + 4 + th, y0 = Math.Max(12, (h - block) / 2);
        float cx = w / 2f;
        using (SolidBrush tb = new SolidBrush(Gfx.C("#F3F3F3"))) g.FillEllipse(tb, cx - 28, y0, 56, 56);
        GraphicsState st = g.Save();
        g.TranslateTransform(cx, y0 + 28); g.ScaleTransform(1.5f, 1.5f);
        BtnIcons.Draw(g, nl ? "folder-open" : "shield", 0, 0, Gfx.C("#6B6B6B"));
        g.Restore(st);
        TextRenderer.DrawText(g, title, fE, new Rectangle((int)cx - tw / 2, y0 + 70, tw, 28), Gfx.C("#111111"), TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPadding | TextFormatFlags.SingleLine);
        TextRenderer.DrawText(g, text, fD, new Rectangle((int)cx - tw / 2, y0 + 102, tw, th + 2), Gfx.C("#6B6B6B"), TF | TextFormatFlags.HorizontalCenter);
    }
}

// big status line + small counts above the list
public class CheckSummary : Control {
    CheckList list;
    static readonly Font fBig = new Font("Segoe UI Semilight", 17f), fS = new Font("Segoe UI Semilight", 9.5f);
    public CheckSummary() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        BackColor = Color.White;
    }
    public void Bind(CheckList l) { list = l; l.Changed += delegate { Invalidate(); }; }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias;
        g.Clear(Parent != null ? Parent.BackColor : Color.White);
        Color ink = Gfx.C("#111111"), grey = Gfx.C("#6B6B6B");
        TextFormatFlags f = TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPadding | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix;
        string head, icon; bool res = (list != null && list.HasResults);
        int nOk = 0, nW = 0, nF = 0, nI = 0;
        if (res) {
            nOk = list.Count("OK"); nW = list.Count("WARN"); nF = list.Count("FAIL"); nI = list.Count("INFO");
            if (nF > 0) { head = nF == 1 ? "1 problem to fix" : nF + " problems to fix"; icon = "FAIL"; }
            else if (nW > 0) { head = nW == 1 ? "1 warning" : nW + " warnings"; icon = "WARN"; }
            else { head = "Everything looks good"; icon = "OK"; }
        } else {
            bool nl = (list != null && list.Kind == "nolocation");
            head = nl ? "No VHD location yet" : "Not checked yet"; icon = "INFO";
        }
        StatusIcons.Draw(g, icon, 15f, 17f, 30f);
        TextRenderer.DrawText(g, head, fBig, new Rectangle(40, 0, Math.Max(10, Width - 40), 34), ink, f);
        int y = 34;
        if (!res) {
            string sub = (list != null && list.Kind == "nolocation") ? "Pick a location in the sidebar to start." : "Click Run system check.";
            TextRenderer.DrawText(g, sub, fS, new Rectangle(0, y, Width, 20), grey, f); return;
        }
        string[] st = new string[] { "OK", "WARN", "FAIL", "INFO" };
        int[] n = new int[] { nOk, nW, nF, nI };
        string[] lab = new string[] { " OK", nW == 1 ? " warning" : " warnings", nF == 1 ? " problem" : " problems", " info" };
        int x = 0;
        for (int i = 0; i < 4; i++) {
            string s = n[i] + lab[i];
            StatusIcons.Draw(g, st[i], x + 7f, y + 10f, 14f);
            int tw = TextRenderer.MeasureText(s, fS, new Size(1000, 20), TextFormatFlags.NoPadding | TextFormatFlags.SingleLine).Width;
            TextRenderer.DrawText(g, s, fS, new Rectangle(x + 20, y, tw + 4, 20), n[i] > 0 ? ink : grey, f);
            x += 20 + tw + 14;
        }
    }
}
'@
Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition $cs -Language CSharp
Add-Type -Namespace Win -Name Dwm -MemberDefinition '[System.Runtime.InteropServices.DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(System.IntPtr h, int a, ref int v, int s);'
Add-Type -Namespace Win -Name U32 -MemberDefinition '[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool PrintWindow(System.IntPtr h, System.IntPtr hdc, uint flags);'

function C($hex) { [System.Drawing.ColorTranslator]::FromHtml($hex) }
function Pt($x, $y) { New-Object System.Drawing.Point($x, $y) }
function Sz($w, $h) { New-Object System.Drawing.Size($w, $h) }
function Pad($l, $t, $r, $b) { New-Object System.Windows.Forms.Padding($l, $t, $r, $b) }

$script:cInk = C '#111111'; $script:cGrey = C '#6B6B6B'; $script:cHair = C '#DDDDDD'; $script:cWhite = [System.Drawing.Color]::White; $script:cAccent = C '#E04500'
$script:fBody = New-Object System.Drawing.Font('Segoe UI Semilight', 10)
$script:fBold = New-Object System.Drawing.Font('Segoe UI Semibold', 10)
$script:fItal = New-Object System.Drawing.Font('Segoe UI Semilight', 10, [System.Drawing.FontStyle]::Italic)
$script:fSmall = New-Object System.Drawing.Font('Segoe UI Semilight', 9)
$script:fHdr = New-Object System.Drawing.Font('Segoe UI Semibold', 8)
$script:fBtn = New-Object System.Drawing.Font('Segoe UI', 9)
$script:fBtnB = New-Object System.Drawing.Font('Segoe UI Semibold', 9)
$script:fMono = New-Object System.Drawing.Font('Consolas', 9.5)
$script:bWhite = New-Object System.Drawing.SolidBrush($script:cWhite)
$script:bSel = New-Object System.Drawing.SolidBrush((C '#EBEBEB'))
$script:bRunRow = New-Object System.Drawing.SolidBrush((C '#F6F6F6'))
$script:penHair = New-Object System.Drawing.Pen($script:cHair)
$script:penHair2 = New-Object System.Drawing.Pen((C '#EAEAEA'))

# ---- control factories ----
# Rounded button: click runs Invoke-Action <button text> <action>
# default icon per button label (used when New-Btn is not given an explicit -Icon)
$script:BtnIconMap = @{
  'Browse...' = 'folder-open'; 'Refresh' = 'refresh'
  'Run system check' = 'shield'; 'Read editions' = 'list'; 'Create base VHDX' = 'disk'; 'Copy sysprep command' = 'clipboard'
  'New environment from selected' = 'plus'; 'Make standalone copy' = 'copy'; 'Snapshot' = 'camera'; 'Restore snapshot...' = 'restore'
  'Open snapshots folder' = 'folder-open'; 'Restart into this' = 'power'; 'Create desktop shortcut' = 'plus'; 'Set as default boot' = 'star'; 'Set as default' = 'star'
  'Add boot menu entry' = 'plus'; 'Rename boot menu entry' = 'pencil'; 'Rename' = 'pencil'; 'Remove boot menu entries' = 'minus'
  'Disable expand-on-boot' = 'x'; 'Change max size...' = 'resize'; 'Lock / unlock' = 'lock'; 'Reset to fresh' = 'refresh'
  'Delete environment' = 'trash'; 'Delete entry' = 'trash'; 'Delete selected' = 'trash'; 'Set wait' = 'clock'
  'Back up now' = 'save'; 'Restore selected...' = 'restore'; 'Open backups folder' = 'folder-open'
}
function New-Btn([string]$Text, [string]$Kind, [string]$HelpText, [scriptblock]$Action, [int]$W = 0, [int]$H = 32, [string]$Icon = '') {
  $b = New-Object RBtn
  $b.Text = $Text; $b.Kind = $Kind; $b.BackColor = $script:cWhite
  $b.Font = if ($Kind -eq 'primary') { $script:fBtnB } else { $script:fBtn }
  if (-not $Icon -and $script:BtnIconMap.ContainsKey($Text)) { $Icon = $script:BtnIconMap[$Text] }
  if ($Icon) { $b.Icon = $Icon }
  if ($W -le 0) { $W = [System.Windows.Forms.TextRenderer]::MeasureText($Text, $b.Font).Width + 28 + $(if ($Icon) { 24 } else { 0 }) }
  $b.Size = Sz $W $H; $b.Margin = Pad 0 0 8 0
  Add-Help $b $Text $HelpText
  $b.Tag = @{ Name = $Text; Action = $Action }
  $b.Add_Click({ $t = $this.Tag; Invoke-Action $t.Name $t.Action })
  return $b
}

function New-Label([string]$Text, $Font = $script:fBody, $Color = $script:cGrey) {
  $l = New-Object System.Windows.Forms.Label
  $l.Text = $Text; $l.Font = $Font; $l.ForeColor = $Color; $l.BackColor = $script:cWhite; $l.AutoSize = $false; $l.UseMnemonic = $false
  return $l
}
# show the vertical scrollbar of a read-only text box only when the text does not fit
function Set-AutoScroll($tb) {
  $upd = {
    param($s, $e)
    $w = [Math]::Max(50, $s.ClientSize.Width - 17)
    $need = ([System.Windows.Forms.TextRenderer]::MeasureText($s.Text + ' ', $s.Font, (Sz $w 0), [System.Windows.Forms.TextFormatFlags]'WordBreak,NoPadding')).Height -gt $s.ClientSize.Height
    $want = if ($need) { 'Vertical' } else { 'None' }
    if ($s.ScrollBars -ne $want) { $s.ScrollBars = $want }
  }
  $tb.Add_TextChanged($upd); $tb.Add_Resize($upd)
}

function New-Host($inner, [int]$mode, [string]$Title, [string]$HelpText) {
  $inner.Font = $script:fBody; $inner.ForeColor = $script:cInk; $inner.BackColor = $script:cWhite
  $inner.BorderStyle = 'None'
  $h = New-Object RField $inner, $mode
  $h.Dock = 'Fill'; $h.Margin = Pad 0 4 14 4
  if ($HelpText) { Add-Help $inner $Title $HelpText; Add-Help $h $Title $HelpText }
  return $h
}
function New-Text([string]$Text, [string]$Title, [string]$HelpText) {
  $t = New-Object System.Windows.Forms.TextBox; $t.Text = $Text
  return (New-Host $t 0 $Title $HelpText)
}
function New-Num($min, $max, $val, [int]$w, [string]$Title, [string]$HelpText) {
  $n = New-Object System.Windows.Forms.NumericUpDown; $n.Minimum = $min; $n.Maximum = $max; $n.Value = $val
  $h = New-Host $n 2 $Title $HelpText; $h.Dock = 'None'; $h.Anchor = 'Left'; $h.Size = Sz $w 32; $h.Margin = Pad 0 4 8 4
  return $h
}
function New-Multi($font = $script:fMono) {
  $t = New-Object System.Windows.Forms.TextBox
  $t.Multiline = $true; $t.ReadOnly = $true; $t.ScrollBars = 'Vertical'; $t.WordWrap = $true
  $h = New-Host $t 1 '' ''; $t.Font = $font; $h.Margin = Pad 0 0 0 0
  [Gfx]::Explorer($t); Set-AutoScroll $t
  return $h
}
function New-Combo([string]$Title, [string]$HelpText, [string]$Placeholder) {
  $c = New-Object RCombo
  $c.Font = $script:fBody; $c.Dock = 'Fill'; $c.Margin = Pad 0 4 14 4; $c.Placeholder = $Placeholder
  Add-Help $c $Title $HelpText
  return $c
}
function New-Check([string]$Text, [bool]$Checked, [string]$Title, [string]$HelpText) {
  $c = New-Object RCheck
  $c.Text = $Text; $c.Checked = $Checked; $c.Font = $script:fBody; $c.ForeColor = $script:cInk
  $c.BackColor = $script:cWhite; $c.Margin = Pad 0 2 0 2; $c.Dock = 'Fill'
  Add-Help $c $Title $HelpText
  return $c
}
function New-Page { $p = New-Object System.Windows.Forms.Panel; $p.Dock = 'Fill'; $p.BackColor = $script:cWhite; $p.Padding = Pad 0 16 0 0; $p.Visible = $false; return $p }
function New-Flow {
  $f = New-Object System.Windows.Forms.FlowLayoutPanel
  $f.BackColor = $script:cWhite; $f.WrapContents = $true; $f.FlowDirection = 'LeftToRight'
  return $f
}
function New-ListCard($lv) {
  $c = New-Object RCard; $c.Dock = 'Fill'; $c.Padding = Pad 8 6 8 8; $c.Radius = 12
  $c.Controls.Add($lv); return $c
}
function Grp([string]$text) {
  $l = New-Label $text.ToUpper() $script:fHdr $script:cGrey; $l.Size = Sz 200 20; $l.TextAlign = 'BottomLeft'
  return $l
}

# ---- owner-drawn lists (rounded selection bars, pills, hairlines) ----
$script:flagsL = [System.Windows.Forms.TextFormatFlags]'VerticalCenter,Left,EndEllipsis,NoPrefix,SingleLine'
function Draw-Pill($g, [int]$x, [int]$cy, [string]$text, $fill, $fore, $border) {
  $f = $script:fHdr
  $w = [System.Windows.Forms.TextRenderer]::MeasureText($text, $f).Width + 10; $h = 20
  $r = New-Object System.Drawing.Rectangle($x, ($cy - 10), $w, $h)
  $g.SmoothingMode = 'AntiAlias'
  $p = [Gfx]::Round($r, 10)
  if ($fill) { $br = New-Object System.Drawing.SolidBrush($fill); $g.FillPath($br, $p); $br.Dispose() }
  if ($border) { $pn = New-Object System.Drawing.Pen($border); $g.DrawPath($pn, $p); $pn.Dispose() }
  $p.Dispose()
  [System.Windows.Forms.TextRenderer]::DrawText($g, $text, $f, $r, $fore, [System.Windows.Forms.TextFormatFlags]'HorizontalCenter,VerticalCenter,NoPadding,NoPrefix')
  return ($w + 6)
}
$script:drawHeader = {
  param($s, $e)
  $g = $e.Graphics
  $g.FillRectangle($script:bWhite, $e.Bounds)
  $r = New-Object System.Drawing.Rectangle(($e.Bounds.X + 12), $e.Bounds.Y, ([Math]::Max(1, $e.Bounds.Width - 12)), ($e.Bounds.Height - 1))
  [System.Windows.Forms.TextRenderer]::DrawText($g, $e.Header.Text.ToUpper(), $script:fHdr, $r, $script:cGrey, $script:flagsL)
  $g.DrawLine($script:penHair, ($e.Bounds.Left + $(if ($e.ColumnIndex -eq 0) { 4 } else { 0 })), $e.Bounds.Bottom - 1, ($e.Bounds.Right - $(if ($e.ColumnIndex -eq $s.Columns.Count - 1) { 4 } else { 0 })), $e.Bounds.Bottom - 1)
}
$script:drawCell = {
  param($s, $e)
  $g = $e.Graphics; $it = $e.Item; $b = $e.Bounds; $ci = $e.ColumnIndex
  $tag = $it.Tag; $text = [string]$e.SubItem.Text
  $kind = ''
  switch ($s.Name) {
    'EnvList' { if ($tag) { if ($tag.IsRunning) { $kind = 'running' } elseif ($tag.Type -eq 'Base') { $kind = 'base' } } }
    'BootList' { if ($it.SubItems.Count -gt 2 -and $it.SubItems[2].Text -match 'running') { $kind = 'running' } elseif ($it.Font.Bold) { $kind = 'defrow' } }
    'BackupList' { if ($tag -and ([string]$tag.Reason) -match '^manual') { $kind = 'strong' } }
  }
  $g.SmoothingMode = 'AntiAlias'
  $g.FillRectangle($script:bWhite, $b)
  $fb = $null
  if ($it.Selected) { $fb = $script:bSel } elseif ($kind -eq 'running') { $fb = $script:bRunRow }
  $first = ($ci -eq 0); $last = ($ci -eq ($s.Columns.Count - 1))
  if ($fb) {
    $x1 = if ($first) { $b.X + 3 } else { $b.X - 20 }
    $x2 = if ($last) { $b.Right - 3 } else { $b.Right + 20 }
    $rc = New-Object System.Drawing.Rectangle($x1, ($b.Y + 2), ($x2 - $x1), ($b.Height - 5))
    $g.SetClip($b)
    $p = [Gfx]::Round($rc, 8); $g.FillPath($fb, $p); $p.Dispose()
    $g.ResetClip()
  }
  else {
    $g.DrawLine($script:penHair2, ($b.Left + $(if ($first) { 4 } else { 0 })), $b.Bottom - 1, ($b.Right - $(if ($last) { 4 } else { 0 })), $b.Bottom - 1)
  }
  $cy = $b.Y + [int](($b.Height - 1) / 2); $x0 = $b.X + 12
  $g.SetClip($b)
  if ($s.Name -eq 'EnvList') {
    if ($ci -eq 1 -and $text -eq 'Base') { [void](Draw-Pill $g $x0 $cy 'BASE' $null $script:cInk $script:cInk); $g.ResetClip(); return }
    if ($ci -eq 6 -and $text -eq 'RUNNING') { [void](Draw-Pill $g $x0 $cy 'RUNNING' $script:cInk $script:cWhite $null); $g.ResetClip(); return }
    if ($ci -eq 6 -and $text -eq 'locked') { [void](Draw-Pill $g $x0 $cy 'LOCKED' $null $script:cGrey (C '#BDBDBD')); $g.ResetClip(); return }
  }
  if ($s.Name -eq 'BootList' -and $ci -eq 2 -and $text) {
    $x = $x0
    foreach ($tok in ($text -split ',\s*')) {
      if ($tok -eq 'running') { $x += (Draw-Pill $g $x $cy 'RUNNING' $script:cInk $script:cWhite $null) }
      elseif ($tok -eq 'default') { $x += (Draw-Pill $g $x $cy 'DEFAULT' $null $script:cInk $script:cInk) }
    }
    $g.ResetClip(); return
  }
  $font = $script:fBody; $col = $script:cInk
  if ($kind -eq 'base') { $font = $script:fItal; $col = $script:cGrey }
  if ($kind -eq 'running' -and $first) { $font = $script:fBold }
  if ($kind -eq 'strong') { $font = $script:fBold; $col = $script:cAccent }
  if ($kind -eq 'defrow' -and $first) { $font = $script:fBold }
  if ($s.Name -eq 'BootList' -and $ci -eq 3) { $font = $script:fSmall; $col = $script:cGrey }
  $r = New-Object System.Drawing.Rectangle($x0, $b.Y, ([Math]::Max(1, $b.Width - 14)), ($b.Height - 1))
  [System.Windows.Forms.TextRenderer]::DrawText($g, $text, $font, $r, $col, $script:flagsL)
  $g.ResetClip()
}
function New-List([string]$Name, $cols, [string]$EmptyText, [bool]$Multi = $false) {
  $lv = New-Object HList
  $lv.Name = $Name; $lv.Empty = $EmptyText
  $lv.View = 'Details'; $lv.FullRowSelect = $true; $lv.MultiSelect = $Multi; $lv.HideSelection = $false
  $lv.BorderStyle = 'None'; $lv.BackColor = $script:cWhite; $lv.Font = $script:fBody; $lv.OwnerDraw = $true; $lv.Dock = 'Fill'
  $il = New-Object System.Windows.Forms.ImageList; $il.ImageSize = Sz 1 30; $lv.SmallImageList = $il
  foreach ($c in $cols) { [void]$lv.Columns.Add($c[0], $c[1]) }
  $lv.Add_DrawColumnHeader($script:drawHeader); $lv.Add_DrawSubItem($script:drawCell); $lv.Add_DrawItem({ param($s, $e) })
  $lv.Tag = @($cols | ForEach-Object { $_[1] })
  $lv.Add_Resize({
      param($s, $e)
      $w = $s.ClientSize.Width - 4; if ($w -lt 200) { return }
      $t = 0; foreach ($x in $s.Tag) { $t += $x }
      $n = $s.Columns.Count - 1; $used = 0
      for ($i = 0; $i -lt $n; $i++) { $cw = [int]($w * $s.Tag[$i] / $t); $s.Columns[$i].Width = $cw; $used += $cw }
      $s.Columns[$n].Width = $w - $used; $s.Invalidate()
    })
  return $lv
}

# ---- window ----
$Form = New-Object System.Windows.Forms.Form
$Form.Text = 'VHDX Manager'
$Form.StartPosition = 'CenterScreen'
$Form.FormBorderStyle = 'Sizable'
$Form.MaximizeBox = $true
$Form.ClientSize = New-Object System.Drawing.Size(800, 680)
$Form.MinimumSize = $Form.Size   # smallest allowed window
$Form.ClientSize = New-Object System.Drawing.Size(1120, 770)
$Form.BackColor = $script:cWhite; $Form.ForeColor = $script:cInk
$Form.Font = $script:fBody
$Form.KeyPreview = $true
# Window / taskbar icon (assets\icon.ico next to this script; the default icon is kept if it is missing)
try {
  $iconFile = Join-Path $PSScriptRoot 'assets\icon.ico'
  if (Test-Path -LiteralPath $iconFile) { $Form.Icon = New-Object System.Drawing.Icon($iconFile) }
} catch { }
$script:Form = $Form

# Window size / position is remembered between runs
$script:WinStateFile = Join-Path $env:APPDATA 'VhdxBootManager\window.json'
function Restore-WindowState {
  try {
    if (-not (Test-Path -LiteralPath $script:WinStateFile)) { return }
    $s = Get-Content -LiteralPath $script:WinStateFile -Raw | ConvertFrom-Json
    if ($s.Keep) { $k = [int]$s.Keep; if ($k -ge 10 -and $k -le 1000) { $script:KeepBackups = $k; $script:NumKeep.Value = $k } }
    $bounds = New-Object System.Drawing.Rectangle([int]$s.X, [int]$s.Y, [int]$s.W, [int]$s.H)
    $visible = $false
    foreach ($scr in [System.Windows.Forms.Screen]::AllScreens) {
      $inter = [System.Drawing.Rectangle]::Intersect($scr.WorkingArea, $bounds)
      if ($inter.Width -ge 200 -and $inter.Height -ge 100) { $visible = $true }
    }
    if ($visible -and $bounds.Width -ge $script:Form.MinimumSize.Width -and $bounds.Height -ge $script:Form.MinimumSize.Height) {
      $script:Form.StartPosition = 'Manual'
      $script:Form.Bounds = $bounds
    }
    if ($s.Maximized) { $script:Form.WindowState = 'Maximized' }
  }
  catch {}
}
function Save-WindowState {
  try {
    $f = $script:Form
    $b = if ($f.WindowState -eq 'Normal') { $f.Bounds } else { $f.RestoreBounds }
    New-Item -ItemType Directory -Force -Path (Split-Path $script:WinStateFile) | Out-Null
    [pscustomobject]@{ X = $b.X; Y = $b.Y; W = $b.Width; H = $b.Height; Maximized = ($f.WindowState -eq 'Maximized'); Keep = $script:KeepBackups } |
    ConvertTo-Json | Set-Content -LiteralPath $script:WinStateFile -Encoding UTF8
  }
  catch {}
}

# ---- page host (the sidebar picks the page) ----
$Tabs = New-Object System.Windows.Forms.Panel; $Tabs.Dock = 'Fill'; $Tabs.BackColor = $script:cWhite
$script:Tabs = $Tabs
$pCheck = New-Page; $pBase = New-Page; $pEnv = New-Page; $pBoot = New-Page; $pBackup = New-Page
$pageList = @($pCheck, $pBase, $pEnv, $pBoot, $pBackup)
foreach ($p in $pageList) { $Tabs.Controls.Add($p) }

# ======================= PAGE 1: CHECK =======================
$CheckList = New-Object CheckList; $CheckList.Dock = 'Fill'; $script:CheckList = $CheckList
[Gfx]::Explorer($CheckList)
Add-Help $CheckList 'System check results' 'One row per check. A green check means OK, an orange triangle is a warning, a red cross is a problem you should fix before creating a base, and a grey i is just information. Scroll with the mouse wheel if the list does not fit.'
$chkSum = New-Object CheckSummary; $chkSum.Size = Sz 400 54; $chkSum.Bind($CheckList)
$top1 = New-Object System.Windows.Forms.Panel; $top1.Dock = 'Top'; $top1.Height = 118; $top1.BackColor = $script:cWhite
$bRun = New-Btn 'Run system check' 'primary' 'Checks everything needed before you start: your Windows edition, UEFI firmware, whether the VHD folder is on an NTFS drive with enough free space, whether that drive is BitLocker/Device-Encryption encrypted (native VHDX boot fails on encrypted drives), whether you are currently booted from a VHDX, and what is in the boot menu. It only reads information and does not change anything.' { Invoke-SystemCheck } 170 36
$bRun.Location = Pt 0 8
$chkInfo = New-Label 'Start here. If anything shows a red cross, fix it before creating a base (most often: the drive holding the VHD folder is encrypted - pick another drive or turn off Device Encryption in Settings > Privacy & security).' $script:fSmall $script:cGrey
$chkInfo.Location = Pt 0 62; $chkInfo.Size = Sz 400 40
$script:bRun = $bRun; $script:chkSum = $chkSum
$top1.Controls.Add($chkSum); $top1.Controls.Add($bRun); $top1.Controls.Add($chkInfo); $script:chkInfo = $chkInfo
$top1.Add_Resize({
    param($s, $e)
    $w = $s.ClientSize.Width
    $script:bRun.Left = [Math]::Max(0, $w - $script:bRun.Width - 14)
    $script:chkSum.Width = [Math]::Max(100, $script:bRun.Left - 12)
    $script:chkInfo.Width = [Math]::Max(100, $w - 14)
    $th = [System.Windows.Forms.TextRenderer]::MeasureText($script:chkInfo.Text, $script:fSmall, (Sz $script:chkInfo.Width 0), [System.Windows.Forms.TextFormatFlags]'WordBreak,NoPadding').Height
    $script:chkInfo.Height = $th + 2
    $h = 62 + $th + 14
    if ($s.Height -ne $h) { $s.Height = $h }
  })
$pCheck.Controls.Add($CheckList); $pCheck.Controls.Add($top1); $CheckList.BringToFront()
$CheckList.SetEmpty('none')

# ======================= PAGE 2: CREATE BASE =======================
$tl = New-Object System.Windows.Forms.TableLayoutPanel
$tl.Dock = 'Top'; $tl.AutoSize = $true; $tl.BackColor = $script:cWhite; $tl.ColumnCount = 4; $tl.GrowStyle = 'FixedSize'
[void]$tl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Absolute', 124)))
[void]$tl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Percent', 100)))
[void]$tl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('AutoSize')))
[void]$tl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('AutoSize')))
$heights = 36, 36, 36, 36, 36, 30, 30, 36, 30
$tl.RowCount = $heights.Count
foreach ($h in $heights) { [void]$tl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', $h))) }
function Lbl($t) { $l = New-Label $t $script:fBody $script:cGrey; $l.Dock = 'Fill'; $l.TextAlign = 'MiddleLeft'; $l.Margin = Pad 0 0 0 0; return $l }
function Put($c, $col, $row, $span = 1) { $tl.Controls.Add($c, $col, $row); if ($span -gt 1) { $tl.SetColumnSpan($c, $span) } }

$hIso = New-Text '' 'Windows ISO' 'The Windows installation ISO to build the base from. Download the official Windows 11 ISO from microsoft.com/software-download/windows11.'
$TxtIso = $hIso.Inner; $script:TxtIso = $TxtIso
$btnBrowseIso = New-Btn 'Browse...' 'ghost' 'Pick the Windows ISO file. After you choose it, its editions are read automatically.' {
    $d = New-Object System.Windows.Forms.OpenFileDialog
    $d.Filter = 'Windows ISO (*.iso)|*.iso'
    if ($d.ShowDialog($script:Form) -eq [System.Windows.Forms.DialogResult]::OK) { $script:TxtIso.Text = $d.FileName; Read-Editions }
  } 100 32
$btnBrowseIso.Anchor = 'Left'; $btnBrowseIso.Margin = Pad 0 0 8 0
$btnRead = New-Btn 'Read editions' 'ghost' 'Mounts the ISO and lists the Windows editions inside it (the same as "dism /Get-WimInfo"). Pro is selected automatically.' { Read-Editions } 124 32
$btnRead.Anchor = 'Left'; $btnRead.Margin = Pad 0 0 14 0
Put (Lbl 'Windows ISO') 0 0; Put $hIso 1 0; Put $btnBrowseIso 2 0; Put $btnRead 3 0

$CmbEdition = New-Combo 'Edition' 'Which Windows edition to install into the base. Choose Pro (or Enterprise/Education): Home cannot boot from a VHDX. Your digital licence usually activates the same edition you already have on this PC.' 'Pick the ISO, then click Read editions'
$script:CmbEdition = $CmbEdition
Put (Lbl 'Edition') 0 1; Put $CmbEdition 1 1 3

$hName = New-Text 'base' 'File name' 'Name of the base disk file (".vhdx" is added). Use a version in the name if you plan to rebuild later, e.g. base-25H2.'
$TxtBaseName = $hName.Inner; $script:TxtBaseName = $TxtBaseName
$lExt = Lbl '.vhdx'; $lExt.Margin = Pad 0 0 0 0
Put (Lbl 'File name') 0 2; Put $hName 1 2; Put $lExt 2 2 2

$hBoot = New-Text 'Win - Base' 'Boot menu name' 'The name shown in the boot menu when the PC starts. You boot the base only once, to set it up; after that it is locked.'
$TxtBootLabel = $hBoot.Inner; $script:TxtBootLabel = $TxtBootLabel
Put (Lbl 'Boot menu name') 0 3; Put $hBoot 1 3 3

$hSize = New-Num 40 4000 100 110 'Maximum size' 'The largest size the virtual disk can grow to. The file starts small and grows as data is added. Every environment built on this base gets the same maximum. The default is 50% of the free space on the drive of the VHD folder (40-4000 GB); once you change it by hand it is left alone. 80-150 GB is typical; keep games and big data on a physical drive instead. You can change the size later with "Change max size..." on the Environments page.'
$NumSize = $hSize.Inner; $script:NumSize = $NumSize
$script:SizeTouched = $false; $script:SettingSize = $false
$NumSize.Add_ValueChanged({ if (-not $script:SettingSize) { $script:SizeTouched = $true } })
$NumSize.Add_TextChanged({ if (-not $script:SettingSize) { $script:SizeTouched = $true } })
Put (Lbl 'Max size (GB)') 0 4; Put $hSize 1 4

$ChkAddBoot = New-Check 'Add it to the boot menu (needed to set it up)' $true 'Add to boot menu' 'Creates a boot menu entry for the base so you can start it once and finish Windows setup. Your current Windows stays the default.'
$script:ChkAddBoot = $ChkAddBoot
$ChkNoExpand = New-Check "Don't expand the file to full size when booted (saves disk space)" $false "Don't expand at boot" 'Normally Windows grows a dynamic VHDX to its FULL maximum size while it is booted (a 100 GB disk takes 100 GB on the drive). Ticking this writes VirtualDiskExpandOnMount=4 into the new Windows, so files stay small. Every environment built on this base inherits it. Risk: if the physical drive fills up completely, the running environment crashes.'
$script:ChkNoExpand = $ChkNoExpand
Put (Lbl 'Options') 0 5; Put $ChkAddBoot 1 5 3; Put $ChkNoExpand 1 6 3

$hAns = New-Text '' 'Answer file (optional)' 'An unattend.xml / autounattend.xml to apply to the new Windows (skip OOBE, create the user, computer name, language, scripts...). It is copied to Windows\Panther\unattend.xml, so the specialize and oobeSystem passes run on the first boot. windowsPE-pass settings (disk layout, edition, setup product key) cannot apply because Windows Setup is not used. Leave empty to use the one inside the ISO, if there is one.'
$TxtAnswer = $hAns.Inner; $script:TxtAnswer = $TxtAnswer
$btnBrowseAf = New-Btn 'Browse...' 'ghost' 'Choose an external answer file. It overrides any autounattend.xml inside the ISO.' {
    $d = New-Object System.Windows.Forms.OpenFileDialog
    $d.Filter = 'Answer file (*.xml)|*.xml|All files (*.*)|*.*'
    if ($d.ShowDialog($script:Form) -eq [System.Windows.Forms.DialogResult]::OK) { $script:TxtAnswer.Text = $d.FileName }
  } 100 32
$btnBrowseAf.Anchor = 'Left'; $btnBrowseAf.Margin = Pad 0 0 14 0
Put (Lbl 'Answer file') 0 7; Put $hAns 1 7; Put $btnBrowseAf 2 7 2

$ChkIsoAnswer = New-Check 'Pick the ISO and click "Read editions" to look for an autounattend.xml' $false 'Use answer file from ISO' 'Many custom ISOs contain autounattend.xml in the root. Normally only Windows Setup reads it; this tool applies the image directly, so it copies the file (and sources\$OEM$ folders, if present) into the new Windows itself. A file chosen with Browse overrides this.'
$ChkIsoAnswer.Enabled = $false; $script:ChkIsoAnswer = $ChkIsoAnswer
Put $ChkIsoAnswer 1 8 3

$bFlow = New-Flow; $bFlow.Dock = 'Fill'; $bFlow.Margin = Pad 0 0 0 0; $bFlow.Padding = Pad 0 8 0 0
$BtnCreate = New-Btn 'Create base VHDX' 'primary' 'Does everything in one go: creates the virtual disk file in the VHD folder, partitions and formats it, installs the chosen Windows edition into it with DISM (5-15 minutes), applies the answer file and the optional no-expand setting, detaches it and adds a boot menu entry, without changing your default Windows. A backup of the boot configuration is saved first.' { New-BaseVhdx } 230 42
$BtnCreate.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 10.5); $BtnCreate.Radius = 10; $BtnCreate.Margin = Pad 0 0 14 0
$bSys = New-Btn 'Copy sysprep command' 'ghost' "Copies this command to the clipboard:`r`n$SysprepCmd`r`nOptional: run it in an administrator Command Prompt INSIDE the base, as the last thing before you create environments. It gives every environment its own unique identity (recommended if several will be on the network or join a domain). The base then shuts down; each environment runs a short setup on its first boot." {
    [System.Windows.Forms.Clipboard]::SetText($SysprepCmd)
    Write-Log "Copied to clipboard: $SysprepCmd"
  } 190 42
$bSys.Radius = 10
$bFlow.Controls.Add($BtnCreate); $bFlow.Controls.Add($bSys)
# the action buttons are pinned to the bottom of the page so they never scroll out of view
$actPanel = New-Object System.Windows.Forms.Panel
$actPanel.Dock = 'Bottom'; $actPanel.Height = 58; $actPanel.BackColor = $script:cWhite; $actPanel.Padding = Pad 124 0 0 0
$bFlow.Padding = Pad 0 6 0 0; $bFlow.WrapContents = $false
$actPanel.Controls.Add($bFlow)
$script:actPanel = $actPanel
# narrow window: drop the left indent so both buttons stay on one line
$actPanel.Add_Resize({ param($s, $e) $l = $(if ($s.ClientSize.Width -ge 600) { 124 } else { 0 }); if ($s.Padding.Left -ne $l) { $s.Padding = Pad $l 0 0 0 } })

$StepsBox = New-Label ("AFTER THE BASE IS CREATED`r`n`r`n" +
    "1.  Restart and pick the base in the boot menu (the tool offers to do this for you).`r`n`r`n" +
    "2.  Finish Windows setup. Install drivers, all Windows Updates, and the apps EVERY environment should have. Keep it lean.`r`n`r`n" +
    "3.  Optional: run sysprep (button on the left) as the last step.`r`n`r`n" +
    "4.  Shut down and start your normal Windows.`r`n`r`n" +
    "5.  Open this tool > Environments > select the base > 'New environment from selected'. Create as many as you like.`r`n`r`n" +
    "After that, never boot or change the base: the environments are built on it.") $script:fSmall $script:cGrey
$StepsBox.Dock = 'Fill'; $StepsBox.Padding = Pad 32 6 0 0
$stepsSep = New-Object System.Windows.Forms.Panel; $stepsSep.Dock = 'Left'; $stepsSep.Width = 1; $stepsSep.BackColor = $script:cHair
$sideBox = New-Object System.Windows.Forms.Panel; $sideBox.Dock = 'Right'; $sideBox.Width = 291; $sideBox.BackColor = $script:cWhite
$sideBox.Controls.Add($StepsBox); $sideBox.Controls.Add($stepsSep); $stepsSep.SendToBack()
$script:SideBox = $sideBox
$scrBase = New-Object System.Windows.Forms.Panel
$scrBase.Dock = 'Fill'; $scrBase.AutoScroll = $true; $scrBase.BackColor = $script:cWhite
$scrBase.Controls.Add($tl)
$pBase.Controls.Add($sideBox); $pBase.Controls.Add($actPanel); $pBase.Controls.Add($scrBase)
$sideBox.SendToBack(); $scrBase.BringToFront()
# small window: hide the side instructions when they would crowd the form
$pBase.Add_Resize({ param($s, $e) $v = ($s.ClientSize.Width -ge 840); $script:SideBox.Visible = $v })

# ======================= PAGE 3: ENVIRONMENTS =======================
$EnvList = New-List 'EnvList' @(@('Name', 150), @('Type', 110), @('Built on', 120), @('Size', 90), @('Max', 70), @('Boot menu name', 170), @('Status', 110)) 'No .vhdx files in this VHD folder yet. Create a base on the Create base page.'
$script:EnvList = $EnvList
$EnvList.Add_SelectedIndexChanged({ if ($this.SelectedItems.Count) { $e = $this.SelectedItems[0].Tag; Show-HelpText "Selected: $($e.Name)" (Get-EnvSummary $e) } })
Add-Help $EnvList 'Environments' 'Every .vhdx in the VHD folder. Base = the clean Windows that environments are built on (never boot it). Child = an environment that only stores its own changes on top of a base. Standalone = an independent full disk. Select one, then use the buttons below.'
$cardEnv = New-ListCard $EnvList
$rp = New-Object System.Windows.Forms.Panel; $rp.Dock = 'Bottom'; $rp.Height = 160; $rp.BackColor = $script:cWhite
$rp.Add_Paint({ param($s, $e) $e.Graphics.DrawLine($script:penHair, 0, 0, $s.Width, 0) })
$script:envLayout = {
  param($s, $e)
  # narrow window: buttons drop their icons (and the 24px they add) so fewer rows wrap and the list keeps its height
  $narrow = ($s.ClientSize.Width -lt 700)
  if ($null -eq $script:envIcons) { $script:envIcons = @{} }
  foreach ($c in $s.Controls) {
    if ($c -isnot [RBtn]) { continue }
    $k = $c.GetHashCode()
    if ($narrow -and $c.Icon -and -not $script:envIcons.ContainsKey($k)) { $script:envIcons[$k] = $c.Icon; $c.Icon = ''; $c.Width -= 24 }
    elseif (-not $narrow -and $script:envIcons.ContainsKey($k)) { $c.Icon = $script:envIcons[$k]; $c.Width += 24; $script:envIcons.Remove($k) }
  }
  $y = 12; $x = 0
  foreach ($c in $s.Controls) {
    if ($c.Tag -is [string] -and $c.Tag -eq 'grp') { if ($x -gt 0) { $y += 32 }; $c.Location = Pt 0 ($y + 0); $x = 100 }
    else {
      if (($x + $c.Width) -gt $s.ClientSize.Width -and $x -gt 100) { $x = 100; $y += 32 }
      $c.Location = Pt $x $y; $x += $c.Width + 8
    }
  }
  $nh = $y + 30 + 6
  if ($s.Height -ne $nh) { $s.Height = $nh }
  if ($s.Parent) { $s.Parent.PerformLayout() }
}
$rp.Add_Resize($script:envLayout); $script:rp = $rp
function Add-EnvGroup([string]$Name) {
  $gl = Grp $Name; $gl.Size = Sz 92 30; $gl.TextAlign = 'MiddleLeft'; $gl.Tag = 'grp'; $script:rp.Controls.Add($gl)
}
Add-EnvGroup 'Create'
$rp.Controls.Add((New-Btn 'New environment from selected' 'primary' "Creates a new environment (e.g. work, gaming, sandbox) built on the selected base. The new file starts at a few MB and stores only what changes compared to the base. A boot menu entry is added, and the tool offers to lock the base (read-only, removed from the boot menu) so it can't be changed by accident." { New-ChildEnv; Update-All }))
$rp.Controls.Add((New-Btn 'Make standalone copy' 'ghost' 'Creates an independent full copy of the selected environment, merged with its base into one file that no longer depends on anything. Useful for keeping an environment forever, moving it to another drive, or making it the base for a new set. Takes longer and uses more space.' { New-StandaloneCopy; Update-All }))
Add-EnvGroup 'Snapshots'
$rp.Controls.Add((New-Btn 'Snapshot' 'ghost' 'Saves a copy of the selected environment into <VHD folder>\snapshots, with the date and an optional note in the name. Do this before risky changes (driver updates, new software). Environments are usually small, so this is quick. The environment must not be the one you are running.' { Save-Snapshot; Update-All }))
$rp.Controls.Add((New-Btn 'Restore snapshot...' 'ghost' "Rolls the selected environment back to a snapshot you choose. Everything changed since that snapshot is lost. Works only while you're NOT running that environment." { Restore-Snapshot; Update-All }))
$rp.Controls.Add((New-Btn 'Open snapshots folder' 'ghost' 'Opens <VHD folder>\snapshots in File Explorer, where you can delete old snapshots you no longer need.' {
    $d = Join-Path (Get-VhdFolder) 'snapshots'; New-Item -ItemType Directory -Path $d -Force | Out-Null; Start-Process explorer.exe $d }))
Add-EnvGroup 'Boot menu'
$rp.Controls.Add((New-Btn 'Restart into this' 'ghost' 'Restarts the PC straight into the selected environment, for this one restart only (bcdedit /bootsequence). Your default does not change. You are asked before the restart happens.' {
    $e = Get-SelectedEnv; Assert-NoChildren $e; $b = Get-EnvBootEntry $e -OfferToAdd; Update-All; Start-RestartInto $b.Id $b.Description }))
$rp.Controls.Add((New-Btn 'Create desktop shortcut' 'ghost' 'Puts a shortcut on your desktop that restarts the PC into the selected environment, for that one restart only (it asks for confirmation and administrator rights first). If the environment is not in the boot menu yet, you are offered to add it.' {
    $e = Get-SelectedEnv; Assert-NoChildren $e; $b = Get-EnvBootEntry $e -OfferToAdd; Update-All
    $p = New-RestartShortcut $b.Id $b.Description $e.Name
    Show-Info "Shortcut created on your desktop:`r`n$p`r`n`r`nIf you later remove and re-add this environment's boot menu entry, create the shortcut again." }))
$rp.Controls.Add((New-Btn 'Set as default boot' 'ghost' 'Makes the selected environment the one that starts automatically when nobody picks from the boot menu.' {
    $e = Get-SelectedEnv; Assert-NoChildren $e; $b = Get-EnvBootEntry $e -OfferToAdd; Invoke-Bcd @('/default', $b.Id) | Out-Null; Write-Log "Default boot is now '$($b.Description)'."; Update-All }))
$rp.Controls.Add((New-Btn 'Add boot menu entry' 'ghost' 'Adds the selected environment to the boot menu, e.g. a standalone copy, or an environment whose entry you removed. Not allowed for a base that others are built on.' {
    $e = Get-SelectedEnv; Assert-NoChildren $e
    $l = Read-Text 'Name to show in the boot menu:' 'Boot menu name' "Win - $($e.Name)"; if (-not $l) { return }
    New-BootEntry $e.Path $l | Out-Null; Update-All }))
$rp.Controls.Add((New-Btn 'Rename boot menu entry' 'ghost' 'Changes the name shown for the selected environment in the boot menu.' {
    $e = Get-SelectedEnv; $b = Get-EnvBootEntry $e
    $l = Read-Text 'New boot menu name:' 'Rename' $b.Description; if (-not $l) { return }
    Invoke-Bcd @('/set', $b.Id, 'description', $l) | Out-Null; Write-Log "Renamed to '$l'."; Update-All }))
$rp.Controls.Add((New-Btn 'Remove boot menu entries' 'ghost' 'Removes the selected environment from the boot menu. The file is kept, so you can add it back later.' {
    $e = Get-SelectedEnv; Assert-NotRunning $e
    if (-not $e.Boot.Count) { throw "'$($e.Name)' is not in the boot menu." }
    if (-not (Confirm-Action "Remove '$($e.Name)' from the boot menu? (The file is kept.)")) { return }
    foreach ($b in $e.Boot) { Invoke-Bcd @('/delete', $b.Id) | Out-Null; Write-Log "Removed '$($b.Description)'." }; Update-All }))
$rp.Controls.Add((New-Btn 'Disable expand-on-boot' 'ghost' 'Stops the selected environment from growing its file to the full maximum size while it is booted, using the registry setting VirtualDiskExpandOnMount=4. Not needed if you ticked the option when creating the base. Risk: if the physical drive fills up, that Windows crashes.' { Disable-EnvExpand; Update-All }))
Add-EnvGroup 'Manage'
$rp.Controls.Add((New-Btn 'Change max size...' 'ghost' 'Changes the maximum size (the "Max" column) of a standalone disk, or of a base nobody is built on. Growing enlarges the virtual disk and extends the Windows partition inside it automatically. Shrinking needs the Hyper-V PowerShell module and is only possible if the data inside fits. Environments built on a base (differencing disks) cannot be resized: use "Make standalone copy" first. Not allowed for the running Windows or a locked disk, and the disk must not be in use.' { Set-EnvMaxSize; Update-All }))
$rp.Controls.Add((New-Btn 'Lock / unlock' 'ghost' 'Lock = make the file read-only and remove it from the boot menu, so it cannot be changed. Do this for a base once environments are built on it. Unlock makes it writable again, which is only allowed when nothing is built on it.' { Switch-EnvLock; Update-All }))
$rp.Controls.Add((New-Btn 'Reset to fresh' 'danger' 'Erases everything inside the selected environment and starts it again as a clean copy of its base. Its name and boot menu entry stay the same. Ideal for a throwaway "sandbox" environment.' { Reset-Env; Update-All }))
$rp.Controls.Add((New-Btn 'Delete environment' 'danger' 'Permanently deletes the selected environment file and removes its boot menu entries, and optionally its snapshots. A base that other environments are built on cannot be deleted until those are deleted.' { Remove-Env; Update-All }))
foreach ($c in $rp.Controls) { if ($c -is [RBtn]) { $c.Height = 30 } }
$pEnv.Controls.Add($cardEnv); $pEnv.Controls.Add($rp); $cardEnv.BringToFront()

# ======================= PAGE 4: BOOT MENU =======================
$BootList = New-List 'BootList' @(@('Boot menu name', 190), @('Boots from', 300), @('Status', 190), @('Id', 220)) 'No Windows boot entries could be read. Reading the boot menu needs administrator rights.'
$script:BootList = $BootList
Add-Help $BootList 'Boot menu' 'All Windows entries in the boot menu (the default is shown in bold). "Boots from" shows the VHDX file, or the physical partition for a normal install.'
$cardBoot = New-ListCard $BootList
$f4 = New-Flow; $f4.Dock = 'Bottom'; $f4.AutoSize = $true; $f4.Padding = Pad 0 18 0 0
[void]$f4.Controls.Add((New-Btn 'Set as default' 'primary' 'Makes the selected entry start automatically when nobody picks from the boot menu.' {
    $b = Get-SelectedBoot; Assert-BootableEntry $b; Invoke-Bcd @('/default', $b.Id) | Out-Null; Write-Log "Default is now '$($b.Description)'."; Update-All }))
[void]$f4.Controls.Add((New-Btn 'Restart into this' 'ghost' 'Restarts the PC into the selected entry once. The default does not change. You are asked first.' {
    $b = Get-SelectedBoot; Assert-BootableEntry $b; Start-RestartInto $b.Id $b.Description }))
[void]$f4.Controls.Add((New-Btn 'Rename' 'ghost' 'Changes the name of the selected entry in the boot menu.' {
    $b = Get-SelectedBoot; $l = Read-Text 'New boot menu name:' 'Rename' $b.Description; if (-not $l) { return }
    Invoke-Bcd @('/set', $b.Id, 'description', $l) | Out-Null; Write-Log "Renamed to '$l'."; Update-All }))
[void]$f4.Controls.Add((New-Btn 'Delete entry' 'danger' 'Removes the selected entry from the boot menu. Only the menu entry is removed: no files are deleted. You cannot delete the entry of the Windows you are running.' {
    $b = Get-SelectedBoot
    $cur = Get-BootEntries '{current}'; if ($cur.Count -and $cur[0].Id -eq $b.Id) { throw 'That is the Windows you are running right now; its entry cannot be deleted from here.' }
    if (-not (Confirm-Action "Remove '$($b.Description)' from the boot menu?`r`n(No files are deleted.)")) { return }
    Invoke-Bcd @('/delete', $b.Id) | Out-Null; Write-Log "Deleted entry '$($b.Description)'."; Update-All }))
$bRef4 = New-Btn 'Refresh' 'ghost' 'Re-reads the boot menu.' { Update-BootList }
$f4.Controls.Add($bRef4); $f4.SetFlowBreak($bRef4, $true)
$wl = New-Label 'Boot menu wait (seconds):' $script:fBody $script:cGrey; $wl.AutoSize = $true; $wl.Margin = Pad 0 15 10 0
$hTimeout = New-Num 0 999 10 96 'Boot menu wait' 'How many seconds the boot menu waits for you to choose before starting the default. 0 = skip the menu.'
$NumTimeout = $hTimeout.Inner; $script:NumTimeout = $NumTimeout
$hTimeout.Margin = Pad 0 10 8 0; $hTimeout.Anchor = 'None'
$bWait = New-Btn 'Set wait' 'ghost' 'Applies the boot menu wait time on the left.' {
    Invoke-Bcd @('/timeout', [string][int]$NumTimeout.Value) | Out-Null; Write-Log "Boot menu now waits $([int]$NumTimeout.Value) seconds." } 90 32
$bWait.Margin = Pad 0 10 0 0
$f4.Controls.Add($wl); $f4.Controls.Add($hTimeout); $f4.Controls.Add($bWait); $f4.SetFlowBreak($bWait, $true)
$note4 = New-Label 'Every change to the boot menu is backed up automatically. Restore an earlier state on the Backup / restore page.' $script:fSmall $script:cGrey
$note4.Size = Sz 520 34; $note4.Margin = Pad 0 6 0 0; $f4.Controls.Add($note4)
$pBoot.Controls.Add($cardBoot); $pBoot.Controls.Add($f4); $cardBoot.BringToFront()

# ======================= PAGE 5: BACKUP / RESTORE =======================
$BackupList = New-List 'BackupList' @(@('Date / time', 190), @('Reason / action', 380), @('Size', 90)) 'No boot configuration backups yet. One is made automatically before every change, or click Back up now.' $true
$script:BackupList = $BackupList
Add-Help $BackupList 'Boot configuration backups' 'Every saved state of the boot menu, newest first. A backup is made automatically before each change made with this tool (add / remove / rename entries, default, wait time, restore), plus any you create by hand (orange). Select one to see what is in it and what restoring it would change.'
$cardBackup = New-ListCard $BackupList
$detH = New-Multi (New-Object System.Drawing.Font('Consolas', 9)); $detH.Dock = 'Fill'
$BackupInfo = $detH.Inner; $script:BackupInfo = $BackupInfo
$detWrap = New-Object System.Windows.Forms.Panel; $detWrap.Dock = 'Bottom'; $detWrap.Height = 112; $detWrap.BackColor = $script:cWhite; $detWrap.Padding = Pad 0 6 0 0
$dl = Grp 'Details of selected backup'; $dl.Dock = 'Left'; $dl.Width = 240; $dl.TextAlign = 'MiddleLeft'
$kl = New-Label 'Keep newest automatic backups' $script:fBody $script:cGrey; $kl.Dock = 'Right'; $kl.Width = 220; $kl.TextAlign = 'MiddleRight'
$hKeep = New-Num 10 1000 $script:KeepBackups 100 'Backups to keep' 'How many automatic backups to keep. Older automatic ones are deleted when a new one is made. Backups you create with "Back up now" are never deleted automatically. Each backup is only a few tens of KB.'
$NumKeep = $hKeep.Inner; $script:NumKeep = $NumKeep
$NumKeep.Add_ValueChanged({ $script:KeepBackups = [int]$this.Value })
$hKeep.Anchor = 'None'; $hKeep.Dock = 'Right'; $hKeep.Margin = Pad 0 0 0 0
$ksp = New-Object System.Windows.Forms.Panel; $ksp.Dock = 'Right'; $ksp.Width = 10; $ksp.BackColor = $script:cWhite
$hdr = New-Object System.Windows.Forms.Panel; $hdr.Dock = 'Top'; $hdr.Height = 34; $hdr.BackColor = $script:cWhite
$hdr.Controls.Add($dl); $hdr.Controls.Add($kl); $hdr.Controls.Add($ksp); $hdr.Controls.Add($hKeep)
$detWrap.Controls.Add($detH); $detWrap.Controls.Add($hdr); $detH.BringToFront()
$BackupList.Add_SelectedIndexChanged({
    try {
      $n = $script:BackupList.SelectedItems.Count
      if ($n -eq 1) { $script:BackupInfo.Text = Get-BackupInfo $script:BackupList.SelectedItems[0].Tag }
      elseif ($n -gt 1) { $script:BackupInfo.Text = "$n backups selected." }
      else { $script:BackupInfo.Text = '' }
    }
    catch { $script:BackupInfo.Text = "Could not read this backup: $($_.Exception.Message)" }
  })
$f5 = New-Flow; $f5.Dock = 'Bottom'; $f5.AutoSize = $true; $f5.Padding = Pad 0 14 0 0
[void]$f5.Controls.Add((New-Btn 'Back up now' 'primary' 'Saves the current boot menu configuration right now, with an optional note. Manual backups are never removed automatically.' {
    $note = Read-Text 'Optional short note for this backup (e.g. before-bios-update). Leave empty for none:' 'Back up now' ''
    $reason = 'manual'; $s = ConvertTo-Slug $note; if ($s) { $reason = "manual-$s" }
    Backup-Bcd -Reason $reason -Force; Update-BackupList }))
[void]$f5.Controls.Add((New-Btn 'Restore selected...' 'ghost' 'Replaces the whole boot menu with the selected backup: entries, default and wait time. You see exactly what changes first, and the current state is saved automatically so the restore can be undone. VHDX files are not touched.' { Restore-BcdBackup }))
[void]$f5.Controls.Add((New-Btn 'Delete selected' 'danger' 'Deletes the selected backup file(s). Only the backup is removed.' {
    $sel = Get-SelectedBackups
    if (-not (Confirm-Action "Delete $($sel.Count) backup file(s)?")) { return }
    foreach ($b in $sel) { Remove-Item -LiteralPath $b.Path -Force; Write-Log "Deleted backup $($b.Name)" }
    Update-BackupList }))
[void]$f5.Controls.Add((New-Btn 'Open backups folder' 'ghost' 'Opens <VHD folder>\bcd-backups in File Explorer.' { Start-Process explorer.exe (Get-BackupDir) }))
$bRef5 = New-Btn 'Refresh' 'ghost' 'Re-reads the backup list.' { Update-BackupList }
$f5.Controls.Add($bRef5); $f5.SetFlowBreak($bRef5, $true)
$note5 = New-Label 'A backup is made automatically before every change this tool makes to the boot menu, and before every restore.' $script:fSmall $script:cGrey
$note5.Size = Sz 520 34; $note5.Margin = Pad 0 6 0 0; $f5.Controls.Add($note5)
$pBackup.Controls.Add($cardBackup); $pBackup.Controls.Add($detWrap); $pBackup.Controls.Add($f5); $cardBackup.BringToFront()

# ---- sidebar navigation ----
$Nav = New-Object NavRail
$Nav.Dock = 'Left'; $Nav.Width = 212
$Nav.Items = @('Check system', 'Create base', 'Environments', 'Boot menu', 'Backup / restore')
$Nav.Sub = 'Native VHD boot'
$Nav.Footer = $(if ($isAdmin) { 'Running as administrator' } else { 'Not elevated (limited)' })
$script:Nav = $Nav
$Nav.Add_SelectedChanged({ param($s, $e) Show-Page $s.Selected })
$script:lists = @($EnvList, $BootList, $BackupList)
function Show-Page([int]$i) {
  for ($k = 0; $k -lt $script:pageList.Count; $k++) { $script:pageList[$k].Visible = ($k -eq $i) }
  $script:Nav.Pick($i)
  $script:PageTitle.Text = $script:Nav.Items[$i]
  $script:pageList[$i].BringToFront()
  if ($i -eq 2) { & $script:envLayout $script:rp $null }
  # Backup / restore: re-read the saved boot-configuration backups every time the page is opened
  if ($i -eq 4 -and $script:TxtFolder.Text.Trim()) {
    try { Update-BackupList } catch { Write-Log "Could not refresh the backup list: $($_.Exception.Message)" }
  }
  foreach ($l in $script:lists) { if ($l.Visible) { $l.Refresh() } }
}
# the sidebar follows the busy state (Set-Busy disables $script:Tabs)
$Tabs.Add_EnabledChanged({ $script:Nav.Enabled = $this.Enabled })
$Form.Add_KeyDown({
    param($s, $e)
    if ($e.Control -and $e.KeyValue -ge 49 -and $e.KeyValue -le 53 -and $script:Tabs.Enabled) { Show-Page ($e.KeyValue - 49); $e.Handled = $true }
  })

# ---- page title (top of the content area) ----
$top = New-Object System.Windows.Forms.Panel; $top.Dock = 'Top'; $top.Height = 48; $top.BackColor = $script:cWhite
$top.Add_Paint({ param($s, $e) $e.Graphics.DrawLine($script:penHair, 0, $s.Height - 1, $s.Width, $s.Height - 1) })
$PageTitle = New-Label 'Check system' (New-Object System.Drawing.Font('Segoe UI Light', 20)) $script:cInk
$PageTitle.Dock = 'Top'; $PageTitle.Height = 42; $PageTitle.TextAlign = 'MiddleLeft'
$script:PageTitle = $PageTitle
$top.Controls.Add($PageTitle)

# ---- Locations: the saved VHD folders shown at the top of the sidebar ----
# $script:TxtFolder is a hidden TextBox (never added to the form) that holds the ACTIVE folder; everything else reads it
# through Get-VhdFolder. Empty text = no active location (empty state).
$TxtFolder = New-Object System.Windows.Forms.TextBox; $script:TxtFolder = $TxtFolder
$TxtFolder.Add_TextChanged({ try { Update-DefaultBaseSize } catch {} })
$script:Locations = @()          # saved folder paths, in list order
$script:ActiveLocation = ''      # path of the active one ('' = none)
$script:LocLabels = @()
$script:ConfigPersist = -not $VhdFolder     # -VhdFolder (test/demo) runs never read or write config.json
$script:CfgNoted = $false
$script:ScriptDir = $PSScriptRoot
if (-not $script:ScriptDir -and $PSCommandPath) { $script:ScriptDir = Split-Path $PSCommandPath -Parent }
if (-not $script:ScriptDir) { $script:ScriptDir = (Get-Location).Path }
$script:CfgPrimary = Join-Path $script:ScriptDir 'config.json'
$script:CfgFallback = Join-Path $env:APPDATA 'VhdxBootManager\config.json'

function Format-LocPath([string]$p) { return $p.Trim().Trim('"').TrimEnd('\') }
function Test-LocationExists([string]$p) { try { return (Test-Path -LiteralPath $p -PathType Container) } catch { return $false } }
function Find-Location([string]$p) {
  $k = Format-LocPath $p
  for ($i = 0; $i -lt $script:Locations.Count; $i++) { if ((Format-LocPath $script:Locations[$i]) -ieq $k) { return $i } }
  return -1
}
# first existing location from $Start to the end of the list, then backwards from $Start-1; -1 if none exists
function Get-LocationFallback([int]$Start) {
  $n = $script:Locations.Count
  for ($i = $Start; $i -lt $n; $i++) { if ($i -ge 0 -and (Test-LocationExists $script:Locations[$i])) { return $i } }
  for ($i = [Math]::Min($Start, $n) - 1; $i -ge 0; $i--) { if (Test-LocationExists $script:Locations[$i]) { return $i } }
  return -1
}
function Set-ActiveFolder([string]$p) { $script:ActiveLocation = $p; $script:TxtFolder.Text = $p; Update-LocHighlight }
function Update-LocHighlight {
  if (-not $script:Nav) { return }
  $script:Nav.NeedLoc = -not $script:TxtFolder.Text.Trim()   # highlights the sidebar section while no location is active
  $script:Nav.Invalidate()
}

function Read-Config {
  $f = @($script:CfgPrimary, $script:CfgFallback) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } |
  Sort-Object { (Get-Item -LiteralPath $_).LastWriteTime } -Descending | Select-Object -First 1
  if (-not $f) { return $null }
  try {
    $j = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json
    if ($null -eq $j) { throw 'the file is empty' }
    $list = @()
    foreach ($l in @($j.locations)) {
      $p = ''
      if ($l -is [string]) { $p = $l } elseif ($l -and $l.path) { $p = [string]$l.path }
      $p = Format-LocPath $p
      if ($p -and (@($list | Where-Object { $_ -ieq $p }).Count -eq 0)) { $list += $p }
    }
    return @{ Locations = $list; Active = (Format-LocPath ([string]$j.active)) }
  }
  catch { Write-Log "Could not read $f ($($_.Exception.Message)) - starting without saved folders."; return $null }
}

# Atomic write (temp file + move). Falls back to %APPDATA% when the script folder is not writable.
function Save-Config {
  if (-not $script:ConfigPersist) { return }
  $obj = [ordered]@{ locations = @($script:Locations | ForEach-Object { [ordered]@{ path = $_ } }); active = $script:ActiveLocation }
  $json = $obj | ConvertTo-Json -Depth 4
  $err = ''
  foreach ($target in @($script:CfgPrimary, $script:CfgFallback)) {
    $tmp = $target + '.tmp'
    try {
      $dir = Split-Path $target -Parent
      if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
      [IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
      if (Test-Path -LiteralPath $target) {
        [IO.File]::Replace($tmp, $target, ($target + '.bak'))
        Remove-Item -LiteralPath ($target + '.bak') -Force -ErrorAction SilentlyContinue
      }
      else { [IO.File]::Move($tmp, $target) }
      if ($target -eq $script:CfgFallback -and -not $script:CfgNoted) {
        $script:CfgNoted = $true
        Write-Log "Notice: the program folder is not writable, so the folder list is saved in $target instead."
      }
      return
    }
    catch { $err = $_.Exception.Message; Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
  }
  Write-Log "Could not save the folder list: $err"
}

function Get-LocLeaf([string]$p) { try { return [IO.Path]::GetFileName($p.TrimEnd('\')) } catch { return '' } }
# sidebar rows: folder name; 'parent\name' when two locations share a name; full path as tooltip
function Sync-LocationsUi {
  if (-not $script:Nav) { return }
  $leafs = @($script:Locations | ForEach-Object { Get-LocLeaf $_ })
  $labels = @(); $tips = @(); $miss = @()
  for ($i = 0; $i -lt $script:Locations.Count; $i++) {
    $p = $script:Locations[$i]; $leaf = $leafs[$i]; $lab = $leaf
    if (-not $leaf) { $lab = $p }
    elseif (@($leafs | Where-Object { $_ -ieq $leaf }).Count -gt 1) {
      $pl = ''
      try { $dir = [IO.Path]::GetDirectoryName($p.TrimEnd('\')); if ($dir) { $pl = [IO.Path]::GetFileName($dir) } } catch {}
      if ($pl) { $lab = "$pl\$leaf" } else { $lab = $p }
    }
    $gone = -not (Test-LocationExists $p)
    $tip = $p
    if ($gone) { $tip += "`r`n(folder not found)" }
    if (-not $script:ConfigPersist) { $tip += "`r`n(temporary - not saved)" }
    $labels += $lab; $tips += $tip; $miss += $gone
  }
  $script:LocLabels = $labels
  $script:Nav.Locs = [string[]]$labels; $script:Nav.LocTips = [string[]]$tips; $script:Nav.LocMissing = [bool[]]$miss
  $script:Nav.ActiveLoc = $(if ($script:ActiveLocation) { Find-Location $script:ActiveLocation } else { -1 })
  $script:Nav.Relayout()
}

# make a saved location active, save the config and refresh everything (also used to re-read the active one)
# re-runs the system check for the active location (or clears its output when no location is active)
function Update-SystemCheckForLocation {
  if ($script:TxtFolder.Text.Trim()) { Invoke-SystemCheck }
  else { $script:CheckList.SetEmpty('nolocation') }
}
function Select-Location([int]$Index) {
  if ($Index -lt 0 -or $Index -ge $script:Locations.Count) { return }
  $p = $script:Locations[$Index]
  if (-not (Test-LocationExists $p)) { throw "The folder $p was not found (drive disconnected, or the folder was renamed or deleted?). Remove it from the list with the trash icon, or pick another folder." }
  Assert-VhdFolderPath $p
  $same = ($script:ActiveLocation -and ((Format-LocPath $script:ActiveLocation) -ieq (Format-LocPath $p)))
  Set-ActiveFolder $p
  Save-Config
  Update-All
  Update-SystemCheckForLocation
  if ($same) { Write-Log 'Refreshed.' } else { Write-Log "Active folder: $p" }
}

function Add-LocationFromDialog {
  $d = New-Object System.Windows.Forms.FolderBrowserDialog
  $d.Description = 'Folder for VHDX files (NTFS, not BitLocker-encrypted)'
  if ($d.ShowDialog($script:Form) -ne [System.Windows.Forms.DialogResult]::OK) { return }
  $p = Format-LocPath $d.SelectedPath
  Assert-VhdFolderPath $p
  $i = Find-Location $p
  if ($i -lt 0) {
    $script:Locations = @($script:Locations) + @($p)
    $i = $script:Locations.Count - 1
    Write-Log "Added folder $p"
  }
  Select-Location $i
}

# removes the entry from the list only - never touches files
function Remove-Location([int]$Index) {
  if ($Index -lt 0 -or $Index -ge $script:Locations.Count) { return }
  $removed = $script:Locations[$Index]
  $wasActive = [bool]($script:ActiveLocation -and ((Format-LocPath $removed) -ieq (Format-LocPath $script:ActiveLocation)))
  $new = @()
  for ($k = 0; $k -lt $script:Locations.Count; $k++) { if ($k -ne $Index) { $new += $script:Locations[$k] } }
  $script:Locations = $new
  Write-Log "Removed $removed from the VHD locations list (the folder and its files were not touched)."
  if ($wasActive) {
    $j = Get-LocationFallback $Index
    if ($j -ge 0) { Set-ActiveFolder $script:Locations[$j]; Write-Log "Active folder: $($script:Locations[$j])" }
    else { Set-ActiveFolder ''; Write-Log 'No active folder. Click Browse in the VHD locations section to pick one.' }
  }
  Save-Config
  Update-All
  if ($wasActive) { Update-SystemCheckForLocation }
}

function Initialize-Locations {
  if ($VhdFolder) {
    $p = Format-LocPath $VhdFolder
    $script:Locations = @($p); Set-ActiveFolder $p
    return
  }
  $cfg = Read-Config
  if ($cfg) { $script:Locations = @($cfg.Locations) }
  if ($script:Locations.Count -eq 0) {
    # nothing saved: no folder is assumed - the user has to pick one (the sidebar section is highlighted)
    $script:TxtFolder.Text = ''; Update-LocHighlight
    Write-Log 'No VHD location is set yet. Click the Browse icon under VHD LOCATIONS (top left) to pick the folder for your VHDX files.'
    return
  }
  $a = Find-Location $cfg.Active
  if ($a -ge 0 -and (Test-LocationExists $script:Locations[$a])) { Set-ActiveFolder $script:Locations[$a]; return }
  if ($cfg.Active) { Write-Log "The saved folder $($cfg.Active) no longer exists." }
  $j = Get-LocationFallback $(if ($a -ge 0) { $a + 1 } else { 0 })
  if ($j -ge 0) { Set-ActiveFolder $script:Locations[$j]; Write-Log "Using $($script:Locations[$j]) instead." }
  else { Write-Log 'None of the saved folders exist right now. Pick another one with Browse in the VHD locations section.' }
}

$Nav.Add_BrowseClick({ Invoke-Action 'Add folder' { Add-LocationFromDialog } })
$Nav.Add_LocClick({ param($s, $e) $locIdx = $e.Index; Invoke-Action 'Switch folder' { Select-Location $locIdx } })
$Nav.Add_LocRemove({ param($s, $e) $locIdx = $e.Index; Invoke-Action 'Remove folder from list' { Remove-Location $locIdx } })
$Nav.Add_LocHover({
    param($s, $e)
    $i = $e.Index
    if ($i -eq -2) { Show-HelpText 'VHD locations: Browse' 'Pick a folder for your VHDX files (it must be on an NTFS drive that is NOT BitLocker-encrypted, with a plain-letters path). It is added to the VHD locations list, becomes the active folder, and all pages are refreshed. A folder that is already in the list is just made active.' }
    elseif ($i -eq -3) { Show-HelpText 'VHD locations: remove from list' 'Removes this folder from the VHD locations list only. The folder and the files in it are never deleted. If it was the active one, the next folder in the list becomes active.' }
    elseif ($i -ge 0 -and $i -lt $script:Locations.Count) {
      Show-HelpText ("VHD location: " + $script:LocLabels[$i]) ($script:Locations[$i] + "`r`nClick to make this folder the active one: the pages then show its environments, snapshots, backups and log. Click the active folder again to re-read it after changing files outside the tool. The active folder has the orange marker; the trash icon removes it from the list (files are never deleted).")
    }
  })

# ---- bottom card: description, status, log ----
$botCard = New-Object RCard; $botCard.Dock = 'Bottom'; $botCard.Height = 204; $botCard.Padding = Pad 18 10 18 10; $botCard.Radius = 12
$LogBox = New-Object System.Windows.Forms.TextBox
$LogBox.Multiline = $true; $LogBox.ReadOnly = $true; $LogBox.BorderStyle = 'None'; $LogBox.BackColor = $script:cWhite; $LogBox.ForeColor = $script:cGrey
$LogBox.Font = New-Object System.Drawing.Font('Consolas', 9); $LogBox.ScrollBars = 'Vertical'; $LogBox.Dock = 'Fill'
$script:LogBox = $LogBox; [Gfx]::Explorer($LogBox)
$logLine = New-Object System.Windows.Forms.Panel; $logLine.Dock = 'Top'; $logLine.Height = 7; $logLine.BackColor = $script:cWhite
$logLine.Add_Paint({ param($s, $e) $e.Graphics.DrawLine($script:penHair, 0, 3, $s.Width, 3) })
$StatusLbl = New-Label '' (New-Object System.Drawing.Font('Consolas', 8.5)) $script:cGrey
$StatusLbl.Dock = 'Fill'; $StatusLbl.TextAlign = 'MiddleLeft'
$script:StatusLbl = $StatusLbl
# status row: status text on the left, slim progress bar (hidden unless a long operation runs) on the right
$ProgBar = New-Object RProgress; $ProgBar.Dock = 'Right'; $ProgBar.Width = 230; $ProgBar.Visible = $false
$script:ProgBar = $ProgBar
$StatusRow = New-Object System.Windows.Forms.Panel; $StatusRow.Dock = 'Top'; $StatusRow.Height = 20; $StatusRow.BackColor = $script:cWhite
$StatusRow.Controls.Add($StatusLbl); $StatusRow.Controls.Add($ProgBar)
$DescText = New-Object System.Windows.Forms.TextBox
$DescText.Multiline = $true; $DescText.ReadOnly = $true; $DescText.BorderStyle = 'None'; $DescText.BackColor = $script:cWhite; $DescText.ForeColor = $script:cGrey
$DescText.Font = $script:fBody; $DescText.ScrollBars = 'None'; $DescText.Dock = 'Top'; $DescText.Height = 66
[Gfx]::Explorer($DescText); Set-AutoScroll $DescText
$DescTitle = New-Label 'Description' (New-Object System.Drawing.Font('Segoe UI Semibold', 10.5)) $script:cInk
$DescTitle.Dock = 'Top'; $DescTitle.Height = 22
$script:DescTitle = $DescTitle; $script:DescText = $DescText
$botCard.Controls.Add($LogBox); $botCard.Controls.Add($logLine); $botCard.Controls.Add($StatusRow); $botCard.Controls.Add($DescText); $botCard.Controls.Add($DescTitle)
Show-HelpText 'Hover over any button' 'Move the mouse over a button or field and its explanation appears here. Work through the pages from top to bottom: check the PC, create a base Windows, then create environments from it.'

$script:botCard = $botCard
# short window: the description / log card gets smaller to leave room for the page
$Form.Add_Resize({
    $small = ($script:Form.ClientSize.Height -lt 740)
    $h = if ($small) { 168 } else { 204 }
    if ($script:botCard.Height -ne $h) { $script:botCard.Height = $h; $script:DescText.Height = $(if ($small) { 54 } else { 66 }) }
  })
$gap = New-Object System.Windows.Forms.Panel; $gap.Dock = 'Bottom'; $gap.Height = 14; $gap.BackColor = $script:cWhite
$right = New-Object System.Windows.Forms.Panel; $right.Dock = 'Fill'; $right.BackColor = $script:cWhite; $right.Padding = Pad 24 6 24 24
$right.Controls.Add($Tabs); $right.Controls.Add($gap); $right.Controls.Add($botCard); $right.Controls.Add($top)
$Form.Controls.Add($right); $Form.Controls.Add($Nav)
Show-Page 0

# ---- startup / shutdown ----
$running = $null
try { $running = Get-RunningVhd } catch {}
Restore-WindowState
Initialize-Locations

# window chrome (Windows 11 title bar colours) and verification helpers
function Set-Dwm($attr, $val) { try { [void][Win.Dwm]::DwmSetWindowAttribute($script:Form.Handle, $attr, [ref]$val, 4) } catch {} }
function Save-Shot([string]$Path) {
  $f = $script:Form
  $bmp = New-Object System.Drawing.Bitmap($f.Width, $f.Height)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $hdc = $g.GetHdc()
  try { [void][Win.U32]::PrintWindow($f.Handle, $hdc, 2) } finally { $g.ReleaseHdc($hdc) }
  $g.Dispose(); $bmp.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
}

$Form.Add_Shown({
    Set-Dwm 20 0; Set-Dwm 35 0x00FFFFFF; Set-Dwm 36 0x00111111; Set-Dwm 34 0x00DDDDDD
    Invoke-Action 'Loading' {
      Write-Log "VHDX Manager started. Booted from: $(if ($running) { $running } else { 'physical disk' })"
      Update-All
      if ($script:TxtFolder.Text.Trim()) { Invoke-SystemCheck }
      else { $script:CheckList.SetEmpty('nolocation') }
    }
    Show-Page 0
    if ($ScreenshotDir) {
      $script:shotTimer = New-Object System.Windows.Forms.Timer; $script:shotTimer.Interval = 600
      $script:shotTimer.Add_Tick({
          $script:shotTimer.Stop()
          try {
            New-Item -ItemType Directory -Force -Path $ScreenshotDir | Out-Null
            for ($k = 1; $k -le 5; $k++) {
              Show-Page ($k - 1)
              [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 400; [System.Windows.Forms.Application]::DoEvents()
              Save-Shot (Join-Path $ScreenshotDir ("page{0}.png" -f $k))
            }
          }
          finally { $script:Form.Close() }
        })
      $script:shotTimer.Start()
    }
  })
$Form.Add_FormClosing({ Save-WindowState; Dismount-Iso })

if ($AutoCloseSeconds -gt 0) {
  $script:closeTimer = New-Object System.Windows.Forms.Timer; $script:closeTimer.Interval = $AutoCloseSeconds * 1000
  $script:closeTimer.Add_Tick({ $script:closeTimer.Stop(); $script:Form.Close() }); $script:closeTimer.Start()
}
[void]$Form.ShowDialog()
