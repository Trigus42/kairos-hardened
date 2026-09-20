# kairos-hardened

Self-maintained [Kairos](https://kairos.io) + K3s OS images for the `home-c1` cluster rebuild (see `docs/todo/node-os/kairos.md` in the infra repo).

Two targets, one multi-arch pipeline:

| Target | Arch | Base flavor | Install media |
|--------|------|-------------|---------------|
| K3s server (x86 control plane) | amd64 | `standard-amd64-generic` | ISO |
| K3s agent (RPi 4, 1–2 GB) | arm64 | `standard-arm64-rpi4` | RAW SD image |

Hardening on top of the stock Kairos-Alpine base: AppArmor userland + `apparmor` boot service (see `Dockerfile`). The `lsm=apparmor` kernel arg is a boot/cloud-init concern, applied when nodes are provisioned — not baked here.

## Versions

All version pins live in **`images.env`** (tag **and** sha256 digest). Renovate updates them automatically — both digests (rebased same-tag base) and the tag's two independent version axes (Kairos OS and K3s/K8s), arch-locked so an amd64 image never gets an arm64 tag. Nothing here needs a manual version bump.

Current target: Kairos v3.7.2 / Alpine 3.21, K3s for Kubernetes **v1.35.0** (highest Kairos publishes; the infra doc's v1.36.2 is not yet available on Kairos, and server + agents share one minor).

## Build

CI-agnostic: all logic is in `build.sh`; the GitHub Actions workflow only sets env and calls it. Porting to another CI = replicate three steps (checkout, registry login, `./build.sh`) on a native runner per arch.

```sh
# Build + load an image locally (no push, no media):
ARCH=amd64 ./build.sh

# Build, push the OCI image, and produce install media into ./output:
ARCH=arm64 PUSH=true MEDIA=true ./build.sh
```

Env vars: `ARCH` (required, `amd64`|`arm64`), `REGISTRY`, `TAG`, `PUSH`, `MEDIA`. RAW/ISO builds need Docker + the daemon socket and run privileged (loop devices); `build.sh` handles the flags.

Local checks are managed with `mise`: `mise run lint` (shellcheck) and `mise run audit-ci` (zizmor). `act` is available to run the workflow locally.

### CI

`.github/workflows/build.yaml` runs each arch on its **native** runner (`ubuntu-latest` / `ubuntu-24.04-arm`) — no QEMU — builds + pushes to `ghcr.io/<owner>/kairos-hardened`, and uploads ISO/RAW media as run artifacts on pushes to `main`. PRs build without pushing. Weekly schedule rebuilds to absorb rebased bases.

## Flashing

- **RPi 4:** `dd` the `output/*.raw` to the SD card (`dd if=... of=/dev/sdX bs=10M oflag=sync status=progress`), drop a `cloud-config.yaml` into the `COS_OEM` partition as `90_custom.yaml`.
- **x86:** write `output/**/*.iso` to USB; boot installs A/B to disk.

Node join (K3s token, cluster identity, Longhorn disk re-adoption, Submariner gateway) is cluster config, not OS config — tracked in the infra repo.
