# RelayChat v5：第三轮 10 轮全栈深度审计、边界渗透加固与缺失能力补齐报告

本文档记录在 `RelayChat v4`（提交 `9ccf84a5`）基础上执行的**第三轮 10 轮系统性深度审计与全栈补齐（Passes 1–10）**。每一轮均针对跨层协议状态机、加密媒体安全边界、跨平面隐私隔离、服务端鉴权与分页游标、近场 BLE DoS 防护、原生宿主桥接与 Flutter Material 3 交互完整性进行了逐项排查、修复与回归验证。

---

## 第 1 轮（Pass 1）：在线 Nostr / NIP-17 / NIP-28 / Marmot OpenMLS 发送幂等性与收件箱中继路由

### 审计发现的问题
1. **Outbox 重试导致双花棘轮与重复消息 ID**：此前 `outbox` 在重试时重新签名 NIP-59 `kind 1059` 礼物封装或重新推进 OpenMLS 发送端棘轮，可能导致对端收到重复 `rumor_id` 或 MLS Sender Ratchet 失步；同时附件发送失败后未进入持久化 `outbox` 重试链路。
2. **缺少对端 `kind 10050` 私信收件箱中继定向路由**：NIP-17 礼物封装此前广播至全部通用中继，未优先查询并定向投递至接收方声明的 `kind 10050` DM Relays。
3. **NIP-59 随机化时间戳回溯窗口不足**：NIP-59 将 `kind 1059` 外层 `created_at` 随机回拨最多 2 天（`172800` 秒），原水位线未减扣重叠窗口可能导致漏收离线礼物封装。
4. **`update_message_delivery` 状态倒退与 `record_outbox_attempt` 约束冲突**：晚到的 `accepted` 可能覆盖已落库的 `delivered/read` 状态，且重试计数更新时状态枚举不满足 SQLite `CHECK` 约束。

### 修复与增强
- **精确报文落库重试（`engine.rs` / `store.rs`）**：在网络发送前将已签名的精确报文（`nip17_wraps`、`signed_nostr`、`marmot_frame`）持久化至加密 `outbox` 表，`flush_outbox` 重发完全相同的密文帧，零重复 `rumor_id`、零 MLS 棘轮二次推进；补齐附件消息的 `outbox` 持久化与重试恢复。
- **对端 `kind 10050` 定向发现与投递**：新增 `discover_recipient_dm_relays`，通过 `client.send_event(ev).to(target_urls)` 定向投递接收方 DM 收件箱中继，并支持 `require_recipient_dm_relays` 严格策略（缺失时返回 `RecipientNotReady`）。
- **NIP-59 2 天重叠同步窗口与单调投递状态机**：`nostr_giftwrap_sync_secs` 自动回退 `172800` 秒重叠窗口（由 `seen_packets` 幂等去重）；`update_message_delivery` 严格按单调优先级推进，绝不从 `read/delivered` 倒退回 `accepted`。

---

## 第 2 轮（Pass 2）：Blossom E2EE 加密媒体存储 SSRF、任意本地文件读取/删除与流式上限加固

### 审计发现的问题
1. **恶意 `file://` URL 任意本地文件读取风险**：远端对端若在附件元数据中注入 `url: "file:///etc/passwd"`，下载逻辑可能读取本地敏感文件并缓存返回。
2. **`delete_attachment_everywhere` 任意路径删除风险**：远端入站消息若携带构造路径，删除附件时可能误删应用沙盒外文件；同时 `sweep_expired` 未校验 `ciphertext_sha256` 是否为严格 64 位小写十六进制。
3. **Blossom HTTP SSRF、30x 重定向绕过与超大响应体内存膨胀**：HTTP 客户端默认跟随重定向至内网地址，且未按流式分块限制下载体积；BUD-11 `Authorization: Nostr <token>` Base64 编码变体不统一。

### 修复与增强
- **严格沙盒隔离（`media.rs` / `store.rs`）**：仅当账号未配置 `blossom_url` 且规范化路径严格位于 `<vault_dir>/blossom_staging/<64-hex-sha256>` 内时才允许读取本地暂存密文；外部注入 `file://` 一律拒绝（`InvalidRelay`）；删除操作严格限定在自身 `blossom_staging` 与 `attachment_cache` 目录内，`sweep_expired` 强制校验 64 位十六进制哈希。
- **SSRF 防护与流式大小门控**：`reqwest` 禁用自动重定向（`redirect::Policy::none()`），解析并拒绝私网/链路本地/云元数据 IP（仅允许显式配置的本地测试源）；下载采用分块流式累加，超过 `MAX_ATTACHMENT_BYTES + 64` 立即中止；BUD-11 统一采用标准无填充 `base64url`（`URL_SAFE_NO_PAD`）。

---

## 第 3 轮（Pass 3）：客户端加密保险箱补齐会话置顶/免打扰/未读计数、跨平面身份绑定吊销与受控转发门控

### 审计发现的问题
1. **`U04` 会话管理缺失置顶、免打扰与未读计数**：`ConversationView` 缺少 `pinned`、`muted`、`unread_count` 字段与持久化接口。
2. **`U09` 跨平面身份绑定缺少查看与吊销能力**：扫码绑定 Nostr 公钥与 RelayMesh 指纹后，用户无法在本地查看已生效绑定或主动撤销绑定，且过期绑定未被定期清理。
3. **`U05` 跨平面消息转发缺少内核级受众二次确认强制门控**：设计规范要求跨会话/跨平面分享必须经过显式受众确认（否则返回 `permission_required`），此前内核层未提供该受控命令。

### 修复与增强
- **会话元数据与未读引擎（`store.rs` / `engine.rs` / `ffi.rs`）**：在加密 `settings` 表（`conv_meta:<conversation_id>`）持久化 `pinned` 与 `muted`，会话列表按 `pinned DESC, last_activity_ms DESC` 排序，精准统计入站未读消息并在 `mark_message_read` 时清零；导出 FFI 命令 `conversations_pin` 与 `conversations_mute`。
- **身份绑定列表、吊销与过期清理**：新增 `IdentityBindingViewDto`、`mesh_list_bindings` 与 `mesh_revoke_binding` FFI 命令，并在 `sweep_expired` 中自动清理已过期的 `identity_bindings`。
- **跨平面受控转发门控（`messages_share_cross_plane`）**：当源消息跨越会话或通信平面且 `audience_confirmed == false` 时，Rust 内核直接拒绝并返回 `EngineError::PermissionRequired`（`"permission_required"`）。

---

## 第 4 轮（Pass 4）：WebRTC / LiveKit SFU 通话成员变更自动轮换密钥、跨会话信令隔离与重放防御

### 审计发现的问题
1. **Marmot MLS 群成员移除或退群未联动活跃通话**：当群组执行成员移除或退群时，同一会话下正在进行的音视频通话未立即吊销被移除者并轮换媒体密钥。
2. **通话信令缺少跨会话绑定校验与 `key_epoch` 单调性防重放**：跨会话伪造 `call_id` 信令或重放旧 `rekey` 信令可能导致状态错乱，且 `rekey` 信令未携带更新后的 `invitation_capability`。

### 修复与增强
- **MLS 群成员与通话密钥强联动（`engine.rs` / `calls.rs`）**：`modify_marmot_membership`（`add`/`remove`/`leave`）自动同步更新该会话所有活跃通话参与者并推进 SFrame 媒体密钥 Epoch；当入站 MLS Commit 将本机移出群组时自动终止本地活跃通话。
- **严格信令会话绑定与单调 Epoch 校验**：所有通话信令强制校验 `st.view.conversation_id == conv_id`；`rekey` 信令强制要求 `signal.key_epoch > st.view.key_epoch`（重放旧轮次返回 `IdempotencyConflict`），并同步刷新 `invitation_capability`。

---

## 第 5 轮（Pass 5）：Go `relaychatd` 后端唯一标签校验、游标主体绑定与吊销清理加固

### 审计发现的问题
1. **NIP-98 / BUD-11 重复关键标签歧义攻击**：构造多个 `u`、`method`、`t`、`expiration` 或 `x` 标签可能造成验证器与业务逻辑读取不一致。
2. **`GET /v1/devices` 分页游标未绑定认证主体（Principal）**：跨账号复用游标存在枚举边界偏移隐患。
3. **吊销设备未同步清理推送令牌，且通话重放缓存早于参与者白名单检查**：`DELETE /v1/devices/{id}` 后残留推送订阅；被踢出通话列表的成员若重放旧 `Idempotency-Key` 可能拿到缓存的旧 `JoinGrant`；`GET /list/{pubkey}` 未强制要求认证公钥等于目标 `pubkey`。

### 修复与增强
- **`nostrauth.go` 严格唯一标签验证**：限制 `MaxEventTags = 64`，新增 `uniqueTagValue` 拒绝重复关键标签、未来偏移时间戳及非 64 位小写十六进制 `x` 哈希。
- **`server.go` 安全加固与并发竞态验证**：分页游标采用 HMAC-SHA256 绑定当前认证公钥；吊销设备立即级联删除 `service_push_subscriptions`；`joinCall` 先校验当前参与者白名单再读取幂等缓存；`GET /list/{pubkey}` 强制本人公钥鉴权。新增 `TestV5DuplicateTagCursorBindingAndEvictedJoinHardening` 并通过 `go vet ./... && go test -race ./...`。

---

## 第 6 轮（Pass 6）：`RelayMesh v1` 与 `BitChat v1` 蓝牙分片重组防污染、流配额与缓存权限加固

### 审计发现的问题
1. **BitChat 分片重组键缺少发送者隔离与单源配额**：`bitchat_fragments` 仅以 `(account_id, fragment_id)` 为键，附近恶意节点可碰撞 `fragment_id` 污染正常重组流或耗尽全局分片表。
2. **GATT 入站帧大小、过期 `RCM1` 包与密钥变更节点（`changed`）拦截不严**：超大畸形帧、已过期 `RCM1` 包、超上限 `hop_count` 及已处于 `changed` 隔离态的 BitChat 节点需在入口直接丢弃；离线内联附件落盘需强制 `0600` 权限。

### 修复与增强
- **发送者作用域隔离与双层流配额（`mesh.rs`）**：`bitchat_fragments` 改为 `(account_id, sender_id, fragment_id)` 复合键，实施单源最多 `32` 流、全局最多 `256` 流、单分片上限 `1024` 字节配额；`push_gatt_frame` 同样实施队列与字节上限。
- **入口包过滤与 `0600` 密文缓存**：丢弃已过期 `RCM1` 帧、钳制 `MAX_MESH_HOPS`、拦截 `trust == "changed"` 的 BitChat 对端帧，并在 Unix 平台对内联解密缓存强制设置 `0o600` 权限。新增 `native/relaychat_nostr/tests/v5_audit_security_and_state.rs`（全部 34 项 Rust 测试与 `clippy -D warnings` 零警告通过）。

---

## 第 7 轮（Pass 7）：Android / iOS / Linux 原生宿主安全清单、文件选择器上限与隐私防截屏加固

### 审计发现的问题
1. **Android 备份泄漏风险与 Android 14+ 前台音视频服务权限缺失**：`AndroidManifest.xml` 未显式设置 `android:allowBackup="false"`，且缺少 `FOREGROUND_SERVICE_MICROPHONE` 与 `FOREGROUND_SERVICE_CAMERA`。
2. **移动端文件选择器无体积上限，且缺少 `clearPin` 与防截屏/后台模糊遮罩控制**：选择超大文件可能撑爆临时缓存；解除 PIN 时未同步清除系统生物识别凭据；缺少 Android `FLAG_SECURE` 与 iOS 后台切换高斯模糊遮罩。
3. **Linux CMake configure 期静态判断导致重新编译的 `.so` 未自动随 `install` 更新**。

### 修复与增强
- **Android / iOS 原生插件加固**：`AndroidManifest.xml` 禁用云备份并补齐前台麦克风/摄像头服务权限；`RelayChatHostPlugin.kt` 与 `RelayChatHostPlugin.swift` 为文件选择器增加 `20 MiB` 流式上限与 `0600` 权限，并实现 `io.relaychat.security/biometrics` 的 `"clearPin"` 与 `"setScreenPrivacy"`（Android `FLAG_SECURE` + iOS `AppDelegate.swift` 切换后台自动挂载 `UIVisualEffectView` 模糊隐私盾）。
- **Linux `CMakeLists.txt` 构建修复**：改为安装期 `install(CODE ...)` 动态拷贝最新 `librelaychat_nostr.so` 至 `bundle/lib/`。

---

## 第 8 轮（Pass 8）：`relaychat_core` 与 `relaychat_native` 持久 Worker Isolate FFI 全链路升级

### 修复与增强
- 在 `ConversationSummary` 补齐 `pinned`、`muted`、`unreadCount`，在 `CallSessionView` 补齐 `participants`，在 `MessageItem` 新增协议诚实状态标签 `honestDeliveryLabel`（严格区分 `中继已接收`、`近场已广播 (无回执)`、`信使携行中`、`对端已送达` 与 `对端已读`），并新增 `IdentityBindingSummary` 与 `MessagingFailure.permissionRequired / identityChanged`。
- 在 `RelayChatEngineGateway`、`InMemoryMultiPlaneGateway`、`WorkerIsolateEngineGateway` 与 `RelayChatController` 完整打通 `conversations_pin`、`conversations_mute`、`mesh_list_bindings`、`mesh_revoke_binding`、`messages_share_cross_plane`、`updateActiveCallParticipants` 与 `handleAppBackgroundedAutoLock`。
- 补充 `reactive_controller_test.dart` 与真实 Rust 动态库驱动的 `worker_isolate_gateway_test.dart` 端到端测试，全部通过。

---

## 第 9 轮（Pass 9）：Flutter Material 3 全界面交互、诚实投递状态、跨平面转发确认弹窗与后台自动锁库

### 修复与增强
- **生命周期自动锁库与系统安全桥接（`relaychat_app.dart` / `store.dart` / `settings_view.dart`）**：`RelayChatAdaptiveShell` 实现 `WidgetsBindingObserver`，在应用进入 `hidden/paused` 后台且已启用 PIN 时自动锁定加密保险箱；导航栏聊天图标显示未读角标；设置页新增“防截屏与后台应用切换器模糊保护”开关，并在解除 PIN 或擦除账户时同步调用 `clearBiometricPin`。
- **会话置顶/免打扰/未读角标、受控跨平面转发与通话成员轮换（`chats_view.dart`）**：收件箱渲染置顶图钉、免打扰图标、未读徽章与无障碍 `Semantics` 描述；消息气泡显示诚实协议投递标签，并新增“跨平面受控转发…”弹窗（展示目标会话加密/公开属性并强制勾选受众二次确认后方可转发）；通话栏新增“成员轮换”弹窗支持实时增删通话成员并推进 Epoch。
- **跨平面身份绑定可视化与一键撤销（`nearby_view.dart`）**：展示所有已核验的 `Nostr ↔ RelayMesh` 身份绑定并支持一键撤销。新增 `v5 UI` 端到端组件测试全部通过。

---

## 第 10 轮（Pass 10）：契约 Schema 同步、全栈 CI 门禁验证与 Linux Release 桌面包构建

### 完成工作与验证结果
- 同步更新 `api/native-bridge.json` 与 `api/native-types.schema.json`（新增 `IdentityBindingView`、`ConversationRef` 置顶/免打扰/未读字段以及 `conversations.pin`、`conversations.mute`、`messages.shareCrossPlane`、`mesh.listBindings`、`mesh.revokeBinding`、`calls.updateMembership` 命令契约）。
- 执行全仓库端到端验证门禁并全部 100% 通过：
  1. `python tools/validate_design.py` 与 `pytest tools/tests` 设计契约、OpenAPI、SQLite/PostgreSQL Schema、SVG 与本地链接校验通过。
  2. `services/relaychatd`：`go vet ./... && go test -race ./...` 全部通过。
  3. `native/relaychat_nostr`：`cargo clippy --all-targets -- -D warnings` 零警告，全部 34 项集成与单元测试通过，`cargo build --release` 产出最新 `librelaychat_nostr.so`。
  4. `packages/relaychat_core`、`packages/relaychat_native`、`packages/relaychat_ui`、`apps/relaychat_native_demo`：`dart analyze` 零问题，`flutter test` 全部通过。
  5. `flutter build linux --release` 构建独立桌面发行版成功，确认 `build/linux/x64/release/bundle/lib/librelaychat_nostr.so` 已自动随构建安装就位。
