#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

require_root
require_ubuntu

step "Scheduling daily database backups"

install -d -m 0700 /srv/backups

if [[ ! -x "$SCRIPT_DIR/backup_databases.sh" ]]; then
    error "backup_databases.sh is missing or not executable in $SCRIPT_DIR"
    exit 1
fi

# The unit has to name an absolute path, and the toolkit's location is only known
# at install time, so the template carries a placeholder.
service_temp="$(mktemp)"
sed "s|__SCRIPT_DIR__|$SCRIPT_DIR|g" \
    "$SCRIPT_DIR/templates/dpm-db-backup.service" > "$service_temp"
install -m 0644 "$service_temp" /etc/systemd/system/dpm-db-backup.service
rm -f "$service_temp"

install -m 0644 "$SCRIPT_DIR/templates/dpm-db-backup.timer" \
    /etc/systemd/system/dpm-db-backup.timer

systemctl daemon-reload
systemctl enable --now dpm-db-backup.timer

# Enabling a timer says nothing about whether the job itself runs, so verify the
# unit loads and report when it will next fire.
systemd-analyze verify /etc/systemd/system/dpm-db-backup.service
systemctl list-timers --all dpm-db-backup.timer --no-pager

success "Daily Postgres backups are scheduled at 02:30 into /srv/backups."
info "Run one now with: sudo bash $SCRIPT_DIR/manage.sh backup"
warning "These dumps stay on the same disk as the databases. Copy them off this"
warning "host before you rely on them as real backups."
