#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

require_root

SITES_ROOT="${SITES_ROOT:-/srv/sites}"
BACKUP_ROOT="${BACKUP_ROOT:-/srv/backups}"
KEEP_DUMPS="${KEEP_DUMPS:-14}"
# Images whose name marks the service as something pg_dumpall can talk to.
DB_IMAGE_PATTERN="${DB_IMAGE_PATTERN:-postgres|postgis|timescale}"

if [[ ! "$KEEP_DUMPS" =~ ^[0-9]+$ ]] || (( KEEP_DUMPS < 1 )); then
    error "KEEP_DUMPS must be a positive number."
    exit 1
fi

for required_command in docker jq gzip; do
    if ! command -v "$required_command" >/dev/null 2>&1; then
        error "Missing required command: $required_command"
        exit 1
    fi
done

install -d -m 0700 "$BACKUP_ROOT"

dumped=0
skipped=0
failed=0

shopt -s nullglob
for site_dir in "$SITES_ROOT"/*/; do
    project="$(basename "$site_dir")"

    compose_file=""
    for candidate in docker-compose.yml docker-compose.yaml compose.yml compose.yaml; do
        if [[ -f "$site_dir$candidate" ]]; then
            compose_file="$candidate"
            break
        fi
    done
    if [[ -z "$compose_file" ]]; then
        continue
    fi

    # config resolves .env, so image names and POSTGRES_USER arrive expanded.
    config_json=""
    if ! config_json="$(cd "$site_dir" && docker compose -f "$compose_file" config --format json 2>/dev/null)"; then
        warning "$project: Compose configuration could not be read; skipping."
        (( skipped += 1 ))
        continue
    fi

    mapfile -t db_services < <(
        jq -r --arg pattern "$DB_IMAGE_PATTERN" \
            '.services | to_entries[] | select((.value.image // "") | test($pattern; "i")) | .key' \
            <<< "$config_json"
    )
    if (( ${#db_services[@]} == 0 )); then
        continue
    fi

    mapfile -t running_services < <(cd "$site_dir" && docker compose -f "$compose_file" ps --services --status running 2>/dev/null)

    for service in "${db_services[@]}"; do
        service_running="no"
        for running in "${running_services[@]}"; do
            if [[ "$running" == "$service" ]]; then
                service_running="yes"
                break
            fi
        done
        if [[ "$service_running" != "yes" ]]; then
            warning "$project/$service: container is not running; skipping."
            (( skipped += 1 ))
            continue
        fi

        db_user="$(jq -r --arg s "$service" '.services[$s].environment.POSTGRES_USER // "postgres"' <<< "$config_json")"
        target_dir="$BACKUP_ROOT/$project"
        install -d -m 0700 "$target_dir"
        stamp="$(date +%Y%m%d_%H%M%S)"
        final="$target_dir/${project}-${service}-${stamp}.sql.gz"
        partial="$final.partial"

        # pg_dumpall captures every database plus roles. A partial name until the
        # pipeline succeeds means a truncated dump is never mistaken for a backup.
        if (cd "$site_dir" && docker compose -f "$compose_file" exec -T "$service" \
                pg_dumpall -U "$db_user" --clean --if-exists) 2>/dev/null | gzip -9 > "$partial"; then
            if [[ -s "$partial" ]]; then
                chmod 0600 "$partial"
                mv "$partial" "$final"
                success "$project/$service -> $final ($(du -h "$final" | cut -f1))"
                (( dumped += 1 ))
            else
                error "$project/$service: dump was empty."
                rm -f "$partial"
                (( failed += 1 ))
            fi
        else
            error "$project/$service: pg_dumpall failed (user '$db_user')."
            rm -f "$partial"
            (( failed += 1 ))
        fi

        # Retention is per project and service, so one busy site cannot evict another's history.
        mapfile -t stale < <(find "$target_dir" -maxdepth 1 -type f \
            -name "${project}-${service}-*.sql.gz" -printf '%T@ %p\n' 2>/dev/null \
            | sort -rn | tail -n "+$((KEEP_DUMPS + 1))" | cut -d' ' -f2-)
        for old_dump in "${stale[@]}"; do
            rm -f "$old_dump"
            info "Removed old dump: $(basename "$old_dump")"
        done
    done
done
shopt -u nullglob

echo
echo "Dumped: $dumped   Skipped: $skipped   Failed: $failed"
echo "Keeping the newest $KEEP_DUMPS dumps per database under $BACKUP_ROOT."

if (( failed > 0 )); then
    exit 1
fi
if (( dumped == 0 )); then
    warning "No databases were backed up. Deploy a project with a Postgres service first."
fi
