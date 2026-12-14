# Client Reactive Architecture, Non-Blocking FFI & Design Considerations

> **Back to Hub**: [Documentation Hub](../README.md) · **Related**: [System Architecture (EN)](system-architecture.md) · [系统架构说明书 (中文)](system-architecture.zh-CN.md) · [Deployment Guide](../operations/deployment.md)

This document explains the architectural design and engineering trade-offs behind RelayChat's **non-blocking 5-isolate FFI runtime**, **in-memory delta-patch event engine**, **optimistic messaging model**, **fine-grained reactive UI state slices**, **zero-sync-I/O asset cache**, and **bundled Latin-first typography**.

---

## 1. Non-Blocking 5-Isolate / 4-Lane FFI Architecture (`packages/relaychat_native`)

### Problem Solved
Earlier two-worker FFI designs routed every mutation (from a 100-byte text message to a 20 MiB Blossom attachment upload, an Argon2id backup, or a slow NIP-46 bunker RPC) onto a single `Command` Dart Isolate. Because each C-ABI invocation synchronously parks its calling Dart Isolate while Rust's Tokio runtime resolves network/crypto work, any slow transfer or network timeout caused **head-of-line blocking** for interactive chat sends and settings writes.

### Current 4-Lane + EventPump Topology

`WorkerIsolateEngineGateway.open()` spawns **four dedicated worker lanes concurrently via `Future.wait`** plus a dedicated **Event-Pump Isolate** (5 background isolates total):

| Lane | Debug Name | Routed Commands (`WorkerIsolateEngineGateway.laneForCommand`) | Concurrency Goal |
| :--- | :--- | :--- | :--- |
| **Command** | `relaychat-ffi-command` | `messages_send_text`, `messages_edit`, `messages_react`, `messages_redact`, `conversations_*`, `calls_start/join/end`, `settings_put`, account CRUD | Sub-frame interactive messaging & call control |
| **Media** | `relaychat-ffi-media` | `attachments_send`, `attachments_download`, `attachments_delete`, `attachments_send_voice_note`, `accounts_backup`, `accounts_restore`, `devices_pair_*` | Heavy Blossom encryption/uploads, WAV voice notes & Argon2id backups never stall text messaging |
| **Sync** | `relaychat-ffi-sync` | `outbox_flush`, `maintenance_sweep`, `accounts_connect_nip46`, `profile_*`, `contacts_*`, `nip05_resolve`, `relays_*`, `mls_publish_key_package`, `proxy_test`, `diagnostics_run`, `services_*` | Slow remote relay/HTTP/Tor/bunker RPCs never block interactive actions or media |
| **Realtime** | `relaychat-ffi-realtime` | `state_snapshot`, `timeline_page`, `conversations_list`, `conversations_members`, `messages_mark_read`, `messages_search`, `peers_list`, `peers_safety_number`, `settings_get`, `mesh_*`, `calls_encrypt/decrypt/send_mesh_frame` | Low-latency local SQLite reads, 50 Hz SFrame call frames & BLE GATT frame pumps |
| **EventPump** | `relaychat-event-pump` | Blocking `relaychat_engine_poll_events` loop | Zero-timer real-time push stream (`Stream<BridgeEvent>`) |

**Design Consideration — Why Fixed Semantic Lanes Instead of an Unbounded Isolate Pool?**
- Spawning isolates dynamically per request adds cold-start latency and unbounded FFI handle contention.
- Four fixed semantic lanes guarantee strict QoS isolation (media/sync/realtime never starve chat commands) with predictable memory overhead (~8 MiB total across Dart worker heaps) and clean deterministic shutdown/rollback in `open()` and `close()`.

---

## 2. In-Memory Delta-Patch Event Engine (`packages/relaychat_core`)

### Problem Solved
Previously, almost every `BridgeEvent` triggered `_scheduleCoalescedEventRefresh()`, executing 10+ sequential FFI round-trips (`loadSnapshot`, `listIdentityBindings`, 4× `getSetting`, `hasDuressPin`, `loadTimeline(80)`, `listMembers`, 3× `getSetting`) even though the Rust engine already serialized the complete updated DTO inside the event payload.

### Delta-Patch Dispatch Matrix (`RelayChatController._handleBridgeEvent`)

| `BridgeEvent.type` | Inline Payload Used | In-Memory State Patch | Extra FFI RPCs |
| :--- | :--- | :--- | :---: |
| `timelineChanged` | `message` (`MessageItem`) | Upserts into `_timelines[convId]` (reconciling optimistic `client_id` placeholders), updates `ConversationSummary.lastActivityMs` & deduplicated `unreadCount`, auto-calls `markRead` if currently selected | **0** (falls back only if conversation is brand-new) |
| `timelineChanged` | `reason: nip28_channel_metadata_updated` / `epoch` | Patches `ConversationSummary.title` or `mlsEpoch` directly | **0** snapshot calls |
| `deliveryUpdated` / `operationChanged` | `message_id`, `state` | Patches `MessageItem.deliveryState` across cached timelines | **0** |
| `callStateChanged` / `callUpdated` | `call` (`CallSessionView`), `action`, `sender` | Upserts `CallSessionView` into `_calls` and updates/clears `_incomingCall` | **0** |
| `callMediaFrame` | `call_id`, `frame_b64` | Increments `_receivedMeshCallFramesCount` & notifies `calls` topic only | **0** |
| `peerChanged` / `identityChanged` | `peer` (`PeerSummary`) / `handshake: progress` | Upserts `PeerSummary` into `_peers` (sets quarantine alert on `identityChanged`; ignores transient handshake steps) | **0** |
| `attachmentProgress` | `direction`, `attachment_id`, `percent`, `state`, `local_cache_path` | Updates upload/download percentages (`transfers` topic only); patches `AttachmentSummary` on terminal completion | **0** |
| `resyncRequired` / `syncApplied` / `marmot_welcome` / `purged_expired` | Structural changes | Evicts stale caches and runs parallelized `_refreshSnapshotFor` + `_loadConversationDetails` | Parallel `Future.wait` |

**Parallel Safety Invariant**: Whenever a full snapshot or conversation load *is* required, all independent read-only FFI queries execute inside a single `Future.wait([...])` (never sequential `await f1; await f2;` on pre-started futures) so concurrent account locks (`MessagingFailure.accountLocked`) never leak unhandled async zone exceptions.

---

## 3. Optimistic Messaging & Scoped Non-Blocking Operations

### Problem Solved
Using a single global `_busyDepth` (`ctrl.busy`) disabled the composer and dozens of unrelated buttons across all tabs whenever any async operation ran.

### Optimistic Lifecycle
1. **Exclusive vs. Scoped Busy**:
   - `ctrl.busy` (`ctrl.isAccountBusy`) is now reserved strictly for mutually-exclusive account/session/destructive transitions (account create/import/switch/lock/unlock/restore/wipe, endpoint reconfigure, MLS membership commits).
   - Interactive operations (`sendComposerText`, `toggleReaction`, `redactMessage`, `pin/mute/rename/archiveConversation`, `sendEncryptedAttachment`, `downloadAttachment`, `sendVoiceNoteMessage`, `searchDecryptedMessages`, `loadOlderMessages`, `refreshAll`, `flushPendingOutbox`) run via `_runScoped(opKey, ...)` or optimistic state transitions without freezing unrelated controls.
2. **Instant Optimistic Text Sends**:
   - `sendComposerText` synchronously inserts a local `MessageItem(messageId: 'optimistic-$clientId', deliveryState: 'sending', clientId: clientId, ...)` and clears `_replyingTo` **before** awaiting FFI, allowing rapid back-to-back concurrent sends (`inFlightSends`).
   - **Reconciliation**: Whichever arrives first — the EventPump's `timelineChanged` (`message.clientId == clientId`) or the command's `OperationReceipt` — promotes the placeholder to its canonical `messageId` and `deliveryState` with zero duplicates and zero extra timeline fetches.
   - **Failure Semantics**:
     - *Transient errors* (relay disconnect/timeout): the bubble stays visible with `deliveryState: 'failed'` and a one-tap retry icon invoking `retryOptimisticMessage(msg)`.
     - *Permanent policy/security rejections* (`invalidRecipient` / blocked peer, `identityChanged` / quarantined peer, `invalidRequest`): the optimistic bubble is removed cleanly and the composer draft is restored so the user never loses unsent text.
3. **Pagination/Reload Merge Safety**: `_loadConversationDetails` preserves any still-in-flight `optimistic-*` messages whose `clientId` is not yet persisted in SQLite, preventing flicker during concurrent sends.

---

## 4. Fine-Grained Reactive State Slices (`packages/relaychat_ui`)

### Problem Solved
Wrapping the root `MaterialApp` (`relaychat_app.dart`) and `RelayChatAdaptiveShell` in a coarse `ListenableBuilder(listenable: store)` caused every single incoming message, upload tick, or 50 Hz call audio frame to rebuild the entire widget tree.

### Domain Bitmask & `ValueNotifier` Slice Isolation

`RelayChatController` tags every `_notify(topics)` call with a `ControllerChangeTopics` bitmask (`account`, `conversations`, `timeline`, `calls`, `meshPeers`, `transfers`, `status`) that advances O(1) monotonic domain revision counters. `RelayChatStore` diffs those counters and notifies **only** the affected `ValueListenable` slices:

| Slice on `RelayChatStore` | Type | Subscribed UI Subtrees | Isolated From |
| :--- | :--- | :--- | :--- |
| `themeModeListenable` | `ValueListenable<ThemeMode>` | Root `MaterialApp` in `RelayChatRootApp` | Messages, calls, uploads, unread counts, syncs |
| `shellListenable` | `ValueListenable<RelayChatShellSlice>` (value-equality `==`) | `RelayChatAdaptiveShell` (sidebar, bottom bar, unread/quarantine badges, incoming-call banner, error bar) | Active-chat messages (when unread stays 0), 50 Hz SFrame call frames, 10 Hz upload/download progress |
| `conversationsListenable` | `ValueListenable<int>` | Split-view selection & inbox conversation list | Theme toggles, call audio frames, transfer ticks |
| `timelineListenable` | `ValueListenable<int>` | Active chat message timeline & composer | Theme toggles, call audio frames, transfer ticks |
| `callsListenable` | `ValueListenable<int>` | Active E2EE call stage bar (`_buildActiveCallBar`) | Timeline, inbox, shell, `MaterialApp`, transfers |
| `transfersListenable` | `ValueListenable<int>` | 2.5px upload bar & per-attachment download bar | Timeline, inbox, shell, `MaterialApp`, calls |
| `meshPeersListenable` | `ValueListenable<int>` | `ContactsView`, `NearbyView` | Theme, calls, transfers |
| `accountListenable` / `statusListenable` | `ValueListenable<int>` | `SettingsView`, `OnboardingScreen`, `RelayChatLockScreen`, scoped indicators | High-frequency media/call frames |

**Design Consideration — Why Zero-Dependency `ValueNotifier` Slices Instead of Riverpod/BLoC?**
- Keeps `pubspec.lock` lean with zero extra third-party runtime dependencies or code-generation steps.
- Remains 100% backwards-compatible with existing `ChangeNotifier` listeners while achieving O(1) subtree rebuild isolation verifiable directly in widget tests.

---

## 5. Zero-Sync-I/O Rendering & Asset Caching (`UiAssetCache` & `RepaintBoundary`)

1. **Zero Synchronous Disk I/O**: Every `FileSystemEntity.typeSync`, `existsSync`, `lengthSync`, and `deleteSync` call has been eliminated from `packages/relaychat_ui/lib`.
2. **`UiAssetCache` (`packages/relaychat_ui/lib/src/ui_asset_cache.dart`)**:
   - **Decoded Thumbnail LRU (`maxThumbnails = 256`)**: Decodes `thumbnailB64` at most once into a cached `MemoryImage`, eliminating per-frame `base64Decode` GC churn inside `build()`.
   - **Optimistic Async File Presence Cache (`maxFileEntries = 512`)**: For downloaded attachments and local avatars, returns immediately without blocking frame 1 (`assumePresentUntilVerified: true`) while running a single deduplicated async `FileSystemEntity.type(path, followLinks: false)` probe in the background; if a file was deleted externally, `fileAvailabilityListenable` flips only that widget to its fallback/redownload control.
3. **`QrCodeView` Matrix Cache**: Bounded static LRU (`32` entries) avoids recomputing ISO/IEC 18004 Reed-Solomon error-correction matrices on parent rebuilds.
4. **`RepaintBoundary` Layer Isolation**: Applied to every message bubble row in `ListView.builder`, voice waveform rows, the active E2EE call stage, and QR `CustomPaint` widgets so animations (voice progress, call duration, scrolling) never repaint neighboring widgets.

---

## 6. Lightweight Latin-First Typography & Shadow-Free WeChat 4.0 Visual System (`WeChatTypography` & `WeChatColors`)

### Problem Solved
1. **Typography Bloat vs. Crisp Latin Rendering**: Using CJK fonts as `ThemeData.fontFamily` forced English letters, timestamps, and numbers to render with loose CJK Latin glyphs, while bundling three static 8 MB CJK OTFs bloated app binaries by ~25 MB even though every major OS already ships high-quality native Simplified Chinese typefaces.
2. **Flat WeChat Visual Discipline**: Excessive `BoxShadow` glows, decorative gradients, and curved left borders on rounded reply quotes felt like a generic SaaS web app rather than native WeChat 4.0.

### Chosen Stack & Engineering Rationale
- **Ultra-Lean Bundled Assets (`packages/relaychat_ui/assets/fonts/`, ~1.5 MB total, SIL OFL 1.1)**:
  - **Primary Latin / Numerals**: `Inter v4.1` (`400 / 500 / 600`, ~1.2 MB)
  - **Monospace Technical Text**: `JetBrains Mono v2.304` (`400`, ~268 KB) via `WeChatTypography.mono()` with `FontFeature.tabularFigures()`
  - **Simplified Chinese Fallback (OS-Native, 0 MB bundled)**: `PingFang SC` (macOS/iOS), `HarmonyOS Sans SC` / `MiSans` / `Noto Sans CJK SC` (Android), `Microsoft YaHei UI` (Windows), and `Noto Sans CJK SC` / `Source Han Sans SC` / `WenQuanYi Micro Hei` (Linux).
- **Why Explicit `'packages/relaychat_ui/<Family>'` Names Without `TextStyle(package: ...)`?**
  - Setting `package: 'relaychat_ui'` on `TextStyle` prefixes *every* string in `fontFamilyFallback`, which would break system `'PingFang SC'`, `'Noto Sans CJK SC'`, and system Emoji fallbacks. Explicit package-qualified constants keep bundled `Inter` and `JetBrainsMono` resolvable while preserving all OS-native CJK and Emoji fonts unprefixed.
- **Shadow-Free RelayChat Signature Visual System (`RelayChatVisualStyle` + `ThemeExtension<WeChatSurfaceColors>`)**:
  - Three switchable flat identities × Light/Dark (6 curated themes persisted per account in SQLite `ui_visual_style`): **Pine Teal** (`#0F766E` / `#F6F6F4` default), **Signal Cobalt** (`#2563EB` / `#F7F8FA`), and **Warm Paper & Olive** (`#4A6B18` / `#F7F6F1`).
  - Signature details: asymmetric `12/12/3/12 px` flat speech bubbles (zero shadows, zero gradients), theme-adaptive desktop navigation rail (`pal.railBg`), Signal Amber (`#D97706`) dual-plane markers distinguishing offline BLE/LAN mesh conversations from online encrypted chats, framed rounded composer islands, and flat neutral `5px` reply quote chips (`pal.replyChipBg`) with zero left-border arc artifacts.
  - Restrained `elevatedShadow` is reserved strictly for floating overlays (select dropdowns, popup menus, modal dialogs).

---

## 7. Key System-Wide Trade-Offs & Design Considerations

| Decision | Chosen Approach | Trade-Off & Rationale |
| :--- | :--- | :--- |
| **Backend Language & DB (`relaychatd`)** | Pure Rust (`axum` + bundled SQLite WAL + `0600` AES-256-GCM at-rest encryption) | Single static binary, zero external DB ops, ~12 MiB runtime RSS, shares exact Rust crypto crates with client engine; scales vertically per self-hosted team instead of multi-region clustered SQL. |
| **Single-Host WebStack Deployment** | Host Caddy `:443` multiplexing `/* -> relaychatd (127.0.0.1:10007)` and `/relay* -> nostr-rs-relay (127.0.0.1:10008)` | Works cleanly behind strict HTTP/HTTPS-only NSG firewalls (ports 80/443) with automatic Let's Encrypt TLS and ~24 MiB combined RAM; full WebRTC UDP media SFU remains optional when UDP `3478`/`30000-30100`/`50000-50100` are opened (clients gracefully use SFrame fallback otherwise). |
| **Protocol-Honest Delivery Status** | Explicit labels (`加密发送中…`, `待发队列`, `中继已接收`, `信使携行中`, `对端已送达`, `对端已读`) | Avoids deceptive double-checkmarks when a relay only accepted an event or BLE broadcast has no receipt. |
| **Trust-Gated Interactive Cards** | `ApprovalActionCard` buttons activate only for `verified`/`pinned`/self senders | Prevents social-engineering/phishing prompts from unknown Nostr or nearby mesh senders while preserving safe readability. |
| **Lightweight Typography (~1.5 MB)** | Bundled `Inter` (400/500/600) + `JetBrainsMono` (400) + OS-native CJK (`PingFang SC` / `HarmonyOS Sans SC` / `Microsoft YaHei UI` / `Noto Sans CJK SC`) | Cuts ~25 MB from repository & app packages compared to bundling multi-weight CJK OTFs while preserving sharp Latin/numeric metrics and authentic OS-native Chinese rendering with zero runtime network font downloads. |
