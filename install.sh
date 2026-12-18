#!/bin/sh
# Arpeio ADBC driver installer (Linux / macOS).
#
#   curl -fsSL https://raw.githubusercontent.com/arpe-io/adbc-drivers/main/install.sh | sh -s -- <driver> [options]
#   curl -fsSL https://raw.githubusercontent.com/arpe-io/adbc-drivers/main/install.sh | sh -s -- --list
#
# Downloads a prebuilt, license-gated Arpeio ADBC driver from the public
# GitHub Releases of arpe-io/adbc-drivers, verifies its checksum, installs the
# shared library, and writes an ADBC driver manifest so the driver can be loaded
# by name (e.g. driver="arpemssql"). The binaries are free to download but require
# a valid Arpeio licence at runtime — see --license below.
#
# Dependencies: sh, curl (or wget), and sha256sum (Linux) or shasum (macOS).
set -eu

DIST_REPO="arpe-io/adbc-drivers"
API="https://api.github.com/repos/${DIST_REPO}/releases"
DL="https://github.com/${DIST_REPO}/releases/download"

# ---- registry (mirror of registry.json; kept small + dependency-free) --------
# driver_field <name> <field>  where field ∈ lib|display|dbms
driver_field() {
  case "$1" in
    arpemssql)  _lib=arpemssql_adbc_driver;  _display=ArpeMSSQL;  _dbms="Microsoft SQL Server" ;;
    arpepgsql) _lib=arpepgsql_adbc_driver; _display=ArpePGSQL; _dbms="PostgreSQL" ;;
    arpeoracle)  _lib=arpeoracle_adbc_driver;  _display=ArpeOracle;  _dbms="Oracle" ;;
    arpenz)      _lib=arpenz_adbc_driver;      _display=ArpeNetezza; _dbms="IBM Netezza" ;;
    arpeteradata) _lib=arpeteradata_adbc_driver; _display=ArpeTeradata; _dbms="Teradata" ;;
    arpedb2)     _lib=arpedb2_adbc_driver;     _display=ArpeDb2;     _dbms="IBM Db2" ;;
    arpeinformix) _lib=arpeinformix_adbc_driver; _display=ArpeInformix; _dbms="IBM Informix" ;;
    *) return 1 ;;
  esac
  case "$2" in
    lib) printf '%s\n' "$_lib" ;;
    display) printf '%s\n' "$_display" ;;
    dbms) printf '%s\n' "$_dbms" ;;
  esac
}
ALL_DRIVERS="arpemssql arpepgsql arpeoracle arpenz arpeteradata arpedb2 arpeinformix"

# ---- helpers -----------------------------------------------------------------
info() { printf '%s\n' "$*" >&2; }
err()  { printf 'error: %s\n' "$*" >&2; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

# GitHub API call. If GITHUB_TOKEN (or GH_TOKEN) is set it is sent along, which
# lifts GitHub's limit of 60 unauthenticated requests per hour per IP address —
# the limit shared CI runners run into. The token goes to the API only: binary
# downloads (download, below) never carry it.
fetch() { # url -> stdout
  _token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
  if have curl; then
    if [ -n "$_token" ]; then curl -fsSL -H "Authorization: Bearer $_token" "$1"
    else curl -fsSL "$1"; fi
  else
    if [ -n "$_token" ]; then wget -qO- --header="Authorization: Bearer $_token" "$1"
    else wget -qO- "$1"; fi
  fi
}
download() { # url dest
  if have curl; then curl -fSL --retry 3 -o "$2" "$1"; else wget -q -O "$2" "$1"; fi
}
sha256_of() {
  if have sha256sum; then sha256sum "$1" | awk '{print $1}';
  elif have shasum; then shasum -a 256 "$1" | awk '{print $1}';
  else err "need sha256sum or shasum to verify the download"; fi
}

# Compare a local file against its entry in a local SHA256SUMS file. A missing
# entry for the asset — or a mismatch — is fatal. The caller decides what to do
# when the SHA256SUMS file (or a sha tool) is absent.
verify_local_checksum() { # <sums_file> <asset> <asset_path>
  _sums=$1; _asset=$2; _path=$3
  _want=$(grep " $_asset\$" "$_sums" | awk '{print $1}' | head -n1)
  [ -n "$_want" ] || err "SHA256SUMS has no entry for $_asset"
  _got=$(sha256_of "$_path")
  [ "$_want" = "$_got" ] || err "checksum mismatch for $_asset (expected $_want, got $_got)"
  info "  checksum OK"
}

# Verify <asset_path> against the release SHA256SUMS, which is saved to
# <sums_dest>. Every release ships a SHA256SUMS, so one that cannot be downloaded
# is fatal, like a mismatch or a SHA256SUMS with no entry for the asset: an
# unverified binary is never installed silently. --skip-checksum turns the whole
# check off.
verify_checksum() { # <sums_url> <asset> <asset_path> <sums_dest>
  _sums_url=$1; _asset=$2; _path=$3; _sums_dest=$4
  if [ "$SKIP_CHECKSUM" = 1 ]; then
    info "  warning: --skip-checksum given — continuing without checksum verification"
    return 0
  fi
  download "$_sums_url" "$_sums_dest" 2>/dev/null \
    || err "could not download the release SHA256SUMS, so the download cannot be verified
  ($_sums_url)
  re-run the command, or pass --skip-checksum to continue without verification"
  verify_local_checksum "$_sums_dest" "$_asset" "$_path"
}

# Detect OS + the two arch spellings we need:
#   ASSET_ARCH  (x64)         — used in the release asset filename
#   MANIFEST_KEY (linux_amd64…) — the ADBC driver-manager platform tuple
detect_platform() {
  _os=$(uname -s); _machine=$(uname -m)
  case "$_os" in
    Linux)  OS_ASSET=linux; OS_MANIFEST=linux; LIB_PREFIX=lib; LIB_EXT=so ;;
    # macOS is not published yet. The macOS plumbing below (dylib, manifest dirs)
    # is kept intact so this is a one-line re-enable once binaries are ready:
    #   Darwin) OS_ASSET=macos; OS_MANIFEST=macos; LIB_PREFIX=lib; LIB_EXT=dylib ;;
    Darwin) err "macOS is not supported yet (Linux and Windows only for now)" ;;
    *) err "unsupported OS '$_os' (use install.ps1 on Windows)" ;;
  esac
  case "$_machine" in
    x86_64|amd64) ASSET_ARCH=x64;   MANIFEST_ARCH=amd64 ;;
    # arm64 is not published yet: releases carry x64 binaries only. Re-enable
    # with this line once arm64 binaries are ready:
    #   arm64|aarch64) ASSET_ARCH=arm64; MANIFEST_ARCH=arm64 ;;
    arm64|aarch64) err "arm64 is not supported yet (x64 only for now)" ;;
    *) err "unsupported architecture '$_machine'" ;;
  esac
  MANIFEST_KEY="${OS_MANIFEST}_${MANIFEST_ARCH}"
}

# Load the tag of EVERY release of the dist repo into RELEASE_TAGS, one per
# line, once per run. The API serves at most 100 releases per page and all the
# drivers share the one listing, so every page is read: stopping at the first
# would hide the drivers whose latest release sits further down. A page that
# cannot be fetched is fatal — a partial listing would silently report the wrong
# "latest". Call this from the main shell before resolve_versions/resolve_latest
# so the error stops the run (those two are used inside pipelines and $(...)).
RELEASE_TAGS=""
RELEASE_TAGS_LOADED=0
RELEASE_PAGE_SIZE=100
RELEASE_MAX_PAGES=50
load_release_tags() {
  [ "$RELEASE_TAGS_LOADED" = 1 ] && return 0
  RELEASE_TAGS=""
  _p=1
  while :; do
    [ "$_p" -le "$RELEASE_MAX_PAGES" ] \
      || err "the GitHub API release listing of ${DIST_REPO} does not end after ${RELEASE_MAX_PAGES} pages — giving up"
    _page=$(fetch "${API}?per_page=${RELEASE_PAGE_SIZE}&page=${_p}") \
      || err "could not list the releases of ${DIST_REPO} from the GitHub API
  (no network access, or GitHub's limit of 60 unauthenticated requests per hour
  per IP address was reached). Retry later, set GITHUB_TOKEN to a GitHub token to
  lift that limit, or install a specific version, which needs no API call:
    install.sh <driver> --version <X.Y.Z>"
    _tags=$(printf '%s\n' "$_page" | grep '"tag_name":' \
      | sed -E 's/.*"tag_name": *"([^"]+)".*/\1/' || true)
    _n=0
    if [ -n "$_tags" ]; then
      # Pages are joined with an explicit newline: $(...) strips the trailing one.
      RELEASE_TAGS="${RELEASE_TAGS}${_tags}
"
      _n=$(printf '%s\n' "$_tags" | grep -c .)
    fi
    [ "$_n" -ge "$RELEASE_PAGE_SIZE" ] || break   # a short page is the last one
    _p=$((_p + 1))
  done
  RELEASE_TAGS_LOADED=1
}

# All published STABLE versions for a driver, highest version first (empty if
# none), one per line, without the "<name>-v" tag prefix. The versions are
# sorted here, number by number: the order GitHub lists releases in is not the
# order they were published in (it can put 0.4.9 ahead of 0.4.10).
# Prereleases — any version carrying a hyphen, e.g. 0.5.19-rc1 — are skipped;
# install one explicitly with `--version 0.5.19-rc1`.
resolve_versions() {
  load_release_tags
  printf '%s' "$RELEASE_TAGS" \
    | grep "^$1-v" \
    | while IFS= read -r _t; do
        case "${_t#"$1"-v}" in
          *-*) : ;;                    # prerelease version — skip
          *) printf '%s\n' "${_t#"$1"-v}" ;;
        esac
      done \
    | sort -t . -k 1,1nr -k 2,2nr -k 3,3nr -k 4,4nr
}

# Latest published STABLE tag for a driver, e.g. "arpemssql-v0.5.19" (empty if
# none) — the newest version from resolve_versions, with the tag prefix restored.
resolve_latest() {
  resolve_versions "$1" | head -n1 | while IFS= read -r _v; do printf '%s\n' "$1-v$_v"; done
}

usage() {
  cat >&2 <<EOF
Arpeio ADBC driver installer

Usage:
  install.sh <driver> [--version <X.Y.Z|latest>] [--user|--system]
             [--license <path> | --license-content <text>] [--prefix <dir>]
             [--skip-checksum]
  install.sh <driver> --download-only [--version <X.Y.Z|latest>] [--dir <path>]
             [--skip-checksum]
  install.sh <driver> --offline [--dir <path>] [--version <X.Y.Z>] [--user|--system]
             [--license <path> | --license-content <text>] [--prefix <dir>]
             [--skip-checksum]
  install.sh --installed [--user|--system]
  install.sh --uninstall <driver> [--user|--system]
  install.sh --list
  install.sh --versions [<driver>]
  install.sh --help

Drivers: ${ALL_DRIVERS}

Options:
  --version          Driver version to install (default: latest).
  --user             Install for the current user (default): lib under
                     ~/.local/lib/arpeio-adbc, manifest in the user ADBC dir.
  --system           Install system-wide (/opt/arpeio-adbc + system ADBC dir;
                     needs write permission — run with sudo).
  --license          Path to your Arpeio licence (.lic); copied next to the
                     driver as arpeio_adbc.lic.
  --license-content  The licence text itself; written verbatim to arpeio_adbc.lic
                     (handy for CI — note it is visible in the process list).
  --prefix           Override the library install directory.
  --download-only    Just download the driver binary + a ready-to-use manifest and
                     the release SHA256SUMS into a plain directory (see --dir); no
                     licence is copied, no system dir is touched. Point
                     ADBC_DRIVER_PATH at the dir and supply the licence yourself, or
                     move the dir to an offline machine and finish with --offline.
  --offline          Install a bundle previously fetched with --download-only, with
                     no network access: a normal managed install (standard locations
                     + ADBC manifest + licence) from the bundle in --dir. The version
                     is read from the bundled manifest unless --version is given.
  --dir              Bundle directory: destination for --download-only, source for
                     --offline (default: current dir).
  --skip-checksum    Continue without checksum verification. By default the
                     download (or, with --offline, the bundle) is verified against
                     the release SHA256SUMS, and a SHA256SUMS that is missing or
                     cannot be downloaded stops the command.
  --installed        List the drivers installed on this machine (both scopes by
                     default; narrow with --user/--system).
  --uninstall        Remove a driver: its library, copied licence, and manifest.
                     Acts on the user scope by default; --system for a machine one.
  --list             List the available drivers and their latest published versions,
                     with the installed version of each and how to update it.
  --versions         List every published version of each driver (or one driver,
                     if named), newest first.

Licence sources are tried in this order: --license, --license-content,
\$ARPEIO_ADBC_LICENCE_FILE (a path), \$ARPEIO_ADBC_LICENCE (the content). The
downloaded binary is licence-gated: it needs a valid Arpeio licence at runtime.
There is no trial build.

Finding the latest version reads the public GitHub API. If \$GITHUB_TOKEN (or
\$GH_TOKEN) is set, it is sent with that call only, which lifts GitHub's limit
of 60 unauthenticated requests per hour per IP address (useful in CI).
EOF
}

# ---- manifest + install locations --------------------------------------------
# Where a driver's library goes for a scope when --prefix is not given.
default_libdir() { # <name> <scope>
  if [ "$2" = system ]; then printf '%s\n' "/opt/arpeio-adbc/$1"
  else printf '%s\n' "$HOME/.local/lib/arpeio-adbc/$1"; fi
}
user_manifest_dir() {
  # macOS branch parked until macOS binaries ship (see detect_platform):
  #   if [ "$OS_MANIFEST" = macos ]; then
  #     printf '%s\n' "$HOME/Library/Application Support/ADBC/Drivers"
  #   else
  printf '%s\n' "${XDG_CONFIG_HOME:-$HOME/.config}/adbc/drivers"
  #   fi
}
system_manifest_dir() {
  # macOS branch parked until macOS binaries ship (see detect_platform):
  #   if [ "$OS_MANIFEST" = macos ]; then
  #     printf '%s\n' "/Library/Application Support/ADBC/Drivers"
  #   else
  printf '%s\n' "/etc/adbc/drivers"
  #   fi
}

write_manifest() { # <path> <name> <version> <libpath>
  _mpath=$1; _name=$2; _ver=$3; _libpath=$4
  cat > "$_mpath" <<EOF
# Generated by the Arpeio ADBC installer — do not edit by hand.
manifest_version = 1
name = "$(driver_field "$_name" display) ADBC Driver"
version = "${_ver}"
publisher = "Arpeio"

[ADBC]
version = "1.1.0"

[Driver]
entrypoint = "AdbcDriverInit"

[Driver.shared]
${MANIFEST_KEY} = "${_libpath}"
EOF
}

# Read fields back out of an installed manifest (source of truth for uninstall).
manifest_version_of() { # <manifest> -> driver version (first `version = ` line)
  grep -E '^version = ' "$1" | sed -E 's/^version = "([^"]+)".*/\1/' | head -n1
}
manifest_libpath_of() { # <manifest> -> the shared library path
  awk -F' = ' '/^\[Driver\.shared\]/{f=1;next} f && / = /{gsub(/"/,"",$2);print $2;exit}' "$1"
}

# Resolve the licence from the first source that is set and write it next to the
# driver as arpeio_adbc.lic. Precedence:
#   --license <file> > --license-content <text> > $ARPEIO_ADBC_LICENCE_FILE
#   (file) > $ARPEIO_ADBC_LICENCE (content). Returns 1 if no source was given.
install_license() { # <libdir>
  _dest="$1/arpeio_adbc.lic"
  if [ -n "${LICENSE:-}" ]; then
    [ -z "${LICENSE_CONTENT:-}" ] || err "pass only one of --license / --license-content"
    [ -f "$LICENSE" ] || err "licence file not found: $LICENSE"
    cp "$LICENSE" "$_dest"; info "  licence installed from --license: $_dest"
  elif [ -n "${LICENSE_CONTENT:-}" ]; then
    printf '%s\n' "$LICENSE_CONTENT" > "$_dest"; info "  licence installed from --license-content: $_dest"
  elif [ -n "${ARPEIO_ADBC_LICENCE_FILE:-}" ]; then
    [ -f "$ARPEIO_ADBC_LICENCE_FILE" ] || err "licence file not found: $ARPEIO_ADBC_LICENCE_FILE"
    cp "$ARPEIO_ADBC_LICENCE_FILE" "$_dest"; info "  licence installed from ARPEIO_ADBC_LICENCE_FILE: $_dest"
  elif [ -n "${ARPEIO_ADBC_LICENCE:-}" ]; then
    printf '%s\n' "$ARPEIO_ADBC_LICENCE" > "$_dest"; info "  licence installed from ARPEIO_ADBC_LICENCE: $_dest"
  else
    return 1
  fi
}

# The higher of two versions, compared number by number.
version_max() { # <a> <b>
  printf '%s\n%s\n' "$1" "$2" | sort -t . -k 1,1nr -k 2,2nr -k 3,3nr -k 4,4nr | head -n1
}

# The install.sh arguments that re-install <name> exactly where it is installed
# now: same scope, and the same --prefix if it was installed with one. Installing
# over the same directory is what keeps the licence file in place.
update_args() { # <name> <scope> <libpath>
  _ua=$1
  if [ "$2" = system ]; then _ua="$_ua --system"; fi
  _ld=$(dirname "$3")
  if [ "$_ld" != "$(default_libdir "$1" "$2")" ] && [ "$(basename "$_ld")" = "$1" ]; then
    _pf=$(dirname "$_ld")
    case "$_pf" in
      *[[:space:]]*) _ua="$_ua --prefix \"$_pf\"" ;;   # quoted so it can be pasted
      *) _ua="$_ua --prefix $_pf" ;;
    esac
  fi
  printf '%s\n' "$_ua"
}

# ---- commands ----------------------------------------------------------------
# List the available drivers with their latest published version and, for the
# ones installed on this machine, the installed version and whether it is
# behind — followed by the command that updates each outdated one.
do_list() {
  detect_platform
  load_release_tags
  info "Available Arpeio ADBC drivers (dist: ${DIST_REPO}):"
  info ""
  _updates=""
  for d in $ALL_DRIVERS; do
    _tag=$(resolve_latest "$d" || true)
    if [ -n "${_tag:-}" ]; then _ver="${_tag#"$d"-v}"; else _ver="(not published yet)"; fi
    _note=""
    for _scope in user system; do
      if [ "$_scope" = user ]; then _mdir=$(user_manifest_dir); else _mdir=$(system_manifest_dir); fi
      _m="$_mdir/$d.toml"
      [ -f "$_m" ] || continue
      _iv=$(manifest_version_of "$_m")
      [ -n "$_iv" ] || continue
      _state=""
      if [ -n "${_tag:-}" ]; then
        if [ "$_iv" = "$_ver" ]; then
          _state=" (up to date)"
        elif [ "$(version_max "$_iv" "$_ver")" = "$_ver" ]; then
          _state=" (update available)"
          _updates="${_updates}  install.sh $(update_args "$d" "$_scope" "$(manifest_libpath_of "$_m")")
"
        fi
      fi
      _note="${_note}   installed ${_iv}, ${_scope}${_state}"
    done
    printf '  %-12s %-22s %-8s%s\n' "$d" "$(driver_field "$d" dbms)" "$_ver" "$_note" >&2
  done
  info ""
  if [ -n "$_updates" ]; then
    info "Update with (your licence file stays in place):"
    printf '%s' "$_updates" >&2
    info ""
  fi
  info "Install:  install.sh <driver> --license <your.lic>"
}

# List every published stable version of each driver (or just one, if a driver
# name is given), newest-first.
do_versions() {
  if [ -n "${DRIVER:-}" ]; then
    driver_field "$DRIVER" lib >/dev/null 2>&1 || err "unknown driver '$DRIVER' (see --list)"
    _drivers=$DRIVER
  else
    _drivers=$ALL_DRIVERS
  fi
  load_release_tags
  info "Published Arpeio ADBC driver versions (dist: ${DIST_REPO}):"
  info ""
  for d in $_drivers; do
    _joined=""
    for _v in $(resolve_versions "$d"); do _joined="${_joined:+$_joined, }$_v"; done
    [ -n "$_joined" ] || _joined="(not published yet)"
    printf '  %-12s %-22s %s\n' "$d" "$(driver_field "$d" dbms)" "$_joined" >&2
  done
  info ""
  info "Install a specific one:  install.sh <driver> --version <X.Y.Z>"
}

do_install() {
  name=$1
  driver_field "$name" lib >/dev/null 2>&1 || err "unknown driver '$name' (see --list)"
  detect_platform

  # Resolve version -> tag.
  if [ "$VERSION" = latest ]; then
    load_release_tags
    tag=$(resolve_latest "$name" || true)
    [ -n "${tag:-}" ] || err "no published release for '$name' yet"
  else
    tag="${name}-v${VERSION#v}"
  fi
  ver="${tag#"$name"-v}"

  lib=$(driver_field "$name" lib)
  asset="${LIB_PREFIX}${lib}-${OS_ASSET}-${ASSET_ARCH}.${LIB_EXT}"
  url="${DL}/${tag}/${asset}"
  sums_url="${DL}/${tag}/SHA256SUMS"

  # Install locations.
  if [ -n "${PREFIX:-}" ]; then libdir="$PREFIX/$name"
  else libdir=$(default_libdir "$name" "$SCOPE"); fi
  if [ "$SCOPE" = system ]; then mandir=$(system_manifest_dir); else mandir=$(user_manifest_dir); fi

  info "Installing ${name} ${ver} (${MANIFEST_KEY})"
  info "  from ${url}"

  tmp=$(mktemp -d "${TMPDIR:-/tmp}/arpeio-adbc.XXXXXX")
  trap 'rm -rf "$tmp"' EXIT INT TERM
  download "$url" "$tmp/$asset" || err "download failed (is ${name} ${ver} published for ${OS_ASSET}-${ASSET_ARCH}?)"
  verify_checksum "$sums_url" "$asset" "$tmp/$asset" "$tmp/SHA256SUMS"

  mkdir -p "$libdir" "$mandir" || err "cannot create install dirs (try --user, or sudo for --system)"
  libpath="$libdir/$asset"
  mv "$tmp/$asset" "$libpath"
  chmod 0755 "$libpath"

  # Licence: install it from whichever source was given (see install_license).
  install_license "$libdir" || true

  manifest="$mandir/$name.toml"
  write_manifest "$manifest" "$name" "$ver" "$libpath"

  info ""
  info "Installed:"
  info "  library:  $libpath"
  info "  manifest: $manifest"
  # macOS check parked until macOS binaries ship (was: && [ "$OS_MANIFEST" != macos ]):
  if [ "$SCOPE" != system ]; then
    info "  (user manifest dir; if your ADBC client doesn't find it, set"
    info "   ADBC_DRIVER_PATH=$mandir)"
  fi
  if [ ! -f "$libdir/arpeio_adbc.lic" ]; then
    info ""
    info "  ACTION REQUIRED: this driver needs a valid Arpeio licence to load. Supply"
    info "  it with --license <file> or --license-content <text>, set"
    info "  ARPEIO_ADBC_LICENCE_FILE / ARPEIO_ADBC_LICENCE, or place arpeio_adbc.lic"
    info "  in $libdir."
  fi
  info ""
  info "Load it by name, e.g. in Python:"
  info "  import adbc_driver_manager.dbapi as dbapi"
  info "  dbapi.connect(driver=\"$name\", db_kwargs={...})"
}

# Download the driver binary (and a ready-to-use manifest) into a plain directory,
# without performing a managed install: no licence is copied, no system directory
# is touched, and no env var is set. Destination is --dir (default: current dir).
# The user wires it up themselves (point ADBC_DRIVER_PATH at the dir) and supplies
# the licence on their own.
do_download() {
  name=$1
  driver_field "$name" lib >/dev/null 2>&1 || err "unknown driver '$name' (see --list)"
  detect_platform

  # Resolve version -> tag (same as do_install).
  if [ "$VERSION" = latest ]; then
    load_release_tags
    tag=$(resolve_latest "$name" || true)
    [ -n "${tag:-}" ] || err "no published release for '$name' yet"
  else
    tag="${name}-v${VERSION#v}"
  fi
  ver="${tag#"$name"-v}"

  lib=$(driver_field "$name" lib)
  asset="${LIB_PREFIX}${lib}-${OS_ASSET}-${ASSET_ARCH}.${LIB_EXT}"
  url="${DL}/${tag}/${asset}"
  sums_url="${DL}/${tag}/SHA256SUMS"

  # Destination dir (default: current dir), absolutised so the manifest's library
  # path works regardless of the caller's working directory at load time.
  destdir="${DIR:-.}"
  mkdir -p "$destdir" || err "cannot create directory: $destdir"
  destdir=$(cd "$destdir" && pwd)

  info "Downloading ${name} ${ver} (${MANIFEST_KEY})"
  info "  from ${url}"

  tmp=$(mktemp -d "${TMPDIR:-/tmp}/arpeio-adbc.XXXXXX")
  trap 'rm -rf "$tmp"' EXIT INT TERM
  download "$url" "$tmp/$asset" || err "download failed (is ${name} ${ver} published for ${OS_ASSET}-${ASSET_ARCH}?)"
  # Save SHA256SUMS into the bundle (not the temp dir) so it can be verified later
  # by an offline install (see --offline).
  verify_checksum "$sums_url" "$asset" "$tmp/$asset" "$destdir/SHA256SUMS"

  libpath="$destdir/$asset"
  mv "$tmp/$asset" "$libpath"
  chmod 0755 "$libpath"

  manifest="$destdir/$name.toml"
  write_manifest "$manifest" "$name" "$ver" "$libpath"

  info ""
  info "Downloaded:"
  info "  library:   $libpath"
  info "  manifest:  $manifest"
  if [ -f "$destdir/SHA256SUMS" ]; then info "  checksums: $destdir/SHA256SUMS"; fi
  info ""
  info "To load it by name, point the ADBC driver manager at this directory:"
  info "  export ADBC_DRIVER_PATH=$destdir"
  info ""
  info "  This driver is licence-gated; supply a licence yourself: place your"
  info "  arpeio_adbc.lic next to the library, or set ARPEIO_ADBC_LICENCE_FILE /"
  info "  ARPEIO_ADBC_LICENCE at runtime."
  info ""
  info "For an air-gapped install, copy this directory (and install.sh) to the"
  info "offline machine — same OS/arch — and run a managed install with no network:"
  info "  sh install.sh ${name} --offline --dir ${destdir} --license <your.lic>"
}

# Install a pre-downloaded bundle (see --download-only) with ZERO network access:
# a normal MANAGED install into the standard locations + ADBC manifest + licence.
# The bundle dir is --dir (default: current dir) and must contain the driver
# binary for THIS platform. SHA256SUMS and <driver>.toml are used if present.
do_offline() {
  name=$1
  driver_field "$name" lib >/dev/null 2>&1 || err "unknown driver '$name' (see --list)"
  detect_platform

  srcdir="${DIR:-.}"
  [ -d "$srcdir" ] || err "bundle directory not found: $srcdir (create it on an online machine with --download-only)"
  srcdir=$(cd "$srcdir" && pwd)

  lib=$(driver_field "$name" lib)
  asset="${LIB_PREFIX}${lib}-${OS_ASSET}-${ASSET_ARCH}.${LIB_EXT}"
  srcasset="$srcdir/$asset"
  [ -f "$srcasset" ] || err "driver binary not found in the bundle: $srcasset
  download it on an online machine of the same OS/arch with:
    install.sh ${name} --download-only --dir <dir>"

  # Resolve the version WITHOUT network. An explicit --version wins; otherwise read
  # it back from the bundled manifest; error if neither is available. The sentinel
  # "latest" cannot be resolved offline, so it means "use the bundled manifest".
  bundle_manifest="$srcdir/$name.toml"
  if [ "$VERSION" != latest ]; then
    ver="${VERSION#v}"
  elif [ -f "$bundle_manifest" ]; then
    ver=$(manifest_version_of "$bundle_manifest")
    [ -n "$ver" ] || err "cannot read the version from $bundle_manifest — pass --version X.Y.Z"
  else
    err "cannot determine the version offline: no $bundle_manifest in the bundle and no --version (pass --version X.Y.Z)"
  fi

  # Install locations (identical to do_install).
  if [ -n "${PREFIX:-}" ]; then libdir="$PREFIX/$name"
  else libdir=$(default_libdir "$name" "$SCOPE"); fi
  if [ "$SCOPE" = system ]; then mandir=$(system_manifest_dir); else mandir=$(user_manifest_dir); fi

  info "Installing ${name} ${ver} (${MANIFEST_KEY}) — offline from ${srcdir}"

  # Verify against the bundled SHA256SUMS. Because every release ships one, a
  # missing SHA256SUMS almost always means an incomplete bundle, so it is fatal
  # (as is a mismatch or a missing entry). --skip-checksum installs unverified.
  if [ "$SKIP_CHECKSUM" = 1 ]; then
    info "  warning: --skip-checksum given — installing without checksum verification"
  elif [ ! -f "$srcdir/SHA256SUMS" ]; then
    err "no SHA256SUMS in the bundle: $srcdir/SHA256SUMS
  the bundle looks incomplete — re-copy it from the --download-only output,
  or pass --skip-checksum to install without verification"
  elif have sha256sum || have shasum; then
    verify_local_checksum "$srcdir/SHA256SUMS" "$asset" "$srcasset"
  else
    err "need sha256sum or shasum to verify the bundle (or pass --skip-checksum to install without verification)"
  fi

  mkdir -p "$libdir" "$mandir" || err "cannot create install dirs (try --user, or sudo for --system)"
  libpath="$libdir/$asset"
  cp "$srcasset" "$libpath"   # copy, not move: keep the bundle reusable
  chmod 0755 "$libpath"

  # Licence: install it from whichever source was given (see install_license).
  install_license "$libdir" || true

  manifest="$mandir/$name.toml"
  write_manifest "$manifest" "$name" "$ver" "$libpath"   # fresh absolute path for THIS host

  info ""
  info "Installed:"
  info "  library:  $libpath"
  info "  manifest: $manifest"
  # macOS check parked until macOS binaries ship (was: && [ "$OS_MANIFEST" != macos ]):
  if [ "$SCOPE" != system ]; then
    info "  (user manifest dir; if your ADBC client doesn't find it, set"
    info "   ADBC_DRIVER_PATH=$mandir)"
  fi
  if [ ! -f "$libdir/arpeio_adbc.lic" ]; then
    info ""
    info "  ACTION REQUIRED: this driver needs a valid Arpeio licence to load. Supply"
    info "  it with --license <file> or --license-content <text>, set"
    info "  ARPEIO_ADBC_LICENCE_FILE / ARPEIO_ADBC_LICENCE, or place arpeio_adbc.lic"
    info "  in $libdir."
  fi
  info ""
  info "Load it by name, e.g. in Python:"
  info "  import adbc_driver_manager.dbapi as dbapi"
  info "  dbapi.connect(driver=\"$name\", db_kwargs={...})"
}

# List drivers actually installed on this machine, scanning both the user and
# system locations (or just one if --user/--system was given). The manifest is
# the source of truth; version + library path are read back out of it.
do_installed() {
  detect_platform
  if [ "$SCOPE_SET" = 1 ]; then _scopes=$SCOPE; else _scopes="user system"; fi
  _found=0
  info "Installed Arpeio ADBC drivers:"
  info ""
  for d in $ALL_DRIVERS; do
    for _scope in $_scopes; do
      if [ "$_scope" = user ]; then _mdir=$(user_manifest_dir); else _mdir=$(system_manifest_dir); fi
      _m="$_mdir/$d.toml"
      [ -f "$_m" ] || continue
      _found=1
      _ver=$(manifest_version_of "$_m"); [ -n "$_ver" ] || _ver="?"
      _lp=$(manifest_libpath_of "$_m")
      if [ -n "$_lp" ] && [ -f "$(dirname "$_lp")/arpeio_adbc.lic" ]; then _lic=yes; else _lic=no; fi
      printf '  %-12s %-22s %-9s %-6s licence:%-4s %s\n' \
        "$d" "$(driver_field "$d" dbms)" "$_ver" "$_scope" "$_lic" "$_lp" >&2
    done
  done
  if [ "$_found" = 0 ]; then
    info "  (none installed)"
    info ""
    info "Install one with:  install.sh <driver> --license <your.lic>"
  fi
}

# Remove a driver from a single scope (default user; --system for the machine
# install), matching how install resolves scope. Removes the library, the copied
# licence, the now-empty per-driver dir, and the manifest.
do_uninstall() {
  name=$1
  driver_field "$name" lib >/dev/null 2>&1 || err "unknown driver '$name' (see --list)"
  detect_platform
  if [ "$SCOPE" = system ]; then mandir=$(system_manifest_dir); _other="--user"; else mandir=$(user_manifest_dir); _other="--system"; fi
  manifest="$mandir/$name.toml"
  [ -f "$manifest" ] || err "'$name' is not installed at the $SCOPE level (try $_other?)"

  info "Uninstalling ${name} (${SCOPE})"
  libpath=$(manifest_libpath_of "$manifest")
  if [ -n "$libpath" ] && [ -e "$libpath" ]; then
    libdir=$(dirname "$libpath")
    rm -f "$libpath" || err "cannot remove $libpath (system install? re-run with sudo)"
    info "  removed library:  $libpath"
    if [ -f "$libdir/arpeio_adbc.lic" ]; then
      rm -f "$libdir/arpeio_adbc.lic" && info "  removed licence:  $libdir/arpeio_adbc.lic"
    fi
    if rmdir "$libdir" 2>/dev/null; then info "  removed dir:      $libdir"; fi
  else
    info "  (library from manifest not found on disk; removing manifest only)"
  fi
  rm -f "$manifest" || err "cannot remove $manifest (system install? re-run with sudo)"
  info "  removed manifest: $manifest"
  info ""
  info "Uninstalled ${name}."
}

# Allow `. install.sh` to load the functions without running main (for tests).
if [ "${ARPEIO_ADBC_INSTALL_SOURCE:-}" = 1 ]; then return 0 2>/dev/null || exit 0; fi

# ---- arg parsing -------------------------------------------------------------
DRIVER=""
VERSION="latest"
SCOPE="user"
SCOPE_SET=0
LICENSE=""
LICENSE_CONTENT=""
PREFIX=""
DIR=""
SKIP_CHECKSUM=0
ACTION=install

while [ $# -gt 0 ]; do
  case "$1" in
    --list) ACTION=list ;;
    --versions) ACTION=versions ;;
    --installed) ACTION=installed ;;
    --uninstall) ACTION=uninstall ;;
    --download-only) ACTION=download ;;
    --offline) ACTION=offline ;;
    --skip-checksum) SKIP_CHECKSUM=1 ;;
    --dir) shift; DIR="${1:?--dir needs a path}" ;;
    --dir=*) DIR="${1#*=}" ;;
    --help|-h) usage; exit 0 ;;
    --version) shift; VERSION="${1:?--version needs a value}" ;;
    --version=*) VERSION="${1#*=}" ;;
    --user) SCOPE="user"; SCOPE_SET=1 ;;
    --system) SCOPE="system"; SCOPE_SET=1 ;;
    --license) shift; LICENSE="${1:?--license needs a path}" ;;
    --license=*) LICENSE="${1#*=}" ;;
    --license-content) shift; LICENSE_CONTENT="${1:?--license-content needs a value}" ;;
    --license-content=*) LICENSE_CONTENT="${1#*=}" ;;
    --prefix) shift; PREFIX="${1:?--prefix needs a dir}" ;;
    --prefix=*) PREFIX="${1#*=}" ;;
    -*) err "unknown option '$1' (see --help)" ;;
    *) [ -z "$DRIVER" ] || err "unexpected argument '$1'"; DRIVER="$1" ;;
  esac
  shift
done

case "$ACTION" in
  list)      have curl || have wget || err "need curl or wget"; do_list ;;
  versions)  have curl || have wget || err "need curl or wget"; do_versions ;;
  installed) do_installed ;;
  uninstall) [ -n "$DRIVER" ] || err "--uninstall needs a driver name (see --installed)"
             do_uninstall "$DRIVER" ;;
  install)   have curl || have wget || err "need curl or wget"
             [ -n "$DRIVER" ] || { usage; exit 2; }
             do_install "$DRIVER" ;;
  download)  have curl || have wget || err "need curl or wget"
             [ -n "$DRIVER" ] || err "--download-only needs a driver name (see --list)"
             do_download "$DRIVER" ;;
  offline)   [ -n "$DRIVER" ] || err "--offline needs a driver name (see --list)"
             do_offline "$DRIVER" ;;
esac
