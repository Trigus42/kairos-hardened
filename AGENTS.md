## Rules

### General Work Rules

- Use `mise` to install required tooling and run the repository's checks.
- Write readable scripts with focused functions, named policy constants, explicit control flow and clear, credential-free failure messages. Avoid dense pipelines, unexplained numbers and large inline programs where a named script is clearer.
- Find the supported, intended path before implementing something custom. Use existing platform mechanisms for the responsibilities they own; add custom code only for requirements they cannot cover, rather than duplicating their orchestration or state.
- Before pushing, run `mise run lint`, `mise run test` and `mise run audit-ci` after the final edit. Do not push if a check fails or cannot run; do not bypass checks, weaken validation or fabricate successful state.
- Keep tests focused on consumer-visible behavior and failure paths. Verify outcomes, not merely configuration: enabling automation or dispatching a job does not prove it completed successfully.

### Documentation Rules

- Keep guidance compact, current and organized by purpose. Keep detailed operating procedures in the relevant documentation rather than expanding these rules into a runbook.
- Prune obsolete guidance and avoid duplicating code or documenting historical workarounds as permanent requirements.

### Maintaining Agent Guidance

- Capture durable preferences and decision principles, not session history, temporary workarounds or a catalogue of implementation details. Put operating procedures in the relevant documentation and link to them when needed.
- Organize rules by purpose and actual scope. Separate general principles from narrower constraints only where that distinction matters; do not copy another repository's headings mechanically or create a redundant repository-specific section.
- Keep additions compact and actionable. Consolidate overlapping rules and prune obsolete ones; preserve the reasoning behind a preference without turning one example into a universal restriction.

### Image Inputs

- Keep images generic. Node identities, network configuration, join credentials, storage mounts and deployment secrets belong in the deployment repository, never the image or public build logs.
- Keep upstream version and checksum pins in `images.env`. Verify dependency automation detects both version and digest updates and keeps coupled architecture inputs together; schema validation alone does not prove tracking works.
- Check upstream releases and support matrices before choosing a version. Kubernetes minor, Alpine release-line and bootloader changes require explicit compatibility decisions; do not silently follow `latest`.
- Keep image-build tooling separate from deployment orchestration. Building an image is not applying it; deployment integrations should use the platform's supported lifecycle mechanism.

### Build and Verification

- Build and test each architecture natively. Resolve package updates from metadata without executing foreign-architecture images.
- Rebuild only when source inputs or the resolved installed package set change. Include package names, versions, checksums, dependency additions and removals; repository-index churn alone is not a relevant change.
- An unchanged check must not build, push, create tags or publish a release. Missing or malformed publication metadata fails closed; missing discovery aliases are not changes.
- Verify changed runtime behavior on the relevant native architecture. A RAM boot does not prove installed-disk boot, persistence or reboot behavior; use disposable media for destructive tests.

### Publication and Consumption

- Publish one complete release only after both native image/media builds and signatures succeed. `images.json` records both exact versioned image digests, the source fingerprint and fixed-CET build day. Preserve per-architecture artifact names when merging downloads; do not introduce discovery aliases.
- Scheduled package-only refreshes publish at most once per fixed CET day. Changed sources, PRs and explicit dispatches are not suppressed by this package cap. Fallback schedules must not cancel an active publication.
- GitHub Actions schedules are best-effort, not punctuality guarantees. Distinguish fixed-offset schedules from daylight-saving local time.
- Consumers must use successful publication metadata and verify exact image signatures. Unchanged images must not cause unnecessary deployment actions or node reboots.
- Keep `build-checks` required in branch protection. Verify an actual eligible PR's merge outcome rather than assuming automerge configuration works.
