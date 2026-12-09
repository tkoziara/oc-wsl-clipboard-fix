#!/usr/bin/env bash
#
# uninstall.sh - remove the opencode WSL clipboard fix.
#
# It puts everything back the way it was:
#   1. stops and removes the systemd user service
#   2. removes the daemon
#   3. restores opencode's cli.json from the backup install.sh took
#   4. restores Windows Terminal's settings.json from its backup
#
# Usage:
#   ./uninstall.sh [options]
#
# Options:
#   --purge    also delete the log and the state files
#   --keep-config   leave opencode's cli.json alone
#   --keep-wt       leave Windows Terminal's settings.json alone
#   -h, --help      show this help
#
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"

OPT_PURGE=0
OPT_CONFIG=1
OPT_WT=1

usage() {
    sed -n '3,18p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --purge)       OPT_PURGE=1 ;;
        --keep-config) OPT_CONFIG=0 ;;
        --keep-wt)     OPT_WT=0 ;;
        -h|--help)     usage 0 ;;
        *)             die "unknown option: $1 (try --help)" ;;
    esac
    shift
done

# --------------------------------------------------------------------------
# 1. the service
# --------------------------------------------------------------------------

log "stopping the service"

if systemctl --user list-unit-files 2>/dev/null | grep -q 'opencode-clipmirror.service'; then
    systemctl --user disable --now opencode-clipmirror.service 2>/dev/null || true
    ok "service stopped and disabled"
else
    ok "no service was installed"
fi

if [ -f "$UNIT_PATH" ]; then
    rm -f "$UNIT_PATH"
    systemctl --user daemon-reload 2>/dev/null || true
    ok "removed $UNIT_PATH"
else
    ok "no unit file to remove"
fi

# --------------------------------------------------------------------------
# 2. the daemon
# --------------------------------------------------------------------------

log "removing the daemon"

if [ -f "$DAEMON_BIN" ]; then
    rm -f "$DAEMON_BIN"
    ok "removed $DAEMON_BIN"
else
    ok "the daemon was not installed"
fi

# --------------------------------------------------------------------------
# 3. opencode's configuration
# --------------------------------------------------------------------------

if [ "$OPT_CONFIG" = 1 ]; then
    log "restoring opencode's configuration"
    if restore_file "$OPENCODE_CLI_JSON" "$BACKUP_DIR/cli.json.orig"; then
        :
    else
        warn "no backup of $OPENCODE_CLI_JSON was found - leaving it alone"
    fi
else
    log "leaving opencode's configuration alone (--keep-config)"
fi

# --------------------------------------------------------------------------
# 4. Windows Terminal
# --------------------------------------------------------------------------

if [ "$OPT_WT" = 1 ]; then
    log "restoring Windows Terminal's configuration"
    WT_SETTINGS="$(detect_wt_settings || true)"
    if [ -z "$WT_SETTINGS" ]; then
        warn "Windows Terminal's settings.json was not found - skipping"
    elif restore_file "$WT_SETTINGS" "$BACKUP_DIR/wt-settings.json.orig"; then
        :
    else
        warn "no backup of $WT_SETTINGS was found - leaving it alone"
    fi
else
    log "leaving Windows Terminal's configuration alone (--keep-wt)"
fi

# --------------------------------------------------------------------------
# 5. leftovers
# --------------------------------------------------------------------------

# The PowerShell bridge script that the daemon writes into the Windows
# temp directory.
for ps_script in \
    /mnt/c/Users/*/AppData/Local/Temp/opencode-clipmirror.ps1 \
    /mnt/c/Windows/Temp/opencode-clipmirror.ps1
do
    [ -f "$ps_script" ] && { rm -f "$ps_script"; ok "removed $ps_script"; }
done

if [ "$OPT_PURGE" = 1 ]; then
    log "purging the state files"
    rm -rf "$BACKUP_DIR"
    rm -f "$LOG_FILE" "${STATE_DIR}/clipmirror.state"
    ok "removed the log and the state files"
else
    log "keeping the log and the state files (--purge removes them)"
    echo "  log: $LOG_FILE"
fi

echo
log "uninstalled"
echo
echo "  opencode must be RESTARTED to pick up the restored configuration."
echo
