# kairos-hardened

Self-maintained [Kairos](https://kairos.io) + K3s OS images for generic x86 systems and Raspberry Pi 4 nodes.

Two targets, one multi-arch pipeline:

| Target | Arch | Base flavor | Install media |
|--------|------|-------------|---------------|
| K3s server (x86 control plane) | amd64 | `standard-amd64-generic` | ISO |
| K3s agent (RPi 4, 1–2 GB) | arm64 | `standard-arm64-rpi4` | RAW SD image |

Images use the official Kairos Factory with Alpine/OpenRC. They include AppArmor userland and its boot service, AMD and Realtek Wi-Fi firmware, iSCSI/NFS prerequisites, and disabled zram tooling. The image extends Alpine's `runc` attachment to K3s's bundled runtime so containerd can stop confined containers; it does not relax container profiles. The initrd includes Ethernet firmware and selects a carrier-connected port before DHCP, including on multi-NIC systems. Activate AppArmor with an `lsm=` list that includes `apparmor` and the other required LSMs, plus `apparmor=1`; configure swap when provisioning nodes. Machine-specific settings are not baked into the image.

The complete gVisor runtime is baked into `/usr/libexec/gvisor` on both architectures, including its containerd shim and all `gvisor-bin` sidecars. `/usr/bin/containerd-shim-runsc-v1` links to the image-baked shim so containerd can rediscover running tasks after a restart using its standard `PATH`; no node-specific path override is needed. On installed boots, the OpenRC `gvisor` oneshot prepares a base-extending K3s containerd v3 template and systrap configuration before `k3s` or `k3s-agent`, without network access or service restarts. Live and recovery boots leave persistent configuration untouched. It updates only its own managed files and refuses unrelated configuration. Installing the verified signed image enables this boot service; existing published images do not gain it automatically. Updated node profiles should also add `gvisor` to K3s's `rc_need` so configuration failures prevent startup. Select the `runsc` containerd handler through a Kubernetes RuntimeClass.

## Versions

All version pins live in **`images.env`** (tag **and** sha256 digest). Renovate updates both same-tag digests and compatible releases, arch-locked so an amd64 image never gets an arm64 tag. K3s releases and their two binary checksums update together in one PR. Full gVisor point releases and both archive checksums also update together, independently of container-image pins. Automatic updates stay within Kubernetes **1.37** and Alpine **3.25**; changing those release lines requires a manual pin/configuration update.

Renovate auto-merges compatible updates only after CI passes: both native image/media builds must succeed. This includes stable gVisor point releases, K3s patch/build releases, Alpine patch releases, same-tag digest refreshes, Kairos Factory/media patch releases, non-major build-tool updates, and non-major GitHub Actions updates. Kairos minor/major, EFI version changes, and major action updates require manual compatibility review. Renovate has no configured hourly, concurrent-PR, or concurrent-branch limits and no update/merge time window; hosting-platform limits and Renovate's own execution cadence still apply. Renovate enables GitHub-native auto-merge so eligible PRs do not wait for another bot run after CI passes. Keep **`build-checks`** required in branch protection with up-to-date branches required: it enforces both architectures for all merges and fails if source discovery fails. Native auto-merge is unsafe without that protection.

Current target: Kairos **v4.9.3**, Alpine **3.25.1**, K3s **v1.37.4+k3s1**, and gVisor **release-20261230.0**. Server and agent images share one Kubernetes minor. Official K3s binaries are checksum-verified before and after Factory initialization; check these versions against your deployment's compatibility requirements.

Renovate proposes stable K3s releases across Kubernetes major and minor versions, but those PRs require manual merging and deployment compatibility review. Only K3s patch/build and checksum updates are eligible for automerge; the deployment's reviewed Kubernetes release line must be updated separately before applying a major or minor upgrade.

## Build

CI-agnostic: all logic is in `build.sh`; the GitHub Actions workflow only sets env and calls it. Porting to another CI = replicate three steps (checkout, registry login, `./build.sh`) on a native runner per arch.

```sh
# Build + load an image locally (no push, no media):
ARCH=amd64 ./build.sh

# Build, push the OCI image, and produce install media into ./output:
ARCH=arm64 PUSH=true MEDIA=true ./build.sh
```

Env vars: `ARCH` (required, `amd64`|`arm64`), `REGISTRY`, `TAG`, `PUSH`, `MEDIA`. RAW/ISO builds need Docker + the daemon socket and run privileged (loop devices); `build.sh` handles the flags.

Local checks are managed with `mise`: `mise run lint` (shellcheck), `mise run test` (publication failure paths and source-change detection), and `mise run audit-ci` (zizmor). Every image build also checks the selected K3s and gVisor versions, runtime sidecar permissions, generated containerd configuration and required kernel features. `act` is available to run the workflow locally.

### CI

`.github/workflows/build.yaml` runs each arch on its **native** runner (`ubuntu-latest` / `ubuntu-24.04-arm`) — no QEMU — builds and pushes the OCI image to `ghcr.io/<owner>/kairos-hardened`, keyless-signs the image and its build provenance with cosign, then keyless-signs the media and publishes it as GitHub Releases (`release.sh`). PRs build changed inputs without pushing or releasing. Pushes to `main` check immediately; scheduled checks run at **02:57, 03:07, 03:17 and 03:27 UTC = fixed 03:57, 04:07, 04:17 and 04:27 CET (UTC+1 all year)**, not daylight-saving local time. The earlier check and fallbacks avoid the busy top of the hour, but GitHub may delay or drop scheduled events; this is not an exact-time scheduler. Only superseded PR builds are cancelled; scheduled and main-branch publication runs finish before queued runs check their fingerprints.

The source fingerprint covers pinned inputs, the Dockerfile, build/publication scripts and workflow—not whole Alpine repository indexes. CI reads `images.json` from the latest successful GitHub release; changed source fingerprints rebuild both architectures. Missing release metadata fails closed, never causes a rebuild. Otherwise, a native Alpine container runs APK's dependency solver against copies of each published image's package database, world constraints, keys and repositories. It compares the resulting package names, versions and signed-index checksums to the installed set. Unrelated package updates and index metadata changes do not trigger builds; dependency additions, removals and relevant checksum changes do. No foreign-architecture executables or package installation are needed for the check. Registry, index or solver failures fail closed.

Scheduled package-only checks publish at most once per fixed CET day: after the complete release records that day's publication, fallbacks skip package resolution and publication. Changed sources still build normally; incomplete release metadata fails rather than triggering a build. Push, PR and explicit dispatch checks are not subject to this daily package cap. The aggregate `build-checks` check passes a skipped build only when source discovery succeeds.

When inputs change, the build disables Docker layer reuse and runs `apk upgrade --no-cache` before installing packages, so unchanged pinned base digests still receive available fixes from the selected Alpine repositories. Updating a base-image digest remains Renovate's job; rebuilding does not unpin or silently pull a newer base version.

Only after both native builds, image/provenance/media signing and artifact uploads succeed does CI publish one release with `images.json`. It records both versioned native image references by digest, the source fingerprint and fixed-CET build day. Consumers read the latest successful release, verify their exact OCI manifest/config and signature, and upgrade only when that digest differs from the installed image. No discovery image aliases are created or required. Unchanged sources and relevant packages produce no build, image push, tag or release.

Media goes to **Releases, not Actions artifacts**: releases have no size/bandwidth limit and don't count against the artifact/packages storage quota, whereas ~1.2 GB artifacts per arch would blow the Free/Pro quota on every daily build.

## Releases

Each changed-input build publishes one unique `build-<run-id>-<attempt>` GitHub release and marks it Latest. Unchanged checks publish nothing. The GitHub Latest-release API selects a completed publication; no rolling `latest` or version release tags are created.

Each release carries the **zstd-compressed** media — `.iso.zst` (amd64) / `.raw.zst` (arm64) — with a `.zst.sha256` checksum and a cosign `.zst.sigstore.json` bundle per file. Raw images are mostly empty partition space and shrink hugely; compression is for download speed (releases have no storage/bandwidth cost). The **OCI image digests** in `images.json` and the release notes are the immutable anchors. The last 8 build releases are retained; older build releases are pruned.

The cosign signature is over the compressed artifact you download, so it proves both integrity and authenticity; the `.sha256` is just an unsigned convenience for a quick `sha256sum -c`.

Fetch, verify, and decompress the newest media:

```sh
gh release download --repo <owner>/kairos-hardened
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
