# Vendored dependencies (personal build)

- `SideSign/` — github.com/LiveContainer/SideSign @ 7167e5d (AGPL-3.0; SideStore/SideSign plus the BariStore sign-in failover) plus SideSign PR #10 (ExtensionKit) and log-redaction / GSA timeout / anisette-cache lock / ODA SHA-256 hardening.
- `CodeSignKit/` — github.com/mahee96/CodeSignKit @ d0c6771 (AGPL-3.0) plus an `ASN1Helper.parseTLV` bounds fix (SideStore issue #1630).

Vendored (instead of submodule / SPM branch) so the patched code is what gets built. Original copyright notices and licences are kept.
