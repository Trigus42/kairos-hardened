#!/usr/bin/env bash
# Publish the built media as GitHub Releases (rolling tags) and prune old ones.
#
# CI-agnostic: the workflow only downloads the media and sets env, then calls
# this. Needs `gh` authenticated (GH_TOKEN) and the media in ./dist:
#   *.iso *.raw *.sha256 *.sigstore.json version image.ref
#
# Three rolling tags (all move; none is immutable — pin the OCI digest for
# reproducibility):
#   latest                 newest build overall
#   <version>              newest build of that Kairos/K3s version
#   <version>-<short-sha>  newest build for this commit
#
# Env:
#   SHA        git commit sha (default: `git rev-parse HEAD`)
#   KEEP       how many <version>-<sha> releases to retain (default 8)
#   DIST       media dir (default ./dist)
set -euo pipefail
cd "$(dirname "$0")"

DIST="${DIST:-dist}"
KEEP="${KEEP:-8}"
SHA="${SHA:-$(git rev-parse HEAD)}"
SHORT="${SHA:0:7}"

VERSION="$(cat "$DIST/version")"
IMAGE_REF="$(cat "$DIST/image.ref" 2>/dev/null || echo "unknown")"

# Assets = everything except the two metadata files.
mapfile -t ASSETS < <(find "$DIST" -maxdepth 1 -type f \
  ! -name version ! -name image.ref | sort)

NOTES="$(cat <<EOF
Hardened Kairos + K3s media.

- Version: \`${VERSION}\`
- OCI image (immutable anchor — pin this for reproducibility): \`${IMAGE_REF}\`
- Commit: \`${SHA}\`

Rolling release: these tags move on each build. Verify media with the
\`.sha256\` files and the cosign \`.sigstore.json\` bundles.
EOF
)"

# Create or move a rolling release to the current commit + assets.
# $3 = "true" to mark this the GitHub "Latest" release.
publish() {
  local tag="$1" title="$2" latest="$3"
  # Delete any existing release + tag so we can re-point it cleanly.
  gh release delete "$tag" --cleanup-tag --yes 2>/dev/null || true
  gh release create "$tag" "${ASSETS[@]}" \
    --target "$SHA" \
    --title "$title" \
    --notes "$NOTES" \
    --latest="$latest"
}

# Only the `latest` tag is flagged as GitHub's "Latest" release.
publish "$VERSION"            "$VERSION"              false
publish "${VERSION}-${SHORT}" "${VERSION} (${SHORT})" false
publish "latest"              "latest ($VERSION)"     true

# Prune old <version>-<sha> releases, keeping the newest $KEEP. Only matches
# the version+sha form (7-hex suffix); never touches `latest` or bare version.
echo ">> Pruning <version>-<sha> releases, keeping $KEEP"
gh release list --limit 200 --json tagName --jq '.[].tagName' \
  | grep -E -- '-[0-9a-f]{7}$' \
  | tail -n "+$((KEEP + 1))" \
  | while read -r old; do
      echo "   deleting $old"
      gh release delete "$old" --cleanup-tag --yes || true
    done
