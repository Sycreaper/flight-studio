# stage-node-runtime.ps1 — download, verify and stage the app-private Node.js
# runtime into a Windows x64 release staging tree.
#
# Consumes runtime/node-runtime-lock.json (version/URL/SHA256 pinned; the SHA
# must be a verified 64-hex value, never a placeholder). Downloads the official
# win-x64 ZIP exactly once into a cache dir, verifies the SHA256, extracts to a
# fresh temp dir, stages the COMPLETE runtime into <StageRoot>/runtime/node
# (never overlaid onto a non-empty destination), then probes node and npm for
# exact versions and win32-x64 architecture before writing the manifest.
#
# Used by the release staging workflow (and manually on a dev machine). This
# script is the ONLY place the Node runtime enters a build — the app itself
# never downloads Node at runtime.
#
# Usage:
#   powershell -NoProfile -File scripts/stage-node-runtime.ps1 -StageRoot stage-win-x64
#   pwsh -NoProfile -File scripts/stage-node-runtime.ps1 -StageRoot stage-win-x64 -CacheDir build/node-runtime-cache
#
# Exit codes: 0 success; 1 verification failure; 2 bad lock file.
param(
    [Parameter(Mandatory = $true)]
    [string]$StageRoot,
    [string]$LockFile = "",
    [string]$CacheDir = ""
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# --- locate the lock file relative to this script -----------------------------
if (-not $LockFile) {
    $LockFile = Join-Path (Join-Path $PSScriptRoot '..') 'runtime/node-runtime-lock.json'
}
$LockFile = (Resolve-Path -LiteralPath $LockFile).Path

$spec = Get-Content -LiteralPath $LockFile -Raw | ConvertFrom-Json
foreach ($field in @('version', 'platform', 'archive', 'url', 'sha256', 'npmVersion')) {
    if (-not $spec.$field) {
        Write-Error "node-runtime-lock.json is missing field '$field' — refusing to stage."; exit 2
    }
}
if ($spec.sha256 -notmatch '^[0-9a-fA-F]{64}$') {
    Write-Error "Unverified Node sha256 in the lock file (must be a 64-hex digest from the signed official SHASUMS256.txt)."
    exit 2
}
if ($spec.platform -ne 'win-x64') {
    # The first release ships Windows x64 only; other targets need their own
    # verified runtime entries, not a reused one.
    Write-Error "This stager only handles platform 'win-x64' (lock says '$($spec.platform)')."; exit 2
}

# --- resolve cache + destination ----------------------------------------------
$repoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
if (-not $CacheDir) { $CacheDir = Join-Path $repoRoot 'build/node-runtime-cache' }
New-Item -ItemType Directory -Path $CacheDir -Force | Out-Null

$dest = Join-Path (Join-Path $StageRoot 'runtime') 'node'
if (Test-Path -LiteralPath $dest) {
    # Never layer two versions onto one destination — a stale mixed tree is a
    # corrupted artifact, not an optimization.
    Write-Error "Destination '$dest' already exists — remove it before staging (no overlaying)."
    exit 1
}

# --- download (cache hit still re-verifies) ------------------------------------
$zip = Join-Path $CacheDir $spec.archive
if (-not (Test-Path -LiteralPath $zip)) {
    Write-Host "Downloading $($spec.url)"
    Invoke-WebRequest -Uri $spec.url -OutFile $zip
} else {
    Write-Host "Cache hit: $zip"
}

$actual = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
if ($actual -ine $spec.sha256) {
    Write-Error "Node archive hash mismatch: expected $($spec.sha256), got $actual — removing the corrupt download."
    Remove-Item -LiteralPath $zip -Force
    exit 1
}
Write-Host "SHA256 verified: $actual"

# --- extract to a fresh temp dir, then stage ----------------------------------
$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("node-stage-" + [System.Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
try {
    Expand-Archive -LiteralPath $zip -DestinationPath $tempDir
    $src = Join-Path $tempDir ("node-v" + $spec.version + "-" + $spec.platform)
    if (-not (Test-Path -LiteralPath $src)) {
        Write-Error "Extraction did not produce the expected folder '$src'."; exit 1
    }

    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    Copy-Item -Path (Join-Path $src '*') -Destination $dest -Recurse -Force
} finally {
    Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

# --- probe the staged runtime: exact versions + architecture -------------------
$nodeExe = Join-Path $dest 'node.exe'
$npmCli  = Join-Path $dest 'node_modules/npm/bin/npm-cli.js'
foreach ($required in @($nodeExe, $npmCli, (Join-Path $dest 'LICENSE'))) {
    if (-not (Test-Path -LiteralPath $required)) {
        Write-Error "Staged runtime is missing a required file: $required"; exit 1
    }
}

$nodeVersion = (& $nodeExe --version).Trim()
if ($nodeVersion -ne ('v' + $spec.version)) {
    Write-Error "Staged node.exe reports $nodeVersion, lock pins v$($spec.version)."; exit 1
}
$npmVersion = (& $nodeExe $npmCli --version).Trim()
if ($npmVersion -ne $spec.npmVersion) {
    Write-Error "Staged npm reports $npmVersion, lock pins $($spec.npmVersion)."; exit 1
}
$platArch = (& $nodeExe -p "process.platform + '-' + process.arch").Trim()
if ($platArch -ne 'win32-x64') {
    Write-Error "Staged runtime is $platArch, expected win32-x64."; exit 1
}
Write-Host "Staged Node $nodeVersion (npm $npmVersion, $platArch) -> $dest"

# --- manifest consumed by the app's bundled-runtime probe ----------------------
$manifest = @{
    runtime  = 'node'
    version  = $spec.version
    npmVersion = $npmVersion
    platform = 'win32-x64'
    archiveSha256 = $spec.sha256
    lockFile = 'runtime/node-runtime-lock.json'
} | ConvertTo-Json
Set-Content -LiteralPath (Join-Path $dest 'node-runtime-manifest.json') -Value $manifest

Write-Host $manifest
exit 0
