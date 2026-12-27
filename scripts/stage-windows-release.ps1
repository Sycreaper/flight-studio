# stage-windows-release.ps1 — assemble the Windows x64 release staging tree.
#
# Single entry point for the release artifact (CI-01): combines the Flutter
# release runner, the bundled Node.js runtime, the gateway template
# (package.json + package-lock.json + built dist/) and the compiled stdio MCP
# bundle into <StageRoot>, then asserts every required piece exists and writes
# buildinfo.json + a SHA256 manifest. The MSIX/packaging step consumes this
# tree as its ONLY input.
#
# Prerequisites (run before this script):
#   flutter build windows --release
#   agent_gateway: npm ci && npm run build
#   dart build cli -t bin/mcp_flightstudio_core.dart -o build/mcp-build/
#
# Usage:
#   powershell -NoProfile -File scripts/stage-windows-release.ps1 -StageRoot build/stage-win-x64 `
#       -Commit abc1234 -FlutterVersion 3.50.3 -NodeVersion 22.24.0
param(
    [string]$StageRoot = "build/stage-win-x64",
    [string]$Commit = "dev",
    [string]$FlutterVersion = "",
    [string]$NodeVersion = "22.24.0",
    [string]$RepoRoot = ""
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

if (-not $RepoRoot) { $RepoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path }
# The SHA256SUMS writer strips this prefix from each staged file's absolute
# FullName — a relative stage root would silently corrupt every manifest
# entry, so normalize it to an absolute path before any use.
if (-not [System.IO.Path]::IsPathRooted($StageRoot)) {
    $StageRoot = [System.IO.Path]::GetFullPath((Join-Path $RepoRoot $StageRoot))
}
$RunnerOut = Join-Path $RepoRoot 'build\windows\x64\runner\Release'
$McpBuild  = Join-Path $RepoRoot 'build\mcp-build\bundle'
$Gateway   = Join-Path $RepoRoot 'agent_gateway'

# --- fresh stage dir (never overlay) ------------------------------------------
if (Test-Path -LiteralPath $StageRoot) {
    Write-Host "Removing existing stage tree: $StageRoot"
    Remove-Item -LiteralPath $StageRoot -Recurse -Force
}
New-Item -ItemType Directory -Path $StageRoot -Force | Out-Null

function Assert-Dir($path, $what) {
    if (-not (Test-Path -LiteralPath $path)) { Write-Error "Missing $what at '$path' — run its build step first."; exit 1 }
}
function Assert-File($path, $what) {
    if (-not (Test-Path -LiteralPath $path)) { Write-Error "Missing $what at '$path' — run its build step first."; exit 1 }
}

# --- 1. Flutter release runner ------------------------------------------------
Assert-Dir $RunnerOut 'the Flutter Windows release output'
Copy-Item -Path (Join-Path $RunnerOut '*') -Destination $StageRoot -Recurse -Force

# --- 2. Bundled Node runtime (download/verify/stage) ---------------------------
& (Join-Path $PSScriptRoot 'stage-node-runtime.ps1') -StageRoot $StageRoot
if ($LASTEXITCODE -ne 0) { Write-Error 'Node runtime staging failed.'; exit 1 }
# stage-node-runtime exits via exit codes; a script-level failure also throws
# under Stop preference, so reaching here means success.

# --- 3. Gateway template (immutable; deps install into the user generation) ---
$gwDest = Join-Path $StageRoot 'agent_gateway'
New-Item -ItemType Directory -Path $gwDest -Force | Out-Null
Assert-File (Join-Path $Gateway 'package.json') 'gateway package.json'
Assert-File (Join-Path $Gateway 'package-lock.json') 'gateway package-lock.json'
Assert-File (Join-Path $Gateway 'dist\index.js') 'gateway dist/index.js'
Copy-Item -LiteralPath (Join-Path $Gateway 'package.json') -Destination $gwDest
Copy-Item -LiteralPath (Join-Path $Gateway 'package-lock.json') -Destination $gwDest
Copy-Item -Path (Join-Path $Gateway 'dist') -Destination $gwDest -Recurse -Force
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'letta-msix.cjs') -Destination (Join-Path $StageRoot 'runtime\node\letta-msix.cjs') -ErrorAction Stop

# --- 4. Compiled stdio MCP bundle (bin/ + lib/ layout is load-bearing) ---------
$mcpDest = Join-Path $StageRoot 'mcp'
Assert-File (Join-Path $McpBuild 'bin\mcp_flightstudio_core.exe') 'the compiled MCP executable'
Assert-File (Join-Path $McpBuild 'lib\sqlite3.dll') 'the MCP sqlite3 native library'
Copy-Item -Path $McpBuild -Destination $mcpDest -Recurse -Force

# --- 5. Licenses ---------------------------------------------------------------
$licDest = Join-Path $StageRoot 'licenses'
New-Item -ItemType Directory -Path $licDest -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $RepoRoot 'LICENSE') -Destination $licDest
if (Test-Path -LiteralPath (Join-Path $RepoRoot 'LICENSE-THIRD-PARTY')) {
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'LICENSE-THIRD-PARTY') -Destination $licDest
}

# --- 6. Assertions: every load-bearing file must exist -------------------------
$required = @(
    (Join-Path $StageRoot 'flight_studio.exe'),
    (Join-Path $StageRoot 'flutter_windows.dll'),
    (Join-Path $StageRoot 'data'),
    (Join-Path $StageRoot 'runtime\node\node.exe'),
    (Join-Path $StageRoot 'runtime\node\letta-msix.cjs'),
    (Join-Path $StageRoot 'runtime\node\node_modules\npm\bin\npm-cli.js'),
    (Join-Path $StageRoot 'runtime\node\LICENSE'),
    (Join-Path $StageRoot 'agent_gateway\package.json'),
    (Join-Path $StageRoot 'agent_gateway\package-lock.json'),
    (Join-Path $StageRoot 'agent_gateway\dist\index.js'),
    (Join-Path $StageRoot 'mcp\bin\mcp_flightstudio_core.exe'),
    (Join-Path $StageRoot 'mcp\lib\sqlite3.dll')
)
$i = 0
foreach ($path in $required) {
    $i++
    if (-not (Test-Path -LiteralPath $path)) {
        Write-Error "ASSERT $i/$($required.Count) FAILED: required artifact missing: $path"
        exit 1
    }
}
Write-Host "Assertions: $($required.Count)/$($required.Count) required artifacts present."

# --- 7. buildinfo.json ----------------------------------------------------------
$lockHash = (Get-FileHash -LiteralPath (Join-Path $Gateway 'package-lock.json') -Algorithm SHA256).Hash.ToLower()
$buildInfo = [ordered]@{
    target        = 'win-x64'
    commit        = $Commit
    flutterVersion = $FlutterVersion
    nodeVersion   = $NodeVersion
    gatewayLockSha256 = $lockHash
    builtAt       = (Get-Date).ToUniversalTime().ToString('o')
}
$buildInfoJson = ConvertTo-Json $buildInfo
Set-Content -LiteralPath (Join-Path $StageRoot 'buildinfo.json') -Value $buildInfoJson
Write-Host $buildInfoJson

# --- 8. SHA256 manifest of every staged file ------------------------------------
$manifestPath = Join-Path $StageRoot 'SHA256SUMS.txt'
$files = Get-ChildItem -LiteralPath $StageRoot -Recurse -File |
    Where-Object { $_.Name -ne 'SHA256SUMS.txt' } |
    Sort-Object FullName
$lines = foreach ($f in $files) {
    $hash = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash.ToLower()
    $rel = $f.FullName.Substring($StageRoot.Length + 1)
    "$hash  $rel"
}
Set-Content -LiteralPath $manifestPath -Value ($lines -join "`r`n")
Write-Host ("Manifest: {0} files hashed -> {1}" -f $files.Count, $manifestPath)
exit 0
