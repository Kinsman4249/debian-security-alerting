#!/bin/sh
# Auto apt update + upgrade, run from /etc/cron.d/apt-auto-update
# Skips if another instance is already running.
exec 9>/run/lock/apt-auto-update.lock
flock -n 9 || exit 0

export DEBIAN_FRONTEND=noninteractive

apt-get update -y
apt-get -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" upgrade
