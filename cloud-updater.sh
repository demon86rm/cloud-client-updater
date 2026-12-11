#!/usr/bin/env bash
#
# Install/update OpenShift & cloud CLIs (oc ocm tkn kn helm rosa aws az)
# on Linux and macOS. On Windows use cloud-updater.ps1.
#
# Originally by Marco Placidi <mplacidi@redhat.com>, 2022/05/05
#
# Compatible with bash 3.2 (stock macOS): no associative arrays, no mapfile.
# Errors are handled per client, so "set -e" is deliberately not used.

set -uo pipefail

ALL_CLIENTS=(oc ocm tkn kn helm rosa aws az)
MIRROR="https://mirror.openshift.com/pub/openshift-v4/clients"

CLIENTS=()
DEST_OVERRIDE=""
DRY_RUN=0
FORCE=0
ASSUME_YES=0
NO_SUDO=0
LOG=0
LIST=0
RESULTS=""
BREW=""
BREW_DECLINED=0
SUDO=()

# ---------------------------------------------------------------- helpers

log()  { printf '%s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1; }
is_tty() { [[ -t 0 && -t 1 ]]; }
if is_tty; then CURL_Q=(-fS --progress-bar); else CURL_Q=(-fsS); fi

sha256_of() {
  if need sha256sum; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

record() { RESULTS="${RESULTS}$1|$2"$'\n'; }

usage() {
  cat <<'EOF'
Usage: cloud-updater.sh [options]

Installs or updates OpenShift/cloud CLIs. No prompts when not run from a terminal.

Options:
  -c, --client LIST  Client(s): oc ocm tkn kn helm rosa aws az all.
                     Comma-separated or repeated. Default: all
      --dest DIR     Install directory (default: where the client already is,
                     else ~/.local/bin if in PATH, else /usr/local/bin)
      --dry-run      Show what would be done, change nothing
      --force        Reinstall even when already up to date
      --no-sudo      Never use sudo: clients needing it fail instead
  -y, --yes          Answer yes to prompts (e.g. install Homebrew on macOS)
  -l, --log          Also write all output to a log file in the temp dir
      --list         Show installed clients and versions, then exit
  -d, --debug        set -x
  -h, --help         This help

Windows: use cloud-updater.ps1.
EOF
}

# ---------------------------------------------------------------- platform

detect_platform() {
  case "$(uname -s)" in
    Linux)  OS=linux ;;
    Darwin) OS=macos ;;
    MINGW*|MSYS*|CYGWIN*) die "Windows detected: run cloud-updater.ps1 from PowerShell" ;;
    *) die "Unsupported OS: $(uname -s)" ;;
  esac
  case "$(uname -m)" in
    x86_64|amd64)  ARCH=amd64 ;;
    aarch64|arm64) ARCH=arm64 ;;
    ppc64le)       ARCH=ppc64le ;;
    s390x)         ARCH=s390x ;;
    *) die "Unsupported architecture: $(uname -m)" ;;
  esac
}

check_deps() {
  local missing=() t
  for t in curl tar awk; do need "$t" || missing+=("$t"); done
  need sha256sum || need shasum || missing+=("sha256sum")
  if (( ${#missing[@]} )); then die "Missing required tools: ${missing[*]}"; fi
}

# ---------------------------------------------------------------- destination / privileges

in_path() { case ":$PATH:" in *":$1:"*) return 0 ;; *) return 1 ;; esac; }

# Path of an already-installed client: in --dest if given, else in PATH.
find_existing() {
  if [[ -n "$DEST_OVERRIDE" ]]; then
    [[ -x "$DEST_OVERRIDE/$1" ]] && printf '%s\n' "$DEST_OVERRIDE/$1"
    return 0
  fi
  command -v "$1" 2>/dev/null || true
}

pick_dest() { # $1 = existing binary path or empty
  if [[ -n "$DEST_OVERRIDE" ]]; then printf '%s\n' "$DEST_OVERRIDE"; return; fi
  if [[ -n "$1" ]]; then dirname "$1"; return; fi
  if in_path "$HOME/.local/bin"; then printf '%s\n' "$HOME/.local/bin"; return; fi
  if [[ -w /usr/local/bin || "$EUID" -eq 0 ]]; then printf '%s\n' /usr/local/bin; return; fi
  printf '%s\n' "$HOME/.local/bin"
}

# Fills SUDO with (sudo) only if $1 (or its first existing parent) is not writable.
set_priv() {
  local d="$1"
  SUDO=()
  while [[ ! -e "$d" ]]; do d="$(dirname "$d")"; done
  [[ -w "$d" ]] && return 0
  [[ "$EUID" -eq 0 ]] && return 0
  if (( NO_SUDO )); then warn "no write access to $1 and --no-sudo is set (try --dest)"; return 1; fi
  if ! need sudo; then warn "no write access to $1 and sudo not available (try --dest)"; return 1; fi
  if ! is_tty && ! sudo -n true 2>/dev/null; then
    warn "no write access to $1 and sudo needs a password (non-interactive; try --dest)"; return 1
  fi
  SUDO=(sudo)
}

install_bin() { # src dir name
  local src="$1" dir="$2" name="$3"
  set_priv "$dir" || return 1
  ${SUDO[@]+"${SUDO[@]}"} mkdir -p "$dir" || return 1
  ${SUDO[@]+"${SUDO[@]}"} install -m 0755 "$src" "$dir/.$name.new" || return 1
  ${SUDO[@]+"${SUDO[@]}"} mv -f "$dir/.$name.new" "$dir/$name" || return 1
  if ! in_path "$dir"; then warn "$dir is not in PATH"; fi
}

# ---------------------------------------------------------------- download specs

# Sets SPEC_NAME SPEC_URL SPEC_KIND (bin|tar) SPEC_SHA_URL. Returns 1 if unsupported here.
resolve_spec() {
  local c="$1" base os_tag tag
  SPEC_KIND=bin; SPEC_NAME=""; SPEC_URL=""; SPEC_SHA_URL=""
  case "$c" in
    oc)
      base="$MIRROR/ocp/stable"; SPEC_KIND=tar
      if [[ "$OS" == macos ]]; then
        case "$ARCH" in
          amd64) SPEC_NAME=openshift-client-mac.tar.gz ;;
          arm64) SPEC_NAME=openshift-client-mac-arm64.tar.gz ;;
          *) return 1 ;;
        esac
      else
        case "$ARCH" in
          amd64) SPEC_NAME=openshift-client-linux.tar.gz ;;
          arm64|ppc64le) SPEC_NAME="openshift-client-linux-$ARCH.tar.gz" ;;
          *) return 1 ;;
        esac
      fi
      SPEC_URL="$base/$SPEC_NAME"; SPEC_SHA_URL="$base/sha256sum.txt" ;;
    tkn)
      base="$MIRROR/pipelines/latest"; SPEC_KIND=tar
      if [[ "$OS" == macos ]]; then
        [[ "$ARCH" == amd64 || "$ARCH" == arm64 ]] || return 1
        os_tag=macos
      else os_tag=linux; fi
      SPEC_NAME="tkn-$os_tag-$ARCH.tar.gz"
      SPEC_URL="$base/$SPEC_NAME"; SPEC_SHA_URL="$base/sha256sum.txt" ;;
    kn|helm)
      if [[ "$c" == kn ]]; then base="$MIRROR/serverless/latest"; else base="$MIRROR/helm/latest"; fi
      if [[ "$OS" == macos ]]; then
        [[ "$ARCH" == amd64 || "$ARCH" == arm64 ]] || return 1
        os_tag=darwin
      else os_tag=linux; fi
      SPEC_NAME="$c-$os_tag-$ARCH"
      SPEC_URL="$base/$SPEC_NAME"; SPEC_SHA_URL="$base/sha256sum.txt" ;;
    rosa)
      base="$MIRROR/rosa/latest"
      if [[ "$OS" == macos ]]; then
        SPEC_NAME=rosa-macos
        [[ "$ARCH" == arm64 ]] && warn "rosa: mirror only ships a macOS amd64 build (runs via Rosetta)"
      else
        [[ "$ARCH" == amd64 ]] || return 1
        SPEC_NAME=rosa-linux
      fi
      SPEC_URL="$base/$SPEC_NAME"; SPEC_SHA_URL="$base/sha256sum.txt" ;;
    ocm)
      if [[ "$OS" == macos ]]; then
        [[ "$ARCH" == amd64 || "$ARCH" == arm64 ]] || return 1
        os_tag=darwin
      else os_tag=linux; fi
      tag="$(curl -sIL -o /dev/null -w '%{url_effective}' https://github.com/openshift-online/ocm-cli/releases/latest)"
      tag="${tag##*/}"
      [[ "$tag" == v* ]] || { warn "ocm: cannot determine latest release"; return 1; }
      SPEC_NAME="ocm-$os_tag-$ARCH"
      SPEC_URL="https://github.com/openshift-online/ocm-cli/releases/download/$tag/$SPEC_NAME"
      SPEC_SHA_URL="$SPEC_URL.sha256" ;;
    *) return 1 ;;
  esac
}

# Prints the expected sha256 of $SPEC_NAME (empty if unavailable).
fetch_sha() {
  curl -fsSL --retry 2 "$SPEC_SHA_URL" 2>/dev/null |
    awk -v f="$SPEC_NAME" 'NF==1 {print $1; exit} $2==f || $2=="*" f {print $1; exit}'
}

state_file() {
  printf '%s\n' "${XDG_STATE_HOME:-$HOME/.local/state}/cloud-updater/$1.sha256"
}

# ---------------------------------------------------------------- Homebrew (macOS)

find_brew() {
  if need brew; then BREW="$(command -v brew)"
  elif [[ -x /opt/homebrew/bin/brew ]]; then BREW=/opt/homebrew/bin/brew
  elif [[ -x /usr/local/bin/brew ]]; then BREW=/usr/local/bin/brew
  fi
}

ensure_brew() {
  [[ -n "$BREW" ]] && return 0
  (( BREW_DECLINED )) && return 1
  local ans=""
  if (( DRY_RUN )); then log "[dry-run] Homebrew not found: would offer to install it"; BREW_DECLINED=1; return 1; fi
  if (( ASSUME_YES )); then ans=y
  elif is_tty; then read -r -p "Homebrew not found. Install it? [y/N] " ans
  else BREW_DECLINED=1; return 1; fi
  case "$ans" in
    [Yy]*)
      if ! is_tty; then export NONINTERACTIVE=1; fi
      if /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"; then
        find_brew
        [[ -n "$BREW" ]] && return 0
      fi
      BREW_DECLINED=1; return 1 ;;
    *) BREW_DECLINED=1; return 1 ;;
  esac
}

brew_formula() {
  case "$1" in
    oc) echo openshift-cli ;;   ocm) echo ocm ;;   tkn) echo tektoncd-cli ;;
    kn) echo kn ;;              helm) echo helm ;; rosa) echo rosa-cli ;;
    az) echo azure-cli ;;       aws) echo awscli ;;
  esac
}

# Returns 0 if handled by brew (result recorded), 1 if caller should fall back.
try_brew() {
  local c="$1" existing f prefix
  [[ "$OS" == macos ]] || return 1
  find_brew
  existing="$(command -v "$c" 2>/dev/null || true)"
  f="$(brew_formula "$c")"
  if [[ -n "$existing" ]]; then
    [[ -n "$BREW" ]] || return 1
    prefix="$("$BREW" --prefix)"
    case "$existing" in "$prefix"/*) ;; *) return 1 ;; esac   # not brew-managed: update in place
    if (( DRY_RUN )); then log "[dry-run] brew upgrade $f"; record "$c" "dry-run"; return 0; fi
    log "$c: brew upgrade $f"
    if "$BREW" upgrade "$f"; then record "$c" "brew upgrade ok"; else record "$c" "FAILED (brew upgrade)"; fi
    return 0
  fi
  ensure_brew || return 1
  if (( DRY_RUN )); then log "[dry-run] brew install $f"; record "$c" "dry-run"; return 0; fi
  log "$c: brew install $f"
  if "$BREW" install "$f"; then record "$c" "installed (brew)"; else record "$c" "FAILED (brew install)"; fi
  return 0
}

# ---------------------------------------------------------------- direct download (oc ocm tkn kn helm rosa)

update_direct() {
  local c="$1" existing dest expected actual state work src b payload_ok
  if ! resolve_spec "$c"; then
    warn "$c: no build available for $OS/$ARCH"; record "$c" "skipped (unsupported $OS/$ARCH)"; return 0
  fi
  existing="$(find_existing "$c")"
  dest="$(pick_dest "$existing")"
  expected="$(fetch_sha)"
  [[ -n "$expected" ]] || warn "$c: no published checksum found, download will not be verified"
  state="$(state_file "$c")"

  if [[ -n "$existing" && -n "$expected" && "$FORCE" -eq 0 && -f "$state" && "$(cat "$state")" == "$expected" ]]; then
    log "$c: already up to date ($existing)"; record "$c" "up-to-date"; return 0
  fi
  if (( DRY_RUN )); then
    log "[dry-run] $c: would download $SPEC_URL -> $dest/$c"; record "$c" "dry-run"; return 0
  fi

  set_priv "$dest" || { record "$c" "FAILED (no privileges)"; return 0; }
  work="$WORKDIR/$c"; mkdir -p "$work/x"
  log "$c: downloading $SPEC_NAME"
  if ! curl "${CURL_Q[@]}" -L --retry 3 -o "$work/$SPEC_NAME" "$SPEC_URL"; then
    record "$c" "FAILED (download)"; return 0
  fi
  if [[ -n "$expected" ]]; then
    actual="$(sha256_of "$work/$SPEC_NAME")"
    if [[ "$actual" != "$expected" ]]; then
      warn "$c: checksum mismatch (expected $expected, got $actual)"; record "$c" "FAILED (checksum)"; return 0
    fi
  fi

  if [[ "$SPEC_KIND" == tar ]]; then
    tar -xzf "$work/$SPEC_NAME" -C "$work/x" || { record "$c" "FAILED (extract)"; return 0; }
    payload_ok=1
    for b in "$c" $( [[ "$c" == oc ]] && echo kubectl ); do
      src="$(find "$work/x" -type f -name "$b" | head -n1)"
      if [[ -z "$src" ]]; then
        [[ "$b" == "$c" ]] && payload_ok=0
        continue
      fi
      install_payload "$b" "$src" "$dest" "$existing" || payload_ok=0
    done
    (( payload_ok )) || { record "$c" "FAILED (install)"; return 0; }
  else
    install_payload "$c" "$work/$SPEC_NAME" "$dest" "$existing" || { record "$c" "FAILED (install)"; return 0; }
  fi

  if [[ -n "$expected" ]]; then
    mkdir -p "$(dirname "$state")" && printf '%s\n' "$expected" > "$state"
  fi
  if [[ -n "$existing" ]]; then record "$c" "updated ($dest/$c)"; else record "$c" "installed ($dest/$c)"; fi
}

# install_payload name src dest existing  -> skips when identical to installed file
install_payload() {
  local name="$1" src="$2" dest="$3" existing="$4" cur
  cur="$dest/$name"
  if [[ -f "$cur" && "$FORCE" -eq 0 ]] && cmp -s "$src" "$cur"; then
    log "$name: installed binary already identical"; return 0
  fi
  install_bin "$src" "$dest" "$name" && log "$name: installed in $dest"
}

# ---------------------------------------------------------------- aws

aws_remote_version() {
  curl -fsSL --retry 2 https://raw.githubusercontent.com/aws/aws-cli/v2/CHANGELOG.rst 2>/dev/null |
    grep -m1 -E '^[0-9]+\.[0-9]+\.[0-9]+$'
}

update_aws() {
  local existing local_v remote_v dest inst zip_arch work
  existing="$(command -v aws 2>/dev/null || true)"
  if [[ "$OS" == macos ]]; then
    try_brew aws && return 0
  fi
  remote_v="$(aws_remote_version || true)"
  if [[ -n "$existing" ]]; then
    local_v="$(aws --version 2>&1 | sed -n 's|^aws-cli/\([0-9][0-9.]*\).*|\1|p')"
    if [[ -n "$remote_v" && "$local_v" == "$remote_v" && "$FORCE" -eq 0 ]]; then
      log "aws: already up to date ($local_v)"; record aws "up-to-date"; return 0
    fi
  fi
  if (( DRY_RUN )); then log "[dry-run] aws: would install/update to ${remote_v:-latest}"; record aws "dry-run"; return 0; fi
  work="$WORKDIR/aws"; mkdir -p "$work"
  if [[ "$OS" == macos ]]; then
    set_priv /usr/local || { record aws "FAILED (no privileges)"; return 0; }
    log "aws: downloading AWSCLIV2.pkg"
    curl "${CURL_Q[@]}" -L --retry 3 -o "$work/AWSCLIV2.pkg" https://awscli.amazonaws.com/AWSCLIV2.pkg || { record aws "FAILED (download)"; return 0; }
    if ${SUDO[@]+"${SUDO[@]}"} installer -pkg "$work/AWSCLIV2.pkg" -target /; then record aws "installed/updated"; else record aws "FAILED (installer)"; fi
    return 0
  fi
  case "$ARCH" in
    amd64) zip_arch=x86_64 ;; arm64) zip_arch=aarch64 ;;
    *) record aws "skipped (unsupported $ARCH)"; return 0 ;;
  esac
  need unzip || { warn "aws: unzip is required"; record aws "FAILED (unzip missing)"; return 0; }
  dest="$(pick_dest "$existing")"
  inst="$(dirname "$dest")/aws-cli"
  set_priv "$dest" || { record aws "FAILED (no privileges)"; return 0; }
  log "aws: downloading awscli-exe-linux-$zip_arch.zip"
  curl "${CURL_Q[@]}" -L --retry 3 -o "$work/aws.zip" "https://awscli.amazonaws.com/awscli-exe-linux-$zip_arch.zip" || { record aws "FAILED (download)"; return 0; }
  unzip -q -o "$work/aws.zip" -d "$work" || { record aws "FAILED (unzip)"; return 0; }
  if ${SUDO[@]+"${SUDO[@]}"} "$work/aws/install" -i "$inst" -b "$dest" --update; then
    record aws "installed/updated ($dest/aws)"
  else record aws "FAILED (installer)"; fi
  in_path "$dest" || warn "$dest is not in PATH"
}

# ---------------------------------------------------------------- az

pkg_managed_az() { dpkg -s azure-cli >/dev/null 2>&1 || rpm -q azure-cli >/dev/null 2>&1; }

update_az() {
  local existing dest venv
  existing="$(command -v az 2>/dev/null || true)"
  if [[ "$OS" == macos ]]; then try_brew az && return 0; fi
  if (( DRY_RUN )); then log "[dry-run] az: would install/update"; record az "dry-run"; return 0; fi

  if [[ -n "$existing" ]]; then
    if pkg_managed_az; then
      set_priv /usr || { record az "FAILED (no privileges)"; return 0; }
      log "az: upgrading via system package manager"
      if need apt-get;   then ${SUDO[@]+"${SUDO[@]}"} apt-get install -y --only-upgrade azure-cli
      elif need dnf;     then ${SUDO[@]+"${SUDO[@]}"} dnf upgrade -y azure-cli
      elif need yum;     then ${SUDO[@]+"${SUDO[@]}"} yum update -y azure-cli
      elif need zypper;  then ${SUDO[@]+"${SUDO[@]}"} zypper --non-interactive update azure-cli
      else false; fi
    else
      log "az: running 'az upgrade'"
      az upgrade --yes
    fi
    if [[ $? -eq 0 ]]; then record az "updated"; else record az "FAILED (upgrade)"; fi
    return 0
  fi

  # Not installed: isolated venv + symlink (no curl|python, no prompts)
  need python3 || { record az "FAILED (python3 missing)"; return 0; }
  venv="${XDG_DATA_HOME:-$HOME/.local/share}/azure-cli-venv"
  dest="$(pick_dest "")"
  set_priv "$dest" || { record az "FAILED (no privileges)"; return 0; }
  log "az: installing azure-cli into $venv"
  if python3 -m venv "$venv" && "$venv/bin/pip" install --quiet --upgrade pip azure-cli; then
    ${SUDO[@]+"${SUDO[@]}"} mkdir -p "$dest" && ${SUDO[@]+"${SUDO[@]}"} ln -sf "$venv/bin/az" "$dest/az" &&
      record az "installed ($dest/az)" || record az "FAILED (symlink)"
    in_path "$dest" || warn "$dest is not in PATH"
  else
    warn "az: venv/pip failed (on Debian/Ubuntu install python3-venv)"; record az "FAILED (pip)"
  fi
}

# ---------------------------------------------------------------- list / main

installed_version() {
  local c="$1" p v
  p="$(command -v "$c" 2>/dev/null)" || { printf '%-5s not installed\n' "$c"; return; }
  case "$c" in
    oc)   v="$("$p" version --client 2>&1 | head -n1)" ;;
    helm) v="$("$p" version --short 2>&1 | head -n1)" ;;
    aws|az) v="$("$p" --version 2>&1 | head -n1)" ;;
    *)    v="$("$p" version 2>&1 | head -n1)" ;;
  esac
  printf '%-5s %s  [%s]\n' "$c" "$p" "$v"
}

add_clients() {
  local part parts c ok
  IFS=, read -r -a parts <<< "$1"
  for part in "${parts[@]}"; do
    if [[ "$part" == all ]]; then CLIENTS=("${ALL_CLIENTS[@]}"); continue; fi
    ok=0
    for c in "${ALL_CLIENTS[@]}"; do [[ "$c" == "$part" ]] && ok=1; done
    (( ok )) || die "'$part' is not a valid client (valid: ${ALL_CLIENTS[*]} all)"
    CLIENTS+=("$part")
  done
}

main() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h|--help)   usage; exit 0 ;;
      -d|--debug)  set -x ;;
      -l|--log)    LOG=1 ;;
      -y|--yes)    ASSUME_YES=1 ;;
      --dry-run)   DRY_RUN=1 ;;
      --force)     FORCE=1 ;;
      --no-sudo)   NO_SUDO=1 ;;
      --list)      LIST=1 ;;
      --dest)      [[ $# -ge 2 ]] || die "--dest needs a directory"; DEST_OVERRIDE="$2"; shift ;;
      -c|--client) [[ $# -ge 2 ]] || die "$1 needs a value"; add_clients "$2"; shift ;;
      *) usage >&2; die "unknown option: $1" ;;
    esac
    shift
  done

  detect_platform
  if (( LOG )); then
    LOGFILE="${TMPDIR:-/tmp}/cloud-updater_$(date +%Y.%m.%d-%H.%M.%S).log"
    exec > >(tee -a "$LOGFILE") 2>&1
    log "Logging to $LOGFILE"
  fi
  (( ${#CLIENTS[@]} )) || CLIENTS=("${ALL_CLIENTS[@]}")

  if (( LIST )); then
    local c
    for c in "${CLIENTS[@]}"; do installed_version "$c"; done
    exit 0
  fi

  check_deps
  WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/cloud-updater.XXXXXX")" || die "cannot create temp dir"
  trap 'rm -rf "$WORKDIR"' EXIT
  find_brew
  log "Platform: $OS/$ARCH"

  local c
  for c in "${CLIENTS[@]}"; do
    case "$c" in
      aws) update_aws ;;
      az)  update_az ;;
      *)   try_brew "$c" || update_direct "$c" ;;
    esac
  done

  log ""
  log "Summary"
  printf '%s' "$RESULTS" | while IFS='|' read -r name status; do
    [[ -n "$name" ]] && printf '  %-5s %s\n' "$name" "$status"
  done
  if printf '%s' "$RESULTS" | grep -q 'FAILED'; then exit 1; fi
  exit 0
}

main "$@"
