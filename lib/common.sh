#!/usr/bin/env bash
# Shared helpers for install.sh and uninstall.sh.
#
# Everything here is detection and bookkeeping: the scripts themselves
# stay short, and both of them see the same view of the machine.

# --------------------------------------------------------------------------
# output
# --------------------------------------------------------------------------

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RESET=$'\033[0m'; C_OK=$'\033[32m'; C_WARN=$'\033[33m'
    C_ERR=$'\033[31m'; C_HEAD=$'\033[1;36m'
else
    C_RESET=''; C_OK=''; C_WARN=''; C_ERR=''; C_HEAD=''
fi

log()  { printf '%s==>%s %s\n' "$C_HEAD" "$C_RESET" "$*"; }
ok()   { printf '%s  ok%s  %s\n' "$C_OK" "$C_RESET" "$*"; }
warn() { printf '%swarn%s  %s\n' "$C_WARN" "$C_RESET" "$*" >&2; }
err()  { printf '%sfail%s  %s\n' "$C_ERR" "$C_RESET" "$*" >&2; }
die()  { err "$*"; exit 1; }

# --------------------------------------------------------------------------
# well-known locations
# --------------------------------------------------------------------------

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/opencode"
BACKUP_DIR="$STATE_DIR/clipmirror-backups"
LOG_FILE="$STATE_DIR/clipmirror.log"

BIN_DIR="$HOME/.local/bin"
DAEMON_SRC_NAME="opencode-clipmirror"
DAEMON_BIN="$BIN_DIR/$DAEMON_SRC_NAME"

UNIT_DIR="$HOME/.config/systemd/user"
UNIT_NAME="opencode-clipmirror.service"
UNIT_PATH="$UNIT_DIR/$UNIT_NAME"

OPENCODE_CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
OPENCODE_CLI_JSON="$OPENCODE_CONFIG_DIR/cli.json"

# The Windows Terminal settings file. There are two packaged variants
# (stable and Preview) and an unpackaged one; whichever exists is used.
WT_SETTINGS_REL="Packages/Microsoft.WindowsTerminal_8wekyb3d8bbwe/LocalState/settings.json"
WT_SETTINGS_PREVIEW_REL="Packages/Microsoft.WindowsTerminalPreview_8wekyb3d8bbwe/LocalState/settings.json"
WT_SETTINGS_UNPACKAGED_REL="Microsoft/Windows Terminal/settings.json"

# --------------------------------------------------------------------------
# detection
# --------------------------------------------------------------------------

# Is this WSL? WSL_DISTRO_NAME is set by WSL itself; the kernel release
# string is the fallback for older versions.
detect_wsl() {
    [ -n "${WSL_DISTRO_NAME:-}" ] && return 0
    if [ -r /proc/sys/kernel/osrelease ] && \
       grep -qiE 'microsoft|wsl' /proc/sys/kernel/osrelease; then
        return 0
    fi
    return 1
}

# The absolute path to powershell.exe, or empty.
detect_powershell() {
    local cand
    for cand in \
        /mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe \
        /mnt/c/Windows/System32/powershell.exe \
        /mnt/c/Program\ Files/PowerShell/*/pwsh.exe
    do
        [ -x "$cand" ] && { printf '%s' "$cand"; return 0; }
    done
    command -v powershell.exe 2>/dev/null && return 0
    command -v pwsh.exe 2>/dev/null && return 0
    return 1
}

# The Linux clipboard reader we will use: wl-paste (Wayland, quiet) is
# preferred over xclip (X11, which WSLg's weston logs on every read).
detect_clip_tool() {
    if command -v wl-paste >/dev/null 2>&1; then
        printf 'wl-paste'
    elif command -v xclip >/dev/null 2>&1; then
        printf 'xclip'
    else
        return 1
    fi
}

# The X display / Wayland socket of the running session.
detect_display() {
    local name
    if [ -n "${DISPLAY:-}" ]; then printf '%s' "$DISPLAY"; return 0; fi
    for name in /tmp/.X11-unix/X*; do
        [ -S "$name" ] || continue
        printf ':%s' "${name##*X}"
        return 0
    done
    return 1
}

detect_wayland_display() {
    local runtime name
    if [ -n "${WAYLAND_DISPLAY:-}" ]; then printf '%s' "$WAYLAND_DISPLAY"; return 0; fi
    runtime="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    for name in "$runtime"/wayland-*; do
        case "$name" in
            *.lock) continue ;;
            *wayland-*) printf '%s' "${name##*/}"; return 0 ;;
        esac
    done
    return 1
}

detect_runtime_dir() {
    if [ -n "${XDG_RUNTIME_DIR:-}" ]; then printf '%s' "$XDG_RUNTIME_DIR"; return 0; fi
    printf '/run/user/%s' "$(id -u)"
}

# The Windows Terminal settings file, or empty if WT is not installed.
detect_wt_settings() {
    local local_state base
    local_state="/mnt/c/Users"
    # The Windows profile of the current user, if it can be found.
    local wuser="${USER:-}"
    local candidates=()
    if [ -n "$wuser" ] && [ -d "$local_state/$wuser/AppData/Local" ]; then
        candidates+=("$local_state/$wuser/AppData/Local/$WT_SETTINGS_REL")
        candidates+=("$local_state/$wuser/AppData/Local/$WT_SETTINGS_PREVIEW_REL")
        candidates+=("$local_state/$wuser/AppData/Local/$WT_SETTINGS_UNPACKAGED_REL")
    fi
    for base in "$local_state"/*/AppData/Local; do
        [ -d "$base" ] || continue
        candidates+=("$base/$WT_SETTINGS_REL")
        candidates+=("$base/$WT_SETTINGS_PREVIEW_REL")
        candidates+=("$base/$WT_SETTINGS_UNPACKAGED_REL")
    done
    local c
    for c in "${candidates[@]}"; do
        [ -f "$c" ] && { printf '%s' "$c"; return 0; }
    done
    return 1
}

# Does 'systemctl --user' work here? Some WSL setups have no user
# systemd at all, in which case the daemon cannot be a service.
detect_systemd_user() {
    systemctl --user is-system-running >/dev/null 2>&1
    local rc=$?
    # 'degraded' or 'running' are fine; anything else is not usable.
    [ $rc -eq 0 ] && return 0
    [ "$(systemctl --user is-system-running 2>/dev/null)" = "degraded" ] && return 0
    return 1
}

# --------------------------------------------------------------------------
# bookkeeping
# --------------------------------------------------------------------------

# Save a pristine copy of a file we are about to modify. The FIRST copy
# wins, so that re-running install.sh does not overwrite the original
# with an already-modified file.
backup_file() {
    local src="$1" dest="$2"
    mkdir -p "$BACKUP_DIR"
    if [ -e "$dest" ]; then
        ok "$dest is already backed up (kept the original)"
        return 0
    fi
    if [ -f "$src" ]; then
        cp -p "$src" "$dest"
        ok "backed up $src"
    else
        : > "$dest"
        ok "noted that $src does not exist yet"
    fi
}

# Restore a file from its backup. If the backup is empty, the file did
# not exist before and is removed again.
restore_file() {
    local dest="$1" backup="$2"
    [ -e "$backup" ] || return 1
    if [ ! -s "$backup" ]; then
        rm -f "$dest"
        ok "removed $dest (it did not exist before the install)"
        return 0
    fi
    cp -p "$backup" "$dest"
    ok "restored $dest"
    return 0
}
