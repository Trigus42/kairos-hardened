# kairos-hardened

Self-maintained [Kairos](https://kairos.io) + K3s OS images for generic x86 systems and Raspberry Pi 4 nodes.

Two targets, one multi-arch pipeline:

| Target | Arch | Base flavor | Install media |
|--------|------|-------------|---------------|
| K3s server (x86 control plane) | amd64 | `standard-amd64-generic` | ISO |
| K3s agent (RPi 4, 1–2 GB) | arm64 | `standard-arm64-rpi4` | RAW SD image |

Images use the official Kairos Factory with Alpine/OpenRC. They include AppArmor userland and its boot service, AMD and Realtek Wi-Fi firmware, iSCSI/NFS prerequisites, and disabled zram tooling. The initrd includes Ethernet firmware and selects a carrier-connected port before DHCP, including on multi-NIC systems. Activate AppArmor with an `lsm=` list that includes `apparmor` and the other required LSMs, plus `apparmor=1`; configure swap when provisioning nodes. Machine-specific settings are not baked into the image.

## Versions

All version pins live in **`images.env`** (tag **and** sha256 digest). Renovate updates both same-tag digests and compatible releases, arch-locked so an amd64 image never gets an arm64 tag. K3s releases and their two binary checksums update together in one PR. Automatic updates stay within Kubernetes **1.37** and Alpine **3.25**; changing those release lines requires a manual pin/configuration update.

Renovate auto-merges compatible updates only after CI passes: both native image/media builds must succeed. This includes K3s patch/build releases, Alpine patch releases, same-tag digest refreshes, Kairos Factory/media patch releases, non-major build-tool updates, and non-major GitHub Actions updates. Kairos minor/major, EFI version changes, and major action updates require manual compatibility review. Renovate has no configured hourly, concurrent-PR, or concurrent-branch limits and no update/merge time window; hosting-platform limits and Renovate's own execution cadence still apply. Renovate enables GitHub-native auto-merge so eligible PRs do not wait for another bot run after CI passes. Keep **`build-checks`** required in branch protection with up-to-date branches required: it enforces both architectures for all merges and fails if source discovery fails. Native auto-merge is unsafe without that protection.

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

Local checks are managed with `mise`: `mise run lint` (shellcheck), `mise run test` (publication failure paths and source-change detection), and `mise run audit-ci` (zizmor). Every image build also checks the selected K3s binary and required kernel features. `act` is available to run the workflow locally.

### CI

`.github/workflows/build.yaml` runs each arch on its **native** runner (`ubuntu-latest` / `ubuntu-24.04-arm`) — no QEMU — builds and pushes the OCI image to `ghcr.io/<owner>/kairos-hardened`, keyless-signs the image and its build provenance with cosign, then keyless-signs the media and publishes it as GitHub Releases (`release.sh`). PRs build changed inputs without pushing or releasing. Pushes to `main` check immediately; scheduled checks run at **02:57, 03:07, 03:17 and 03:27 UTC = fixed 03:57, 04:07, 04:17 and 04:27 CET (UTC+1 all year)**, not daylight-saving local time. The earlier check and fallbacks avoid the busy top of the hour, but GitHub may delay or drop scheduled events; this is not an exact-time scheduler. Only superseded PR builds are cancelled; scheduled and main-branch publication runs finish before queued runs check their fingerprints.

The source fingerprint covers pinned inputs, the Dockerfile, build/publication scripts and workflow—not whole Alpine repository indexes. A missing daily alias or changed source fingerprint rebuilds both architectures. Otherwise, a native Alpine container runs APK's dependency solver against copies of each published image's package database, world constraints, keys and repositories. It compares the resulting package names, versions and signed-index checksums to the installed set. Unrelated package updates and index metadata changes do not trigger builds; dependency additions, removals and relevant checksum changes do. No foreign-architecture executables or package installation are needed for the check. Registry, index or solver failures fail closed.

Scheduled package-only checks publish at most once per fixed CET day: after **both** daily images carry that day's `org.opencontainers.image.build-day`, fallbacks skip package resolution and publication. If either architecture is missing or sources change, they retry/build normally. Push, PR and explicit dispatch checks are not subject to this daily package cap. The aggregate `build-checks` check passes a skipped build only when source discovery succeeds.

When inputs change, the build disables Docker layer reuse and runs `apk upgrade --no-cache` before installing packages, so unchanged pinned base digests still receive available fixes from the selected Alpine repositories. Updating a base-image digest remains Renovate's job; rebuilding does not unpin or silently pull a newer base version.

After a native build, image/provenance/media signing, and media artifact upload succeed on `main`, CI publishes **`daily-amd64`** or **`daily-arm64`** as a discovery alias. Each alias preserves that architecture's signed native manifest digest; it does not create a multi-architecture index and does not wait for the separate rolling GitHub Release. Use the image's `org.opencontainers.image.version` label and architecture to resolve `<version>-<arch>@sha256:<digest>` for deployment, then verify that exact digest. Aliases roll independently and are never published by PR builds; pin the resolved digest, not the alias. Consumers should upgrade and reboot only when that image digest differs from the already applied digest.

Media goes to **Releases, not Actions artifacts**: releases have no size/bandwidth limit and don't count against the artifact/packages storage quota, whereas ~1.2 GB artifacts per arch would blow the Free/Pro quota on every daily build.

## Releases

Each changed-input build publishes three **rolling GitHub Release** tags (all move; none is immutable); unchanged checks publish nothing:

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
