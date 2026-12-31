#!/usr/bin/env bash
# Isolated build-time archive and installed-boot configuration behavior.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/bundle/gvisor-bin" "$work/run"
for name in runsc containerd-shim-runsc-v1 gvisor-bin/gvisor_sentry gvisor-bin/checkpointgofer gvisor-bin/runsc-netgofer; do
  printf 'release fixture: %s\n' "$name" > "$work/bundle/$name"
done
printf '#!/bin/sh\nprintf "shim-recovered\\n"\n' > "$work/bundle/containerd-shim-runsc-v1"
chmod -R 0700 "$work/bundle"
tar -cjf "$work/gvisor.tar.bz2" -C "$work/bundle" .
checksum="$(sha256sum "$work/gvisor.tar.bz2" | cut -d ' ' -f 1)"
cat > "$work/bin/curl" <<'CURL'
#!/usr/bin/env bash
set -euo pipefail
out= url=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --output) out="$2"; shift 2 ;;
    --proto|--proto-redir) [[ "$2" = '=https' ]]; shift 2 ;;
    --*) shift ;;
    *) url="$1"; shift ;;
  esac
done
printf '%s\n' "$url" > "$DOWNLOAD_URL"
cp "$ARCHIVE" "$out"
CURL
chmod +x "$work/bin/curl"
export PATH="$work/bin:$PATH" ARCHIVE="$work/gvisor.tar.bz2" DOWNLOAD_URL="$work/url"
for arch in amd64 arm64; do
  shim_directory="$work/system-bin-$arch"
  sh "$root/scripts/install-gvisor.sh" 20990101.2 "$arch" "$checksum" "$work/runtime-$arch" "$shim_directory/containerd-shim-runsc-v1" > "$work/log" 2>&1
  test "$shim_directory/containerd-shim-runsc-v1" -ef "$work/runtime-$arch/containerd-shim-runsc-v1"
  test "$(PATH="$shim_directory:/usr/bin:/bin" sh -c 'exec containerd-shim-runsc-v1')" = shim-recovered
  case "$arch" in amd64) release_arch=x86_64 ;; arm64) release_arch=aarch64 ;; esac
  grep -Fx "https://storage.googleapis.com/gvisor/releases/release/20990101.2/$release_arch/gvisor.tar.bz2" "$DOWNLOAD_URL" >/dev/null
  diff -r "$work/bundle" "$work/runtime-$arch"
  test -z "$(find "$work/runtime-$arch" -type f ! -perm -005 -print)"
  test -z "$(find "$work/runtime-$arch" -type d ! -perm -005 -print)"
done
# Never replace an unrelated executable in the canonical discovery location.
mkdir "$work/foreign-bin"
printf 'retain shim\n' > "$work/foreign-bin/containerd-shim-runsc-v1"
if sh "$root/scripts/install-gvisor.sh" 20990101.2 amd64 "$checksum" "$work/foreign-runtime" "$work/foreign-bin/containerd-shim-runsc-v1" > "$work/log" 2>&1; then
  echo 'Replaced an unrelated shim executable' >&2
  exit 1
fi
grep -Fx 'retain shim' "$work/foreign-bin/containerd-shim-runsc-v1" >/dev/null
test ! -e "$work/foreign-runtime"
# A dangling link is a conflicting destination too, not a free filename.
ln -s "$work/missing-shim" "$work/foreign-bin/dangling-shim"
if sh "$root/scripts/install-gvisor.sh" 20990101.2 amd64 "$checksum" "$work/dangling-runtime" "$work/foreign-bin/dangling-shim" > "$work/log" 2>&1; then
  echo 'Replaced an unrelated dangling shim link' >&2
  exit 1
fi
test "$(readlink "$work/foreign-bin/dangling-shim")" = "$work/missing-shim"
test ! -e "$work/dangling-runtime"
# A wrong pinned checksum must refuse extraction and preserve existing content.
mkdir "$work/rejected"
printf 'retain\n' > "$work/rejected/existing"
if sh "$root/scripts/install-gvisor.sh" 20990101.2 amd64 "$(printf '%064d' 0)" "$work/rejected" "$work/rejected-bin/containerd-shim-runsc-v1" > "$work/log" 2>&1; then
  echo 'Installed an archive with the wrong checksum' >&2
  exit 1
fi
grep -Fx retain "$work/rejected/existing" >/dev/null
test ! -e "$work/rejected/runsc"

# Source the actual oneshot, relocating only filesystem paths to the fixture.
# OpenRC normally provides these result-reporting functions.
ebegin() { :; }
eend() { return "$1"; }
sed "s|/run/cos/|$work/run/|g" "$root/scripts/gvisor.openrc" > "$work/gvisor.openrc"
# shellcheck source=/dev/null
source "$work/gvisor.openrc"
config_source="$root/scripts/gvisor-config"
config_dir="$work/containerd"
managed_marker="$(head -n 1 "$config_source/config-v3.toml.tmpl")"
start
cmp "$config_source/config-v3.toml.tmpl" "$config_dir/config-v3.toml.tmpl"
cmp "$config_source/runsc.toml" "$config_dir/runsc.toml"
# Identical content keeps the same files, including their timestamp and inode.
cp -p "$config_dir/config-v3.toml.tmpl" "$work/original-template"
ln "$config_dir/config-v3.toml.tmpl" "$work/template-link"
start
test "$config_dir/config-v3.toml.tmpl" -ef "$work/template-link"
test ! "$config_dir/config-v3.toml.tmpl" -nt "$work/original-template"
# Image updates replace an owned template atomically, preserving base runtime.
printf '%s\nold image template\n' "$managed_marker" > "$config_dir/config-v3.toml.tmpl"
start
cmp "$config_source/config-v3.toml.tmpl" "$config_dir/config-v3.toml.tmpl"
# Neither config is changed if either destination belongs to someone else.
for foreign in config-v3.toml.tmpl runsc.toml; do
  other=runsc.toml
  [[ "$foreign" != runsc.toml ]] || other=config-v3.toml.tmpl
  printf 'unrelated configuration\n' > "$config_dir/$foreign"
  printf '%s\nretain owned file\n' "$managed_marker" > "$config_dir/$other"
  if start > "$work/log" 2>&1; then
    echo "Overwrote unrelated $foreign" >&2
    exit 1
  fi
  grep -Fx 'unrelated configuration' "$config_dir/$foreign" >/dev/null
  grep -Fx 'retain owned file' "$config_dir/$other" >/dev/null
  cp "$config_source/$foreign" "$config_dir/$foreign"
done
# An existing v2 template must not be silently shadowed by the new v3 template.
printf 'retain legacy runtime\n' > "$config_dir/config.toml.tmpl"
if start > "$work/log" 2>&1; then
  echo 'Shadowed an existing containerd v2 template' >&2
  exit 1
fi
grep -Fx 'retain legacy runtime' "$config_dir/config.toml.tmpl" >/dev/null
rm "$config_dir/config.toml.tmpl"
rm "$config_dir/config-v3.toml.tmpl"
ln -s "$work/original-template" "$config_dir/config-v3.toml.tmpl"
if start > "$work/log" 2>&1; then
  echo 'Accepted a symlink configuration destination' >&2
  exit 1
fi
cmp "$config_source/config-v3.toml.tmpl" "$work/original-template"
rm "$config_dir/config-v3.toml.tmpl"
# Live and recovery starts leave installed state alone, even if it conflicts.
printf 'do not touch installed state\n' > "$config_dir/config-v3.toml.tmpl"
for mode in live_mode recovery_mode; do
  touch "$work/run/$mode"
  start
  grep -Fx 'do not touch installed state' "$config_dir/config-v3.toml.tmpl" >/dev/null
  rm "$work/run/$mode"
done
printf 'Baked gVisor installation and configuration tests passed\n'
