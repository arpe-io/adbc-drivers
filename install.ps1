<#
.SYNOPSIS
  Arpeio ADBC driver installer (Windows).

.DESCRIPTION
  Downloads a prebuilt, license-gated Arpeio ADBC driver from the public GitHub
  Releases of arpe-io/adbc-drivers, verifies its checksum, installs the DLL, and
  writes an ADBC driver manifest so the driver can be loaded by name
  (e.g. driver="arpemssql"). The binaries are free to download but require a valid
  Arpeio licence at runtime (no trial build).

.EXAMPLE
  # One-liner (lists drivers when run with no driver):
  irm https://raw.githubusercontent.com/arpe-io/adbc-drivers/main/install.ps1 | iex

  # With arguments:
  & ([scriptblock]::Create((irm https://raw.githubusercontent.com/arpe-io/adbc-drivers/main/install.ps1))) arpemssql -License C:\path\to\your.lic
#>
[CmdletBinding()]
param(
  [Parameter(Position = 0)] [string] $Driver,
  [string] $Version = "latest",
  [ValidateSet("user", "system")] [string] $Scope = "user",
  [string] $License,
  [string] $LicenseContent,
  [string] $Prefix,
  [string] $Dir,
  [switch] $DownloadOnly,
  [switch] $Offline,
  [switch] $SkipChecksum,
  [switch] $List,
  [switch] $Versions,
  [switch] $Installed,
  [switch] $Uninstall,
  [switch] $Help
)

$ErrorActionPreference = "Stop"
# Did the caller pass -Scope explicitly? (used to decide whether -Installed scans
# both levels or just one).
$ScopeExplicit = $PSBoundParameters.ContainsKey("Scope")
$DistRepo = "arpe-io/adbc-drivers"
$Api = "https://api.github.com/repos/$DistRepo/releases"
$Dl  = "https://github.com/$DistRepo/releases/download"

$Registry = [ordered]@{
  arpemssql  = @{ display = "ArpeMSSQL";  dbms = "Microsoft SQL Server"; lib = "arpemssql_adbc_driver"  }
  arpepgsql = @{ display = "ArpePGSQL"; dbms = "PostgreSQL";           lib = "arpepgsql_adbc_driver" }
  arpeoracle  = @{ display = "ArpeOracle";  dbms = "Oracle";               lib = "arpeoracle_adbc_driver"  }
  arpenz      = @{ display = "ArpeNetezza"; dbms = "IBM Netezza";          lib = "arpenz_adbc_driver"      }
  arpeteradata = @{ display = "ArpeTeradata"; dbms = "Teradata";           lib = "arpeteradata_adbc_driver" }
  arpedb2     = @{ display = "ArpeDb2";     dbms = "IBM Db2";              lib = "arpedb2_adbc_driver"     }
  arpeinformix = @{ display = "ArpeInformix"; dbms = "IBM Informix";       lib = "arpeinformix_adbc_driver" }
}

function Write-Info { param([string]$m) Write-Host $m }
function Fail { param([string]$m) Write-Error $m; exit 1 }

function Get-PlatformArch {
  switch ($env:PROCESSOR_ARCHITECTURE) {
    "AMD64" { return @{ asset = "x64";   manifest = "amd64" } }
    # arm64 is not published yet: releases carry x64 binaries only. Re-enable
    # with this line once arm64 binaries are ready:
    #   "ARM64" { return @{ asset = "arm64"; manifest = "arm64" } }
    "ARM64" { Fail "arm64 is not supported yet (x64 only for now)" }
    default { Fail "unsupported architecture '$($env:PROCESSOR_ARCHITECTURE)'" }
  }
}

# The two manifest search dirs. On Windows the system mechanism is really the
# registry; we install/scan a stable ProgramData dir added to ADBC_DRIVER_PATH.
function Get-UserManifestDir   { Join-Path $env:LOCALAPPDATA "ADBC\Drivers" }
function Get-SystemManifestDir { Join-Path $env:ProgramData "arpeio-adbc\adbc\drivers" }

# Where a driver's library goes for a scope when -Prefix is not given.
function Get-DefaultLibDir {
  param([string]$name, [string]$scope)
  if ($scope -eq "system") { return (Join-Path $env:ProgramFiles "arpeio-adbc\$name") }
  return (Join-Path $env:LOCALAPPDATA "arpeio-adbc\$name")
}

# The value ADBC_DRIVER_PATH must take for $dir to be on it. On Windows the
# variable is a semicolon-separated list of directories, and other software may
# have put its own there: the existing entries are kept and $dir is appended,
# unless it is already listed (compared without case or a trailing backslash),
# in which case $current is returned unchanged.
function Join-DriverPath {
  param([string]$current, [string]$dir)
  $wanted = $dir.Trim().TrimEnd('\')
  $entries = @($current -split ';' | Where-Object { $_.Trim() })
  foreach ($e in $entries) {
    if ($e.Trim().TrimEnd('\') -ieq $wanted) { return $current }
  }
  return (@($entries) + $dir) -join ';'
}

# Put the system manifest dir on the machine ADBC_DRIVER_PATH (-Scope system).
function Add-MachineDriverPath {
  param([string]$mandir)
  $current = [Environment]::GetEnvironmentVariable("ADBC_DRIVER_PATH", "Machine")
  $wanted = Join-DriverPath $current $mandir
  if ($wanted -ceq $current) {
    Write-Info "  ($mandir is already on the machine ADBC_DRIVER_PATH)"
  } else {
    [Environment]::SetEnvironmentVariable("ADBC_DRIVER_PATH", $wanted, "Machine")
    Write-Info "  (added $mandir to the machine ADBC_DRIVER_PATH; open a new shell)"
  }
}

# Read fields back out of an installed manifest (source of truth for uninstall).
function Read-ManifestVersion {
  param([string]$path)
  # First `version = "..."` line is the driver version (the [ADBC] one follows).
  $m = Select-String -Path $path -Pattern '^version = "([^"]+)"' | Select-Object -First 1
  if ($m) { return $m.Matches[0].Groups[1].Value }
  return $null
}
function Read-ManifestLibPath {
  param([string]$path)
  $inShared = $false
  foreach ($line in (Get-Content -Path $path)) {
    if ($line -match '^\[Driver\.shared\]') { $inShared = $true; continue }
    if ($inShared -and $line -match '= "(.+)"\s*$') {
      # Install writes doubled backslashes for valid TOML; unescape them.
      return ($matches[1] -replace '\\\\', '\')
    }
  }
  return $null
}

# The tag of EVERY release of the dist repo, loaded once per run. The API serves
# at most 100 releases per page and all the drivers share the one listing, so
# every page is read: stopping at the first would hide the drivers whose latest
# release sits further down. A page that cannot be fetched is fatal - a partial
# listing would silently report the wrong "latest".
# The cache is a hashtable changed in place (not a $script: variable), so that it
# is this run's own whichever way the script was started (file, iex, scriptblock).
# If GITHUB_TOKEN (or GH_TOKEN) is set it is sent with the listing, which lifts
# GitHub's limit of 60 unauthenticated requests per hour per IP address - the limit
# shared CI runners run into. The token goes to the API only: binary downloads
# never carry it.
$ReleaseCache = @{ Tags = $null }
$ReleasePageSize = 100
$ReleaseMaxPages = 50
function Get-ReleaseTag {
  if ($null -ne $ReleaseCache.Tags) { return $ReleaseCache.Tags }
  $tags = @()
  $headers = @{ "User-Agent" = "arpeio-adbc-installer" }
  $token = if ($env:GITHUB_TOKEN) { $env:GITHUB_TOKEN } else { $env:GH_TOKEN }
  if ($token) { $headers["Authorization"] = "Bearer $token" }
  for ($page = 1; ; $page++) {
    if ($page -gt $ReleaseMaxPages) {
      Fail "the GitHub API release listing of $DistRepo does not end after $ReleaseMaxPages pages - giving up"
    }
    $rels = $null
    $failure = $null
    # Catch everything: the exception type differs between Windows PowerShell 5.1
    # and PowerShell 7. Fail is called outside the try so it is not caught here.
    try {
      $rels = Invoke-RestMethod -Uri "${Api}?per_page=$ReleasePageSize&page=$page" -Headers $headers
    } catch {
      $failure = "$_"
    }
    if ($failure) {
      Fail ("could not list the releases of $DistRepo from the GitHub API: $failure`n" +
            "  (no network access, or GitHub's limit of 60 unauthenticated requests per hour`n" +
            "  per IP address was reached). Retry later, set GITHUB_TOKEN to a GitHub token to`n" +
            "  lift that limit, or install a specific version, which needs no API call:`n" +
            "    install.ps1 <driver> -Version X.Y.Z")
    }
    $count = 0
    foreach ($r in $rels) {
      if ($r -and $r.tag_name) { $tags += $r.tag_name; $count++ }
    }
    if ($count -lt $ReleasePageSize) { break }   # a short page is the last one
  }
  $ReleaseCache.Tags = $tags
  return $tags
}

# All published STABLE versions for a driver, highest version first (empty array
# if none), without the "<name>-v" tag prefix. The versions are sorted here,
# number by number: the order GitHub lists releases in is not the order they
# were published in (it can put 0.4.9 ahead of 0.4.10).
# Prereleases (any version carrying a hyphen, e.g. 0.5.19-rc1) are skipped;
# install one explicitly with -Version 0.5.19-rc1.
function Resolve-Version {
  param([string]$name)
  $out = @()
  foreach ($tag in @(Get-ReleaseTag)) {
    if ($tag -like "$name-v*") {
      $rest = $tag.Substring("$name-v".Length)
      if ($rest -notmatch '-') { $out += $rest }
    }
  }
  # A version that does not parse as numbers sorts last instead of failing.
  return @($out | Sort-Object -Descending -Property {
      $v = $null
      if ([version]::TryParse($_, [ref]$v)) { $v } else { [version]'0.0' }
    })
}

# Latest published STABLE tag for a driver, e.g. "arpemssql-v0.5.19" (null if none)
# - the newest version from Resolve-Version, with the tag prefix restored.
function Resolve-LatestTag {
  param([string]$name)
  $vers = @(Resolve-Version $name)
  if ($vers.Count -gt 0) { return "$name-v$($vers[0])" }
  return $null
}

# The install.ps1 arguments that re-install $name exactly where it is installed
# now: same scope, and the same -Prefix if it was installed with one. Installing
# over the same directory is what keeps the licence file in place.
function Get-UpdateArgument {
  param([string]$name, [string]$scope, [string]$libpath)
  $cmd = $name
  if ($scope -eq "system") { $cmd += " -Scope system" }
  if ($libpath) {
    $libdir = Split-Path -Parent $libpath
    if (($libdir -ine (Get-DefaultLibDir $name $scope)) -and ((Split-Path -Leaf $libdir) -ieq $name)) {
      $prefix = Split-Path -Parent $libdir
      # Quoted when it holds a space, so the command can be pasted as is.
      if ($prefix -match '\s') { $cmd += " -Prefix '$prefix'" } else { $cmd += " -Prefix $prefix" }
    }
  }
  return $cmd
}

# List the available drivers with their latest published version and, for the
# ones installed on this machine, the installed version and whether it is
# behind - followed by the command that updates each outdated one.
function Show-List {
  Write-Info "Available Arpeio ADBC drivers (dist: $DistRepo):"
  Write-Info ""
  $updates = @()
  foreach ($name in $Registry.Keys) {
    $tag = Resolve-LatestTag $name
    $ver = if ($tag) { $tag.Substring("$name-v".Length) } else { "(not published yet)" }
    $note = ""
    foreach ($scope in @("user", "system")) {
      $mdir = if ($scope -eq "system") { Get-SystemManifestDir } else { Get-UserManifestDir }
      $manifest = Join-Path $mdir "$name.toml"
      if (-not (Test-Path $manifest)) { continue }
      $installed = Read-ManifestVersion $manifest
      if (-not $installed) { continue }
      $state = ""
      if ($tag) {
        $vi = $null; $vl = $null
        if ($installed -eq $ver) {
          $state = " (up to date)"
        } elseif ([version]::TryParse($installed, [ref]$vi) -and [version]::TryParse($ver, [ref]$vl) -and ($vi -lt $vl)) {
          $state = " (update available)"
          $updates += "  install.ps1 " + (Get-UpdateArgument $name $scope (Read-ManifestLibPath $manifest))
        }
      }
      $note += "   installed $installed, $scope$state"
    }
    Write-Info ("  {0,-12} {1,-22} {2,-8}{3}" -f $name, $Registry[$name].dbms, $ver, $note)
  }
  Write-Info ""
  if ($updates.Count -gt 0) {
    Write-Info "Update with (your licence file stays in place):"
    foreach ($u in $updates) { Write-Info $u }
    Write-Info ""
  }
  Write-Info "Install:  install.ps1 arpemssql -License C:\path\to\your.lic"
}

# List every published stable version of each driver (or just one, if a driver
# name is given), newest-first.
function Show-Version {
  param([string]$name)
  $drivers = if ($name) {
    if (-not $Registry.Contains($name)) { Fail "unknown driver '$name' (try -List)" }
    @($name)
  } else { @($Registry.Keys) }
  Write-Info "Published Arpeio ADBC driver versions (dist: $DistRepo):"
  Write-Info ""
  foreach ($d in $drivers) {
    $vers = @(Resolve-Version $d)
    $shown = if ($vers.Count -gt 0) { $vers -join ", " } else { "(not published yet)" }
    Write-Info ("  {0,-12} {1,-22} {2}" -f $d, $Registry[$d].dbms, $shown)
  }
  Write-Info ""
  Write-Info "Install a specific one:  install.ps1 <driver> -Version X.Y.Z"
}

function Show-Usage {
  Write-Info @"
Arpeio ADBC driver installer (Windows)

Usage:
  install.ps1 <driver> [-Version <X.Y.Z|latest>] [-Scope user|system]
              [-License <path> | -LicenseContent <text>] [-Prefix <dir>]
              [-SkipChecksum]
  install.ps1 <driver> -DownloadOnly [-Version <X.Y.Z|latest>] [-Dir <path>]
              [-SkipChecksum]
  install.ps1 <driver> -Offline [-Dir <path>] [-Version <X.Y.Z>] [-Scope user|system]
              [-License <path> | -LicenseContent <text>] [-Prefix <dir>]
              [-SkipChecksum]
  install.ps1 -Installed [-Scope user|system]
  install.ps1 -Uninstall <driver> [-Scope user|system]
  install.ps1 -List
  install.ps1 -Versions [<driver>]

Drivers: $($Registry.Keys -join ', ')

  -License         Path to your Arpeio licence (.lic); copied next to the driver.
  -LicenseContent  The licence text itself; written verbatim to arpeio_adbc.lic.
  -DownloadOnly    Just download the driver binary + a ready-to-use manifest and the
                   release SHA256SUMS into a plain directory (see -Dir); no licence is
                   copied, no system dir is touched. Point ADBC_DRIVER_PATH at the dir
                   and supply the licence yourself, or move the dir to an offline
                   machine and finish with -Offline.
  -Offline         Install a bundle previously fetched with -DownloadOnly, with no
                   network access: a normal managed install (standard locations + ADBC
                   manifest + licence) from the bundle in -Dir. The version is read
                   from the bundled manifest unless -Version is given.
  -Dir             Bundle directory: destination for -DownloadOnly, source for
                   -Offline (default: current dir).
  -SkipChecksum    Continue without checksum verification. By default the download
                   (or, with -Offline, the bundle) is verified against the release
                   SHA256SUMS, and a SHA256SUMS that is missing or cannot be
                   downloaded stops the command.
  -Versions        List every published version of each driver (or one driver,
                   if named), newest first.
  -Installed       List the drivers installed on this machine (both scopes by
                   default; narrow with -Scope).
  -Uninstall <d>   Remove a driver (its library, copied licence, and manifest;
                   -Scope system for a machine install).

Licence sources are tried in order: -License, -LicenseContent,
`$env:ARPEIO_ADBC_LICENCE_FILE (a path), `$env:ARPEIO_ADBC_LICENCE (the content).
The downloaded binary is licence-gated: it needs a valid Arpeio licence at
runtime. There is no trial build.

Finding the latest version reads the public GitHub API. If `$env:GITHUB_TOKEN (or
`$env:GH_TOKEN) is set, it is sent with that call only, which lifts GitHub's limit
of 60 unauthenticated requests per hour per IP address (useful in CI).
"@
}

# Resolve the licence from the first source that is set and write it next to the
# driver as arpeio_adbc.lic. Precedence:
#   -License <file> > -LicenseContent <text> > $env:ARPEIO_ADBC_LICENCE_FILE
#   (file) > $env:ARPEIO_ADBC_LICENCE (content). No-op if no source was given.
function Install-License {
  param([string]$libdir)
  $licDest = Join-Path $libdir "arpeio_adbc.lic"
  if ($License) {
    if ($LicenseContent) { Fail "pass only one of -License / -LicenseContent" }
    if (-not (Test-Path $License)) { Fail "licence file not found: $License" }
    Copy-Item -Force $License $licDest
    Write-Info "  licence installed from -License: $licDest"
  } elseif ($LicenseContent) {
    Set-Content -Path $licDest -Value $LicenseContent -Encoding UTF8
    Write-Info "  licence installed from -LicenseContent: $licDest"
  } elseif ($env:ARPEIO_ADBC_LICENCE_FILE) {
    if (-not (Test-Path $env:ARPEIO_ADBC_LICENCE_FILE)) { Fail "licence file not found: $($env:ARPEIO_ADBC_LICENCE_FILE)" }
    Copy-Item -Force $env:ARPEIO_ADBC_LICENCE_FILE $licDest
    Write-Info "  licence installed from ARPEIO_ADBC_LICENCE_FILE: $licDest"
  } elseif ($env:ARPEIO_ADBC_LICENCE) {
    Set-Content -Path $licDest -Value $env:ARPEIO_ADBC_LICENCE -Encoding UTF8
    Write-Info "  licence installed from ARPEIO_ADBC_LICENCE: $licDest"
  }
}

# Compare $dest against its entry in a local SHA256SUMS file. A missing entry for
# the asset (or a mismatch) is fatal. The caller decides what to do when the
# SHA256SUMS file is absent.
function Test-LocalChecksum {
  param([string]$sumsFile, [string]$asset, [string]$dest)
  $sums = Get-Content -Raw -Path $sumsFile
  # Match on the exact filename field (last whitespace-delimited token) so the
  # parse is immune to CRLF vs LF and trailing whitespace.
  $want = ($sums -split "`r?`n" |
           ForEach-Object { $_.Trim() } |
           Where-Object { ($_ -split '\s+')[-1] -eq $asset } |
           ForEach-Object { ($_ -split '\s+')[0] } | Select-Object -First 1)
  if (-not $want) { Fail "SHA256SUMS has no entry for $asset" }
  $got = (Get-FileHash -Algorithm SHA256 -Path $dest).Hash.ToLower()
  if ($want.ToLower() -ne $got) { Fail "checksum mismatch for $asset" }
  Write-Info "  checksum OK"
}

# Verify $dest against the release SHA256SUMS, which is saved to $sumsFile. Every
# release ships a SHA256SUMS, so one that cannot be downloaded is fatal, like a
# mismatch or a SHA256SUMS with no entry for the asset: an unverified binary is
# never installed silently. -SkipChecksum turns the whole check off.
function Test-Checksum {
  param([string]$sumsUrl, [string]$asset, [string]$dest, [string]$sumsFile)
  if ($SkipChecksum) {
    Write-Info "  warning: -SkipChecksum given - continuing without checksum verification"
    return
  }
  # Download to a file and read it back as text. On Windows PowerShell 5.1,
  # Invoke-WebRequest returns .Content as a byte[] (not a string) for
  # application/octet-stream responses like SHA256SUMS, so an in-memory
  # `.Content -split` splits each byte individually and never matches.
  # -OutFile + Get-Content -Raw always yields text; -UseBasicParsing also
  # avoids the IE DOM parser (the "risque d'execution de script" prompt) on 5.1.
  # Catch everything: the exception type differs between Windows PowerShell 5.1
  # and PowerShell 7. Fail is called outside the try so it is not caught here.
  $failure = $null
  try {
    Invoke-WebRequest -Uri $sumsUrl -OutFile $sumsFile -UseBasicParsing -Headers @{ "User-Agent" = "arpeio-adbc-installer" }
  } catch {
    $failure = "$_"
  }
  if ($failure) {
    Fail ("could not download the release SHA256SUMS, so the download cannot be verified: $failure`n" +
          "  ($sumsUrl)`n" +
          "  re-run the command, or pass -SkipChecksum to continue without verification")
  }
  Test-LocalChecksum $sumsFile $asset $dest
}

# Write the ADBC driver manifest for $name at $manifestFile, pointing at $libpath.
function Write-DriverManifest {
  param([string]$name, [string]$ver, [string]$manifestKey, [string]$libpath, [string]$manifestFile)
  # The manifest path must use doubled backslashes to be a valid TOML string.
  $tomlPath = $libpath -replace '\\', '\\'
  $manifest = @"
# Generated by the Arpeio ADBC installer - do not edit by hand.
manifest_version = 1
name = "$($Registry[$name].display) ADBC Driver"
version = "$ver"
publisher = "Arpeio"

[ADBC]
version = "1.1.0"

[Driver]
entrypoint = "AdbcDriverInit"

[Driver.shared]
$manifestKey = "$tomlPath"
"@
  Set-Content -Path $manifestFile -Value $manifest -Encoding UTF8
}

function Install-Driver {
  param([string]$name)
  if (-not $Registry.Contains($name)) { Fail "unknown driver '$name' (try -List)" }
  $arch = Get-PlatformArch
  $lib  = $Registry[$name].lib

  if ($Version -eq "latest") {
    $tag = Resolve-LatestTag $name
    if (-not $tag) { Fail "no published release for '$name' yet" }
  } else {
    $v = $Version -replace '^v', ''
    $tag = "$name-v$v"
  }
  $ver = $tag.Substring("$name-v".Length)

  $asset   = "$lib-win-$($arch.asset).dll"
  $url     = "$Dl/$tag/$asset"
  $sumsUrl = "$Dl/$tag/SHA256SUMS"
  $manifestKey = "windows_$($arch.manifest)"

  if ($Prefix) { $libdir = Join-Path $Prefix $name }
  else         { $libdir = Get-DefaultLibDir $name $Scope }

  # No auto-searched system directory exists on Windows for .toml manifests (the
  # system mechanism is the registry); -Scope system installs to a stable
  # ProgramData dir appended to the machine ADBC_DRIVER_PATH.
  if ($Scope -eq "system") { $mandir = Get-SystemManifestDir } else { $mandir = Get-UserManifestDir }

  Write-Info "Installing $name $ver ($manifestKey)"
  Write-Info "  from $url"

  $tmp = New-Item -ItemType Directory -Path (Join-Path $env:TEMP ("arpeio-adbc-" + [guid]::NewGuid()))
  try {
    $dest = Join-Path $tmp $asset
    Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing -Headers @{ "User-Agent" = "arpeio-adbc-installer" }
    Test-Checksum $sumsUrl $asset $dest (Join-Path $tmp "SHA256SUMS")

    New-Item -ItemType Directory -Force -Path $libdir, $mandir | Out-Null
    $libpath = Join-Path $libdir $asset
    Move-Item -Force $dest $libpath

    # Licence: install it from whichever source was given (see Install-License).
    Install-License $libdir
    $licDest = Join-Path $libdir "arpeio_adbc.lic"

    $manifestFile = Join-Path $mandir "$name.toml"
    Write-DriverManifest $name $ver $manifestKey $libpath $manifestFile

    Write-Info ""
    Write-Info "Installed:"
    Write-Info "  library:  $libpath"
    Write-Info "  manifest: $manifestFile"
    if ($Scope -eq "system") {
      Add-MachineDriverPath $mandir
    }
    if (-not (Test-Path $licDest)) {
      Write-Info ""
      Write-Info "  ACTION REQUIRED: this driver needs a valid Arpeio licence to load."
      Write-Info "  Supply it with -License <file> or -LicenseContent <text>, set"
      Write-Info "  ARPEIO_ADBC_LICENCE_FILE / ARPEIO_ADBC_LICENCE, or place"
      Write-Info "  arpeio_adbc.lic in $libdir."
    }
    Write-Info ""
    Write-Info "Load it by name, e.g. in Python:"
    Write-Info "  import adbc_driver_manager.dbapi as dbapi"
    Write-Info "  dbapi.connect(driver=`"$name`", db_kwargs={...})"
  } finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
  }
}

# Download the driver binary (and a ready-to-use manifest) into a plain directory,
# without a managed install: no licence is copied, no system dir is touched, and no
# env var is set. Destination is -Dir (default: current dir). The user wires it up
# themselves (point ADBC_DRIVER_PATH at the dir) and supplies the licence on their own.
function Save-Driver {
  param([string]$name)
  if (-not $Registry.Contains($name)) { Fail "unknown driver '$name' (try -List)" }
  $arch = Get-PlatformArch
  $lib  = $Registry[$name].lib

  if ($Version -eq "latest") {
    $tag = Resolve-LatestTag $name
    if (-not $tag) { Fail "no published release for '$name' yet" }
  } else {
    $v = $Version -replace '^v', ''
    $tag = "$name-v$v"
  }
  $ver = $tag.Substring("$name-v".Length)

  $asset   = "$lib-win-$($arch.asset).dll"
  $url     = "$Dl/$tag/$asset"
  $sumsUrl = "$Dl/$tag/SHA256SUMS"
  $manifestKey = "windows_$($arch.manifest)"

  # Destination dir (default: current dir), absolutised so the manifest's library
  # path works regardless of the caller's working directory at load time.
  $destdir = if ($Dir) { $Dir } else { (Get-Location).Path }
  New-Item -ItemType Directory -Force -Path $destdir | Out-Null
  $destdir = (Resolve-Path $destdir).Path

  Write-Info "Downloading $name $ver ($manifestKey)"
  Write-Info "  from $url"

  $tmp = New-Item -ItemType Directory -Path (Join-Path $env:TEMP ("arpeio-adbc-" + [guid]::NewGuid()))
  try {
    $dest = Join-Path $tmp $asset
    Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing -Headers @{ "User-Agent" = "arpeio-adbc-installer" }
    # Save SHA256SUMS into the bundle (not the temp dir) so it can be verified later
    # by an offline install (see -Offline).
    $sumsFile = Join-Path $destdir "SHA256SUMS"
    Test-Checksum $sumsUrl $asset $dest $sumsFile

    $libpath = Join-Path $destdir $asset
    Move-Item -Force $dest $libpath

    $manifestFile = Join-Path $destdir "$name.toml"
    Write-DriverManifest $name $ver $manifestKey $libpath $manifestFile

    Write-Info ""
    Write-Info "Downloaded:"
    Write-Info "  library:   $libpath"
    Write-Info "  manifest:  $manifestFile"
    if (Test-Path $sumsFile) { Write-Info "  checksums: $sumsFile" }
    Write-Info ""
    Write-Info "To load it by name, point the ADBC driver manager at this directory:"
    Write-Info "  setx ADBC_DRIVER_PATH `"$destdir`""
    Write-Info ""
    Write-Info "  This driver is licence-gated; supply a licence yourself: place your"
    Write-Info "  arpeio_adbc.lic next to the library, or set ARPEIO_ADBC_LICENCE_FILE /"
    Write-Info "  ARPEIO_ADBC_LICENCE at runtime."
    Write-Info ""
    Write-Info "For an air-gapped install, copy this directory (and install.ps1) to the"
    Write-Info "offline machine - same OS/arch - and run a managed install with no network:"
    Write-Info "  .\install.ps1 $name -Offline -Dir $destdir -License <your.lic>"
  } finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
  }
}

# Install a pre-downloaded bundle (see -DownloadOnly) with ZERO network access: a
# normal MANAGED install into the standard locations + ADBC manifest + licence.
# The bundle dir is -Dir (default: current dir) and must contain the driver DLL
# for THIS platform. SHA256SUMS and <driver>.toml are used if present.
function Install-DriverOffline {
  param([string]$name)
  if (-not $Registry.Contains($name)) { Fail "unknown driver '$name' (try -List)" }
  $arch = Get-PlatformArch
  $lib  = $Registry[$name].lib

  $srcdir = if ($Dir) { $Dir } else { (Get-Location).Path }
  if (-not (Test-Path $srcdir -PathType Container)) {
    Fail "bundle directory not found: $srcdir (create it on an online machine with -DownloadOnly)"
  }
  $srcdir = (Resolve-Path $srcdir).Path

  $asset = "$lib-win-$($arch.asset).dll"
  $srcasset = Join-Path $srcdir $asset
  if (-not (Test-Path $srcasset)) {
    Fail ("driver binary not found in the bundle: $srcasset`n" +
          "  download it on an online machine of the same OS/arch with:`n" +
          "    install.ps1 $name -DownloadOnly -Dir <dir>")
  }
  $manifestKey = "windows_$($arch.manifest)"

  # Resolve the version WITHOUT network. An explicit -Version wins; otherwise read
  # it back from the bundled manifest; error if neither is available. The default
  # "latest" cannot be resolved offline, so it means "use the bundled manifest".
  $bundleManifest = Join-Path $srcdir "$name.toml"
  if ($Version -ne "latest") {
    $ver = $Version -replace '^v', ''
  } elseif (Test-Path $bundleManifest) {
    $ver = Read-ManifestVersion $bundleManifest
    if (-not $ver) { Fail "cannot read the version from $bundleManifest - pass -Version X.Y.Z" }
  } else {
    Fail "cannot determine the version offline: no $bundleManifest in the bundle and no -Version (pass -Version X.Y.Z)"
  }

  if ($Prefix) { $libdir = Join-Path $Prefix $name }
  else         { $libdir = Get-DefaultLibDir $name $Scope }
  if ($Scope -eq "system") { $mandir = Get-SystemManifestDir } else { $mandir = Get-UserManifestDir }

  Write-Info "Installing $name $ver ($manifestKey) - offline from $srcdir"

  # Verify against the bundled SHA256SUMS. Because every release ships one, a
  # missing SHA256SUMS almost always means an incomplete bundle, so it is fatal
  # (as is a mismatch or a missing entry). -SkipChecksum installs unverified.
  $sumsFile = Join-Path $srcdir "SHA256SUMS"
  if ($SkipChecksum) {
    Write-Info "  warning: -SkipChecksum given - installing without checksum verification"
  } elseif (-not (Test-Path $sumsFile)) {
    Fail ("no SHA256SUMS in the bundle: $sumsFile`n" +
          "  the bundle looks incomplete - re-copy it from the -DownloadOnly output,`n" +
          "  or pass -SkipChecksum to install without verification")
  } else {
    Test-LocalChecksum $sumsFile $asset $srcasset
  }

  New-Item -ItemType Directory -Force -Path $libdir, $mandir | Out-Null
  $libpath = Join-Path $libdir $asset
  Copy-Item -Force $srcasset $libpath   # copy, not move: keep the bundle reusable

  # Licence: install it from whichever source was given (see Install-License).
  Install-License $libdir
  $licDest = Join-Path $libdir "arpeio_adbc.lic"

  $manifestFile = Join-Path $mandir "$name.toml"
  Write-DriverManifest $name $ver $manifestKey $libpath $manifestFile

  Write-Info ""
  Write-Info "Installed:"
  Write-Info "  library:  $libpath"
  Write-Info "  manifest: $manifestFile"
  if ($Scope -eq "system") {
    Add-MachineDriverPath $mandir
  }
  if (-not (Test-Path $licDest)) {
    Write-Info ""
    Write-Info "  ACTION REQUIRED: this driver needs a valid Arpeio licence to load."
    Write-Info "  Supply it with -License <file> or -LicenseContent <text>, set"
    Write-Info "  ARPEIO_ADBC_LICENCE_FILE / ARPEIO_ADBC_LICENCE, or place"
    Write-Info "  arpeio_adbc.lic in $libdir."
  }
  Write-Info ""
  Write-Info "Load it by name, e.g. in Python:"
  Write-Info "  import adbc_driver_manager.dbapi as dbapi"
  Write-Info "  dbapi.connect(driver=`"$name`", db_kwargs={...})"
}

# List drivers actually installed on this machine, scanning both the user and
# system locations (or just one if -Scope was given). The manifest is the source
# of truth; version + library path are read back out of it.
function Show-Installed {
  $scopes = if ($ScopeExplicit) { @($Scope) } else { @("user", "system") }
  $found = $false
  Write-Info "Installed Arpeio ADBC drivers:"
  Write-Info ""
  foreach ($name in $Registry.Keys) {
    foreach ($scope in $scopes) {
      $mdir = if ($scope -eq "system") { Get-SystemManifestDir } else { Get-UserManifestDir }
      $manifest = Join-Path $mdir "$name.toml"
      if (-not (Test-Path $manifest)) { continue }
      $found = $true
      $ver = Read-ManifestVersion $manifest; if (-not $ver) { $ver = "?" }
      $lp  = Read-ManifestLibPath $manifest
      $lic = if ($lp -and (Test-Path (Join-Path (Split-Path $lp -Parent) "arpeio_adbc.lic"))) { "yes" } else { "no" }
      Write-Info ("  {0,-12} {1,-22} {2,-9} {3,-6} licence:{4,-4} {5}" -f `
        $name, $Registry[$name].dbms, $ver, $scope, $lic, $lp)
    }
  }
  if (-not $found) {
    Write-Info "  (none installed)"
    Write-Info ""
    Write-Info "Install one with:  install.ps1 <driver> -License C:\path\to\your.lic"
  }
}

# Remove a driver from a single scope (default user; -Scope system for the
# machine install), matching how install resolves scope. Removes the library,
# the copied licence, the now-empty per-driver dir, and the manifest.
function Uninstall-Driver {
  param([string]$name)
  if (-not $Registry.Contains($name)) { Fail "unknown driver '$name' (try -List)" }
  if ($Scope -eq "system") { $mdir = Get-SystemManifestDir; $other = "-Scope user" }
  else                     { $mdir = Get-UserManifestDir;   $other = "-Scope system" }
  $manifest = Join-Path $mdir "$name.toml"
  if (-not (Test-Path $manifest)) { Fail "'$name' is not installed at the $Scope level (try ${other}?)" }

  Write-Info "Uninstalling $name ($Scope)"
  try {
    $libpath = Read-ManifestLibPath $manifest
    if ($libpath -and (Test-Path $libpath)) {
      $libdir = Split-Path $libpath -Parent
      Remove-Item -Force $libpath
      Write-Info "  removed library:  $libpath"
      $lic = Join-Path $libdir "arpeio_adbc.lic"
      if (Test-Path $lic) { Remove-Item -Force $lic; Write-Info "  removed licence:  $lic" }
      if ((Get-ChildItem -Force $libdir -ErrorAction SilentlyContinue | Measure-Object).Count -eq 0) {
        Remove-Item -Force $libdir; Write-Info "  removed dir:      $libdir"
      }
    } else {
      Write-Info "  (library from manifest not found on disk; removing manifest only)"
    }
    Remove-Item -Force $manifest
    Write-Info "  removed manifest: $manifest"
  } catch {
    Fail "could not remove $name (system install? re-run in an elevated shell): $_"
  }
  # We intentionally leave the machine ADBC_DRIVER_PATH env var (set by a -Scope
  # system install) in place; it is harmless if the dir is empty.
  Write-Info ""
  Write-Info "Uninstalled $name."
}

# Allow dot-sourcing to load the functions without running main (for tests).
if ($env:ARPEIO_ADBC_INSTALL_SOURCE -eq "1") { return }

# ---- main --------------------------------------------------------------------
if ($Help) { Show-Usage; return }
if ($Installed) { Show-Installed; return }
if ($Uninstall) {
  if (-not $Driver) { Fail "-Uninstall needs a driver name (see -Installed)" }
  Uninstall-Driver $Driver; return
}
if ($List) { Show-List; return }
if ($Versions) { Show-Version $Driver; return }
if ($DownloadOnly) {
  if (-not $Driver) { Fail "-DownloadOnly needs a driver name (see -List)" }
  Save-Driver $Driver; return
}
if ($Offline) {
  if (-not $Driver) { Fail "-Offline needs a driver name (see -List)" }
  Install-DriverOffline $Driver; return
}
if (-not $Driver) { Show-List; return }
Install-Driver $Driver
