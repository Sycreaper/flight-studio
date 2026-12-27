# package-msix.ps1 — package the assembled Windows x64 staging tree into a
# signed MSIX.
#
# The staging tree produced by stage-windows-release.ps1 is this script's ONLY
# input: it never compiles anything. It copies the stage to a fresh packaging
# root (so the stage stays a pristine CI artifact), generates the package
# manifest + icon assets, runs Windows SDK MakeAppx, then signs with either a
# provided certificate thumbprint or a throwaway self-signed local certificate.
#
# Local/test packaging: the default identity (FlightStudio.LocalTest / CN=FlightStudioLocalTest)
# is a placeholder. A Microsoft Store submission must replace it with the real
# Partner Center identity (Package Identity Name + Publisher) and a trusted
# certificate chain — see RELEASE-CHECKLIST.md and MSIX-08 in the audit.
#
# Usage:
#   powershell -NoProfile -File scripts/package-msix.ps1 -StageRoot build/stage-win-x64
#
# The PFX and the .msix land under build/ (gitignored). Nothing in this script
# pushes, tags, or publishes anything.
param(
    [Parameter(Mandatory = $true)]
    [string]$StageRoot,
    [string]$OutFile = "",
    [string]$PackageRoot = "",
    [string]$IdentityName = "FlightStudioLocalTest",
    [string]$Publisher = "CN=FlightStudioLocalTest",
    [string]$DisplayName = "Flight Studio",
    [string]$Version = "",
    [string]$CertThumbprint = "",
    [switch]$NoSign
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$RepoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
if (-not [System.IO.Path]::IsPathRooted($StageRoot)) {
    $StageRoot = [System.IO.Path]::GetFullPath((Join-Path $RepoRoot $StageRoot))
}
if (-not $OutFile) { $OutFile = Join-Path $RepoRoot 'build/msix/FlightStudio-win-x64.msix' }
if (-not $PackageRoot) { $PackageRoot = Join-Path $RepoRoot 'build/msix-root' }
$OutDir = Split-Path -Parent $OutFile
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null

# --- the stage must be complete before packaging -------------------------------
$required = @(
    'flight_studio.exe',
    'flutter_windows.dll',
    'data',
    'runtime\node\node.exe',
    'runtime\node\letta-msix.cjs',
    'runtime\node\node_modules\npm\bin\npm-cli.js',
    'runtime\node\node-runtime-manifest.json',
    'agent_gateway\package.json',
    'agent_gateway\package-lock.json',
    'agent_gateway\dist\index.js',
    'mcp\bin\mcp_flightstudio_core.exe',
    'mcp\lib\sqlite3.dll',
    'buildinfo.json',
    'licenses\LICENSE',
    'licenses\LICENSE-THIRD-PARTY'
)
foreach ($rel in $required) {
    if (-not (Test-Path -LiteralPath (Join-Path $StageRoot $rel))) {
        Write-Error "Stage is missing '$rel' — run scripts/stage-windows-release.ps1 first."
        exit 1
    }
}
Write-Host "Stage verified: $($required.Count)/$($required.Count) required artifacts present."

# --- version: pubspec 0.1.0+2 -> MSIX 0.1.0.2 -----------------------------------
# The 4th MSIX segment uses the pubspec BUILD number (+N): MSIX in-place
# upgrades require strictly increasing version numbers, so same-app-version
# rebuilds (preview.2 over preview.1) must differ. A future Microsoft Store
# identity is a NEW package family with its own version line (Store rules
# keep the 4th segment 0 there) — not affected by this sideload scheme.
if (-not $Version) {
    $versionLine = (Select-String -LiteralPath (Join-Path $RepoRoot 'pubspec.yaml') -Pattern '^version:\s*(\d+)\.(\d+)\.(\d+)(?:\+(\d+))?').Matches[0]
    if (-not $versionLine) { Write-Error 'Could not parse the version from pubspec.yaml.'; exit 1 }
    $build = if ($versionLine.Groups[4].Success) { $versionLine.Groups[4].Value } else { '0' }
    $Version = "$($versionLine.Groups[1].Value).$($versionLine.Groups[2].Value).$($versionLine.Groups[3].Value).$build"
}
Write-Host "Package identity: $IdentityName, $Publisher, version $Version"

# --- fresh packaging root: a copy of the stage, never mutated ------------------
if (Test-Path -LiteralPath $PackageRoot) { Remove-Item -LiteralPath $PackageRoot -Recurse -Force }
New-Item -ItemType Directory -Path $PackageRoot -Force | Out-Null
Copy-Item -Path (Join-Path $StageRoot '*') -Destination $PackageRoot -Recurse -Force

# --- icon assets: render the runner icon to the manifest-referenced PNGs -------
Add-Type -AssemblyName System.Drawing
$assetsDir = Join-Path $PackageRoot 'Assets'
New-Item -ItemType Directory -Path $assetsDir -Force | Out-Null
$icoPath = Join-Path $RepoRoot 'windows/runner/resources/app_icon.ico'

# GDI+ Icon.ToBitmap() cannot decode this .ico (it fails even on the BMP
# frames), so parse the ICO directory manually and decode the largest frame.
$icoBytes = [System.IO.File]::ReadAllBytes($icoPath)
$frameCount = [BitConverter]::ToUInt16($icoBytes, 4)
$best = -1
$bestWidth = 0
for ($i = 0; $i -lt $frameCount; $i++) {
    $entry = 6 + 16 * $i
    $width = $icoBytes[$entry]
    if ($width -eq 0) { $width = 256 }
    if ($width -gt $bestWidth) { $bestWidth = $width; $best = $entry }
}
if ($best -lt 0) { Write-Error 'No frames found in the app icon.'; exit 1 }
$imgOffset = [BitConverter]::ToUInt32($icoBytes, $best + 12)
$imgLength = [BitConverter]::ToUInt32($icoBytes, $best + 8)
$frameBytes = New-Object byte[] $imgLength
[Array]::Copy($icoBytes, $imgOffset, $frameBytes, 0, $imgLength)
$decodedPath = Join-Path $env:TEMP ('flight-studio-icon-' + [System.Guid]::NewGuid().ToString('N') + '.png')
if ($icoBytes[$imgOffset] -eq 0x89) {
    # PNG-compressed frame: the bytes ARE a standalone PNG.
    [System.IO.File]::WriteAllBytes($decodedPath, $frameBytes)
} else {
    # BMP/DIB frame: wrap the whole .ico in a stream for the decoder.
    $icoStream = New-Object System.IO.MemoryStream(,$icoBytes)
    $icon = New-Object System.Drawing.Icon($icoStream, $bestWidth, $bestWidth)
    $icon.ToBitmap().Save($decodedPath, [System.Drawing.Imaging.ImageFormat]::Png)
    $icoStream.Dispose()
}
$source = [System.Drawing.Image]::FromFile($decodedPath)
try {
    foreach ($size in @(44, 150)) {
        $bmp = New-Object System.Drawing.Bitmap($size, $size)
        $gfx = [System.Drawing.Graphics]::FromImage($bmp)
        $gfx.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $gfx.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
        $gfx.DrawImage($source, 0, 0, $size, $size)
        $gfx.Dispose()
        $name = if ($size -eq 44) { 'Square44x44Logo.png' } else { 'Square150x150Logo.png' }
        $bmp.Save((Join-Path $assetsDir $name), [System.Drawing.Imaging.ImageFormat]::Png)
        $bmp.Dispose()
    }
} finally {
    $source.Dispose()
    Remove-Item -LiteralPath $decodedPath -Force -ErrorAction SilentlyContinue
}
Write-Host "Assets written to $assetsDir"

# --- the manifest ---------------------------------------------------------------
# Full-trust packaged desktop app (mediumIL, per-user) — matches the audit's
# layout: the app spawns its bundled Node, the gateway and the MCP stdio
# server as normal child processes and binds loopback ports only.
$manifest = @"
<?xml version="1.0" encoding="utf-8"?>
<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"
         xmlns:uap="http://schemas.microsoft.com/appx/manifest/uap/windows10"
         xmlns:rescap="http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities"
         xmlns:desktop6="http://schemas.microsoft.com/appx/manifest/desktop/windows10/6"
         IgnorableNamespaces="desktop6">
  <Identity Name="$IdentityName"
            Version="$Version"
            Publisher="$Publisher"
            ProcessorArchitecture="x64" />
  <Properties>
    <DisplayName>$DisplayName</DisplayName>
    <PublisherDisplayName>$DisplayName</PublisherDisplayName>
    <Logo>Assets\Square150x150Logo.png</Logo>
    <!-- The app does real file IO in AppData (SQLite WAL, logs, settings).
         Default AppData virtualization redirects those writes into
         %LOCALAPPDATA%\Packages\<pfn>\LocalCache\... — a write-time-copy
         filter that is fragile under heavy IO and adds ~60 characters to
         every path, which alone pushed the npm dependency tree past MAX_PATH
         on machines without long-path support. Full-trust desktop apps with
         real data locations disable it. -->
    <desktop6:FileSystemWriteVirtualization>disabled</desktop6:FileSystemWriteVirtualization>
  </Properties>
  <Dependencies>
    <TargetDeviceFamily Name="Windows.Desktop" MinVersion="10.0.19041.0" MaxVersionTested="10.0.26100.0" />
  </Dependencies>
  <Applications>
    <Application Id="App"
                 Executable="flight_studio.exe"
                 EntryPoint="Windows.FullTrustApplication">
      <uap:VisualElements DisplayName="$DisplayName"
                          Description="Open-source AI flight agent workbench for X-Plane 12"
                          BackgroundColor="transparent"
                          Square150x150Logo="Assets\Square150x150Logo.png"
                          Square44x44Logo="Assets\Square44x44Logo.png" />
    </Application>
  </Applications>
  <Capabilities>
    <rescap:Capability Name="runFullTrust" />
    <!-- Required by desktop6:FileSystemWriteVirtualization=disabled (they
         are a documented pair; MakeAppx rejects one without the other). -->
    <rescap:Capability Name="unvirtualizedResources" />
  </Capabilities>
</Package>
"@
$manifestPath = Join-Path $PackageRoot 'AppxManifest.xml'
# No BOM: MakeAppx accepts UTF-8, but a BOM before <?xml is a known hard failure.
[System.IO.File]::WriteAllText($manifestPath, $manifest, (New-Object System.Text.UTF8Encoding($false)))
Write-Host "Manifest written: $manifestPath"

# --- locate the newest Windows SDK x64 tools -----------------------------------
$kitRoot = 'C:\Program Files (x86)\Windows Kits\10\bin'
$makeAppx = Get-ChildItem -LiteralPath $kitRoot -Directory |
    Where-Object { $_.Name -match '^\d+\.\d+' } |
    Sort-Object { [version]$_.Name } -Descending |
    ForEach-Object { Join-Path $_.FullName 'x64/makeappx.exe' } |
    Where-Object { Test-Path -LiteralPath $_ } |
    Select-Object -First 1
$signtool = Get-ChildItem -LiteralPath $kitRoot -Directory |
    Where-Object { $_.Name -match '^\d+\.\d+' } |
    Sort-Object { [version]$_.Name } -Descending |
    ForEach-Object { Join-Path $_.FullName 'x64/signtool.exe' } |
    Where-Object { Test-Path -LiteralPath $_ } |
    Select-Object -First 1
if (-not $makeAppx) { Write-Error 'makeappx.exe not found — install the Windows SDK.'; exit 1 }
Write-Host "Using makeappx: $makeAppx"

# --- pack (MakeAppx validates the manifest structure) ---------------------------
& $makeAppx pack /d $PackageRoot /p $OutFile /o
if ($LASTEXITCODE -ne 0) { Write-Error "MakeAppx pack failed with exit code $LASTEXITCODE."; exit 1 }
Write-Host "Packed: $OutFile"

# --- sign ------------------------------------------------------------------------
if (-not $NoSign) {
    if (-not $signtool) { Write-Error 'signtool.exe not found — install the Windows SDK.'; exit 1 }
    $thumb = $CertThumbprint
    $pfxPath = $null
    $passwordPlain = $null
    $cerPath = Join-Path $OutDir 'local-packaging-cert.cer'
    if (-not $thumb) {
        # Throwaway self-signed certificate for local/test installs only.
        $passwordPlain = $env:FLIGHTSTUDIO_MSIX_CERT_PASSWORD
        if (-not $passwordPlain) {
            $passwordPlain = [System.Guid]::NewGuid().ToString('N')
            Write-Host "Generated a throwaway PFX password (shown ONCE): $passwordPlain"
        }
        $cert = New-SelfSignedCertificate -Type Custom `
            -Subject $Publisher `
            -KeyUsage DigitalSignature `
            -FriendlyName 'Flight Studio local packaging (throwaway)' `
            -CertStoreLocation 'Cert:\CurrentUser\My' `
            -NotAfter (Get-Date).AddYears(3)
        $thumb = $cert.Thumbprint
        $pfxPath = Join-Path $OutDir 'local-packaging-cert.pfx'
        $password = ConvertTo-SecureString -String $passwordPlain -Force -AsPlainText
        Export-PfxCertificate -Cert $cert -FilePath $pfxPath -Password $password | Out-Null
        Write-Host "Self-signed cert created: subject '$Publisher', thumbprint $thumb"
    }
    # Sign straight from the certificate store — the password never appears in
    # a process command line; the PFX exists only as a transferable backup.
    # PS 5.1 + ErrorActionPreference=Stop promotes redirected native stderr
    # into terminating errors, so relax it around tools that legitimately
    # write stderr (signtool reports the untrusted self-signed root there).
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & $signtool sign /fd SHA256 /sha1 $thumb $OutFile
    $signExit = $LASTEXITCODE
    $verifyOutput = (& $signtool verify /pa $OutFile 2>&1 | Out-String)
    $verifyExit = $LASTEXITCODE
    $ErrorActionPreference = $previousPreference
    Write-Host $verifyOutput.TrimEnd()
    if ($signExit -ne 0) { Write-Error "SignTool sign failed with exit code $signExit."; exit 1 }
    if ($verifyExit -ne 0) {
        # A throwaway self-signed cert is by definition not rooted in a trust
        # provider the machine knows — that is an install-time trust step, not
        # a packaging defect. Anything else is a real failure.
        if ($verifyOutput -match 'not trusted') {
            Write-Warning 'Signature valid but its root is not trusted on this machine (expected for the self-signed cert). Trust it to install:'
            Write-Host "  Import-Certificate -FilePath '$cerPath' -CertStoreLocation Cert:\LocalMachine\TrustedPeople  (admin)"
        } else {
            Write-Error 'Signature verification failed.'
            exit 1
        }
    }
    # Export the public certificate for trusting on test machines.
    $storeCert = Get-ChildItem 'Cert:\CurrentUser\My' | Where-Object Thumbprint -eq $thumb | Select-Object -First 1
    if ($storeCert) {
        Export-Certificate -Cert $storeCert -FilePath $cerPath | Out-Null
        Write-Host "Public cert exported: $cerPath"
    }
    if ($pfxPath) { Write-Host "PFX backup: $pfxPath (needed to trust this package on another test machine)" }
} else {
    Write-Host 'Skipping signing (-NoSign). An unsigned MSIX cannot be installed.'
}

$size = (Get-Item -LiteralPath $OutFile).Length
$hash = (Get-FileHash -LiteralPath $OutFile -Algorithm SHA256).Hash.ToLower()
Write-Host ("Done: {0} ({1:N1} MB)" -f $OutFile, ($size / 1MB))
Write-Host "SHA256: $hash"
Write-Host ''
Write-Host 'To install locally: trust the PFX in Cert:\LocalMachine\TrustedPeople (admin), then:'
Write-Host "  Add-AppxPackage -Path '$OutFile'"
exit 0
