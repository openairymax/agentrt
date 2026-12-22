#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# heapstore schema version management for `agentrt db`.
#
# The C runtime stores the schema version in <heapstore_root>/.schema_version
# and the registry database at <heapstore_root>/registry/registry.db.
# Root resolution matches heapstore_get_root():
#   AIRY_HEAPSTORE_ROOT > ${AIRY_HOME:-$HOME/.airymaxrt}/data/agentrt/heapstore
# Schema version scheme: MAJOR * 10000 + MINOR * 100 + PATCH (v1.0.0 = 10000),
# matching HEAPSTORE_SCHEMA_VERSION_CURRENT in heapstore_migration.h.

set -eu

CURRENT_VERSION=10000
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MIGRATIONS_DIR="$REPO_ROOT/heapstore/migrations"

resolve_root() {
    if [ -n "${AIRY_HEAPSTORE_ROOT:-}" ]; then
        printf '%s' "$AIRY_HEAPSTORE_ROOT"
        return 0
    fi
    local home
    if [ -n "${AIRY_HOME:-}" ]; then
        home="$AIRY_HOME"
    elif [ -n "${HOME:-}" ]; then
        home="$HOME/.airymaxrt"
    else
        printf 'ERROR: neither AIRY_HOME nor HOME is set\n' >&2
        return 1
    fi
    printf '%s/data/agentrt/heapstore' "$home"
}

read_version() {
    local file="$1"
    if [ ! -f "$file" ]; then
        printf '0'
        return 0
    fi
    local raw
    raw="$(head -n 1 "$file" | tr -d ' \t\r\n')"
    case "$raw" in
        ''|*[!0-9]*)
            printf 'ERROR: corrupt schema version file: %s\n' "$file" >&2
            return 1
            ;;
    esac
    printf '%s' "$raw"
}

write_version() {
    local file="$1" version="$2"
    local tmp="${file}.tmp.$$"
    printf '%s\n' "$version" > "$tmp"
    mv -f "$tmp" "$file"
}

cmd_status() {
    local root db ver state
    root="$(resolve_root)"
    db="$root/registry/registry.db"
    ver="$(read_version "$root/.schema_version")"
    if [ "$ver" = "0" ]; then
        state="uninitialized"
    elif [ "$ver" -lt "$CURRENT_VERSION" ]; then
        state="needs-migration (supported: $CURRENT_VERSION)"
    elif [ "$ver" -eq "$CURRENT_VERSION" ]; then
        state="up-to-date"
    else
        state="newer-than-runtime (supported: $CURRENT_VERSION)"
    fi
    printf 'heapstore root : %s\n' "$root"
    printf 'registry db    : %s (%s)\n' "$db" "$([ -f "$db" ] && echo present || echo absent)"
    printf 'schema version : %s\n' "$ver"
    printf 'runtime schema : %s\n' "$CURRENT_VERSION"
    printf 'status         : %s\n' "$state"
}

cmd_migrate() {
    local dry_run=0 force=0
    for arg in "$@"; do
        case "$arg" in
            --dry-run) dry_run=1 ;;
            --force) force=1 ;;
            *) printf 'ERROR: unknown migrate option: %s\n' "$arg" >&2; return 2 ;;
        esac
    done

    local root ver
    root="$(resolve_root)"
    ver="$(read_version "$root/.schema_version")"

    if [ "$ver" -eq "$CURRENT_VERSION" ]; then
        printf 'Schema already at %s, nothing to migrate.\n' "$CURRENT_VERSION"
        return 0
    fi
    if [ "$ver" -gt "$CURRENT_VERSION" ]; then
        printf 'ERROR: on-disk schema %s is newer than runtime %s; refusing\n' \
            "$ver" "$CURRENT_VERSION" >&2
        return 1
    fi
    if [ "$ver" -ne 0 ] && [ "$force" -ne 1 ]; then
        printf 'ERROR: no forward migration step registered from %s to %s\n' \
            "$ver" "$CURRENT_VERSION" >&2
        printf 'Refusing to rewrite the version file; use --force to accept.\n' >&2
        return 1
    fi

    if [ "$dry_run" -eq 1 ]; then
        printf 'DRY-RUN: would set schema version %s -> %s (%s)\n' \
            "$ver" "$CURRENT_VERSION" "$root/.schema_version"
        return 0
    fi
    mkdir -p "$root"
    write_version "$root/.schema_version" "$CURRENT_VERSION"
    printf 'Schema version set %s -> %s\n' "$ver" "$CURRENT_VERSION"
}

cmd_rollback() {
    local force=0
    for arg in "$@"; do
        case "$arg" in
            --force) force=1 ;;
            *) printf 'ERROR: unknown rollback option: %s\n' "$arg" >&2; return 2 ;;
        esac
    done
    if [ "$force" -ne 1 ]; then
        printf 'Rollback requires --force.\n' >&2
        return 1
    fi
    printf 'ERROR: heapstore migrations are forward-only; no rollback step exists.\n' >&2
    printf 'Restore registry/registry.db.pre_migration_bak manually if present.\n' >&2
    return 1
}

cmd_new() {
    local name="${1:-}"
    if [ -z "$name" ]; then
        printf 'ERROR: new requires a migration name\n' >&2
        return 1
    fi
    case "$name" in
        *[!A-Za-z0-9_-]*)
            printf 'ERROR: migration name may only contain [A-Za-z0-9_-]: %s\n' \
                "$name" >&2
            return 1
            ;;
    esac
    mkdir -p "$MIGRATIONS_DIR"
    local max=0 num f base
    for f in "$MIGRATIONS_DIR"/V[0-9]*_*.sql; do
        [ -e "$f" ] || continue
        base="$(basename "$f")"
        num="${base#V}"
        num="${num%%_*}"
        case "$num" in
            ''|*[!0-9]*) continue ;;
        esac
        if [ "$((10#$num))" -gt "$max" ]; then
            max=$((10#$num))
        fi
    done
    local next
    next="$(printf '%03d' "$((max + 1))")"
    local out="$MIGRATIONS_DIR/V${next}_${name}.sql"
    if [ -e "$out" ]; then
        printf 'ERROR: migration already exists: %s\n' "$out" >&2
        return 1
    fi
    {
        printf -- '-- Migration: V%s\n' "$next"
        printf -- '-- Description: %s\n' "$name"
        printf -- '-- Created: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf -- '-- Forward-only: true\n\n'
        printf -- 'BEGIN;\n\nCOMMIT;\n'
    } > "$out"
    printf 'Created %s\n' "$out"
}

usage() {
    cat <<'EOF'
Usage: db-migrate.sh <command> [options]
  status                     Show heapstore schema version and db path
  migrate [--dry-run|--force] Apply pending migrations
  rollback --force           Not supported (forward-only)
  new <name>                 Create a new migration template
EOF
}

if [ "$#" -lt 1 ]; then
    usage >&2
    exit 2
fi
cmd="$1"
shift
case "$cmd" in
    status) cmd_status ;;
    migrate) cmd_migrate "$@" ;;
    rollback) cmd_rollback "$@" ;;
    new) cmd_new "$@" ;;
    -h|--help|help) usage ;;
    *) printf 'ERROR: unknown command: %s\n' "$cmd" >&2; usage >&2; exit 2 ;;
esac
