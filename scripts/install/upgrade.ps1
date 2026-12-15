<#
.SYNOPSIS
  LeanSignal Agent upgrader for Windows.

  Upgrades an EXISTING install in place. By default only the agent (the
  OpenTelemetry Collector) is upgraded: it stops just the LeanSignalAgent
  service, swaps leansignal-agent.exe, and starts it again. VictoriaMetrics and
  its on-disk data (%ProgramData%\LeanSignal\Agent\vm) are never touched.

  With -WithVM it ALSO upgrades VictoriaMetrics: it snapshots first (and ABORTS
  if the snapshot can't be confirmed), then swaps the VM binary against the SAME
  --storageDataPath, so existing data is kept. The snapshot is removed once the
  upgrade is healthy.

  The binary is rolled back automatically if the service does not come back healthy.

  Every run also sets the agent service to restart when it exits unexpectedly
  (sc.exe failure actions). The agent exits after applying a config saved in
  the LeanSignal app and relies on that restart; installs made by an older
  install.ps1 lack it, and the agent then stays stopped.

  Remote config write is now off unless the config sets it. The script says
  when this agent's config relied on the old default (editing from the
  LeanSignal app then stops after the upgrade); -AllowRemoteConfig sets
  remote_config_write: true to keep it.

.EXAMPLE
  # agent -> latest, VM untouched (run from an elevated PowerShell)
  .\upgrade.ps1
.EXAMPLE
  .\upgrade.ps1 -Version v0.2.0
.EXAMPLE
  .\upgrade.ps1 -WithVM          # also upgrade VictoriaMetrics (snapshots first)
.EXAMPLE
  .\upgrade.ps1 -AllowRemoteConfig   # keep editing the config from the LeanSignal app
#>
[CmdletBinding()]
param(
  [string]$Version = "latest",
  [string]$Repo = "LeanSignal/leansignal-agent",
  [switch]$WithVM,
  [string]$VmVersion,
  [switch]$SkipSnapshot,
  [switch]$AllowRemoteConfig
)

$ErrorActionPreference = "Stop"

function Info($m) { Write-Host "[leansignal] $m" -ForegroundColor Cyan }
function Warn($m) { Write-Host "[leansignal] WARNING: $m" -ForegroundColor Yellow }
function Die($m)  { Write-Host "[leansignal] ERROR: $m" -ForegroundColor Red; exit 1 }

# --- remote config write (keep identical in install.ps1 and upgrade.ps1) -----
# Line-based, like the awk in install.sh: these read and set
# `remote_config_write` under the leansignal_edge_controller extension in the
# block layout the shipped configs use (the extension's keys indented under it,
# possibly interleaved with blank lines and comments).
function Get-Indent([string]$line) { return $line.Length - $line.TrimStart(' ').Length }
function Test-SkipLine([string]$line) { return $line -match '^\s*(#.*)?$' }

# The setting's literal value ("true", "false", ...), "unset" when the
# extension does not set it, or "none" when the file is missing or has no
# leansignal_edge_controller extension (edge mode).
function Get-RemoteConfigWrite([string]$path) {
  if (-not (Test-Path -LiteralPath $path)) { return "none" }
  $found = $false; $base = 0; $value = ""
  foreach ($line in (Get-Content -LiteralPath $path)) {
    if (-not $found) {
      if ($line -match '^\s*leansignal_edge_controller:\s*(#.*)?$') { $found = $true; $base = Get-Indent $line }
      continue
    }
    if (Test-SkipLine $line) { continue }
    if ((Get-Indent $line) -le $base) { break }
    if ($line -match '^\s*remote_config_write:\s*([^#]*?)\s*(#.*)?$') { $value = $Matches[1] -replace '["'']', '' }
  }
  if (-not $found) { return "none" }
  if (-not $value) { return "unset" }
  return $value
}

# Sets the key in place, inserting it as the extension's first key when absent.
# Returns $false, leaving the file untouched, when it has no such extension.
function Set-RemoteConfigWrite([string]$path, [string]$value) {
  $lines = @(Get-Content -LiteralPath $path)
  $hdr = -1; $base = 0; $child = 0; $keys = @()
  for ($i = 0; $i -lt $lines.Count; $i++) {
    $line = $lines[$i]
    if ($hdr -lt 0) {
      if ($line -match '^\s*leansignal_edge_controller:\s*(#.*)?$') { $hdr = $i; $base = Get-Indent $line }
      continue
    }
    if (Test-SkipLine $line) { continue }
    if ((Get-Indent $line) -le $base) { break }
    if (-not $child) { $child = Get-Indent $line }
    if ($line -match '^\s*remote_config_write:') { $keys += $i }
  }
  if ($hdr -lt 0) { return $false }
  $out = New-Object System.Collections.Generic.List[string]
  for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($keys -contains $i) { $out.Add((' ' * (Get-Indent $lines[$i])) + "remote_config_write: $value"); continue }
    $out.Add($lines[$i])
    if (($i -eq $hdr) -and ($keys.Count -eq 0)) {
      $n = if ($child) { $child } else { $base + 2 }
      $out.Add((' ' * $n) + "remote_config_write: $value")
    }
  }
  Set-Content -LiteralPath $path -Value $out -Encoding UTF8
  return $true
}

# --- service recovery (keep identical in install.ps1 and upgrade.ps1) --------
# The agent exits on purpose (status 75) after applying a config saved in the
# LeanSignal app, and relies on its service manager to start it again, as
# systemd's Restart=on-failure and launchd's KeepAlive do. The SCM restarts a
# service only when it has failure actions, which sc.exe create does not set,
# so without this the agent stayed stopped after every edit from the app (and
# after any crash). Restart after 5s, 5s, then 30s for every later failure;
# the count resets after a day without one. The agent's exit ends the process
# while it still reports Running, which the SCM treats as a crash. failureflag
# 1 also covers a service that stops itself with a non-zero exit code, as the
# collector does when it fails to start. Idempotent: it overwrites the settings.
function Set-SvcRecovery([string]$name) {
  sc.exe failure $name reset= 86400 actions= restart/5000/restart/5000/restart/30000 | Out-Null
  $rc = $LASTEXITCODE
  if ($rc -eq 0) { sc.exe failureflag $name 1 | Out-Null; $rc = $LASTEXITCODE }
  if ($rc -ne 0) {
    Warn "could not set restart-on-failure for $name (sc.exe exit $rc); it stays stopped after a crash or a config change from the LeanSignal app"
    return $false
  }
  return $true
}

# Start a service without letting a failure become terminating — rollback paths
# must always attempt every service start (the agent depends on the VM service).
function Start-Svc($name) { try { Start-Service $name } catch { Warn "failed to start ${name}: $_" } }

# Stop the agent service and put $src in place of its binary. Stopping once is
# not enough after a failed upgrade: with service recovery set, the SCM keeps
# restarting an agent that fails (after 5s, 5s, then every 30s), and a running
# binary cannot be overwritten. So retry the stop and the copy a few times.
function Set-AgentBinary($src) {
  for ($i = 0; $i -lt 4; $i++) {
    try { Stop-Service LeanSignalAgent -Force; Copy-Item $src $agentExe -Force; return }
    catch { Start-Sleep -Seconds 2 }
  }
  Stop-Service LeanSignalAgent -Force
  Copy-Item $src $agentExe -Force
}

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)) {
  Die "must run from an elevated (Administrator) PowerShell"
}

$arch = if ([Environment]::Is64BitOperatingSystem) { "amd64" } else { Die "unsupported architecture" }
$installDir = Join-Path $env:ProgramFiles "LeanSignal\Agent"
$dataDir    = Join-Path $env:ProgramData "LeanSignal\Agent"
$vmData     = Join-Path $dataDir "vm"
$agentExe   = Join-Path $installDir "leansignal-agent.exe"
$vmExe      = Join-Path $installDir "victoria-metrics.exe"

if (-not (Test-Path $agentExe)) { Die "no existing agent at $agentExe — use install.ps1 for a fresh install" }

# Installs made before the installer set service recovery leave the agent
# stopped after a config change from the LeanSignal app. Set it on every run,
# before the "already at this version" exit below, since the fix is in this
# script and not in the binary.
if (Set-SvcRecovery "LeanSignalAgent") { Info "service recovery: LeanSignalAgent restarts when it exits unexpectedly" }

# Remote config write: report, never change it silently.
$agentCfg = Join-Path $dataDir "config.yaml"
$rcw = Get-RemoteConfigWrite $agentCfg
if ($AllowRemoteConfig -and ($rcw -eq "none")) {
  Warn "-AllowRemoteConfig ignored: $agentCfg has no leansignal_edge_controller extension (edge agents have no control channel)"
  $AllowRemoteConfig = $false
}
if ($AllowRemoteConfig) {
  Info "remote config write: will be turned ON in $agentCfg (-AllowRemoteConfig)"
  Warn "the agent service runs as LocalSystem, so a config edit from the LeanSignal app can read any file on this host"
} elseif ($rcw -eq "unset") {
  Warn "remote config write is now OFF unless set, and $agentCfg does not set it. After this upgrade the LeanSignal app shows this agent's config read-only. To keep editing it there, re-run with -AllowRemoteConfig, or add 'remote_config_write: true' under leansignal_edge_controller and restart the agent."
} elseif ($rcw -eq "true") {
  Warn "remote config write is ON while the agent runs as LocalSystem: a config edit from the LeanSignal app can read any file on this host"
}

function Wait-Healthy($url, $label) {
  for ($i = 0; $i -lt 30; $i++) {
    try { Invoke-WebRequest -UseBasicParsing -Uri $url -TimeoutSec 3 | Out-Null; Info "$label healthy"; return $true }
    catch { Start-Sleep -Seconds 1 }
  }
  return $false
}

# first "X.Y.Z" (optionally -prerelease) token in a --version banner, or ""
function Get-Semver($s) { [regex]::Match([string]$s, '\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?').Value }

# Resolve target agent version
if ($Version -eq "latest") {
  Info "resolving latest release..."
  $Version = (Invoke-RestMethod "https://api.github.com/repos/$Repo/releases/latest").tag_name
}
$verNoV = $Version.TrimStart("v")
$base   = "https://github.com/$Repo/releases/download/$Version"
$tmp    = Join-Path $env:TEMP ("lsa-upg-" + $verNoV)
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

$curVer = (& $agentExe --version 2>$null | Select-Object -First 1)
Info "current agent: $curVer"
Info "target release: $Version"

# Exact-version skip (parsed semver equality, so 0.2.10 != 0.2.1)
$curSem = Get-Semver $curVer
# Not with -AllowRemoteConfig, whose config change needs the restart below.
if ((-not $WithVM) -and (-not $AllowRemoteConfig) -and $curSem -and ($curSem -eq $verNoV)) {
  Info "agent already at $Version; nothing to do"; exit 0
}

function Get-ReleaseFile($name, [switch]$Optional) {
  try { Invoke-WebRequest -UseBasicParsing -Uri "$base/$name" -OutFile (Join-Path $tmp $name); return $true }
  catch { if ($Optional) { return $false } else { Die "download failed: $base/$name" } }
}
# Fail-CLOSED integrity check: read the matched line's .Line (NOT the stringified
# MatchInfo, which is "<path>:<lineno>:<content>"), and abort if the file or the
# asset's line is missing — a real release always ships the checksum file.
function Confirm-Checksum($asset, $sumsFile) {
  $p = Join-Path $tmp $sumsFile
  if (-not (Test-Path $p)) { Die "checksum file $sumsFile unavailable; refusing to install $asset unverified" }
  $mi = Select-String -Path $p -Pattern ([regex]::Escape($asset)) | Select-Object -First 1
  if (-not $mi) { Die "no pinned checksum for $asset in $sumsFile; refusing to install unverified" }
  $want = (($mi.Line -split '\s+') | Where-Object { $_ })[0]
  $got  = (Get-FileHash (Join-Path $tmp $asset) -Algorithm SHA256).Hash.ToLower()
  if ($want.ToLower() -ne $got) { Die "checksum mismatch for $asset (aborting, nothing changed)" }
  Info "checksum verified: $asset"
}

# ============================ AGENT UPGRADE ==================================
# Uses the agent-only archive (just the collector .exe), not the full bundle.
$agentZip = "leansignal-agent_${verNoV}_windows_${arch}.zip"
Info "downloading $agentZip"
Get-ReleaseFile $agentZip | Out-Null
Get-ReleaseFile "checksums.txt" | Out-Null
Confirm-Checksum $agentZip "checksums.txt"

$ax = Join-Path $tmp "agent"; New-Item -ItemType Directory -Force -Path $ax | Out-Null
Expand-Archive -Path (Join-Path $tmp $agentZip) -DestinationPath $ax -Force
$newBin = (Get-ChildItem -Path $ax -Recurse -Filter "leansignal-agent.exe" | Select-Object -First 1).FullName
if (-not $newBin) { Die "leansignal-agent.exe not found inside $agentZip" }

$backup = "$agentExe.prev"
Info "backing up current agent -> $backup"
Copy-Item $agentExe $backup -Force

Info "stopping the agent service (VictoriaMetrics keeps running)"
Set-AgentBinary $newBin
$cfgChanged = $false
if ($AllowRemoteConfig) {
  Copy-Item $agentCfg (Join-Path $tmp "config.yaml.orig") -Force
  if (Set-RemoteConfigWrite $agentCfg "true") { $cfgChanged = $true; Info "set remote_config_write: true in $agentCfg" }
  else { Warn "could not set remote_config_write in $agentCfg" }
}
Start-Svc LeanSignalAgent

if (Wait-Healthy "http://127.0.0.1:13133/" "agent") {
  $newVer = (& $agentExe --version 2>$null | Select-Object -First 1)
  Info "agent upgraded: $curVer -> $newVer"
  Remove-Item $backup -Force -ErrorAction SilentlyContinue
} else {
  Warn "agent did not become healthy — rolling back to the previous binary"
  Set-AgentBinary $backup
  if ($cfgChanged) { Copy-Item (Join-Path $tmp "config.yaml.orig") $agentCfg -Force; Warn "restored the previous $agentCfg" }
  Start-Svc LeanSignalAgent
  Die "agent upgrade failed and was rolled back (VictoriaMetrics data untouched)"
}

# ============================ VM UPGRADE (opt) ===============================
if ($WithVM) {
  $vmSvc = Get-Service LeanSignalVictoriaMetrics -ErrorAction SilentlyContinue
  if ((-not $vmSvc) -or (-not (Test-Path $vmExe))) {
    Warn "no local VictoriaMetrics installed here; skipping -WithVM"
  } else {
    $vmver = $VmVersion
    if (-not $vmver -and (Get-ReleaseFile "VERSIONS.txt" -Optional)) {
      $mi = Select-String -Path (Join-Path $tmp "VERSIONS.txt") -Pattern '^victoria-metrics=' | Select-Object -First 1
      if ($mi) { $vmver = ($mi.Line -replace '^victoria-metrics=','').Trim() }
    }
    if (-not $vmver) { Die "could not determine target VictoriaMetrics version; pass -VmVersion X.Y.Z" }

    $curVm = (& $vmExe --version 2>$null | Select-Object -First 1)
    $curVmSem = Get-Semver $curVm
    Info "current VM: $curVm ; target VM: v$vmver"
    if ($curVmSem -and ($curVmSem -eq $vmver)) {
      Info "VictoriaMetrics already at v$vmver; skipping VM upgrade"
    } else {
      # Instant snapshot before touching VM — the only data-level rollback point,
      # so an unconfirmed snapshot ABORTS before any change.
      $snapName = $null
      if (-not $SkipSnapshot) {
        Info "creating a VictoriaMetrics snapshot before upgrading"
        try { $snap = Invoke-RestMethod -Uri "http://127.0.0.1:8428/snapshot/create" -TimeoutSec 15 }
        catch { Die "snapshot request failed; aborting before touching VM (use -SkipSnapshot to override)" }
        if ($snap.status -ne 'ok') { Die "snapshot not confirmed (status: $($snap.status)); aborting before touching VM" }
        $snapName = $snap.snapshot
        Info "snapshot ok: $snapName"
      } else {
        Warn "-SkipSnapshot: proceeding without a pre-upgrade snapshot"
      }

      $vmZip = "victoria-metrics-windows-${arch}-v${vmver}.zip"
      Info "downloading $vmZip"
      Get-ReleaseFile $vmZip | Out-Null
      Get-ReleaseFile "bundle-checksums.txt" | Out-Null
      Confirm-Checksum $vmZip "bundle-checksums.txt"

      $vx = Join-Path $tmp "vm"; New-Item -ItemType Directory -Force -Path $vx | Out-Null
      Expand-Archive -Path (Join-Path $tmp $vmZip) -DestinationPath $vx -Force
      $newVm = (Get-ChildItem -Path $vx -Recurse -Filter "victoria-metrics*.exe" | Select-Object -First 1).FullName
      if (-not $newVm) { Die "victoria-metrics.exe not found inside $vmZip" }

      $vmBackup = "$vmExe.prev"
      Copy-Item $vmExe $vmBackup -Force
      # Agent depends on the VM service, so stop the agent first, then VM.
      Info "stopping services to swap VictoriaMetrics (data at $vmData is preserved)"
      Stop-Service LeanSignalAgent -Force
      Stop-Service LeanSignalVictoriaMetrics -Force
      Copy-Item $newVm $vmExe -Force
      Start-Svc LeanSignalVictoriaMetrics
      Start-Svc LeanSignalAgent

      if (Wait-Healthy "http://127.0.0.1:8428/health" "VictoriaMetrics") {
        Info "VictoriaMetrics upgraded -> v$vmver"
        Remove-Item $vmBackup -Force -ErrorAction SilentlyContinue
        if ($snapName) { try { Invoke-RestMethod -Uri "http://127.0.0.1:8428/snapshot/delete?snapshot=$snapName" -TimeoutSec 15 | Out-Null; Info "removed pre-upgrade snapshot $snapName" } catch { } }
      } else {
        Warn "VictoriaMetrics did not become healthy — rolling back"
        Stop-Service LeanSignalAgent -Force
        Stop-Service LeanSignalVictoriaMetrics -Force
        Copy-Item $vmBackup $vmExe -Force
        Start-Svc LeanSignalVictoriaMetrics
        Start-Svc LeanSignalAgent
        if ($snapName) { Warn "kept snapshot $snapName under $vmData\snapshots for manual recovery" }
        Die "VictoriaMetrics upgrade failed and was rolled back (data dir untouched)"
      }
    }
  }
}

Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
Info "upgrade complete. health: http://127.0.0.1:13133  vm: http://127.0.0.1:8428"
