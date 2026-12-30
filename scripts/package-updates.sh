#!/usr/bin/env bash
# Resolve published package metadata without executing foreign-architecture code.
set -euo pipefail

readonly PACKAGE_QUERY_TIMEOUT_SECONDS=30
readonly PACKAGE_METADATA_ROOT=/target
readonly PACKAGE_ARCHIVE_NAME=packages.tar

work=''
published_container=''
resolver_container=''

cleanup() {
    local container
    for container in "$published_container" "$resolver_container"; do
        if [[ -n "$container" ]]; then
            docker rm -f "$container" >/dev/null 2>&1 || true
        fi
    done
    if [[ -n "$work" ]]; then
        rm -rf "$work"
    fi
}
trap cleanup EXIT

apk_architecture() {
    case "$1" in
        amd64) echo x86_64 ;;
        arm64) echo aarch64 ;;
        *) echo "Unsupported image architecture: $1" >&2; return 1 ;;
    esac
}

copy_published_metadata() {
    local image="$1" architecture="$2"
    mkdir -p "$work/root/etc" "$work/root/lib/apk"
    # Never start this container: only its package metadata is needed.
    published_container="$(docker create --platform "linux/$architecture" --entrypoint sh "$image")"
    docker cp "$published_container:/etc/apk" "$work/root/etc/" >&2
    docker cp "$published_container:/lib/apk/db" "$work/root/lib/apk/" >&2
}

resolve_repository_packages() {
    local resolver_image="$1" architecture="$2" exit_status
    # Native APK can solve another architecture's metadata without installing it.
    resolver_container="$(docker create --entrypoint sh "$resolver_image" -ec '
        metadata_root="$1"
        architecture="$2"
        query_timeout="$3"
        mkdir -p "$metadata_root/var/cache/apk"
        apk --root "$metadata_root" --arch "$architecture" --timeout "$query_timeout" update >&2
        apk --root "$metadata_root" --arch "$architecture" --timeout "$query_timeout" \
            query --recursive --world --available --from repositories \
            --format json --fields name,version > "$metadata_root/selected.json"
        cd "$metadata_root"
        tar -cf - lib/apk/db/installed selected.json var/cache/apk
    ' sh "$PACKAGE_METADATA_ROOT" "$architecture" "$PACKAGE_QUERY_TIMEOUT_SECONDS")"
    docker cp "$work/root" "$resolver_container:$PACKAGE_METADATA_ROOT" >&2
    docker start -a "$resolver_container" > "$work/$PACKAGE_ARCHIVE_NAME"
    exit_status="$(docker inspect --format '{{.State.ExitCode}}' "$resolver_container")"
    if [[ "$exit_status" != 0 ]]; then
        echo "Native APK resolver failed: exit $exit_status" >&2
        return 1
    fi
}

main() {
    if [[ $# != 3 ]]; then
        echo "Usage: $0 IMAGE RESOLVER_IMAGE amd64|arm64" >&2
        return 1
    fi
    local image="$1" resolver_image="$2" architecture="$3" package_architecture
    package_architecture="$(apk_architecture "$architecture")"
    work="$(mktemp -d)"
    copy_published_metadata "$image" "$architecture"
    resolve_repository_packages "$resolver_image" "$package_architecture"
    python3 "$(dirname "$0")/package_updates.py" "$work/$PACKAGE_ARCHIVE_NAME"
}

main "$@"
