# RelayChat v7：第五轮 10 轮全栈深度审计、抗 DoS / 反伪造 / 多设备闭环与双 Isolate 无阻塞加固报告

本文档记录在 `RelayChat v6`（提交 `15a03c09`）基础上执行的**第五轮 10 轮系统性深度审计与全栈加固（Passes 1–10）**。本轮围绕不可信中继发现防 SSRF、OpenMLS 多设备全叶原子驱逐、崩溃后 Outbox 诚实状态恢复、Noise XX 半开握手抗抢占、多上传者 Blossom 引用计数、双工作 Isolate 无阻塞 FFI 通道，以及移动端无云备份保险箱目录与系统来电 `call_id` 精确同步展开。

---

## 第 1 轮（Pass 1）：Nostr 协议边界、不可信中继发现防 SSRF 与 OpenMLS 多设备群组闭环

### 审计发现的问题
1. **不可信对端 `kind 10050` 收件箱中继 SSRF 与连接池膨胀风险**：自动连接对端发布的 `kind 10050` 中继时未限制仅允许公网 `wss://` 域名，恶意对端可诱导客户端向内网/回环发起连接或无限扩张中继池。
2. **NIP-59 内层 Rumor 缺少负载上限、未来时钟漂移与 NIP-40 过期拦截**；`kind 0` / `kind 3` / `kind 10002` 读取路径缺少显式 `event.verify()`。
3. **NIP-46 远程签名回包缺少客户端公钥核对且 `seen` 集合无界**。
4. **OpenMLS 群组移除成员时仅移除首个匹配叶节点**，若目标成员拥有多台配对副设备叶节点则会残留群组解密权限；本机被移出群组后未归档清理本地群状态；账户锁定时后台 Nostr 连接与待读事件未清理。

### 修复与增强
- **`nostr_ext.rs` / `engine.rs`**：新增 `is_safe_discovered_relay_url`（强制 `wss://`、DNS 解析拦截私网/回环/元数据 IP，并限制单账号动态连接池 `< 48`）；NIP-59 拆封实施 `256 KiB` 上限、`now + 15m` 未来漂移拦截与 NIP-40 `expiration` 过期丢弃；`kind 0/3/10002` 与 `process_inbound_nostr_event` 入口统一执行 `MAX_EVENT_BYTES` 与 `event.verify()`；NIP-46 校验客户端公钥并将 `seen` 限制为 `2048` 有界队列。
- **`mls.rs` / `engine.rs`**：OpenMLS 支持同账号多叶节点识别，移除成员时收集该公钥关联的**全部**叶节点索引并在单次 `remove_members` Commit 中原子驱逐；本机叶节点被移除时自动清理 `engine_mls_groups` 并标记会话归档；`lock_account` 立即断开后台运行态并清空 `EventBus` 中该账户的待推送事件，`unlock_account` 自动重连并刷出 Outbox。

---

## 第 2 轮（Pass 2）：本地加密保险箱（OWASP Argon2id）、崩溃恢复、防伪造回执与完整便携备份

### 审计发现的问题
1. **`argon2::Argon2::default()` 隐式依赖库默认参数**，未显式固定 OWASP 推荐参数；`export_nip49_ncryptsec` 缺少口令长度上限保护。
2. **进程崩溃或断电重启后，处于 `'sending'` 状态的 Outbox 与消息行永久卡死**，违背诚实投递状态机契约。
3. **`record_receipt` 未拒绝发送者自伪造的送达/已读回执**，且部分存储写入 API 缺少 `ensure_unlocked` 门控。
4. **`PortableAccountBackup` 仅备份密钥与端点**，未携带联系人信任表、会话元数据与用户偏好设置；锁屏期间 `sweep_expired` 无法清理已解密落盘的过期附件缓存。

### 修复与增强
- **`crypto.rs` / `store.rs`**：显式锁定 OWASP Argon2id 参数（`m = 19_456 KiB, t = 2, p = 1, 32B`），限制 NIP-49 口令 `<= 1024` 字节；库打开时自动将崩溃遗留的 `'sending'` Outbox 与消息恢复为 `'uncertain'`；为 10 个核心读写入口补齐 `ensure_unlocked` 门控。
- **防伪造回执与完整备份**：`record_receipt` 在检测到 `sender == peer_external_id` 时直接拒绝写入 `receipts` 且不升级消息状态；`timeline_page` SQL 增加 `expires_at_ms` 纵深过滤；`sweep_expired` 支持在锁屏状态下安全物理删除过期解密缓存文件；`PortableAccountBackup` 扩展支持 `peers`、`conversations` 与白名单 `settings`（含 `mesh.courier_enabled`）完整恢复；`aux_client.rs` 增加路径段安全校验。

---

## 第 3 轮（Pass 3）：Blossom 密文媒体与语音消息（MIME 白名单、BiDi 欺骗防护与 NIP-28 元数据）

### 修复与增强
- **`media.rs` / `engine.rs` / `mesh.rs`**：新增 `is_safe_mime_type`（将 `image/svg+xml`、HTML/脚本类 MIME 降级为 `application/octet-stream`）与 `sanitize_display_filename`（剥离路径穿越、控制字符与 Unicode BiDi RLO `\u{202E}` 扩展名欺骗字符）；推迟本地解密缓存落盘至 Blossom 上传成功之后；补齐 NIP-28 `kind 42` 公共频道中的附件与语音波形元数据编解码；支持 `client_id` 媒体发送幂等复用；修复 `send_voice_note_expiring` UTF-8 截断与路径安全校验。

---

## 第 4 轮（Pass 4）：WebRTC / LiveKit SFU 端到端加密通话状态机、墓碑防复活与多设备响铃协同

### 修复与增强
- **`calls.rs` / `engine.rs`**：强制 `MEDIA_FRAME_V2_MAGIC`（`0xF2`）+ 64 位序号 + 64 包滑动窗口反重放（移除无序号旧帧回退，限制单帧 `<= 512 KiB`）；修正 `sanitize_sfu_url` 保留无尾斜杠源站并剥离 URL 片段；新增容量 `256`（10 分钟 TTL）的 `ended_calls` 通话墓碑环防止乱序旧 `"invite"` 复活已挂断通话；新增 `90s` 响铃超时自动清理与单账号单活跃通话门控；校验入站通话信令已认证发送者身份与 `reject_call` 账户归属；本机接听或拒接时通过 NIP-17 自抄送通知同账号其他设备触发 `callDismissed`（`answered_elsewhere`）自动消音。

---

## 第 5 轮（Pass 5）：Go `relaychatd` 服务端时间字典序修复、多上传者 Blossom 引用计数与 JWS 加固

### 修复与增强
- **`store.go` / `postgres_store.go` / `schema/services.sql`**：使用定宽 `sqlTimeLayout`（`2006-01-02T15:04:05.000000000Z`）修复 `RFC3339Nano` 变长小数位导致的 SQLite 文本时间戳比较乱序问题；新增 `blossom_blob_owners` 引用计数表，确保多用户上传相同密文哈希时单方 `DELETE` 仅移除自身所有权而不破坏其他上传者的密文可用性，支持 `/{sha256}.ext` 删除路径解析与可选 `RequireAuthForBlossomList`。
- **`nostrauth.go` / `server.go` / `push.go`**：强化 `VerifyDeviceProofJWS` 声明与有效期校验；限制单公钥并发挑战数（`32`）；禁止服务端出站 Webhook/Push/LiveKit HTTP 客户端自动跟随重定向；补齐安全响应头与幂等 `handleEndCall`，新增 `TestV7AuditHardening` 全部通过 `go test -race ./...`。

---

## 第 6 轮（Pass 6）：离线蓝牙网格（`RelayMesh v1` + `BitChat v1`）抗握手抢占与自动信使投递

### 修复与增强
- **`mesh.rs`**：将未完成身份认证的响应方 Noise XX 半开握手隔离至有界映射 `pending_responders` 与 `bitchat_responders`（容量 `<= 128`，`15s` 超时），彻底消除伪造 `msg1` 覆盖已建立加密会话的 DoS 漏洞及双向同时发起握手的眩光冲突；限制 `pending_cleartext`（`32`）与已建立会话表（`256`）；当收到目标节点 `"announce"` 信标时自动检索并投递本地暂存的离线信使包裹（`take_courier_payloads_for_routing_tag`），并在 `MeshStatusView` 实时反映 SQLite 持久化信使包裹计数；对近场内联附件同样实施 MIME 与 BiDi 文件名净化；离线信标时间窗兼顾防未来漂移（`<= now + 5m`）与无 NTP 灾备时钟兼容。

---

## 第 7 轮（Pass 7）：Android / iOS / Linux 原生宿主插件并发安全、GATT 队列与交互式扫码清理

### 修复与增强
- **Android (`RelayMeshBlePlugin.kt` / `RelayChatHostPlugin.kt` / `RelayChatConnectionService.kt`)**：按对端地址派生稳定 `peerSourceTag` 防止多节点并发分片重组串包；实现串行 CCCD 描述符写入队列（`onDescriptorWrite`）并将并发 GATT 客户端连接数控制在 `< 8`；录音采样率钳制在 `8_000..48_000 Hz` 且防止并发录音覆盖；拒绝 0 字节空文件选择并启动时清理过期临时附件；支持按 `call_id` 精确关闭系统来电界面。
- **iOS (`RelayMeshBlePlugin.swift` / `RelayChatHostPlugin.swift`) & Linux (`my_application.cc`)**：iOS 同步实现每对端 `peerSourceTag`、采样率钳制、并发录音保护、iOS 15+ 下滑关闭扫码弹窗时的相机与 Continuation 清理（`ScannerPreviewViewController`）及 `call_id` 级 CallKit 挂断；Linux GTK 文件选择器拒绝 0 字节文件；`scripts/build_mobile_native.sh` 增加产物存在性断言。

---

## 第 8 轮（Pass 8）：Rust C-ABI 边界、双工作 Isolate 无阻塞网关与响应式控制器硬化

### 修复与增强
- **`ffi.rs` / `engine.rs`**：统一钳制 `timeline_page` 与 `search_messages` 分页上限（`1..=100`，与 `store.rs` 契约严格一致），增加内存态 PIN 连续失败指数冷却与 `peersChanged` 事件推送，`flush_outbox` 返回明确 `failed` 计数。
- **`worker_isolate_gateway.dart` & `reactive_controller.dart`**：新增独立实时查询 Isolate（`relaychat-ffi-realtime`）分流快照、时间线、连接状态与音频帧发送，使高耗时 Argon2id 密钥派生/备份绝不阻塞 UI 实时读取；实施 `512` 并发请求背压保护与确定性 FNV-1a `_sourceTagToU16`；控制器支持 `callDismissed` 多设备消音提示、`resyncRequired` 非当前会话缓存驱逐、`markRead` 去重与短公钥截断保护。

---

## 第 9 轮（Pass 9）：Flutter UI 状态隔离、防云备份保险箱路径与敏感剪贴板自动擦除

### 修复与增强
- **防云备份目录与宿主联动 (`relaychat_app.dart` / `store.dart`)**：移动端通过 `getVaultDir` 将加密数据库定位至 Android `noBackupFilesDir/relaychat` 与 iOS `Application Support/RelayChat`（标记 `isExcludedFromBackup = true`）；锁屏或退后台自动调用宿主 `stopAudio` 停止语音外放；复制备份密文或 `ncryptsec1` 后 45 秒自动核对并清空系统剪贴板；系统来电事件增加 `call_id` 一致性校验防止过期挂断误伤新来电。
- **`chats_view.dart` / `settings_view.dart`**：通过 `RelayChatStore` 监听在切换会话时安全清空未提交的消息编辑草稿（保持 `build()` 纯净无副作用）；导出备份后立即清空口令输入框，切换账户时自动清理跨账户敏感输入框，并在设置页提供多设备配对二维码相机扫描入口。

---

## 第 10 轮（Pass 10）：全栈编译、静态分析、竞态检测、跨语言联调与 Linux Release 产物验证

| 验证层级 | 执行命令 | 结果 |
| --- | --- | --- |
| 设计与契约校验 | `python tools/validate_design.py` + `unittest discover -s tools/tests -v` | 契约全部通过，19/19 单元测试通过 |
| Rust 核心引擎 (`1.100.0`, `edition = "2024"`) | `cargo clippy --all-targets -- -D warnings` + `cargo test` + `cargo build --release` | **0 警告**，10 个测试二进制共 **43 项集成测试全部通过**（含 `v7_audit_security_and_state`），产出 `librelaychat_nostr.so` |
| Go 后端服务 (`1.27.4`) | `go vet ./...` + `go test -race ./...` | **0 警告**，全部包竞态测试（含 `TestV7AuditHardening`）通过 |
| Dart 核心状态层 (`relaychat_core`) | `flutter analyze && flutter test` | **0 问题**，13/13 测试通过 |
| Dart 双工作 Isolate FFI (`relaychat_native`) | `flutter analyze && flutter test` | **0 问题**，6/6 真实 Rust C-ABI 跨线程并发与配对测试通过 |
| Flutter UI 与宿主桥接 (`relaychat_ui`) | `flutter analyze && flutter test` | **0 问题**，9/9 多平面交互与宿主桥接测试通过 |
| 桌面独立应用 (`relaychat_native_demo`) | `flutter analyze && flutter test && flutter build linux --release` | **0 问题**，3/3 端到端测试通过，成功产出 `build/linux/x64/release/bundle/relaychat_native_demo` |
