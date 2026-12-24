# Oriel's laws

Rules that broke once and lost someone's data, or would let a bad update in.
`zig build laws` runs each law's tests, then breaks the code that keeps the
law, one condition at a time, and fails if the tests don't notice. A law here
is the owner's to change.

## unreadable-store-is-kept

No store opens empty over a file it couldn't read: a failed read or allocation is passed on, and a corrupt file is copied aside first or the store doesn't open.

- Source: AGENTS.md
- Enforced by: test `oriel::GenericStore: openPath propagates every allocation failure without changing disk`, test `oriel::GenericStore: one failed allocation while loading is not a corrupt file`, test `oriel::GenericStore: invalid JSON and non-object roots preserve original bytes`, test `oriel::GenericStore: failed quarantine prevents opening and overwriting original`
- Subject: `src/modules/store/common.zig:GenericStore.openPath`
- Status: agreed 2026-12-24

## updates-are-signed

No update manifest is accepted unless the app's key signed every field of it, for this target.

- Source: docs/updater.md
- Enforced by: test `oriel::Manifest v2 sign, format, and verify with all fields`, test `oriel::combined manifest: per-target verify, tampering, mixing`, test `oriel::Field validation: control chars, sha256, urls, format`, test `oriel::a manifest of the wrong shape is refused before its signature is read`
- Subject: `src/modules/update_manifest.zig:verifyForTarget`, `src/modules/update_manifest.zig:validateManifestFields`, `src/modules/update_manifest.zig:validateSha256`, `src/modules/update_manifest.zig:validateUrl`
- Status: agreed 2026-12-24

## updates-stay-bounded

No update unpacks to more than its limit.

- Source: docs/updater.md
- Enforced by: test `oriel::gzip expansion stops before writing beyond its limit`
- Subject: `src/updater_core.zig:writeExpanded`
- Status: agreed 2026-12-24

## hash-before-replace

No file replaces the app before its hash matched the signed manifest.

- Source: docs/updater.md
- Enforced by: machine `oriel`
- Status: agreed 2026-12-24

## hash-before-expand

No downloaded file is unpacked before its hash matched the signed manifest.

- Source: docs/updater.md
- Enforced by: machine `oriel`
- Status: agreed 2026-12-24
