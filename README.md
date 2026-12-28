# kairos-hardened

Self-maintained [Kairos](https://kairos.io) + K3s OS images for generic x86 systems and Raspberry Pi 4 nodes.

Two targets, one multi-arch pipeline:

| Target | Arch | Base flavor | Install media |
|--------|------|-------------|---------------|
| K3s server (x86 control plane) | amd64 | `standard-amd64-generic` | ISO |
| K3s agent (RPi 4, 1–2 GB) | arm64 | `standard-arm64-rpi4` | RAW SD image |

Images use the official Kairos Factory with Alpine/OpenRC. They include AppArmor userland and its boot service, AMD and Realtek Wi-Fi firmware, iSCSI/NFS prerequisites, and disabled zram tooling. The initrd includes Ethernet firmware and selects a carrier-connected port before DHCP, including on multi-NIC systems. Activate AppArmor with an `lsm=` list that includes `apparmor` and the other required LSMs, plus `apparmor=1`; configure swap when provisioning nodes. Machine-specific settings are not baked into the image.

## Versions

All version pins live in **`images.env`** (tag **and** sha256 digest). Renovate updates them automatically — both digests (rebased same-tag base) and the tag's two independent version axes (Kairos OS and K3s/K8s), arch-locked so an amd64 image never gets an arm64 tag. Nothing here needs a manual version bump.

Current target: Kairos **v4.9.3**, Alpine **3.25.1**, and K3s **v1.37.4+k3s1**. Server and agent images share one Kubernetes minor. Official K3s binaries are checksum-verified before and after Factory initialization; check these versions against your deployment's compatibility requirements.

## Build

CI-agnostic: all logic is in `build.sh`; the GitHub Actions workflow only sets env and calls it. Porting to another CI = replicate three steps (checkout, registry login, `./build.sh`) on a native runner per arch.

```sh
# Build + load an image locally (no push, no media):
ARCH=amd64 ./build.sh

# Build, push the OCI image, and produce install media into ./output:
ARCH=arm64 PUSH=true MEDIA=true ./build.sh
```

Env vars: `ARCH` (required, `amd64`|`arm64`), `REGISTRY`, `TAG`, `PUSH`, `MEDIA`. RAW/ISO builds need Docker + the daemon socket and run privileged (loop devices); `build.sh` handles the flags.

Local checks are managed with `mise`: `mise run lint` (shellcheck), `mise run test` (publication failure paths), and `mise run audit-ci` (zizmor). Every image build also checks the selected K3s binary and required kernel features. `act` is available to run the workflow locally.

### CI

`.github/workflows/build.yaml` runs each arch on its **native** runner (`ubuntu-latest` / `ubuntu-24.04-arm`) — no QEMU — builds and pushes the OCI image to `ghcr.io/<owner>/kairos-hardened`, keyless-signs the image and its build provenance with cosign, then keyless-signs the media and publishes it as GitHub Releases (`release.sh`). PRs build without pushing or releasing. Weekly schedule rebuilds to absorb rebased bases.

Media goes to **Releases, not Actions artifacts**: releases have no size/bandwidth limit and don't count against the artifact/packages storage quota, whereas ~1.2 GB artifacts per arch would blow the Free/Pro quota on every weekly build.

## Releases

Each build publishes three **rolling** tags (all move; none is immutable):

| Tag | Points to |
|-----|-----------|
| `latest` | newest build overall |
| `<version>` (e.g. `v4.9.3-k3s-v1.37.4-k3s1`) | newest build of that Kairos/K3s version |
| `<version>-<short-sha>` | newest build for that commit |

Each release carries the **zstd-compressed** media — `.iso.zst` (amd64) / `.raw.zst` (arm64) — with a `.zst.sha256` checksum and a cosign `.zst.sigstore.json` bundle per file. Raw images are mostly empty partition space and shrink hugely; compression is for download speed (releases have no storage/bandwidth cost). The **OCI image digest** (in the release notes) is the immutable anchor — pin it for reproducibility; the tags roll. The last 8 `<version>-<sha>` releases are kept, older ones pruned.

The cosign signature is over the compressed artifact you download, so it proves both integrity and authenticity; the `.sha256` is just an unsigned convenience for a quick `sha256sum -c`.

Fetch, verify, and decompress the newest media:

```sh
gh release download latest --repo <owner>/kairos-hardened
sha256sum -c kairos-*.zst.sha256
cosign verify-blob \
  --bundle kairos-*.iso.zst.sigstore.json \
  --certificate-identity-regexp '^https://github.com/<owner>/kairos-hardened/' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  kairos-*.iso.zst
zstd -d kairos-*.iso.zst      # -> the .iso to flash
```

Verify the OCI image the same way with `cosign verify --certificate-identity-regexp ... --certificate-oidc-issuer ... <image>`.

## Flashing

Decompress first (`zstd -d …`), then:

- **RPi 4:** `dd` the `.raw` to the SD card (`dd if=... of=/dev/sdX bs=10M oflag=sync status=progress`), drop a `cloud-config.yaml` into the `COS_OEM` partition as `90_custom.yaml`. (`zstd -d` can pipe straight to `dd`: `zstd -dc kairos-*.raw.zst | dd of=/dev/sdX bs=10M oflag=sync status=progress`.)
- **x86:** write the `.iso` to USB; boot installs A/B to disk.

Keep node identities, network settings, join credentials, storage mounts, and other deployment-specific cloud configuration outside this repository. Supply them separately when provisioning nodes.
