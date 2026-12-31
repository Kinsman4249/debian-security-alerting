# Changelog

All notable changes to this project are documented in this file.

The format follows [Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [1.1.0] - 2026-12-30

### Added

- One-shot update script (`update.sh`, documented in the README) that refreshes installed scripts and config templates while preserving alert settings, API key, scan time, reboot time, and apt cron schedule.

### Fixed

- Enabled `clamav-freshclam.service` in `install.sh` and `update.sh`, and refreshed a missing or stale ClamAV database once in the scanner before alerting, so signatures stay current.
- Ignored `systemd-networkd-wait-online.service` in failed-systemd-unit findings when the host has a default route; genuine offline failures still alert.

## [1.0.2] - 2026-12-19

### Added

- One-shot install without cloning: `curl -fsSL https://raw.githubusercontent.com/Kinsman4249/debian-security-alerting/main/install.sh | sudo bash`.
- `install.sh` self-bootstraps by downloading the repo tarball (`INSTALL_REF` selects branch/tag, default `main`) when the helper files are not present next to it.
- `ASSUME_YES=1` env option for fully non-interactive runs when all settings are pre-set; prompts read from `/dev/tty` when the script is piped and a terminal is available.
- README documents the curl and `gh api` tarball one-liners.

## [1.0.1] - 2026-12-19

### Added

- Log size guardrails: `systemd/journald-size.conf` caps the journal at 200 MB (500 MB free-space floor, 14-day retention), and `logrotate/security-scan-alert` rotates the scanner and apt cron logs weekly with compression.
- `systemd/journald-size.conf` and `logrotate/security-scan-alert` are installed by `install.sh`.

## [1.0.0] - 2026-12-19

### Added

- Interactive `install.sh` that configures Debian 12 security scanning, SMTP2GO email alerts, unattended-upgrade automatic reboots, and a scheduled apt update/upgrade cron.
- `bin/security-scan-alert.sh`: runs `debsums`, `chkrootkit`, `rkhunter`, and ClamAV scans plus a failed-systemd-unit check, and emails findings through the SMTP2GO HTTP API only when something is found.
- `bin/apt-auto-update.sh` and `cron/apt-auto-update`: 6-hourly `apt-get update` + `upgrade` with an `flock` overlap guard.
- `systemd/security-scan-alert.service` and `systemd/security-scan-alert.timer`: daily scan schedule (default 03:40 UTC) with persistent catch-up.
- `apt/60auto-reboot`: enables `Unattended-Upgrade::Automatic-Reboot`, with configurable reboot time, and removes unused kernel packages and dependencies after updates.
- README covering install, installed files, configuration, usage, and uninstall steps.
