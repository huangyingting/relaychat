# Historical Implementation & Audit Archive · 历史实施与审计归档

> **Status**: **Archive** — Historical point-in-time milestone logs preserved for engineering traceability.  
> **For current status**, see [Documentation Hub](../README.md), [System Architecture](../architecture/system-architecture.md), and [Security & Hardening Audit Summary](../security/audit-summary.md).

> **Directory Naming Note**: Reports written prior to the `v0.2.0` release reorganization refer to the standalone client directory as `apps/relaychat_native_demo`. That directory was renamed and standardized to [`apps/relaychat`](../../apps/relaychat/README.md) (`io.relaychat.app`).

---

## Chronological Index

| Document | Milestone | Summary |
| :--- | :--- | :--- |
| [NIP-17 P0 Implementation Record](nip17-p0.zh-CN.md) | P0 Baseline | Initial standalone Rust NIP-17 DM core, C JSON ABI, and Linux FFI integration |
| [Full-Stack v1 Report](full-stack-v1.zh-CN.md) | v1 | Multi-plane foundation: Nostr NIP-17, Marmot OpenMLS, RelayMesh v1, Blossom, Calls, Go `relaychatd` |
| [Full-Stack v2 Report](full-stack-v2.zh-CN.md) | v2 | PIN/biometric vault lock, NIP-00/02/05/46/65, MLS device pairing, 512-chunk media & voice notes, BitChat v1 |
| [Full-Stack v3 Audit (10 Passes)](full-stack-v3-audit-10-passes.zh-CN.md) | v3 | First 10-pass full-stack audit across Rust, Go, Dart, and Flutter |
| [Full-Stack v4 Audit (10 Passes)](full-stack-v4-audit-10-passes.zh-CN.md) | v4 | NIP-28 channels, outbox recovery, wake push, BLE RSSI/GATT pump, CallKit/ConnectionService |
| [Full-Stack v5 Audit (10 Passes)](full-stack-v5-audit-10-passes.zh-CN.md) | v5 | Pin/mute ordering, cross-plane share guard, Blossom SSRF, MLS removal auto-kick, outbox envelope persistence |
| [Full-Stack v6 Audit (10 Passes)](full-stack-v6-audit-10-passes.zh-CN.md) | v6 | Media cache integrity, SFrame replay/PCS, mesh DoS & BitChat MITM/QR expiry, FFI isolation |
| [Full-Stack v7 Audit (10 Passes)](full-stack-v7-audit-10-passes.zh-CN.md) | v7 | Relay SSRF, multi-leaf MLS eviction, BiDi filename sanitization, crash recovery, clipboard auto-scrub |
| [Full-Stack v8 Audit (100 Passes)](full-stack-v8-audit-100-passes.zh-CN.md) | v8 | 10-cohort 100-pass hardening across Rust, Go, native hosts, Dart core/FFI, and Flutter UI |
| [Full-Stack v9 Audit (100 Passes)](full-stack-v9-audit-100-passes.zh-CN.md) | v9 | Second 10-cohort 100-pass deep audit covering FFI caps, BitChat UTF-8, full SSRF ranges, CallKit parity, and UI polish |

For post-`v0.2.1` convergence hardening (**Passes 1–29**, through commit `242d9cf3`), see [Security Model & Hardening Audit Summary](../security/audit-summary.md).
