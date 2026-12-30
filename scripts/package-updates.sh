#!/usr/bin/env bash
# Resolve published package metadata with native APK, including foreign arches.
set -euo pipefail
[[ $# = 3 ]] || { echo "Usage: $0 IMAGE RESOLVER_IMAGE amd64|arm64" >&2; exit 1; }
case "$3" in
  amd64) apk_arch=x86_64 ;;
  arm64) apk_arch=aarch64 ;;
  *) echo "Unsupported image architecture: $3" >&2; exit 1 ;;
esac
work="$(mktemp -d)"
published=''
resolver=''
cleanup() {
  for container in "$published" "$resolver"; do
    [[ -z "$container" ]] || docker rm -f "$container" >/dev/null 2>&1 || true
  done
  rm -rf "$work"
}
trap cleanup EXIT
mkdir -p "$work/root/etc" "$work/root/lib/apk"
# Never start the published image: its architecture need not match this runner.
published="$(docker create --platform "linux/$3" --entrypoint sh "$1")"
docker cp "$published:/etc/apk" "$work/root/etc/" >&2
docker cp "$published:/lib/apk/db" "$work/root/lib/apk/" >&2
# Only the resolver image executes; APK operates on an isolated metadata root.
resolver="$(docker create --entrypoint sh "$2" -ec '
  mkdir -p /target/var/cache/apk
  apk --root /target --arch "$1" --timeout 30 update >&2
  apk --root /target --arch "$1" --timeout 30 query --recursive --world \
    --available --from repositories --format json --fields name,version \
    > /target/selected.json
  cd /target
  tar -cf - lib/apk/db/installed selected.json var/cache/apk
' sh "$apk_arch")"
docker cp "$work/root" "$resolver:/target" >&2
docker start -a "$resolver" > "$work/packages.tar"
status="$(docker inspect --format '{{.State.ExitCode}}' "$resolver")"
[[ "$status" = 0 ]] || { echo "Native APK resolver failed: exit $status" >&2; exit 1; }
python3 "$(dirname "$0")/package_updates.py" "$work/packages.tar"
