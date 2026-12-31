#!/usr/bin/env bash
# Daily security scan wrapper: runs debsums, chkrootkit, rkhunter and a
# ClamAV scan, then emails any findings through the SMTP2GO HTTP API.
# Run with --test to send a test email regardless of scan results.

set -uo pipefail

CONF="/etc/security-scan-alert.conf"
LOG="/var/log/security-scan-alert.log"
LOCK="/run/lock/security-scan-alert.lock"

# shellcheck disable=SC1090
source "$CONF"

# Only one scan at a time: skip if a previous run is still going.
exec 9>"$LOCK"
flock -n 9 || exit 0

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FINDINGS="$TMP/findings.txt"
: > "$FINDINGS"

log() { echo "$(date -Is) $*" >> "$LOG"; }

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

send_email() {
    local subject="$1" body="$2"
    local api_key payload http_code response

    if ! api_key="$(cat "$SMTP2GO_API_KEY_FILE" 2>/dev/null)" || [[ -z "$api_key" ]]; then
        log "ERROR: cannot read SMTP2GO API key from $SMTP2GO_API_KEY_FILE"
        return 1
    fi

    payload="$(printf '{"api_key":"%s","sender":"%s","to":["%s"],"subject":"%s","text_body":"%s"}' \
        "$(json_escape "$api_key")" \
        "$(json_escape "$ALERT_FROM")" \
        "$(json_escape "$ALERT_TO")" \
        "$(json_escape "$subject")" \
        "$(json_escape "$body")")"

    # Send the key in the request body via stdin so it never appears in ps.
    response="$(printf '%s' "$payload" | curl --silent --show-error \
        --max-time 30 \
        --request POST "$SMTP2GO_API_URL" \
        --header "Content-Type: application/json" \
        --data @- \
        --write-out $'\n%{http_code}' 2>&1)"
    http_code="${response##*$'\n'}"
    if [[ "$http_code" != "200" ]]; then
        log "ERROR: smtp2go API returned HTTP ${http_code:-000}: ${response:0:300}"
        return 1
    fi
    log "alert email sent to $ALERT_TO (HTTP 200)"
    return 0
}

if [[ "${1:-}" == "--test" ]]; then
    send_email "[$(hostname)] Security alert test" \
        "This is a test alert from $(hostname). Automatic security scan alerts to $ALERT_TO are working."
    exit $?
fi

log "scan start"

# 1. Package file integrity: any output from debsums -s is a mismatch.
if command -v debsums >/dev/null 2>&1; then
    debsums -s > "$TMP/debsums" 2>&1 || true
    if [[ -s "$TMP/debsums" ]]; then
        {
            echo "== debsums: package file checksum mismatches =="
            head -100 "$TMP/debsums"
            echo
        } >> "$FINDINGS"
    fi
else
    echo "== debsums is not installed (package integrity not checked) ==" >> "$FINDINGS"
fi

# 2. chkrootkit: keep suspicious lines, drop clean output and the known
# systemd-networkd AF_PACKET false positive.
if command -v chkrootkit >/dev/null 2>&1; then
    chkrootkit > "$TMP/chkrootkit" 2>&1 || true
    grep -iE "infected|vulnerable|suspicious|warning|packet sniffer|found" "$TMP/chkrootkit" \
        | grep -viE "not infected|not found|nothing found|nothing detected|no .* found|not tested|Checking .sniffer|WARNING: Output from ifpromisc|no packet sniffer sockets|/usr/lib/systemd/systemd-networkd" \
        > "$TMP/chk_findings" || true
    if [[ -s "$TMP/chk_findings" ]]; then
        {
            echo "== chkrootkit findings =="
            head -100 "$TMP/chk_findings"
            echo
        } >> "$FINDINGS"
    fi
fi

# 3. rkhunter: extract warnings and any rootkit match, ignoring the known
# benign entries (clamav user created by the scanner install, PermitRootLogin
# unset in the main sshd_config because the effective setting is set
# elsewhere, and systemd-resolved's own resolv.conf backup).
if command -v rkhunter >/dev/null 2>&1; then
    rkhunter --check --sk --nocolors --logfile "$TMP/rkhunter.log" >/dev/null 2>&1 || true
    grep -E "Warning:|Possible rootkits: *[1-9]|Rootkit.*\[ Found \]" "$TMP/rkhunter.log" 2>/dev/null \
        | grep -viE "User 'clamav' has been added|Group 'clamav' has been added|SSH configuration option 'PermitRootLogin' has not been set|Hidden file found: /etc/\.resolv\.conf\.systemd-resolved\.bak" \
        > "$TMP/rk_findings" || true
    if [[ -s "$TMP/rk_findings" ]]; then
        {
            echo "== rkhunter findings =="
            head -100 "$TMP/rk_findings"
            echo
        } >> "$FINDINGS"
    fi
fi

# 4. ClamAV: try one refresh when the database is missing or stale and the
# updater daemon is not running, then warn if signatures are still missing or
# stale, and scan user, config, web, app and temp directories.
if command -v clamscan >/dev/null 2>&1; then
    db_file="$(ls -t /var/lib/clamav/*.cvd /var/lib/clamav/*.cld 2>/dev/null | head -1 || true)"
    db_age=999
    if [[ -n "$db_file" ]]; then
        db_age=$(( ( $(date +%s) - $(stat -c %Y "$db_file") ) / 86400 ))
    fi
    if command -v freshclam >/dev/null 2>&1 \
        && [[ -z "$db_file" || $db_age -gt 7 ]] \
        && ! systemctl is-active --quiet clamav-freshclam.service 2>/dev/null; then
        timeout 300 freshclam --quiet >/dev/null 2>&1 || true
        db_file="$(ls -t /var/lib/clamav/*.cvd /var/lib/clamav/*.cld 2>/dev/null | head -1 || true)"
    fi
    if [[ -z "$db_file" ]]; then
        echo "== ClamAV: no signature database found in /var/lib/clamav ==" >> "$FINDINGS"
    else
        db_age=$(( ( $(date +%s) - $(stat -c %Y "$db_file") ) / 86400 ))
        if (( db_age > 7 )); then
            echo "== ClamAV: signature database is ${db_age} days old ==" >> "$FINDINGS"
        fi

        clamscan -r -i \
            --exclude-dir='^/proc' --exclude-dir='^/sys' --exclude-dir='^/dev' \
            /home /root /tmp /var/tmp /etc /var/www /usr/share/nginx/html \
            /usr/local /srv /var/spool > "$TMP/clamscan" 2>&1
        clam_rc=$?
        if (( clam_rc == 1 )); then
            {
                echo "== ClamAV: infected files detected =="
                grep -i "FOUND" "$TMP/clamscan" | head -100
                echo
            } >> "$FINDINGS"
        elif (( clam_rc > 1 )); then
            {
                echo "== ClamAV: scan error (exit $clam_rc) =="
                tail -20 "$TMP/clamscan"
                echo
            } >> "$FINDINGS"
        fi
    fi
fi

# 5. Failed systemd units.
failed_units="$(systemctl --failed --no-legend --no-pager 2>/dev/null || true)"
# systemd-networkd-wait-online can fail during boot when cloud-init brings the
# interface up after the 120s wait. Ignore that stale failure only when a
# default route exists; a host with no default route still alerts.
if [[ -n "$failed_units" ]] && ip route show default 2>/dev/null | grep -q .; then
    failed_units="$(printf '%s\n' "$failed_units" | grep -vF 'systemd-networkd-wait-online.service' || true)"
fi
if [[ -n "$failed_units" ]]; then
    {
        echo "== Failed systemd units =="
        echo "$failed_units"
        echo
    } >> "$FINDINGS"
fi

if [[ -s "$FINDINGS" ]]; then
    subject="[$(hostname)] Security scan alert: $(date -u +%F)"
    body="Security scan on $(hostname) at $(date -Is) reported the findings below.

$(cat "$FINDINGS")
--
Automatic alert from /usr/local/bin/security-scan-alert.sh"
    log "findings found:"
    sed 's/^/  /' "$FINDINGS" >> "$LOG"
    send_email "$subject" "$body" || true
else
    log "scan complete: no findings"
fi
