# Tests for the Windows installers' service helpers, without installing
# anything. Runs on any OS with PowerShell 7 (pwsh); sc.exe, Stop-Service and
# Copy-Item are replaced by recording stubs.
#
# install.ps1 and upgrade.ps1 are standalone (they are downloaded on their
# own), so the service recovery helper is duplicated in both. This checks the
# two copies are identical, runs the helper against the stub, checks where the
# scripts call it, and checks upgrade.ps1's binary swap retries.
#
#   pwsh -NoProfile -File scripts/test/installer-functions.ps1
$ErrorActionPreference = "Stop"

$root = Resolve-Path (Join-Path $PSScriptRoot "../..")
$installDir = Join-Path $root "scripts/install"
$script:pass = 0
$script:fail = 0
function Check($name, $got, $want) {
  if ("$got" -ceq "$want") { $script:pass++ }
  else { Write-Host "FAIL $name`n  got:  $got`n  want: $want"; $script:fail++ }
}

function Get-Ast($path) {
  $tokens = $null; $errs = $null
  $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errs)
  if ($errs.Count) { throw "${path}: $($errs[0].Message)" }
  return $ast
}
function Get-Function($ast, $name) {
  $fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
  if (-not $fn) { throw "function $name not found" }
  return $fn
}

# --- the helper is the same in both scripts ----------------------------------
# From the section's header comment to the end of Set-SvcRecovery.
function Get-RecoveryBlock($path) {
  $lines = Get-Content -LiteralPath $path
  $start = [array]::FindIndex([string[]]$lines, [Predicate[string]]{ param($l) $l -like '# --- service recovery (keep identical*' })
  if ($start -lt 0) { throw "service recovery section not found in $path" }
  $end = (Get-Function (Get-Ast $path) "Set-SvcRecovery").Extent.EndLineNumber
  return ($lines[$start..($end - 1)] -join "`n")
}
$installPs1 = Join-Path $installDir "install.ps1"
$upgradePs1 = Join-Path $installDir "upgrade.ps1"
Check "recovery helper identical in install.ps1 and upgrade.ps1" `
  ((Get-RecoveryBlock $installPs1) -ceq (Get-RecoveryBlock $upgradePs1)) "True"

# --- Set-SvcRecovery against a stub sc.exe -----------------------------------
$script:calls = [System.Collections.Generic.List[string]]::new()
$script:warnings = [System.Collections.Generic.List[string]]::new()
$script:scExit = @{}   # sc.exe sub-command -> exit code (default 0)
function sc.exe {
  $script:calls.Add($args -join " ")
  $code = $script:scExit[[string]$args[0]]
  $global:LASTEXITCODE = if ($null -ne $code) { $code } else { 0 }
}
function Warn($m) { $script:warnings.Add($m) }
. ([scriptblock]::Create((Get-Function (Get-Ast $installPs1) "Set-SvcRecovery").Extent.Text))

$ok = Set-SvcRecovery "LeanSignalAgent"
Check "recovery: returns true" $ok "True"
Check "recovery: failure actions" $script:calls[0] `
  "failure LeanSignalAgent reset= 86400 actions= restart/5000/restart/5000/restart/30000"
Check "recovery: non-crash failures too" $script:calls[1] "failureflag LeanSignalAgent 1"
Check "recovery: two sc.exe calls" $script:calls.Count 2
Check "recovery: no warning" $script:warnings.Count 0

# The service is missing (1060): warn, skip failureflag, report it.
$script:calls.Clear(); $script:scExit = @{ failure = 1060 }
$ok = Set-SvcRecovery "LeanSignalAgent"
Check "recovery, sc failure fails: returns false" $ok "False"
Check "recovery, sc failure fails: failureflag skipped" $script:calls.Count 1
Check "recovery, sc failure fails: warns with the exit code" `
  ($script:warnings.Count -eq 1 -and $script:warnings[0] -match 'sc\.exe exit 1060') "True"

$script:calls.Clear(); $script:warnings.Clear(); $script:scExit = @{ failureflag = 5 }
$ok = Set-SvcRecovery "LeanSignalAgent"
Check "recovery, failureflag fails: returns false" $ok "False"
Check "recovery, failureflag fails: warns" ($script:warnings.Count -eq 1 -and $script:warnings[0] -match 'sc\.exe exit 5') "True"
$script:scExit = @{}

# --- where the scripts call it ---------------------------------------------------
# install.ps1: after the agent service exists (on a re-run create fails, so the
# call must not be part of it) and before it is started.
# The line number of the one line matching $pattern; a failed check and -1
# when there is not exactly one.
function Get-LineOf($path, $pattern) {
  $hits = @(Select-String -LiteralPath $path -Pattern $pattern)
  Check "$(Split-Path -Leaf $path): one line matches $pattern" $hits.Count 1
  if ($hits.Count -ne 1) { return -1 }
  return $hits[0].LineNumber
}
$create = @(Select-String -LiteralPath $installPs1 -Pattern '^\s*sc\.exe create LeanSignalAgent ' | ForEach-Object LineNumber)
$call   = Get-LineOf $installPs1 '^\$null = Set-SvcRecovery "LeanSignalAgent"$'
$start  = Get-LineOf $installPs1 '^sc\.exe start LeanSignalAgent '
Check "install.ps1: recovery set after every create" (($create | Where-Object { $_ -gt $call }).Count) 0
Check "install.ps1: recovery set before the start" ($call -lt $start) "True"

# upgrade.ps1: on every run, so before the "already at this version" exit.
$call = Get-LineOf $upgradePs1 '^if \(Set-SvcRecovery "LeanSignalAgent"\)'
$skip = Get-LineOf $upgradePs1 'nothing to do"; exit 0'
Check "upgrade.ps1: recovery set before the up-to-date exit" ($call -lt $skip) "True"

# --- upgrade.ps1's binary swap retries while the SCM restarts the agent -------
$script:stops = 0
$script:copyFailures = 0
function Stop-Service { $script:stops++ }
function Copy-Item {
  if ($script:copyFailures -gt 0) { $script:copyFailures--; throw "The process cannot access the file because it is being used by another process." }
  $script:copied = $args[0]
}
function Start-Sleep { }
$agentExe = "C:\agent.exe"
. ([scriptblock]::Create((Get-Function (Get-Ast $upgradePs1) "Set-AgentBinary").Extent.Text))

$script:copied = $null
Set-AgentBinary "new.exe"
Check "swap: copies" $script:copied "new.exe"
Check "swap: one stop when the binary is free" $script:stops 1

$script:stops = 0; $script:copied = $null; $script:copyFailures = 2
try { Set-AgentBinary "old.exe" } catch { $script:copied = "error: $_" }
Check "swap, binary locked twice: copies on the third try" $script:copied "old.exe"
Check "swap, binary locked twice: stops before every try" $script:stops 3

$script:stops = 0; $script:copied = $null; $script:copyFailures = 99
$threw = $false
try { Set-AgentBinary "old.exe" } catch { $threw = $true }
Check "swap, binary always locked: gives up with an error" $threw "True"
Check "swap, binary always locked: bounded tries" $script:stops 5

Write-Host ("{0} passed, {1} failed" -f $script:pass, $script:fail)
if ($script:fail) { exit 1 }
