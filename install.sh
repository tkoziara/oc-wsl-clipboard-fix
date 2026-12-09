#!/usr/bin/env bash
#
# install.sh - install the opencode WSL clipboard fix.
#
# What it does:
#   1. installs the mirror daemon  (~/.local/bin/opencode-clipmirror)
#   2. installs and starts its systemd user service
#   3. sets opencode's terminal.copy to "select" (so selecting text
#      copies it, with no manual step)
#   4. optionally stops Windows Terminal from writing the clipboard
#      itself, so there is exactly ONE writer
#
# Every file it touches is backed up first and can be put back by
# uninstall.sh.
#
# Usage:
#   ./install.sh [options]
#
# Options:
#   --no-config   do not touch opencode's cli.json
#   --no-wt       do not touch Windows Terminal's settings.json
#   --no-start    install the service but do not start it
#   --uninstall   run uninstall.sh instead
#   -h, --help    show this help
#
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"

OPT_CONFIG=1
OPT_WT=1
OPT_START=1

usage() {
    sed -n '3,20p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --no-config) OPT_CONFIG=0 ;;
        --no-wt)     OPT_WT=0 ;;
        --no-start)  OPT_START=0 ;;
        --uninstall) exec "$HERE/uninstall.sh" ;;
        -h|--help)   usage 0 ;;
        *)           die "unknown option: $1 (try --help)" ;;
    esac
    shift
done

# --------------------------------------------------------------------------
# 1. preflight
# --------------------------------------------------------------------------

log "checking the environment"

detect_wsl || die "this is not WSL - the fix only applies inside WSL"
ok "WSL (${WSL_DISTRO_NAME:-unknown distribution})"

command -v python3 >/dev/null 2>&1 || die "python3 is required but was not found"
ok "python3 ($(python3 -V 2>&1 | awk '{print $2}'))"

PS_BIN="$(detect_powershell)" || die "powershell.exe was not found - the WSL interop is not set up"
ok "powershell.exe ($PS_BIN)"

CLIP_TOOL="$(detect_clip_tool)" || die "neither wl-paste nor xclip was found - install 'wl-clipboard' or 'xclip'"
ok "Linux clipboard reader ($CLIP_TOOL)"

if [ -d /mnt/wslg ]; then
    ok "WSLg is present"
else
    warn "WSLg was not found at /mnt/wslg - the graphical environment may not be set up"
fi

if detect_systemd_user; then
    ok "systemd --user is available"
    HAVE_SYSTEMD=1
else
    warn "systemd --user does not seem to be available."
    warn "The daemon will not be installed as a service; run it yourself with:"
    warn "    $DAEMON_BIN --daemon"
    HAVE_SYSTEMD=0
fi

# --------------------------------------------------------------------------
# 2. the daemon
# --------------------------------------------------------------------------

log "installing the daemon"

mkdir -p "$BIN_DIR"
install -m 0755 "$HERE/$DAEMON_SRC_NAME" "$DAEMON_BIN"
ok "$DAEMON_BIN"

# --------------------------------------------------------------------------
# 3. the service
# --------------------------------------------------------------------------

if [ "$HAVE_SYSTEMD" = 1 ]; then
    log "installing the systemd user service"

    DISPLAY_VAL="$(detect_display || true)"
    WAYLAND_VAL="$(detect_wayland_display || true)"
    RUNTIME_VAL="$(detect_runtime_dir)"

    # The service needs to find the clipboard tools, so their directories
    # go into its PATH. The login PATH is deliberately not used: it
    # carries per-shell directories that rot as soon as that shell exits.
    TOOL_PATH=""
    for tool in wl-paste wl-copy xclip; do
        p="$(command -v "$tool" 2>/dev/null || true)"
        [ -n "$p" ] && TOOL_PATH="$TOOL_PATH:$(dirname "$p")"
    done
    SERVICE_PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin$TOOL_PATH"

    mkdir -p "$UNIT_DIR"
    cat > "$UNIT_PATH" <<EOF
[Unit]
Description=Mirror the Linux clipboard into the Windows clipboard (WSL)
After=default.target

[Service]
Type=simple
ExecStart=$DAEMON_BIN --daemon
Restart=always
RestartSec=2
Environment=DISPLAY=$DISPLAY_VAL
Environment=WAYLAND_DISPLAY=$WAYLAND_VAL
Environment=XDG_RUNTIME_DIR=$RUNTIME_VAL
Environment=PATH=$SERVICE_PATH

[Install]
WantedBy=default.target
EOF
    ok "$UNIT_PATH"
    ok "DISPLAY=$DISPLAY_VAL WAYLAND_DISPLAY=$WAYLAND_VAL"

    systemctl --user daemon-reload
    systemctl --user enable opencode-clipmirror.service
    ok "service enabled"

    if [ "$OPT_START" = 1 ]; then
        systemctl --user restart opencode-clipmirror.service
        sleep 1
        if systemctl --user is-active --quiet opencode-clipmirror.service; then
            ok "service started and running"
        else
            err "the service did not start - check: journalctl --user -u opencode-clipmirror.service"
            exit 1
        fi
    else
        ok "service installed but not started (--no-start)"
    fi
fi

# --------------------------------------------------------------------------
# 4. opencode's configuration
# --------------------------------------------------------------------------

if [ "$OPT_CONFIG" = 1 ]; then
    log "configuring opencode"

    mkdir -p "$OPENCODE_CONFIG_DIR"
    backup_file "$OPENCODE_CLI_JSON" "$BACKUP_DIR/cli.json.orig"

    python3 - "$OPENCODE_CLI_JSON" <<'PY'
import json, os, sys

path = sys.argv[1]
try:
    with open(path, encoding="utf-8") as fh:
        cfg = json.load(fh)
except (OSError, ValueError):
    # No config yet - start from a minimal, valid one.
    cfg = {"$schema": "https://opencode.ai/v2/cli.json"}

# Selecting text copies it immediately: no manual Ctrl+C step.
cfg.setdefault("terminal", {})["copy"] = "select"

tmp = path + ".tmp-install"
with open(tmp, "w", encoding="utf-8") as fh:
    json.dump(cfg, fh, indent=2, ensure_ascii=False)
    fh.write("\n")
os.replace(tmp, path)
print("  terminal.copy = select")
PY
    ok "$OPENCODE_CLI_JSON"
else
    log "skipping opencode's configuration (--no-config)"
fi

# --------------------------------------------------------------------------
# 5. Windows Terminal
# --------------------------------------------------------------------------

if [ "$OPT_WT" = 1 ]; then
    log "configuring Windows Terminal"

    WT_SETTINGS="$(detect_wt_settings || true)"
    if [ -z "$WT_SETTINGS" ]; then
        warn "Windows Terminal's settings.json was not found - skipping"
        warn "If you use Windows Terminal, set \"compatibility.allowOSC52\": false"
        warn "on your WSL profile so that there is only one clipboard writer."
    else
        backup_file "$WT_SETTINGS" "$BACKUP_DIR/wt-settings.json.orig"

        python3 - "$WT_SETTINGS" <<'PY'
import json, os, sys

path = sys.argv[1]
with open(path, encoding="utf-8") as fh:
    d = json.load(fh)

touched = 0
for pr in d.get("profiles", {}).get("list", []):
    # Only the WSL profiles: OSC 52 stays enabled for Windows-native
    # terminals, so this is not a machine-wide change.
    if pr.get("source") == "Microsoft.WSL":
        pr["compatibility.allowOSC52"] = False
        touched += 1

tmp = path + ".tmp-install"
with open(tmp, "w", encoding="utf-8") as fh:
    json.dump(d, fh, indent=2, ensure_ascii=False)
    fh.write("\n")
os.replace(tmp, path)
print(f"  allowOSC52=false on {touched} WSL profile(s)")
PY
        ok "$WT_SETTINGS"
    fi
else
    log "skipping Windows Terminal (--no-wt)"
fi

# --------------------------------------------------------------------------
# 6. done
# --------------------------------------------------------------------------

echo
log "installed"
echo
echo "  daemon:   $DAEMON_BIN"
echo "  service:  opencode-clipmirror.service"
echo "  log:      $LOG_FILE"
echo "  status:   $DAEMON_BIN --status"
echo
echo "  opencode must be RESTARTED to pick up the new configuration."
echo
echo "  to remove everything again:  $HERE/uninstall.sh"
echo
