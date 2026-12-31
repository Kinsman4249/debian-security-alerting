# debian-security-alerting

Set up a Debian 12 server with daily security scans, SMTP2GO email alerts,
automatic reboots after kernel updates, and a scheduled apt update/upgrade cron.

## What it does

- **Daily security scans** (systemd timer, default 03:40 UTC, randomized by up
  to 15 minutes):
  - `debsums -s` for package file checksum mismatches
  - `chkrootkit` for rootkits and sniffers (known `systemd-networkd` false
    positive filtered out)
  - `rkhunter --check` for rootkits, suspicious files, and system warnings
  - `clamscan` over `/home`, `/root`, `/tmp`, `/var/tmp`, `/etc`, `/var/www`,
    `/usr/share/nginx/html`, `/usr/local`, `/srv`, and `/var/spool`
  - failed systemd units
- **Email alerts through the SMTP2GO HTTP API** (`POST /v3/email/send`) only
  when a scan finds something. Clean runs send nothing and are recorded in
  `/var/log/security-scan-alert.log`.
- **Automatic reboot on kernel updates** via `unattended-upgrades`:
  Debian stable and security updates install automatically, and the host
  reboots when an update needs it. The reboot time is configurable (`now` or a
  fixed UTC time), old kernels and unused dependencies are removed.
- **6-hourly apt update/upgrade cron** (`/etc/cron.d/apt-auto-update`) so
  third-party apt repositories are also refreshed and upgraded, with an
  `flock` guard against overlapping runs.
- **Log size guardrails**: caps the systemd journal at 200 MB (14-day
  retention, 500 MB free-space floor) and adds weekly compression/rotation for
  the scanner and apt cron logs.

## Requirements

- Debian 12 (bookworm), root access, systemd.
- An SMTP2GO account with a verified sender address and an API key.

## Install

### One-line install (no clone)

Run directly on the server with `curl`:

```sh
curl -fsSL https://raw.githubusercontent.com/Kinsman4249/debian-security-alerting/main/install.sh | sudo bash
```

`install.sh` notices that the helper files are not next to it, downloads the
repo tarball, and runs the copy inside it. To test a specific branch or tag,
set `INSTALL_REF`, for example `INSTALL_REF=v1.1.0`.

Or fetch the tarball with the GitHub CLI (no git clone):

```sh
tmp=$(mktemp -d) && gh api repos/Kinsman4249/debian-security-alerting/tarball/main \
  | tar -xz -C "$tmp" && sudo bash "$tmp"/*/install.sh
```

### Update an existing install

Run this one-shot command on the server. It updates the installed scripts and
config templates without prompts, enables the ClamAV signature updater, and
keeps the existing alert addresses, API key, scan time, reboot time, and apt
cron schedule:

```sh
curl -fsSL https://raw.githubusercontent.com/Kinsman4249/debian-security-alerting/main/update.sh | sudo bash
```

Set `UPDATE_REF` to a branch or tag to test a specific ref, for example
`UPDATE_REF=main`.

### From a clone

```sh
git clone https://github.com/Kinsman4249/debian-security-alerting.git
cd debian-security-alerting
sudo bash install.sh
```

The installer prompts for:

- Alert recipient email address
- Sender email address (verified at SMTP2GO)
- SMTP2GO API key (entered hidden)
- Auto-reboot time for `unattended-upgrades`: `now` or `HH:MM` UTC
- Daily scan time (default `03:40` UTC)
- apt update/upgrade cron schedule (default `0 */6 * * *`, every 6 hours)

It then shows a summary and asks for confirmation before changing anything.
At the end it offers a full upgrade and, if a new kernel is waiting, a reboot.

The same values can be pre-set in the environment for non-interactive runs
(add `ASSUME_YES=1` so the yes/no prompts use their defaults):

```sh
sudo ALERT_FROM=alerts@example.com ALERT_TO=you@example.com \
  SMTP2GO_API_KEY=api-... REBOOT_TIME=now SCAN_TIME=03:40 \
  UPDATE_CRON='0 */6 * * *' ASSUME_YES=1 bash install.sh
```

## Files installed

| Path | Purpose |
| --- | --- |
| `/usr/local/bin/security-scan-alert.sh` | Runs the scanners and emails findings |
| `/usr/local/bin/apt-auto-update.sh` | `apt-get update` + `upgrade` wrapper |
| `/etc/security-scan-alert.conf` | Alert sender, recipient, API URL (0600) |
| `/etc/security-scan-alert/smtp2go_api_key` | API key, root-only (0600) |
| `/etc/systemd/system/security-scan-alert.service` | Oneshot scan unit |
| `/etc/systemd/system/security-scan-alert.timer` | Daily scan timer |
| `/etc/cron.d/apt-auto-update` | Scheduled apt update/upgrade |
| `/etc/apt/apt.conf.d/20auto-upgrades` | Enables `unattended-upgrades` |
| `/etc/apt/apt.conf.d/60auto-reboot` | Automatic reboot and cleanup settings |
| `/etc/systemd/journald.conf.d/size.conf` | Caps journald at 200 MB / 14 days |
| `/etc/logrotate.d/security-scan-alert` | Weekly rotation for scanner and apt cron logs |

Logs: `/var/log/security-scan-alert.log` and `/var/log/apt-auto-update.log`.

## Usage

Send a test alert email:

```sh
sudo /usr/local/bin/security-scan-alert.sh --test
```

Run a scan immediately:

```sh
sudo systemctl start security-scan-alert.service
sudo tail -n 50 /var/log/security-scan-alert.log
```

Check the timers:

```sh
systemctl list-timers security-scan-alert.timer apt-daily.timer apt-daily-upgrade.timer
```

## Configuration

- **Reboot time / cleanup**: edit
  `/etc/apt/apt.conf.d/60auto-reboot`. Use
  `Unattended-Upgrade::Automatic-Reboot-Time "now";` for immediate reboots or
  a time like `"03:30"`.
- **Scan schedule**: edit `/etc/systemd/system/security-scan-alert.timer`, then
  run `sudo systemctl daemon-reload`.
- **apt cron schedule**: edit `/etc/cron.d/apt-auto-update`.
- **Alert addresses**: edit `/etc/security-scan-alert.conf` (root-only).
- **Known benign rkhunter warnings**: the scan wrapper ignores the `clamav`
  user/group not existing before the scanner install, an unset
  `PermitRootLogin` in the main `sshd_config` (check `sshd -T` for the
  effective value), and systemd-resolved's own hidden
  `/etc/.resolv.conf.systemd-resolved.bak` backup. All other warnings trigger
  an email.

## Uninstall

```sh
sudo systemctl disable --now security-scan-alert.timer
sudo rm -f /etc/systemd/system/security-scan-alert.service \
  /etc/systemd/system/security-scan-alert.timer \
  /usr/local/bin/security-scan-alert.sh /usr/local/bin/apt-auto-update.sh \
  /etc/cron.d/apt-auto-update /etc/security-scan-alert.conf \
  /etc/apt/apt.conf.d/60auto-reboot \
  /etc/logrotate.d/security-scan-alert \
  /etc/systemd/journald.conf.d/size.conf
sudo rm -rf /etc/security-scan-alert
sudo systemctl daemon-reload
```

Review `/etc/apt/apt.conf.d/20auto-upgrades` if you want to keep or remove
`unattended-upgrades`.

## Notes

- `clamav-freshclam` keeps signatures current automatically (service installed
  with the `clamav` package). `install.sh` and `update.sh` enable
  `clamav-freshclam.service`; if the database is still missing or stale and
  that service is not running, the scan wrapper tries one `freshclam` update
  before alerting. The scan reports an alert if the signature database is
  missing or more than 7 days old.
- `chkrootkit.timer` (enabled by the package) is disabled because the scan
  wrapper runs `chkrootkit` itself and alerts by email.
- The SMTP2GO API key is kept in a separate 0600 file and sent in the HTTP
  request body through `curl --data @-` so it does not appear in the process
  list.
- rkhunter may warn about changed file hashes after legitimate package
  upgrades. Run `sudo rkhunter --propupd` to refresh its baseline after
  reviewing the warning.
- The failed-systemd-unit check ignores
  `systemd-networkd-wait-online.service` when the host has a default route,
  because cloud-init can bring the interface up after the boot-time wait
  times out. A host with no default route still alerts.

## Development

Check scripts without installing:

```sh
bash -n install.sh update.sh bin/security-scan-alert.sh bin/apt-auto-update.sh
```

See [CONTRIBUTING.md](./CONTRIBUTING.md) for the contribution workflow.

## Releases

Push a tag matching `vX.Y.Z` to `main`
(`git tag -a vX.Y.Z -m "Release vX.Y.Z" && git push origin vX.Y.Z`).
CI builds and publishes the GitHub Release automatically.

## Community

- [CONTRIBUTING.md](./CONTRIBUTING.md) - how to report bugs, propose features,
  and submit changes.
- [SECURITY.md](./SECURITY.md) - how to report a vulnerability.
- [CODE_OF_CONDUCT.md](./CODE_OF_CONDUCT.md) - the standards this project
  holds contributors to.
