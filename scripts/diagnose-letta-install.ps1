# diagnose-letta-install.ps1 — standalone diagnostic for the Letta install
# failure on end-user machines. Copy this ONE file to the affected machine
# and run it with plain PowerShell (no admin needed; the Defender sections
# simply skip when not elevated).
#
# What it does: locates the installed Flight Studio (MSIX), runs the SAME
# `npm ci` the app runs — twice, once into %TEMP% (a trusted standard
# location) and once into %USERPROFILE%\FlightStudio\diag (the same location
# class as the app's generations) — then reports exactly what landed on
# disk. If native binaries (node-pty prebuilds) survive in %TEMP% but not
# in %USERPROFILE%\FlightStudio, the machine's security software is
# stripping files based on location; if they are missing in BOTH, the
# machine strips native binaries anywhere.
#
# Output: letta-diag-result.txt next to this script — send that file back.

$ErrorActionPreference = 'Continue'
$results = New-Object System.Collections.Generic.List[string]
function Say([string]$line) {
    Write-Host $line
    $results.Add($line)
}

Say "=== Flight Studio Letta install diagnostic — $(Get-Date -Format o) ==="

# --- locate the installed package ----------------------------------------------
$pkg = Get-AppxPackage | Where-Object { $_.Name -like 'FlightStudio*' } | Select-Object -First 1
if (-not $pkg) {
    Say 'No FlightStudio* MSIX package is installed (Get-AppxPackage found nothing).'
    Say 'Install the app first, then re-run this script.'
    $results | Set-Content (Join-Path $PSScriptRoot 'letta-diag-result.txt')
    exit 1
}
$loc = $pkg.InstallLocation
$node = Join-Path $loc 'runtime\node\node.exe'
$npmCli = Join-Path $loc 'runtime\node\node_modules\npm\bin\npm-cli.js'
Say "Package: $($pkg.Name) $($pkg.Version)"
Say "Install location: $loc"
if (-not (Test-Path $node)) { Say "BUNDLED NODE MISSING at $node — the package is broken, reinstall."; exit 1 }
Say "Node: $(& $node --version)  npm: $(& $node $npmCli --version)"

# --- the machine's security software inventory ----------------------------------
Say ''
Say '--- Security software (SecurityCenter2) ---'
try {
    Get-CimInstance -Namespace root/SecurityCenter2 -ClassName AntiVirusProduct |
        ForEach-Object { Say "AV: $($_.displayName)  [$($_.productState)]" }
} catch { Say "SecurityCenter2 query failed: $($_.Exception.Message)" }
try {
    $pref = Get-MpPreference
    Say "Defender exclusions (paths): $($pref.ExclusionPath -join '; ')"
} catch { Say 'Get-MpPreference unavailable (not elevated or Defender not active).' }
try {
    Say 'Recent Defender detections:'
    Get-MpThreatDetection | Sort-Object InitialDetectionTime -Descending |
        Select-Object -First 10 |
        ForEach-Object { Say "  $($_.InitialDetectionTime)  threat=$($_.ThreatID)  $($_.Resources -join ';')" }
} catch { Say 'Get-MpThreatDetection unavailable (needs admin).' }

# --- two extraction runs ---------------------------------------------------------
$template = Join-Path $loc 'agent_gateway'
$cache = Join-Path $env:USERPROFILE 'FlightStudio\ai-runtime\npm-cache'
$targets = @(
    @{ dir = Join-Path $env:TEMP 'flightstudio-diag-temp'; label = 'TEMP (standard trusted location)' },
    @{ dir = Join-Path $env:USERPROFILE 'FlightStudio\diag'; label = 'USERPROFILE\FlightStudio (app-class location)' }
)
foreach ($t in $targets) {
    Say ''
    Say "--- npm ci into: $($t.dir)  [$($t.label)] ---"
    if (Test-Path $t.dir) { Remove-Item -LiteralPath $t.dir -Recurse -Force }
    New-Item -ItemType Directory -Path $t.dir -Force | Out-Null
    Copy-Item (Join-Path $template 'package.json') $t.dir
    Copy-Item (Join-Path $template 'package-lock.json') $t.dir
    $env:NPM_CONFIG_CACHE = $cache
    & $node $npmCli ci --omit=dev --engine-strict --no-fund 2>&1 |
        Select-Object -Last 6 | ForEach-Object { Say "  npm: $_" }
    Say "  npm exit code: $LASTEXITCODE"

    $pty = Join-Path $t.dir 'node_modules\@letta-ai\letta-code\node_modules\node-pty'
    Say "  node-pty dir exists: $(Test-Path $pty)"
    $pre = Join-Path $pty 'prebuilds\win32-x64'
    if (Test-Path $pre) {
        Say '  prebuilds\win32-x64 contents:'
        Get-ChildItem $pre | ForEach-Object { Say "    $($_.Name)  $($_.Length)" }
    } else {
        Say '  PREBUILDS MISSING. What IS in the node-pty dir:'
        if (Test-Path $pty) {
            Get-ChildItem $pty | ForEach-Object { Say "    $($_.Name)$($_.Length)" }
            Get-ChildItem $pty -Recurse -File | Select-Object -First 10 |
                ForEach-Object { Say "    + $($_.FullName.Substring($pty.Length))" }
        } else { Say '    (the whole node-pty dir is absent)' }
        Say '  attrib of @letta-ai dir:'
        Get-ChildItem (Join-Path $t.dir 'node_modules\@letta-ai') -ErrorAction SilentlyContinue |
            ForEach-Object { Say "    $($_.Attributes)  $($_.Name)" }
    }
    $esb = Join-Path $t.dir 'node_modules\@esbuild\win32-x64\esbuild.exe'
    Say "  esbuild.exe (native) present: $(Test-Path $esb)"
}

$outPath = Join-Path $PSScriptRoot 'letta-diag-result.txt'
$results | Set-Content $outPath
Write-Host ''
Write-Host "Result written to: $outPath — send that file back."
