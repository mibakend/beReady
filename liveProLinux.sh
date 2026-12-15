#!/usr/bin/env bash
# liveProLinux.sh — get beProLinux onto a live USB / VM and make the machine reachable.
#
# It looks for the beProLinux/ folder in this order and stops at the first hit:
#   1. USB sticks   (the Ventoy data partition first, then other removable partitions)
#   2. GitHub       https://github.com/mibakend/beProLinux
#   3. LAN share    a fixed CIFS/SMB path
# The project is copied to ~/beProLinux (override with LOCAL_DIR).
#
# Fetch this script on a live ISO, then run it:
#   curl -L <short-link> > liveProLinux.sh
#   bash liveProLinux.sh            # menu
#
# Run `bash liveProLinux.sh help` for all commands.

set -u

GITHUB_REPO="${GITHUB_REPO:-mibakend/beProLinux}"
BRANCH="${BRANCH:-main}"
SHARE="${SHARE:-//192.168.3.24/mnt/mFS1/-MountPoint/CT159-vscode/beProLinux}"
LOCAL_DIR="${LOCAL_DIR:-$HOME/beProLinux}"
CRED_FILE="${CRED_FILE:-$HOME/.smbcredentials}"
SSHD_CONF="${SSHD_CONF:-/etc/ssh/sshd_config}"

SUDO=""
[[ $EUID -eq 0 ]] || SUDO="sudo"

MOUNTED=()   # temporary mount points, unmounted on exit
MNT=""       # result variable of mount_* helpers

die()  { echo "Error: $*" >&2; exit 1; }
info() { echo "==> $*"; }
warn() { echo "    $*" >&2; }

cleanup() {
  local m
  for m in "${MOUNTED[@]:-}"; do
    [[ -n $m && -d $m ]] || continue
    $SUDO umount "$m" 2>/dev/null
    rmdir "$m" 2>/dev/null
  done
}
trap cleanup EXIT

ask() { # ask "Prompt: " [-s]
  local reply
  while true; do
    if [[ ${2:-} == "-s" ]]; then read -r -s -p "$1" reply; echo >&2
    else read -r -p "$1" reply; fi
    [[ -n $reply ]] && { printf '%s\n' "$reply"; return; }
    echo "Again." >&2
  done
}

# ------------------------------------------------------------------ ssh
cmd_ssh() {
  local insecure=0
  [[ ${1:-} == "--insecure" ]] && insecure=1

  command -v sshd >/dev/null 2>&1 || [[ -x /usr/sbin/sshd ]] \
    || die "sshd is not installed (package: openssh / openssh-server)."
  [[ -f $SSHD_CONF ]] || die "$SSHD_CONF not found."

  # Safe default: root may log in, but only with a real password.
  if [[ $insecure -eq 0 ]] && ! $SUDO passwd -S root 2>/dev/null | awk '{exit !($2=="P")}'; then
    info "Root has no password yet. Set one now (needed to log in over SSH)."
    $SUDO passwd root || die "Could not set the root password."
  fi

  $SUDO cp -n "$SSHD_CONF" "$SSHD_CONF.bak"
  $SUDO sed -i -E 's/^#?[[:space:]]*PermitRootLogin.*/PermitRootLogin yes/' "$SSHD_CONF"
  grep -qE '^PermitRootLogin yes' "$SSHD_CONF" \
    || echo 'PermitRootLogin yes' | $SUDO tee -a "$SSHD_CONF" >/dev/null

  if [[ $insecure -eq 1 ]]; then
    echo "WARNING: --insecure allows EMPTY passwords. Throwaway VMs only." >&2
    $SUDO sed -i -E 's/^#?[[:space:]]*PermitEmptyPasswords.*/PermitEmptyPasswords yes/' "$SSHD_CONF"
    grep -qE '^PermitEmptyPasswords yes' "$SSHD_CONF" \
      || echo 'PermitEmptyPasswords yes' | $SUDO tee -a "$SSHD_CONF" >/dev/null
  fi

  local unit=sshd units
  units="$(systemctl list-unit-files 'ssh*.service' 2>/dev/null)"
  if [[ $units != *sshd.service* && $units == *ssh.service* ]]; then unit=ssh; fi
  $SUDO systemctl enable --now "$unit" || die "Could not start $unit."
  $SUDO systemctl restart "$unit"

  info "SSH is on. Connect with:  ssh root@$(hostname -I 2>/dev/null | awk '{print $1}')"
}

# ------------------------------------------------------------------ helpers
# mount_ro <device> [fs-type] [extra-options]  -> sets MNT, returns 0 on success
mount_ro() {
  local dev=$1 type=${2:-} opts=${3:-ro} tmp
  tmp="$(mktemp -d /tmp/liveprolinux.XXXXXX)" || return 1
  if [[ -n $type ]]; then
    $SUDO mount -t "$type" -o "$opts" "$dev" "$tmp" 2>/dev/null
  else
    $SUDO mount -o "$opts" "$dev" "$tmp" 2>/dev/null
  fi || { rmdir "$tmp"; return 1; }
  MOUNTED+=("$tmp")
  MNT="$tmp"
}

release_mnt() { $SUDO umount "$1" 2>/dev/null; rmdir "$1" 2>/dev/null; }

# mounted_at <device> -> prints where the device is already mounted (if it is).
# Compares real paths, so /dev/mapper/VentoyPart and /dev/dm-1 count as the same device.
mounted_at() {
  local want src tgt
  want="$(readlink -f "$1")"
  while read -r src tgt; do
    if [[ $(readlink -f "$src" 2>/dev/null) == "$want" ]]; then
      printf '%b\n' "$tgt"
      return 0
    fi
  done < <(findmnt -rn -o SOURCE,TARGET 2>/dev/null)
  return 1
}

# find_tree <base> [allow-root]  -> prints the project folder inside <base>, if any
find_tree() {
  if [[ -f $1/beProLinux/beprolinux.sh ]]; then echo "$1/beProLinux"
  elif [[ ${2:-} == allow-root && -f $1/beprolinux.sh ]]; then echo "$1"
  fi
}

# install_tree <project-folder>  -> copy to LOCAL_DIR (newer files only)
install_tree() {
  mkdir -p "$LOCAL_DIR" || return 1
  cp -R --update "$1"/. "$LOCAL_DIR"/ || return 1
  # Files edited on Windows carry CRLF line endings; strip them from the scripts.
  find "$LOCAL_DIR" -name '*.sh' -exec sed -i 's/\r$//' {} +
  [[ -f $LOCAL_DIR/beprolinux.sh ]]
}

# ------------------------------------------------------------------ 1. USB
# Ventoy exposes its data partition as /dev/mapper/VentoyPart; create it if missing.
ensure_ventoy() {
  [[ -b /dev/mapper/VentoyPart ]] && return 0
  if command -v udevadm >/dev/null 2>&1; then
    $SUDO udevadm trigger; $SUDO udevadm settle
    [[ -b /dev/mapper/VentoyPart ]] && return 0
  fi
  command -v dmsetup >/dev/null 2>&1 || return 1
  local maps part
  maps="$($SUDO dmsetup ls 2>/dev/null)"
  [[ $maps =~ (^|$'\n')ventoy[[:space:]] ]] || return 1   # not booted through Ventoy
  part="$(lsblk -prno NAME,LABEL 2>/dev/null | awk '$2=="Ventoy"{print $1; exit}')"
  [[ -n $part ]] || return 1
  info "Creating /dev/mapper/VentoyPart on $part"
  echo "0 $($SUDO blockdev --getsz "$part") linear $part 0" | $SUDO dmsetup create VentoyPart
}

try_usb_device() { # device -> 0 if beProLinux/ was found and copied
  local dev=$1 base tree rc owned=0
  # Already mounted (for example by hand at /root/usb)? Use it; mounting twice fails.
  if base="$(mounted_at "$dev")"; then
    info "$dev is already mounted at $base"
  elif mount_ro "$dev"; then
    base="$MNT"; owned=1
  else
    warn "could not mount $dev"
    return 1
  fi
  tree="$(find_tree "$base")"
  rc=1
  if [[ -n $tree ]]; then
    info "Found beProLinux/ on $dev"
    install_tree "$tree"; rc=$?
  fi
  [[ $owned -eq 1 ]] && release_mnt "$base"   # never unmount what the user mounted
  return $rc
}

src_usb() {
  info "[1/3] Looking on USB sticks ..."
  local dev
  if ensure_ventoy && try_usb_device /dev/mapper/VentoyPart; then return 0; fi
  # Other removable partitions (plain USB sticks). RM is 1 for removable media.
  while read -r dev; do
    try_usb_device "$dev" && return 0
  done < <(lsblk -prno NAME,TYPE,RM,FSTYPE 2>/dev/null \
            | awk '$2=="part" && $3==1 && NF>=4 && $4!~/^(swap|crypto_LUKS|LVM2_member|linux_raid_member)$/ {print $1}')
  warn "not found on USB"
  return 1
}

# ------------------------------------------------------------------ 2. GitHub
src_github() {
  info "[2/3] Looking on GitHub (${GITHUB_REPO}, branch ${BRANCH}) ..."
  command -v curl >/dev/null 2>&1 || { warn "curl is not installed"; return 1; }
  command -v tar  >/dev/null 2>&1 || { warn "tar is not installed";  return 1; }
  local url="https://github.com/${GITHUB_REPO}/archive/refs/heads/${BRANCH}.tar.gz" tmp rc=1
  tmp="$(mktemp -d /tmp/liveprolinux-gh.XXXXXX)" || return 1
  curl -fsSL --connect-timeout 10 "$url" | tar -xz --strip-components=1 -C "$tmp" 2>/dev/null
  if [[ ${PIPESTATUS[0]} -eq 0 && ${PIPESTATUS[1]} -eq 0 && -f $tmp/beprolinux.sh ]]; then
    info "Downloaded $url"
    install_tree "$tmp"; rc=$?
  else
    warn "download failed (no network, wrong repo/branch, or a private repo)"
  fi
  rm -rf "$tmp"
  return $rc
}

# ------------------------------------------------------------------ 3. LAN
add_credentials() { ( umask 077; printf 'user=%s\npassword=%s\n' "$2" "$3" >"$1" ); }

src_lan() {
  info "[3/3] Looking on the LAN share ($SHARE) ..."
  command -v mount.cifs >/dev/null 2>&1 || { warn "mount.cifs is missing (package cifs-utils)"; return 1; }
  local host="${SHARE#//}" created=0 tree rc=1
  host="${host%%/*}"
  ping -c1 -W2 "$host" >/dev/null 2>&1 || { warn "host $host is not reachable"; return 1; }

  if [[ ! -e $CRED_FILE ]]; then
    [[ -t 0 ]] || { warn "no credentials in $CRED_FILE and no terminal to ask"; return 1; }
    echo "Account to access the network share:"
    local u p
    u="$(ask "Username: ")"; p="$(ask "Password: " -s)"
    add_credentials "$CRED_FILE" "$u" "$p"; created=1
  fi

  if mount_ro "$SHARE" cifs "ro,credentials=$CRED_FILE"; then
    tree="$(find_tree "$MNT" allow-root)"
    if [[ -n $tree ]]; then
      info "Found beProLinux on $SHARE"
      install_tree "$tree"; rc=$?
    else
      warn "no beprolinux.sh on the share"
    fi
    release_mnt "$MNT"
  else
    warn "mount failed (check the credentials)"
    [[ $created -eq 1 ]] && rm -f "$CRED_FILE"   # ask again next time
  fi
  return $rc
}

# ------------------------------------------------------------------ fetch / run
cmd_fetch() {
  local from="${1:-auto}"
  case $from in
    usb)    src_usb    || die "beProLinux/ not found on a USB stick." ;;
    github) src_github || die "Could not fetch beProLinux from GitHub." ;;
    lan)    src_lan    || die "Could not fetch beProLinux from the LAN share." ;;
    auto)
      src_usb    && { info "Copied to $LOCAL_DIR"; return 0; }
      src_github && { info "Copied to $LOCAL_DIR"; return 0; }
      src_lan    && { info "Copied to $LOCAL_DIR"; return 0; }
      die "beProLinux not found on USB, GitHub or the LAN." ;;
    *) die "Unknown source '$from' (use usb, github or lan)." ;;
  esac
  info "Copied to $LOCAL_DIR"
}

cmd_run() {
  [[ -d $LOCAL_DIR ]] || die "$LOCAL_DIR does not exist. Run:  bash liveProLinux.sh fetch"
  cd "$LOCAL_DIR" || die "Cannot enter $LOCAL_DIR"
  if [[ -z ${1:-} ]]; then bash beprolinux.sh; return; fi
  local d
  for d in opensuse apps desktop; do
    [[ -f "./$d/$1.sh" ]] && { bash "./$d/$1.sh"; return; }
  done
  echo "No script '$1' in opensuse/, apps/ or desktop/" >&2
  return 127
}

cmd_all() { cmd_ssh; cmd_fetch auto; cmd_run "${1:-}"; }

# ------------------------------------------------------------------ menu / help
cmd_help() {
  cat <<'EOF'
liveProLinux.sh — get beProLinux onto a live USB / VM.

  bash liveProLinux.sh                       menu
  bash liveProLinux.sh fetch                 find beProLinux/: USB, then GitHub, then LAN
  bash liveProLinux.sh fetch usb|github|lan  use one source only
  bash liveProLinux.sh ssh [--insecure]      enable SSH (--insecure: allow empty passwords)
  bash liveProLinux.sh run [script]          run the installer, or apps|desktop|opensuse/<script>.sh
  bash liveProLinux.sh all [script]          ssh + fetch + run
  bash liveProLinux.sh help

Settings (environment variables): GITHUB_REPO, BRANCH, SHARE, LOCAL_DIR, CRED_FILE
  e.g.  BRANCH=dev bash liveProLinux.sh fetch github
EOF
}

cmd_menu() {
  local choice
  PS3="Choose an action: "
  select choice in \
    "Enable SSH (root password required)" \
    "Enable SSH (insecure: empty passwords)" \
    "Fetch beProLinux (USB, then GitHub, then LAN)" \
    "Fetch from USB only" \
    "Fetch from GitHub only" \
    "Fetch from LAN only" \
    "Run installer" \
    "Run a script from apps/desktop/opensuse" \
    "Do everything (ssh + fetch + run)" \
    "Quit"; do
    case $REPLY in
      1) cmd_ssh ;;
      2) cmd_ssh --insecure ;;
      3) cmd_fetch auto ;;
      4) cmd_fetch usb ;;
      5) cmd_fetch github ;;
      6) cmd_fetch lan ;;
      7) cmd_run ;;
      8) cmd_run "$(ask "Script name (without .sh): ")" ;;
      9) cmd_all ;;
      10) return 0 ;;
      *) echo "Invalid choice." ;;
    esac
  done
}

# ------------------------------------------------------------------ main
main() {
  local cmd="${1:-menu}"
  [[ $# -gt 0 ]] && shift
  case $cmd in
    ssh)  cmd_ssh "$@" ;;
    fetch) cmd_fetch "$@" ;;
    run)  cmd_run "$@" ;;
    all)  cmd_all "$@" ;;
    menu) cmd_menu ;;
    help|-h|--help) cmd_help ;;
    *)    echo "Unknown command: $cmd" >&2; cmd_help; exit 2 ;;
  esac
}

[[ -n ${LPL_SOURCED:-} ]] || main "$@"
