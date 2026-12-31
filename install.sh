#!/usr/bin/env bash
# install.sh - configure a Debian 12 server with:
#   * daily security scans (debsums, chkrootkit, rkhunter, ClamAV) that email
#     findings through the SMTP2GO HTTP API
#   * unattended-upgrades with automatic reboot for kernel/security updates
#   * a 6-hourly apt-get update + upgrade cron job
#
# Interactive by default. Values can also be pre-set in the environment:
#   ALERT_FROM, ALERT_TO, SMTP2GO_API_KEY, REBOOT_TIME, UPDATE_CRON, SCAN_TIME

set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Run as root: sudo bash install.sh" >&2
    exit 1
fi
if ! command -v systemctl >/dev/null 2>&1; then
    echo "This installer requires systemd." >&2
    exit 1
fi
if [[ -r /etc/os-release ]] && ! grep -q '^ID=debian' /etc/os-release; then
    echo "Warning: this installer targets Debian 12 (bookworm); continuing anyway." >&2
fi

# Interactive prompts need a terminal even when the script arrives on stdin
# (for example: curl -fsSL <install.sh url> | sudo bash).
if [[ ! -t 0 && -r /dev/tty ]]; then
    exec < /dev/tty
fi

# If this script was fetched on its own, the helper files are not next to it.
# Download the repo tarball and run the copy that contains them.
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || true)"
if [[ -n "$SELF_DIR" && -f "$SELF_DIR/apt/60auto-reboot" && -f "$SELF_DIR/bin/security-scan-alert.sh" ]]; then
    REPO_DIR="$SELF_DIR"
else
    REF="${INSTALL_REF:-main}"
    echo "Downloading installer files from GitHub (${REF})..."
    if ! command -v curl >/dev/null 2>&1; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update
        apt-get install -y --no-install-recommends curl ca-certificates
    fi
    BOOTSTRAP_DIR="$(mktemp -d)"
    trap 'rm -rf "$BOOTSTRAP_DIR"' EXIT
    if ! curl -fsSL "https://github.com/Kinsman4249/debian-security-alerting/archive/${REF}.tar.gz" \
        | tar -xz -C "$BOOTSTRAP_DIR"; then
        echo "Failed to download or extract the installer files." >&2
        exit 1
    fi
    BOOTSTRAP_SCRIPT="$(ls -1 "$BOOTSTRAP_DIR"/*/install.sh 2>/dev/null | head -1 || true)"
    if [[ -z "$BOOTSTRAP_SCRIPT" ]]; then
        echo "Downloaded archive did not contain install.sh." >&2
        exit 1
    fi
    bash "$BOOTSTRAP_SCRIPT"
    exit $?
fi

prompt() {
    if [[ ! -t 0 ]]; then
        echo "No terminal available for prompts; pre-set ALERT_FROM, ALERT_TO, SMTP2GO_API_KEY, REBOOT_TIME, SCAN_TIME and UPDATE_CRON in the environment." >&2
        exit 1
    fi
    local __var="$1" __q="$2" __def="${3:-}" __ans
    while :; do
        if [[ -n "$__def" ]]; then
            read -r -p "$__q [$__def]: " __ans || true
            __ans="${__ans:-$__def}"
        else
            read -r -p "$__q: " __ans || true
        fi
        if [[ -n "$__ans" ]]; then
            printf -v "$__var" '%s' "$__ans"
            return 0
        fi
        echo "A value is required."
    done
}

prompt_secret() {
    if [[ ! -t 0 ]]; then
        echo "No terminal available for prompts; pre-set SMTP2GO_API_KEY in the environment." >&2
        exit 1
    fi
    local __var="$1" __q="$2" __ans
    while :; do
        read -r -s -p "$__q: " __ans || true
        echo
        if [[ -n "$__ans" ]]; then
            printf -v "$__var" '%s' "$__ans"
            return 0
        fi
        echo "A value is required."
    done
}

prompt_yesno() {
    local __q="$1" __def="${2:-y}" __ans
    if [[ ! -t 0 ]]; then
        if [[ "${ASSUME_YES:-0}" == "1" ]]; then
            [[ "$__def" =~ ^[Yy] ]]
            return $?
        fi
        echo "No terminal available for prompts; run interactively or set ASSUME_YES=1 with all settings in the environment." >&2
        exit 1
    fi
    while :; do
        read -r -p "$__q [${__def}] " __ans || true
        __ans="${__ans:-$__def}"
        case "${__ans,,}" in
            y|yes) return 0 ;;
            n|no) return 1 ;;
            *) echo "Please answer y or n." ;;
        esac
    done
}

valid_email() { [[ "$1" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]]; }
valid_hhmm() { [[ "$1" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; }

# ---- Gather settings -------------------------------------------------------
if [[ -z "${ALERT_TO:-}" ]]; then
    while :; do
        prompt ALERT_TO "Alert recipient email (e.g. you@example.com)" ""
        valid_email "$ALERT_TO" && break
        echo "That does not look like an email address."
    done
fi
if [[ -z "${ALERT_FROM:-}" ]]; then
    while :; do
        prompt ALERT_FROM "Sender email (must be verified at SMTP2GO)" ""
        valid_email "$ALERT_FROM" && break
        echo "That does not look like an email address."
    done
fi
if [[ -z "${SMTP2GO_API_KEY:-}" ]]; then
    prompt_secret SMTP2GO_API_KEY "SMTP2GO API key"
fi
if [[ -z "${REBOOT_TIME:-}" ]]; then
    while :; do
        prompt REBOOT_TIME 'Auto-reboot time: "now" or HH:MM (UTC)' "now"
        [[ "$REBOOT_TIME" == "now" ]] && break
        valid_hhmm "$REBOOT_TIME" && break
        echo 'Enter "now" or a 24-hour time like 03:30.'
    done
fi
if [[ -z "${SCAN_TIME:-}" ]]; then
    while :; do
        prompt SCAN_TIME "Daily security scan time (HH:MM, UTC)" "03:40"
        valid_hhmm "$SCAN_TIME" && break
        echo "Enter a 24-hour time like 03:40."
    done
fi
if [[ -z "${UPDATE_CRON:-}" ]]; then
    prompt UPDATE_CRON "apt update/upgrade cron schedule (5 cron fields)" "0 */6 * * *"
fi

echo
echo "About to configure this host:"
echo "  Alert sender:      $ALERT_FROM"
echo "  Alert recipient:   $ALERT_TO"
echo "  Auto-reboot after updates: $REBOOT_TIME (UTC)"
echo "  Daily security scan:       $SCAN_TIME (UTC)"
echo "  apt update/upgrade cron:   $UPDATE_CRON"
echo
prompt_yesno "Proceed?" y || { echo "Aborted."; exit 0; }

export DEBIAN_FRONTEND=noninteractive

# ---- Packages ---------------------------------------------------------------
echo "[1/6] Installing packages..."
apt-get update
apt-get install -y --no-install-recommends \
    unattended-upgrades debsums rkhunter chkrootkit clamav curl ca-certificates

# Debian ships the ClamAV signature updater disabled; enable it so daily scans
# do not keep alerting about stale signatures.
systemctl enable --now clamav-freshclam.service 2>/dev/null || true

# ---- Unattended upgrades with automatic reboot ------------------------------
echo "[2/6] Configuring unattended-upgrades and automatic reboot..."
printf '%s\n' \
    'APT::Periodic::Update-Package-Lists "1";' \
    'APT::Periodic::Unattended-Upgrade "1";' \
    > /etc/apt/apt.conf.d/20auto-upgrades

if [[ "$REBOOT_TIME" == "now" ]]; then
    reboot_note="Reboot immediately after an update needs it."
else
    reboot_note="Reboot at ${REBOOT_TIME} UTC after an update needs it."
fi
sed -e "s|__REBOOT_TIME__|${REBOOT_TIME}|g" \
    -e "s|__REBOOT_NOTE__|${reboot_note}|g" \
    "$REPO_DIR/apt/60auto-reboot" > /etc/apt/apt.conf.d/60auto-reboot
chmod 644 /etc/apt/apt.conf.d/60auto-reboot
systemctl enable --now apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true

# ---- 6-hourly apt update/upgrade cron ---------------------------------------
echo "[3/6] Installing apt update/upgrade cron job..."
if prompt_yesno "Install the scheduled apt update/upgrade cron job?" y; then
    install -o root -g root -m 755 "$REPO_DIR/bin/apt-auto-update.sh" /usr/local/bin/apt-auto-update.sh
    sed -e "s|__CRON_SCHEDULE__|${UPDATE_CRON}|g" \
        "$REPO_DIR/cron/apt-auto-update" > /etc/cron.d/apt-auto-update
    chmod 644 /etc/cron.d/apt-auto-update
    systemctl enable --now cron 2>/dev/null || true
fi

# ---- Security scan + SMTP2GO alerting ---------------------------------------
echo "[4/6] Installing security scan and email alerts..."
install -d -o root -g root -m 700 /etc/security-scan-alert
printf '%s\n' "$SMTP2GO_API_KEY" > /etc/security-scan-alert/smtp2go_api_key
chmod 600 /etc/security-scan-alert/smtp2go_api_key

printf '%s\n' \
    'SMTP2GO_API_KEY_FILE="/etc/security-scan-alert/smtp2go_api_key"' \
    'SMTP2GO_API_URL="https://api.smtp2go.com/v3/email/send"' \
    "ALERT_FROM=\"${ALERT_FROM}\"" \
    "ALERT_TO=\"${ALERT_TO}\"" \
    > /etc/security-scan-alert.conf
chmod 600 /etc/security-scan-alert.conf

install -o root -g root -m 755 "$REPO_DIR/bin/security-scan-alert.sh" /usr/local/bin/security-scan-alert.sh
install -o root -g root -m 644 "$REPO_DIR/systemd/security-scan-alert.service" /etc/systemd/system/security-scan-alert.service
sed -e "s|__SCAN_TIME__|${SCAN_TIME}|g" \
    "$REPO_DIR/systemd/security-scan-alert.timer" > /etc/systemd/system/security-scan-alert.timer
chmod 644 /etc/systemd/system/security-scan-alert.timer

# The stock chkrootkit timer is redundant now that the scan wrapper runs it.
systemctl disable --now chkrootkit.timer 2>/dev/null || true

systemctl daemon-reload
systemctl enable --now security-scan-alert.timer

if prompt_yesno "Send a test alert email now?" y; then
    if /usr/local/bin/security-scan-alert.sh --test; then
        echo "Test email accepted by SMTP2GO."
    else
        echo "WARNING: test email failed. Check /var/log/security-scan-alert.log and the API key/sender." >&2
    fi
fi

# ---- Log rotation and journald size cap -------------------------------------
echo "[5/6] Configuring log rotation and journald size cap..."
install -d -o root -g root -m 755 /etc/systemd/journald.conf.d
install -o root -g root -m 644 "$REPO_DIR/systemd/journald-size.conf" /etc/systemd/journald.conf.d/size.conf
install -o root -g root -m 644 "$REPO_DIR/logrotate/security-scan-alert" /etc/logrotate.d/security-scan-alert
systemctl restart systemd-journald
journalctl --vacuum-size=200M >/dev/null 2>&1 || true

# ---- Apply pending updates and reboot if a kernel update is waiting ---------
echo "[6/6] Applying pending updates..."
if prompt_yesno "Run a full package upgrade now?" y; then
    apt-get -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" full-upgrade
fi

reboot_needed=0
if [[ -e /var/run/reboot-required ]]; then
    reboot_needed=1
fi
running_kernel="$(uname -r)"
newest_vmlinuz="$(ls -1 /boot/vmlinuz-* 2>/dev/null | sort -V | tail -1 || true)"
newest_kernel=""
if [[ -n "$newest_vmlinuz" ]]; then
    newest_kernel="$(basename "$newest_vmlinuz")"
    newest_kernel="${newest_kernel#vmlinuz-}"
fi
if [[ -n "$newest_kernel" && "$newest_kernel" != "$running_kernel" ]]; then
    reboot_needed=1
fi

if (( reboot_needed )); then
    echo "Running kernel: $running_kernel"
    [[ -n "$newest_kernel" ]] && echo "Newest kernel:  $newest_kernel"
    if prompt_yesno "A reboot is required to activate the newest kernel. Reboot now?" y; then
        systemctl reboot
        exit 0
    fi
fi

echo
echo "Done. Daily scans run at ${SCAN_TIME} UTC and email ${ALERT_TO} only when findings exist."
echo "Logs: /var/log/security-scan-alert.log, /var/log/apt-auto-update.log"
