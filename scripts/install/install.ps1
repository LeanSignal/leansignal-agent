<#
.SYNOPSIS
  LeanSignal Agent installer for Windows. Installs the agent + local
  VictoriaMetrics and registers them as Windows services.

.EXAMPLE
  # You need your agent key, an agent name, and the tenant slug. The agent
  # resolves its region from control-center at startup and derives the gRPC +
  # ingest hosts. Run from an elevated PowerShell:
  .\install.ps1 -AgentKey KEY -AgentName NAME -Tenant SLUG
  # Advanced: -Domain pins the region (skips the lookup); -Endpoint /
  # -DataplaneEndpoint / -LokiEndpoint / -TempoEndpoint pin individual hosts.
  # -AllowRemoteConfig lets tenant admins edit this agent's config from the
  # LeanSignal app (off by default: a config edit can read any file the agent,
  # which runs as LocalSystem, can read).
#>
[CmdletBinding()]
param(
  [string]$AgentKey,
  [string]$AgentName,
  # EDGE mode when set (or via the CENTRAL_AGENT_GRPC_URL env var): forward OTLP to
  # this central agent, install no local VM, and require no tenant.
  [string]$CentralUrl = $env:CENTRAL_AGENT_GRPC_URL,
  [string]$Tenant,
  # Region domain. Empty → resolve from control-center at startup. Set to pin the
  # region and skip that lookup.
  [string]$Domain = "",
  [string]$CcUrl,
  [string]$ResolveAat,
  [string]$Endpoint,
  [string]$DataplaneEndpoint,
  [string]$LokiEndpoint,
  [string]$TempoEndpoint,
  [string]$Version = "latest",
  [string]$Repo = "LeanSignal/leansignal-agent",
  [switch]$NoVM,
  # Set remote_config_write: true (also in a config kept from an earlier install).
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

# Require admin (needed to create services and write to Program Files).
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)) {
  Die "must run from an elevated (Administrator) PowerShell"
}

$mode = if ($CentralUrl) { "edge" } else { "central" }
if ($mode -eq "edge") { $NoVM = $true }
Info "install mode: $mode"

# Prompt for what's needed when not supplied as parameters.
if (($mode -eq "central") -and (-not $Endpoint) -and (-not $Tenant)) { $Tenant = Read-Host "Tenant slug (the agent resolves its region + hosts from control-center)" }
if (-not $AgentKey) {
  $sec = Read-Host "Agent key / secret token" -AsSecureString
  $AgentKey = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
    [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
}
if (-not $AgentName) { $AgentName = Read-Host "Agent name (identifies this host; becomes the agent_name label)" }

if (-not $AgentKey) { Die "agent key is required (-AgentKey)" }
if (-not $AgentName) { Die "agent name is required (-AgentName)" }
if ($mode -eq "central") {
  # The agent resolves the tenant's region from control-center at startup and
  # derives every backend host from the slug (${leansignal:...} provider). Only
  # the slug is needed unless the gRPC + metrics hosts are both pinned.
  if (((-not $Endpoint) -or (-not $DataplaneEndpoint)) -and (-not $Tenant)) {
    Die "tenant is required (-Tenant), or pin the hosts explicitly (-Endpoint and -DataplaneEndpoint)"
  }
  if ($Tenant) {
    if ($Domain) { Info "tenant: $Tenant  (region pinned: $Domain — control-center lookup skipped)" }
    else         { Info "tenant: $Tenant  (region resolved from control-center at startup)" }
  }
  if ($Endpoint)          { Info "gRPC host pinned:    $Endpoint" }
  if ($DataplaneEndpoint) { Info "metrics host pinned: $DataplaneEndpoint" }
} else {
  Info "central agent (OTLP): $CentralUrl"
}

$arch = if ([Environment]::Is64BitOperatingSystem) { "amd64" } else { Die "unsupported architecture" }

# Resolve version
if ($Version -eq "latest") {
  Info "resolving latest release..."
  $rel = Invoke-RestMethod "https://api.github.com/repos/$Repo/releases/latest"
  $Version = $rel.tag_name
}
$verNoV = $Version.TrimStart("v")
Info "installing version $Version ($arch)"

$installDir = Join-Path $env:ProgramFiles "LeanSignal\Agent"
$dataDir    = Join-Path $env:ProgramData "LeanSignal\Agent"
$confDir    = $dataDir
New-Item -ItemType Directory -Force -Path $installDir, $dataDir, (Join-Path $dataDir "vm") | Out-Null

# Download bundle
$bundle = "leansignal-agent-bundle_${verNoV}_windows_${arch}.zip"
$base   = "https://github.com/$Repo/releases/download/$Version"
$tmp    = Join-Path $env:TEMP "lsa-$verNoV"
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
Info "downloading $bundle"
Invoke-WebRequest -Uri "$base/$bundle" -OutFile (Join-Path $tmp $bundle)

# Optional checksum verification
try {
  Invoke-WebRequest -Uri "$base/bundle-checksums.txt" -OutFile (Join-Path $tmp "bundle-checksums.txt")
  $mi = Select-String -Path (Join-Path $tmp "bundle-checksums.txt") -Pattern ([regex]::Escape($bundle)) | Select-Object -First 1
  $want = if ($mi) { (($mi.Line -split '\s+') | Where-Object { $_ })[0] }
  if ($want) {
    $got = (Get-FileHash (Join-Path $tmp $bundle) -Algorithm SHA256).Hash.ToLower()
    if ($want.ToLower() -ne $got) { Die "checksum mismatch for $bundle" }
    Info "checksum verified"
  }
} catch { Info "WARNING: could not verify checksum" }

Expand-Archive -Path (Join-Path $tmp $bundle) -DestinationPath $tmp -Force

Copy-Item (Join-Path $tmp "bin\leansignal-agent.exe") (Join-Path $installDir "leansignal-agent.exe") -Force
$installVM = -not $NoVM
if ($installVM) {
  $vmExe = Join-Path $tmp "bin\victoria-metrics.exe"
  if (Test-Path $vmExe) { Copy-Item $vmExe (Join-Path $installDir "victoria-metrics.exe") -Force }
  else { Info "WARNING: bundle has no VictoriaMetrics binary; skipping VM"; $installVM = $false }
}

# Config (don't clobber) - edge ships a separate template in the bundle
$cfgSrc = if ($mode -eq "edge") { Join-Path $tmp "config\config-edge.yaml" } else { Join-Path $tmp "config\config.yaml" }
if (-not (Test-Path $cfgSrc)) { Die "bundle is missing $(Split-Path $cfgSrc -Leaf) (need a newer release for edge mode)" }
$cfgDst = Join-Path $confDir "config.yaml"

# Render the single-file config. Windows collects no store logs (there is no
# journal, and the services do not redirect to files), so both placeholders are
# simply stripped - but they MUST be resolved either way or the agent would run
# with a literal __DATA_DIR__ in the file_storage path.
function Render-Config([string]$src, [string]$dst) {
  $out = New-Object System.Collections.Generic.List[string]
  foreach ($line in (Get-Content -LiteralPath $src)) {
    if ($line -match '^\s*# __LS_STORE_LOG_RECEIVERS__$') { continue }
    $line = $line -replace '\s*# __LS_STORE_LOG_RCV_IDS__$', ''
    $out.Add(($line -replace '__DATA_DIR__', $dataDir.Replace('\', '/')))
  }
  Set-Content -LiteralPath $dst -Value $out -Encoding UTF8
}

if (-not (Test-Path $cfgDst)) { Render-Config $cfgSrc $cfgDst }
else { Render-Config $cfgSrc "$cfgDst.new"; Info "existing config kept; template at $cfgDst.new" }

# Remote config write: off unless asked for, since a config saved from the
# LeanSignal app can point a receiver at any file the agent can read. The flag
# also applies to a config kept from an earlier install (an explicit request).
if ($AllowRemoteConfig) {
  if ($mode -eq "edge") { Warn "-AllowRemoteConfig ignored: an edge agent has no control channel to receive edits" }
  else {
    foreach ($f in @($cfgDst, "$cfgDst.new")) {
      if ((Test-Path -LiteralPath $f) -and -not (Set-RemoteConfigWrite $f "true")) {
        Warn "$f has no leansignal_edge_controller extension; remote_config_write not set"
      }
    }
  }
}
$rcw = Get-RemoteConfigWrite $cfgDst
switch ($rcw) {
  "true" {
    Info "remote config write: ON - tenant admins can edit $cfgDst from the LeanSignal app"
    Warn "the agent service runs as LocalSystem, so a config edit from the LeanSignal app can read any file on this host"
  }
  "none" { }
  { $_ -in @("false", "unset") } { Info "remote config write: off (re-run with -AllowRemoteConfig to edit this config from the LeanSignal app)" }
  default { Warn "remote_config_write is '$rcw' in $cfgDst" }
}

# Services (sc.exe). Environment is passed to the agent service via its registry Environment value.
if ($installVM) {
  $vmBin = '"{0}" --storageDataPath="{1}" --retentionPeriod=1d --httpListenAddr=127.0.0.1:8428' -f (Join-Path $installDir "victoria-metrics.exe"), (Join-Path $dataDir "vm")
  sc.exe create LeanSignalVictoriaMetrics binPath= $vmBin start= auto DisplayName= "LeanSignal VictoriaMetrics" | Out-Null
  sc.exe start LeanSignalVictoriaMetrics | Out-Null
}

$agentBin = '"{0}" --config "{1}"' -f (Join-Path $installDir "leansignal-agent.exe"), $cfgDst
if ($installVM) {
  sc.exe create LeanSignalAgent binPath= $agentBin start= auto DisplayName= "LeanSignal Agent" depend= LeanSignalVictoriaMetrics | Out-Null
} else {
  sc.exe create LeanSignalAgent binPath= $agentBin start= auto DisplayName= "LeanSignal Agent" | Out-Null
}
# Set after create rather than as part of it so that a re-run over an existing
# install (where create fails and changes nothing) sets it too.
$null = Set-SvcRecovery "LeanSignalAgent"

# Per-service environment via registry (REG_MULTI_SZ Environment value)
$svcKey = "HKLM:\SYSTEM\CurrentControlSet\Services\LeanSignalAgent"
$envLines = if ($mode -eq "edge") {
  @(
    "LEANSIGNAL_AGENT_KEY=$AgentKey",
    "LEANSIGNAL_AGENT_NAME=$AgentName",
    "CENTRAL_AGENT_GRPC_URL=$CentralUrl"
  )
} else {
  # The slug drives the ${leansignal:...} startup resolve; hosts are written only
  # when explicitly pinned (each becomes a verbatim override).
  $lines = [System.Collections.Generic.List[string]]::new()
  $lines.Add("LEANSIGNAL_TENANT=$Tenant")
  $lines.Add("LEANSIGNAL_AGENT_KEY=$AgentKey")
  $lines.Add("LEANSIGNAL_AGENT_NAME=$AgentName")
  if ($CcUrl)            { $lines.Add("LEANSIGNAL_CC_URL=$CcUrl") }
  if ($ResolveAat)       { $lines.Add("LEANSIGNAL_RESOLVE_AAT=$ResolveAat") }
  if ($Domain)           { $lines.Add("LEANSIGNAL_DOMAIN=$Domain") }
  if ($Endpoint)         { $lines.Add("LEANSIGNAL_ENDPOINT=$Endpoint") }
  if ($DataplaneEndpoint){ $lines.Add("LEANSIGNAL_DATAPLANE_ENDPOINT=$DataplaneEndpoint") }
  if ($LokiEndpoint)     { $lines.Add("LEANSIGNAL_LOKI_ENDPOINT=$LokiEndpoint") }
  if ($TempoEndpoint)    { $lines.Add("LEANSIGNAL_TEMPO_ENDPOINT=$TempoEndpoint") }
  $lines.ToArray()
}
New-ItemProperty -Path $svcKey -Name Environment -PropertyType MultiString -Value $envLines -Force | Out-Null

sc.exe start LeanSignalAgent | Out-Null
Info "installed. Local VictoriaMetrics: http://127.0.0.1:8428 ; agent health: http://127.0.0.1:13133"
