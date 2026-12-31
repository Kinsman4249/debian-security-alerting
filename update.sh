#!/usr/bin/env bash
# update.sh - update an existing debian-security-alerting install from GitHub.
# Keeps alert settings, API key, scan time, reboot time, and apt cron schedule.
# Safe to run more than once.

set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Run as root: sudo bash update.sh" >&2
    exit 1
fi
if ! command -v systemctl >/dev/null 2>&1; then
    echo "This updater requires systemd." >&2
    exit 1
fi

# If this script was fetched on its own, the helper files are not next to it.
# Download the repo tarball and run the copy that contains them.
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || true)"
if [[ -n "$SELF_DIR" && -f "$SELF_DIR/bin/security-scan-alert.sh" && -f "$SELF_DIR/apt/60auto-reboot" ]]; then
    REPO_DIR="$SELF_DIR"
else
    REF="${UPDATE_REF:-${INSTALL_REF:-main}}"
    echo "Downloading updater files from GitHub (${REF})..."
    if ! command -v curl >/dev/null 2>&1; then
        echo "curl is required to download the update files." >&2
        exit 1
    fi
    BOOTSTRAP_DIR="$(mktemp -d)"
    trap 'rm -rf "$BOOTSTRAP_DIR"' EXIT
    if ! curl -fsSL "https://github.com/Kinsman4249/debian-security-alerting/archive/${REF}.tar.gz" \
        | tar -xz -C "$BOOTSTRAP_DIR"; then
        echo "Failed to download or extract the updater files." >&2
        exit 1
    fi
    BOOTSTRAP_SCRIPT="$(ls -1 "$BOOTSTRAP_DIR"/*/update.sh 2>/dev/null | head -1 || true)"
    if [[ -z "$BOOTSTRAP_SCRIPT" ]]; then
        echo "Downloaded archive did not contain update.sh." >&2
        exit 1
    fi
    bash "$BOOTSTRAP_SCRIPT"
    exit $?
fi

CONF="/etc/security-scan-alert.conf"
TIMER="/etc/systemd/system/security-scan-alert.timer"
CRON="/etc/cron.d/apt-auto-update"
REBOOT_CONF="/etc/apt/apt.conf.d/60auto-reboot"

if [[ ! -f "$CONF" || ! -f /usr/local/bin/security-scan-alert.sh ]]; then
    echo "Existing install not found; run install.sh first." >&2
    exit 1
fi

# Read current environment-specific settings before rewriting templates.
scan_time=""
if [[ -f "$TIMER" ]]; then
    scan_time="$(sed -n 's/^OnCalendar=\*-\*-\* \([0-9][0-9]:[0-9][0-9]\):00$/\1/p' "$TIMER" | head -1 || true)"
fi
scan_time="${scan_time:-03:40}"

reboot_time=""
if [[ -f "$REBOOT_CONF" ]]; then
    reboot_time="$(sed -n 's/^Unattended-Upgrade::Automatic-Reboot-Time "\([^"]*\)";$/\1/p' "$REBOOT_CONF" | head -1 || true)"
fi
reboot_time="${reboot_time:-now}"
if [[ "$reboot_time" == "now" ]]; then
    reboot_note="Reboot immediately after an update needs it."
else
    reboot_note="Reboot at ${reboot_time} UTC after an update needs it."
fi

cron_schedule=""
if [[ -f "$CRON" ]]; then
    cron_schedule="$(awk '/\/usr\/local\/bin\/apt-auto-update\.sh/ {print $1" "$2" "$3" "$4" "$5; exit}' "$CRON" || true)"
fi
cron_schedule="${cron_schedule:-0 */6 * * *}"

echo "[1/4] Updating installed scripts..."
install -o root -g root -m 755 "$REPO_DIR/bin/security-scan-alert.sh" /usr/local/bin/security-scan-alert.sh
install -o root -g root -m 755 "$REPO_DIR/bin/apt-auto-update.sh" /usr/local/bin/apt-auto-update.sh

echo "[2/4] Updating systemd and config templates..."
install -o root -g root -m 644 "$REPO_DIR/systemd/security-scan-alert.service" /etc/systemd/system/security-scan-alert.service
sed -e "s|__SCAN_TIME__|${scan_time}|g" \
    "$REPO_DIR/systemd/security-scan-alert.timer" > "$TIMER"
chmod 644 "$TIMER"
if [[ -f "$CRON" ]]; then
    sed -e "s|__CRON_SCHEDULE__|${cron_schedule}|g" \
        "$REPO_DIR/cron/apt-auto-update" > "$CRON"
    chmod 644 "$CRON"
fi
if [[ -f "$REBOOT_CONF" ]]; then
    sed -e "s|__REBOOT_TIME__|${reboot_time}|g" \
        -e "s|__REBOOT_NOTE__|${reboot_note}|g" \
        "$REPO_DIR/apt/60auto-reboot" > "$REBOOT_CONF"
    chmod 644 "$REBOOT_CONF"
fi
install -d -o root -g root -m 755 /etc/systemd/journald.conf.d
journald_conf="/etc/systemd/journald.conf.d/size.conf"
journald_changed=0
if ! cmp -s "$REPO_DIR/systemd/journald-size.conf" "$journald_conf" 2>/dev/null; then
    install -o root -g root -m 644 "$REPO_DIR/systemd/journald-size.conf" "$journald_conf"
    journald_changed=1
fi
install -o root -g root -m 644 "$REPO_DIR/logrotate/security-scan-alert" /etc/logrotate.d/security-scan-alert

echo "[3/4] Enabling the ClamAV signature updater..."
if systemctl cat clamav-freshclam.service >/dev/null 2>&1; then
    systemctl enable clamav-freshclam.service 2>/dev/null || true
    # Refresh now if the database is stale and no updater is running.
    if command -v freshclam >/dev/null 2>&1 && ! systemctl is-active --quiet clamav-freshclam.service 2>/dev/null; then
        db_file="$(ls -t /var/lib/clamav/*.cvd /var/lib/clamav/*.cld 2>/dev/null | head -1 || true)"
        db_age=999
        if [[ -n "$db_file" ]]; then
            db_age=$(( ( $(date +%s) - $(stat -c %Y "$db_file") ) / 86400 ))
        fi
        if [[ -z "$db_file" || $db_age -gt 7 ]]; then
            timeout 300 freshclam --quiet >/dev/null 2>&1 || true
        fi
    fi
    systemctl start clamav-freshclam.service 2>/dev/null || true
else
    echo "WARNING: clamav-freshclam.service is not installed; ClamAV signatures may be stale." >&2
fi

echo "[4/4] Reloading systemd..."
systemctl daemon-reload
if (( journald_changed )); then
    systemctl restart systemd-journald
fi
systemctl enable --now security-scan-alert.timer 2>/dev/null || true

echo
echo "Update complete. Alert settings and schedules were preserved."
echo "ClamAV updater: $(systemctl is-enabled clamav-freshclam.service 2>/dev/null || true) / $(systemctl is-active clamav-freshclam.service 2>/dev/null || true)"
echo "Scan timer:     $(systemctl is-enabled security-scan-alert.timer 2>/dev/null || true) / $(systemctl is-active security-scan-alert.timer 2>/dev/null || true)"
