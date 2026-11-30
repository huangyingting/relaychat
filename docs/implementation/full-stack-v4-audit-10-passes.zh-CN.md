# RelayChat v4：第二轮十遍全栈深度查漏补缺与生产级加固记录（Round-2 10-Pass Full-Stack Audit & Hardening）

本文档记录在 `v3`（`c9f9dcef`）完成首轮十遍审计之后，对 **RelayChat** 全栈（`native/relaychat_nostr`、`services/relaychatd`、`apps/relaychat_native_demo/{android,ios}`、`packages/relaychat_core`、`packages/relaychat_native`、`packages/relaychat_ui`、`api/`、`schema/`、`deploy/`）连续执行的 **第二轮 10 遍系统性深度审查与修复（`v4-pass-01` – `v4-pass-10`）**。

---

## 十轮审查发现与修复总览

### Pass 1（`v4-pass-01`）：NIP-28 公共频道全链路同步与 NIP-46 Relay List 自动发布
- **发现问题**：
  1. Nostr 后台同步守护协程未订阅 NIP-28 `kind 40/41/42`、公域反应 `kind 7` 与撤回 `kind 5`，导致跨客户端加入同一 NIP-28 公共频道后无法实时接收频道消息、元数据更新、点赞与撤回；
  2. NIP-28 `kind 42` 消息未按规范携带 `["e", <channel_id>, <relay_url>, "root"]` 标签，也无法通过已有 64 位十六进制事件 ID 加入存量频道；
  3. NIP-46 远程签名器（`bunker://`）账户在配置中继时未自动签名并发布 `kind 10050`（NIP-17 私信收件箱中继列表）与 `kind 10002`（NIP-65 读写中继列表）。
- **修复内容**：
  - 在 `engine.rs` 扩展实时订阅过滤器覆盖 `kind 40/41/42/7/5`，实现 `ingest_nip28_channel_create`、`ingest_nip28_channel_metadata`、`ingest_nip28_channel_message`、`ingest_public_reaction` 与 `ingest_nip09_deletion`；
  - 支持直接传入 64 位十六进制 `channel_id` 加入已有 NIP-28 频道，发送时自动附带标准 `root` / `reply` 标签；
  - 让 `publish_relay_lists` 统一通过 `AccountNostrSigner` 为本地密钥及 NIP-46 账户签名发布 `10050` 与 `10002`。

### Pass 2（`v4-pass-02`）：跨平面引用回复（Reply Quotes）、反应、编辑、撤回与附件磁盘擦除
- **发现问题**：
  1. 引用回复仅保存本地 UUID 而未映射底层协议事件 ID（Nostr `provider_event_id` / MLS `reply_to` / RelayMesh CBOR `reply_to`），导致接收端无法还原被引用的原消息；
  2. 消息编辑、表情反应与撤回此前仅在部分在线路径生效，Marmot MLS 群组与 RelayMesh 离线平面未统一闭环；
  3. 撤回含附件/语音的消息时仅将数据库标记为 `redacted`，未擦除本地磁盘上的解密附件缓存文件。
- **修复内容**：
  - 在 `store.rs` / `engine.rs` / `mesh.rs` 实现跨平面 `reply_to` 双向解析（发送时解析 `provider_event_id`，接收时回查本地 `message_id` 并输出 `reply_to_message_id`）；
  - 打通 Nostr（NIP-17 / NIP-28 / NIP-25 / NIP-09）、Marmot MLS（加密控制帧 `reaction` / `edit` / `redact`）与 RelayMesh（Noise XX 控制帧）三平面的表情反应、消息编辑与撤回；
  - 撤回消息时自动查询关联附件并彻底删除本地解密缓存文件，同步将附件状态置为 `deleted`。

### Pass 3（`v4-pass-03`）：发件箱重试队列（Outbox Retry）、幂等冲突检测与实时已读回执
- **发现问题**：
  1. `transport_attempts` 表写入在部分失败分支可能产生非规范 `outcome` 值，且断网期间积压的 `queued / uncertain / failed` 消息缺少一键冲刷重发能力；
  2. 相同 `client_id` 若被不同正文复用，此前直接静默去重返回旧记录，违反幂等键防冲突契约；
  3. 跨平面收到对端 `delivered` / `read` 回执更新数据库后，未向前端推送 `timelineChanged` 事件，导致 UI 勾选徽章不实时刷新。
- **修复内容**：
  - 规范化 `transport_attempts` 状态流转与指数退避（最多 8 次尝试），新增 `flush_outbox`（FFI `outbox_flush`）批量重发 Nostr、Marmot 与 RelayMesh 待发队列；
  - 在 `store.rs` 校验同 `(account_id, plane, conversation_id, client_id)` 的正文一致性，不一致时显式返回 `EngineError::IdempotencyConflict`（错误码 `idempotency_conflict`）；
  - 收到 NIP-17 密封回执、MLS 群回执或 RelayMesh Noise 回执并推进 `delivery_state` 时，实时发射 `timelineChanged` 与 `operationChanged`。

### Pass 4（`v4-pass-04`）：辅助服务客户端（`aux_client.rs`）Token 自动续期、无明文唤醒推送与中继引导
- **发现问题**：
  1. `aux_client.rs` 在 Bearer `access_token` 过期收到 `401` 时未自动使用 `refresh_token` 旋转续期；
  2. 语言偏好未向 `relaychatd` 规范的 `zh-CN | en` 归一化；
  3. 客户端引擎缺少调用 `POST /v1/push/wake`（零明文唤醒推送）与 `GET /v1/relays/bootstrap`（推荐中继引导）的原语。
- **修复内容**：
  - 为 `aux_client.rs` 增加透明单次 `POST /v1/sessions/refresh` 自动续期与新令牌加密落盘；
  - 归一化同步偏好字段，新增 `services_wake_push` 与 `services_bootstrap_relays` 引擎及 FFI 命令，并在发起加密通话邀请时自动触发零明文唤醒推送。

### Pass 5（`v4-pass-05`）：Go `relaychatd` 反代安全、连接池、防重放持久化与 Blossom Range 分段下载
- **发现问题**：
  1. 限流器无条件信任客户端伪造的 `X-Forwarded-For` 头，直连部署时可被绕过 IP 限流；
  2. SQLite WAL 未限制单写连接且 PostgreSQL 连接池未配置生命周期上限；
  3. Blossom BUD-01 `GET /{sha256}` 缺少 `Range: bytes=start-end`（`206 Partial Content` / `416`）断点续传与流式媒体支持，且缺少 `(uploader_pubkey, uploaded_unix DESC)` 复合索引。
- **修复内容**：
  - 新增 `-trust-proxy-headers` / `RELAYCHATD_TRUST_PROXY_HEADERS`（默认 `false`，仅受控反代开启时解析 `X-Forwarded-For` / `X-Forwarded-Proto`）；
  - 为 SQLite 配置 `SetMaxOpenConns(1)` + `busy_timeout=5000`，为 PostgreSQL 配置连接池上限与空闲回收；
  - 使用 `http.ServeContent` 原生支持 Blossom `Accept-Ranges: bytes`、`206 Partial Content`、`416 Range Not Satisfiable` 及 `HEAD` 零拷贝响应，并补齐 `blossom_blobs_uploader` 索引与单测。

### Pass 6（`v4-pass-06`）：BLE 信使 GATT 分片修复、NIP-05 SSRF 防护与密码学内存加固
- **发现问题**：
  1. `engine.rs` 离线信使（Store-and-Forward Courier）转发路径曾对超过单帧容量的密文包直接调用 `encode_single_frame`，超过约 400B 时触发 `PayloadTooLarge` 丢包；
  2. NIP-05 `/.well-known/nostr.json` 域名验证未拦截环回地址、RFC1918 私网段、链路本地元数据地址（如 `169.254.169.254`）及 HTTP 重定向，存在 SSRF 风险。
- **修复内容**：
  - 将信使密文转发改为 `RelayMeshFrame::encode_fragmented(..., MAX_GATT_PAYLOAD)`，支持最高 `16 KiB` 密封载荷自动切分为 GATT 分片传输并在对端完整重组；
  - 为 NIP-05 验证器增加 `Policy::none()` 禁重定向、DNS 解析结果全量公网 IP 校验（拦截 Loopback / Private / Link-Local / CGNAT / Multicast / Unspecified）与响应体大小上限；
  - 新增 `tests/v4_audit_capabilities.rs` 覆盖 NIP-28 实时同步、跨平面回复/反应/编辑/撤回、幂等冲突、Outbox 重试、大包信使分片与 SSRF 拦截（Rust 全套 29 项测试与 `clippy -D warnings` 零警告通过）。

### Pass 7（`v4-pass-07`）：Android Kotlin 与 iOS Swift 原生蓝牙 / 生物识别 / 系统通话桥加固
- **发现问题**：
  1. Android `RelayMeshBlePlugin.kt` 调用 `setCharacteristicNotification` 后未写入标准 CCCD 描述符 `0x00002902-...`，且仅订阅了 RelayMesh 特征值而漏订 BitChat 特征值，并在 Android 13+（API 33+）缺少新版 `onCharacteristicChanged(..., value: ByteArray)` 回调；
  2. Android `RelayChatHostPlugin.kt` 在设备未设置系统锁屏时（`!km.isDeviceSecure`）曾误放行 `authenticateBiometric` 返回 `true`，且 SAF 选文件丢失了真实文件名 `DISPLAY_NAME`；
  3. Android `RelayChatConnectionService.kt` 与 iOS `RelayChatHostPlugin.swift` 的系统接听/挂断/静音回调未向 Flutter 暴露统一事件流。
- **修复内容**：
  - 修复双端 BLE 插件：Android 队列化写入 `0x2902` CCCD 描述符、同时订阅 RelayMesh 与 BitChat 特征值、兼容 API 33+ 回调、上报真实 `rssi` 与 `getStatus`；iOS 同时广播/扫描双服务 UUID 并在特征更新时附带最近 `RSSI`；
  - 修复安全漏洞：设备未启用系统安全锁屏时 `authenticateBiometric` 严格返回 `false`；SAF 文件拷贝保留净化后的 `OpenableColumns.DISPLAY_NAME`；补齐 `stopAudio`；
  - 双端新增 `io.relaychat.rtc/callkit_events` `EventChannel`（iOS 在 `AppDelegate.swift` 注册），将系统来电界面的 `answer` / `reject` / `end` / `mute` 动作实时派发至 Dart 层。

### Pass 8（`v4-pass-08`）：Dart 双 Isolate 原生网关与平台宿主桥闭环
- **发现问题**：
  1. `RelayChatEngineGateway` 与 `WorkerIsolateEngineGateway` 尚未暴露 `flushOutbox`、`triggerWakePush` 及 `MessagingFailure.idempotencyConflict` 精确错误映射；
  2. `RelayMeshBleHostBridge._outboundPump` 定时轮询缺少非重入互斥保护，慢速 GATT 写入时可能并发重入导致分片乱序；
  3. 系统 CallKit / ConnectionService 事件尚未与 `RelayChatController` 通话状态机联动。
- **修复内容**：
  - 在 `relaychat_core` 与 `relaychat_native` 补齐 `OutboxFlushResult`、`flushOutbox`、`triggerWakePush` 与 `'idempotency_conflict'` 错误映射（`relaychat_core` 10/10、`relaychat_native` 6/6 真 FFI 测试全绿）；
  - 在 `RelayMeshBleHostBridge` 增加 `_draining` 非重入锁、邻居 `peerRssi` 实时信号强度采集、账户解锁/切换时自动同步 BLE 工作模式、`saveBiometricPin`、`stopAudioPlayback` 以及 `io.relaychat.rtc/callkit_events` 系统通话控制自动联动。

### Pass 9（`v4-pass-09`）：Flutter Material 3 UI 体验升级与组件/宿主桥自动化验证
- **发现问题**：
  1. 新建会话弹窗创建 NIP-28 公共频道时不支持填入已有 64 位十六进制频道 ID 加入存量频道；
  2. 聊天气泡引用回复仅展示截断 ID 而非原消息发送者与正文预览，自己发出的消息缺少 `✓` / `✓✓ 已读` 状态徽章及失败一键重发按钮；
  3. 语音消息播放缺少停止按钮，启用 PIN 锁时未同步写入硬件生物识别保险箱。
- **修复内容**：
  - 升级 `ChatsView` 与 `SettingsView`：支持通过 64-hex Channel ID 加入已有 NIP-28 频道、气泡内嵌原消息预览卡片（`reply-quote-...`）、发送方 `✓` / `✓✓ 已读` 实时回执徽章、单条 `重试发送` 与顶栏/设置页待发队列冲刷按钮、语音停止按钮以及设置 PIN 时自动注册 `saveBiometricPin`；
  - 在 `RelayChatController` 引入微任务事件合并刷新（`_scheduleCoalescedEventRefresh`），消除高频批量事件下的重复快照重拉；
  - 新增 NIP-28 频道加入、引用预览、Outbox 重试 + 实时已读回执以及 BLE/Biometric/CallKit 宿主桥自动化测试（`relaychat_ui` 5/5 测试零警告通过，含 `360x800` 窄屏零溢出回归）。

### Pass 10（`v4-pass-10`）：OpenAPI / JSON-RPC / SQL 契约对齐、代码格式化与 Release 全栈回归门禁
- **发现问题**：
  1. `api/native-bridge.json` 未收录 `idempotency_conflict`、`outbox.flush`、`services.wakePush`、`services.bootstrapRelays` 及 `messages.sendText` 的 `reply_to_message_id` 参数；
  2. `api/relaychat-services.openapi.yaml` 缺少 `POST /v1/push/wake` 与 Blossom `HEAD/PUT /upload`、`GET/HEAD/PUT/DELETE /{sha256}` 完整契约，`schema/services.sql` 与 `schema/calls.sql` 缺少 `service_auth_replays`、`blossom_blobs` 表及 `call_idempotency_expiry` 索引；
  3. `engine.rs` 在构造 NIP-40 `["expiration", ...]` 标签时对毫秒使用向下整除（`exp_ms / 1000`），且对 NIP-17 `kind 15` 加密文件谣言误传毫秒值而非秒级时间戳，导致亚秒级/短 TTL 消息被提前截断过期；
  4. `deploy/Dockerfile.relaychatd` 与 `deploy/docker-compose.yml` 未显式声明 `RELAYCHATD_TRUST_PROXY_HEADERS` 安全默认值。
- **修复内容**：
  - 全面同步 `api/native-bridge.json`、`api/relaychat-services.openapi.yaml`、`api/relaychat-calls.openapi.yaml`、`schema/services.sql`、`schema/calls.sql` 与 `deploy/*`；
  - 在 `engine.rs` 统一使用向上取整秒级时间戳 `exp_ms.div_ceil(1000)` 构造 NIP-17 `kind 14/15` 与 NIP-28 `kind 42` 的 NIP-40 `expiration` 标签；
  - 执行与 `.github/workflows/relaychat.yml` 完全一致的全栈验证门禁：
    - Python 设计与契约校验：`python3 -m unittest discover -s tools/tests -v` & `python3 tools/validate_design.py`
    - Go 后端服务：`gofmt`、`go vet ./...`、`go test -race ./...`、`CGO_ENABLED=0 go build`
    - Rust 多平面核心引擎：`cargo fmt --check`、`cargo clippy --all-targets --locked -- -D warnings`、`cargo test --locked`（29/29 全绿）、`cargo build --locked --release --lib`
    - Dart / Flutter 四包：`dart format --set-exit-if-changed`、`dart/flutter analyze`、`dart/flutter test`（`relaychat_core` 10/10、`relaychat_native` 6/6、`relaychat_ui` 5/5、`relaychat_native_demo` 3/3 全绿）
    - Linux Release 独立桌面产物：`flutter build linux --release` 产出包含最新 `librelaychat_nostr.so` 的可执行包 `build/linux/x64/release/bundle/relaychat_native_demo`。
