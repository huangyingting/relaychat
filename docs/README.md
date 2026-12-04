# RelayChat Documentation Hub · 文档总览

Welcome to the systematic documentation for **RelayChat (微联)** (`v0.2.1`, application ID `io.relaychat.app`).

Use the role-based map below to jump straight to the guide you need. Every local link in this documentation tree is continuously verified by `tools/validate_design.py`.

---

## Documentation Status Legend

| Badge | Meaning |
| :--- | :--- |
| **Current** | Maintained source of truth reflecting `v0.2.1` and `main` |
| **Reference** | Machine-validated protocol/API/SQL contracts or static research baselines |
| **Archive** | Historical milestone and audit records preserved for traceability |

---

## Quick Navigation by Role

| Audience | Recommended Starting Point |
| :--- | :--- |
| **End Users (终端用户)** | [End-User Guide (EN)](user-guide/README.md) · [用户使用指南 (简体中文)](user-guide/README.zh-CN.md) |
| **App & Engine Developers (开发者)** | [Developer Getting Started](developer/getting-started.md) → [Build & Release Guide](developer/build-and-release.md) |
| **Self-Hosters & Operators (运维与自托管)** | [Self-Hosting & Operations Guide](operations/deployment.md) |
| **Architects & Protocol Engineers (架构师)** | [System Architecture (EN)](architecture/system-architecture.md) · [系统架构说明书 (简体中文)](architecture/system-architecture.zh-CN.md) |
| **Security Reviewers (安全审计)** | [Security Model & Hardening Audit Summary](security/audit-summary.md) |

---

## Complete Documentation Map

### 1. End-User Guides (`docs/user-guide/`) — **Current**
- [End-User Guide (English)](user-guide/README.md) — Walkthrough of the WeChat-style (`微联`) 4-tab UI (`消息 · 通讯录 · 发现 · 我`), custom CJK controls, offline nearby mesh, QR verification, calls, and PIN/biometric lock with 9 high-DPI screenshots.
- [终端用户使用指南 (简体中文)](user-guide/README.zh-CN.md) — 完整中文图文使用手册。

### 2. Developer & Release Engineering (`docs/developer/`) — **Current**
- [Getting Started & Local Development](developer/getting-started.md) — Toolchain prerequisites, monorepo layout, local run workflows, and per-layer test/lint commands.
- [Build, Packaging & Multi-Platform Release](developer/build-and-release.md) — Native library cross-compilation (`scripts/build_mobile_native.sh`), platform bundling (Android/iOS/Linux/macOS/Windows), artifact naming conventions, and GitHub Actions CI/CD.
- [Client Host App Reference (`apps/relaychat/README.md`)](../apps/relaychat/README.md) — Platform host layout and native bundling details for `io.relaychat.app`.

### 3. Self-Hosting & Operations (`docs/operations/`) — **Current**
- [Deployment & Operations Guide](operations/deployment.md) — Running `relaychatd` (SQLite WAL or PostgreSQL `pgx/v5`), Docker Compose (`deploy/docker-compose.yml`), environment variable & CLI flag reference, Blossom ciphertext storage, LiveKit SFU & wake-only push setup, and production hardening checklist.

### 4. Architecture & Machine-Validated Contracts (`docs/architecture/`, `api/`, `schema/`) — **Current / Reference**
- [System Architecture & Detailed Design (English)](architecture/system-architecture.md) — 3-isolate concurrency model, C-ABI FFI surface, multi-plane protocols (`NIP-17`, `Marmot/OpenMLS`, `RelayMesh v1`, `BitChat v1`, `Blossom`, `LiveKit E2EE`), and Go backend design.
- [系统架构与详细设计说明书 (简体中文)](architecture/system-architecture.zh-CN.md) — 中文版全栈系统架构说明书。
- [Full-Stack Architecture Diagram (SVG)](architecture/system-architecture.svg)
- Machine-validated contracts:
  - `api/native-bridge.json` & `api/native-types.schema.json` — C-ABI command/event/DTO schema
  - `api/nostr-surface.json` — Supported NIPs and protocol boundaries
  - `api/relaychat-services.openapi.yaml` & `api/relaychat-calls.openapi.yaml` — OpenAPI 3.1 backend specifications
  - `schema/client.sql`, `schema/services.sql`, `schema/calls.sql` — Canonical SQLite & PostgreSQL DDL

### 5. Security & Verification (`docs/security/`) — **Current**
- [Security Model & Hardening Audit Summary](security/audit-summary.md) — Threat model, cross-layer security invariants, consolidated audit milestones (`v1`–`v9` + Passes 1–29 through `242d9cf3`), and verification baseline.

### 6. Design Baseline & Research (`docs/design/`, `docs/reference/`) — **Reference / Archive**
- [Product Design Package (`docs/design/README.zh-CN.md`)](design/README.zh-CN.md) — Original 7-part design specification (`01` protocol evaluation through `07` UI design + [wireframes SVG](design/ui-wireframes.svg)).
- [Legacy Bootstrap Boundary & Research (`docs/reference/legacy-bootstrap.md`)](reference/legacy-bootstrap.md) — Historical `0xchat` bootstrap isolation rules, web preview mode, and clean-room [Mosavi Android Technical Dossier](mosavi-reverse-engineering.md) / [Early Nostr Architecture (`docs/architecture.zh-CN.md`)](architecture.zh-CN.md).

### 7. Historical Implementation & Audit Records (`docs/implementation/`) — **Archive**
- [Implementation & Audit Archive Index](implementation/README.md) — Chronological index of `nip17-p0` and `full-stack-v1` through `full-stack-v9` audit reports.
