# RelayChat Documentation Hub · 文档总览

Welcome to the systematic documentation for **RelayChat (微联)** (`v0.2.3`, application ID `io.relaychat.app`).

Use the role-based map below to jump straight to the guide you need. Every local link in this documentation tree is continuously verified by `tools/validate_design.py`.

---

## Documentation Status Legend

| Badge | Meaning |
| :--- | :--- |
| **Current** | Maintained source of truth reflecting `v0.2.3` and `main` |
| **Reference** | Machine-validated protocol, OpenAPI, JSON Schema, and SQL contracts |

---

## Quick Navigation by Role

| Audience | Recommended Starting Point |
| :--- | :--- |
| **End Users (终端用户)** | [End-User Guide (EN)](user-guide/README.md) · [用户使用指南 (简体中文)](user-guide/README.zh-CN.md) |
| **App & Engine Developers (开发者)** | [Developer Getting Started](developer/getting-started.md) → [Engineering Best Practices & Lessons Learned](developer/engineering-best-practices.md) → [Build & Release Guide](developer/build-and-release.md) |
| **Self-Hosters & Operators (运维与自托管)** | [Self-Hosting & Operations Guide](operations/deployment.md) |
| **Architects & Protocol Engineers (架构师)** | [System Architecture (EN)](architecture/system-architecture.md) · [系统架构说明书 (简体中文)](architecture/system-architecture.zh-CN.md) · [Client Reactive Architecture & Design Considerations](architecture/client-reactive-and-design-considerations.md) |
| **Security Reviewers (安全审计)** | [Security Model & Hardening Audit Summary](security/audit-summary.md) |

---

## Complete Documentation Map

### 1. End-User Guides (`docs/user-guide/`) — **Current**
- [End-User Guide (English)](user-guide/README.md) — Walkthrough of RelayChat's 4-tab UI (`消息 · 通讯录 · 发现 · 我`), 3 switchable signature themes (Pine Teal / Signal Cobalt / Warm Paper) × Light/Dark, optimistic messaging, offline nearby mesh, Walkie-Talkie PTT, SOS & Location cards, 60-digit Safety Number, calls, and PIN/Duress/biometric lock with 12 high-DPI real-font screenshots.
- [终端用户使用指南 (简体中文)](user-guide/README.zh-CN.md) — 完整中文图文使用手册（含 12 张高清多主题截图）。

### 2. Developer & Release Engineering (`docs/developer/`) — **Current**
- [Getting Started & Local Development](developer/getting-started.md) — Toolchain prerequisites, monorepo layout, local run workflows, and per-layer test/lint commands.
- [Engineering Best Practices & Lessons Learned (工程实战经验指南)](developer/engineering-best-practices.md) — Battle-tested lessons and benchmarks across Flutter UI rendering, 10-pass mobile battery/radio/memory optimization, non-blocking FFI & Rust performance, 3-round mobile security hardening, anti-social-engineering UX design, and multi-platform CI/CD.
- [Build, Packaging & Multi-Platform Release](developer/build-and-release.md) — Native library cross-compilation (`scripts/build_mobile_native.sh`), platform bundling (Android/iOS/Linux/macOS/Windows), artifact naming conventions, and GitHub Actions CI/CD.
- [Client Host App Reference (`apps/relaychat/README.md`)](../apps/relaychat/README.md) — Platform host layout and native bundling details for `io.relaychat.app`.

### 3. Self-Hosting & Operations (`docs/operations/`) — **Current**
- [Deployment & Operations Guide](operations/deployment.md) — Running pure-Rust `relaychatd` (bundled SQLite WAL), turnkey Docker Compose (`deploy/docker-compose.yml`), WebStack single-host VM CI/CD (`.github/workflows/deploy-vm.yml` with Trivy scan, live smoke verification, and `rollback_image`), environment variable & CLI flag reference, Blossom ciphertext storage, LiveKit SFU & wake-only push setup, and production hardening checklist.
- [Self-Hosted Observability & Crash Diagnostics](operations/observability.md) — Zero-tracking crash ring-buffer, PII scrubbing, Prometheus `/metrics` & `/v1/diagnostics/summary`, Docker `--profile observability` (Prometheus + Uptime Kuma), and opt-in self-hosted GlitchTip / `sentry_flutter` setup.

### 4. Architecture & Machine-Validated Contracts (`docs/architecture/`, `api/`, `schema/`) — **Current / Reference**
- [System Architecture & Detailed Design (English)](architecture/system-architecture.md) — 5-isolate / 4-lane concurrency model, C-ABI FFI surface, multi-plane protocols (`NIP-17`, `Marmot/OpenMLS`, `RelayMesh v1`, `BitChat v1`, `Blossom`, `LiveKit E2EE`), and pure-Rust `relaychatd` design.
- [系统架构与详细设计说明书 (简体中文)](architecture/system-architecture.zh-CN.md) — 中文版全栈系统架构说明书。
- [Client Reactive Architecture, Non-Blocking FFI & Design Considerations](architecture/client-reactive-and-design-considerations.md) — Deep dive into the 4-lane FFI gateway, zero-refetch delta-patch event engine, optimistic UI & scoped busy model, fine-grained `ValueNotifier` state slices, zero-sync-I/O `UiAssetCache`, bundled SIL OFL typography, and key system trade-offs.
- [Full-Stack Architecture Diagram (SVG)](architecture/system-architecture.svg)
- Machine-validated contracts:
  - `api/native-bridge.json` & `api/native-types.schema.json` — C-ABI command/event/DTO schema
  - `api/nostr-surface.json` — Supported NIPs and protocol boundaries
  - `api/relaychat-services.openapi.yaml` & `api/relaychat-calls.openapi.yaml` — OpenAPI 3.1 backend specifications
  - `schema/client.sql`, `schema/services.sql`, `schema/calls.sql` — Canonical SQLite & PostgreSQL DDL

### 5. Security & Verification (`docs/security/`, `SECURITY.md`) — **Current**
- [Security Policy & Threat Model (`SECURITY.md`)](../SECURITY.md) — Cryptographic primitives, trust boundaries, continuous parser fuzzing, and vulnerability disclosure policy.
- [Security Model & Hardening Audit Summary](security/audit-summary.md) — Cross-layer security invariants, hardening milestones, and full multi-platform CI/CD verification baseline.
- [Local Vault Threat Model](security/local-vault-threat-model.md) — Hardware/OS Keychain KEK (`KEK1`) wrapping across all 5 platforms, encrypted SQLite columns, deletion hygiene, and residual metadata boundaries.
- [Personal State Sync Across Paired Devices](security/personal-sync.md) — Opt-in self-addressed NIP-17 LWW sync for drafts, stars, and read positions with per-device X25519 + HKDF envelopes.

### 6. Reverse-Engineering Research & Analysis Tools (`research/`, `tools/`) — **Reference**
- [Mosavi Android Technical Dossier](mosavi-reverse-engineering.md) — Clean-room static APK, DEX/JADX, ELF/JNI, API contract, and environment analysis.
- Static analysis datasets in `research/` (`research/mosavi-1.9.4.json`, `research/mosavi-api-contracts.json`, `research/mosavi-architecture.json`, `research/mosavi-model-contracts.json`, `research/mosavi-native.json`, `research/mosavi-environment.json`, `research/decentralized-offline-evaluation.json`, `research/upstream.json`) and Python inspection tools (`tools/apk_inspector.py`, `tools/jadx_inventory.py`, `tools/native_inventory.py`, `tools/environment_inspector.py`, `tools/requirements-apk.txt`).
