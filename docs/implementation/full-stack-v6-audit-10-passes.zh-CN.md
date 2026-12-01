# RelayChat v6：第四轮 10 轮全栈深度审计、零信任密码学与状态机闭环加固报告

本文档记录在 `RelayChat v5`（提交 `be8d9770`）基础上执行的**第四轮 10 轮系统性深度审计与全栈加固（Passes 1–10）**。本轮重点消除跨层密码学边缘漏洞、DNS 重绑定 SSRF、预认证 DoS、跨账号内存/通话状态污染、宿主插件权限最小化与 UI 容错隐患。

---

## 第 1 轮（Pass 1）：Nostr NIP-17 / NIP-28 / NIP-46 / NIP-59 / NIP-05 与 Marmot OpenMLS 协议密码学审计

### 审计发现的问题
1. **NIP-46 远程签名事件替换风险**：`AccountNostrSigner::sign_builder` 未核验远程 Bunker 返回事件的 `pubkey`、`kind`、`content`、`tags` 是否与本地构造一致。
2. **NIP-59 三层身份不变量缺失**：拆封 NIP-17 礼物封装时未强制校验 `rumor.pubkey == seal.pubkey`、未拒绝非空 `seal.tags`、未对内层 Rumor 执行 `verify_id()`。
3. **NIP-05 DNS 重绑定 SSRF 与 `ws://` 明文泄漏风险**：NIP-05 解析仅作 URL 语法校验，缺少 DNS 解析后私网 IP 拦截与 `resolve_to_addrs` 固定；非回环中继若配置 `ws://` 将暴露连接元数据。
4. **OpenMLS 多设备自回显误过滤与配对令牌重放**：同账号副设备发送的 `kind 445` 因共享 Nostr 公钥被当作自回显丢弃；`accept_device_pairing_bundle` 缺少 15 分钟有效期与一次性防重放检查。
5. **NIP-28 公共频道元数据越权篡改**：`kind 41` 频道更新未校验签名者是否为 `kind 40` 创建者及单调时间戳。

### 修复与增强
- **`nostr_ext.rs`**：强制校验 NIP-46 远程签名不变量；强制 NIP-59 `seal.tags.is_empty()`、`rumor.pubkey == seal.pubkey` 与 `rumor.verify_id()`；NIP-05 实施 `https://` 强制、DNS 私网/元数据网段拦截、`resolve_to_addrs` 连接固定与 `64 KiB` 流式响应上限；拒绝非回环 `ws://` 中继。
- **`mls.rs` / `engine.rs`**：按 OpenMLS `own_leaf_index()` 精确过滤本机叶节点回显，允许同账号配对副设备消息正常解密入库；配对载荷强制 15 分钟有效期并在 `settings` 记录一次性消费标记，返回 `mls_keypackage_b64` 供主设备立即拉入已有群组；`seen_ids` 改为 `8192` 容量有界 FIFO 队列；NIP-28 `kind 40/41` 实施创建者绑定与单调时间戳校验；反应/撤回/已读回执统一优先路由对端 `kind 10050` 收件箱中继。

---

## 第 2 轮（Pass 2）：本地加密保险箱（SQLite + Argon2id + XChaCha20-Poly1305）、Outbox 退避与诊断脱敏

### 审计发现的问题
1. **主密钥与账户密钥堆内存残留及非原子文件权限**：`ClientStore` 销毁时未对内存中的 32 字节主密钥清零，`vault.key` 与备份文件在写入后才修改权限存在竞态窗口。
2. **Outbox 达到 `attempts == 8` 时违反 SQLite `CHECK (attempts BETWEEN 0 AND 8)` 约束，且缺少指数退避与语义级幂等比对**。
3. **阅后即焚消息在定期 `sweep_expired` 之前仍可被时间线/搜索/未读计入，`mark_conversation_read_up_to` 可能将晚于当前阅读位置的未读消息一并标为已读**。

### 修复与增强
- **`crypto.rs` / `store.rs`**：为密钥持有结构实现 `Drop` 自动 `zeroize()`；Unix 下使用 `OpenOptionsExt::mode(0o600)` 与 `DirBuilderExt::mode(0o700)` 原子创建加密文件与保险箱目录。
- **Outbox 指数退避与语义幂等**：第 8 次失败自动迁移至终态 `failed` 并记录指数退避 `next_attempt_at_ms`；`enqueue_or_load_outbox` 采用 `serde_json::Value` 语义相等判断；`delete_conversation` 改为事务原子清理 `engine_mls_groups` 与本地暂存附件。
- **实时过期过滤与精确已读水位**：所有读取查询实时过滤 `expires_at_ms <= now`；`mark_conversation_read_up_to` 严格按目标消息 `(created_at_ms, rowid)` 水位清零；`aux_submit_diagnostics` 扩展脱敏规则拦截 `nsec1`、`ncryptsec1`、`bunker://`、`Bearer` 与 `Nostr` 令牌。

---

## 第 3 轮（Pass 3）：Blossom 密文媒体（BUD-01/02/06/11）DNS 固定、缓存完整性与多块 WAV 解析

### 修复与增强
- **`media.rs`**：实现 `build_pinned_blossom_client`，对 Blossom 主备镜像执行 DNS 解析私网/链路本地拦截与 `resolve_to_addrs` 固定，非回环强制 `https://`；BUD-11 `GET` 鉴权头仅发送给用户显式受信的同源 Blossom 端点，防止向第三方 `ox` 镜像泄露签名事件。
- 下载流读取块出错时自动故障切换至下一个 BUD-03 镜像；命中本地解密缓存文件时强制重新校验明文 SHA-256（`ox` 标签），防止本地缓存被篡改；`kind 15` 严格验证 64/24 位十六进制密钥/Nonce/哈希；`extract_pcm_from_wav_or_raw` 支持跳过 `JUNK`/`LIST`/`fact` 扩展块精确定位 `fmt ` 与 `data` 块。

---

## 第 4 轮（Pass 4）：WebRTC / LiveKit SFU 通话 SFrame 前向棘轮、反重放滑动窗口与多账号隔离

### 修复与增强
- **`calls.rs` / `engine.rs`**：`ratchet_media_secret` 混入 32 字节 CSPRNG 随机盐；踢出通话成员时立即清零 `prev_media_secret`，实现踢人后的前向保密（PCS）；升级帧格式 `[0xF2 || 8B seq || AEAD]`，将 `(key_epoch, seq)` 绑定至 AAD 并实施 RFC 6479 64 包滑动窗口防重放；为 `ActiveCallState` 实现 `Drop` 密钥清零。
- 通话状态按 `account_id` 严格隔离，账户锁定或登出时立即挂断并清理所属通话；重复 `"invite"` 信令幂等保护且强制要求 32 字节 `media_secret_b64`；入站通话信令强制校验发送者属于当前会话成员。

---

## 第 5 轮（Pass 5）：Go `relaychatd` 服务端生产级密钥门控、CAS 乐观锁与过期通话隔离

### 修复与增强
- **`cmd/relaychatd/main.go` & `deploy/docker-compose.yml`**：移除硬编码开发种子默认回退，非回环监听强制要求显式配置 64 位十六进制 `RELAYCHATD_MASTER_KEY` 与 `RELAYCHATD_SIGNING_SEED`；统一 `RELAYCHATD_TRUST_PROXY` 环境变量；SQLite 数据库以 `0o600` 权限创建。
- **`nostrauth.go` & `server.go`**：仅在 `TrustForwardedHeaders` 开启时信任 `X-Forwarded-Proto`；修复 `handlePutPreferences` 与 `handleUpdateCall` 的并发 CAS 竞态（SQL `WHERE revision = ?` + `RowsAffected() == 1` 校验，竞争失败返回 `412 Precondition Failed`）；过期通话在 `GET` / `PATCH` / `join` 统一返回 `404`；被禁用账户（`disabled_at IS NOT NULL`）立即拒绝 Bearer 与 Refresh 鉴权；强制校验 `consented_at` RFC3339 与 BUD-11 `expiration <= 24h`。全部 7 套 `go test -race` 测试套件通过。

---

## 第 6 轮（Pass 6）：离线蓝牙网格（`RelayMesh v1` + `BitChat v1`）预认证抗 DoS 与 Noise XX 身份绑定

### 修复与增强
- **`mesh.rs` & `bitchat_wire.rs`**：修复预认证 `mesh_seen` 黑洞抢占漏洞（仅在 Ed25519 验签或 Noise XX 解密成功后才写入 `mesh_seen`）与伪造 `ANNOUNCE` 触发 TOFU 隔离漏洞（未验签通告绝不覆盖已固定公钥或触发 `changed` 隔离）；修复 `BitChat v1` Noise XX 握手缺少 `hs.get_remote_static()` 绑定导致的中间人身份冒充漏洞，并为 `BITCHAT_TYPE_PUBLIC_MESSAGE` 补齐 Ed25519 验签；二维码证明增加新鲜度窗口、自扫拦截与 64 位十六进制校验；离线信使队列实施 `<= 256` 条 / `<= 4 MiB` 硬配额与 `Zeroizing` 临时密钥清零；`outbound_gatt_queue` 实施 `2048` 帧上限；登出/擦除时调用 `purge_account_state` 清空近场内存态。

---

## 第 7 轮（Pass 7）：Android / iOS / Linux 原生宿主桥接与跨平台构建脚本加固

### 修复与增强
- **Android（Kotlin）**：`RelayChatConnectionService` 移除伪造公钥回退并采用真实通话状态；`RelayChatHostPlugin` 修复 `BiometricPrompt` 取消/错误未回调导致的 Dart `Future` 永久挂起，使用 `EncryptedSharedPreferences` 替代废弃 MasterKey 构建器，校验音频播放路径位于应用沙盒，并在 `onDetachedFromEngine` 释放录音/播放资源；`RelayMeshBlePlugin` 为 BLE 广播增加 `BLUETOOTH_ADVERTISE` 权限预检与 `mtu - 3` 载荷保护；启用 Release R8 压缩与 ProGuard 规则。
- **iOS（Swift）& Linux（C++）& 脚本**：`AppDelegate` 补齐推送回调转发并过滤空 APNs Token；`RelayChatHostPlugin.swift` 修复二维码取消重复 `FlutterResult` 崩溃、将 Keychain 生物识别绑定至 `kSecAccessControlBiometryCurrentSet` 并在文件拷贝失败时清理半成品；`RelayMeshBlePlugin.swift` 尊重 `maximumUpdateValueLength` 分片上限；Linux `my_application.cc` 补齐桌面原生二维码解码、GTK 文件选择与系统音频播放通道；`scripts/build_mobile_native.sh` 修复 `aarch64` 主机硬编码架构缺陷。

---

## 第 8 轮（Pass 8）：C-ABI FFI 内存安全、`WorkerIsolateEngineGateway` 防泄漏与响应式控制器加固

### 修复与增强
- **`ffi.rs`**：将子串可伪造的 `allows_large_engine_payload` 替换为 `serde_json::from_slice::<CommandHeader>` 精确命令名匹配，堵死在普通请求正文中夹带 `"accounts_restore"` 绕过 `64 KiB` 上限的漏洞；为 `relaychat_nostr_request` 与 `relaychat_nostr_free` 包裹 `catch_unwind` 确保零跨越 `extern "C"` Panic；所有 `calls_*` FFI 命令强制校验 `call_belongs_to_account` 阻断跨账号通话越权；锁定账户拒绝 `mesh_ingest_gatt_frame`；语音文件读取前强制校验非符号链接常规文件且 `<= 25 MiB`。
- **`relaychat_native` & `relaychat_core`**：单遍 UTF-8 编码并消除 0 字节 `calloc` 隐患；`WorkerIsolateEngineGateway.open` 启动失败或超时自动回收端口、引擎句柄与后台 Isolate；补齐全部 16 种 `EngineError -> MessagingFailure` 精确映射；`RelayChatController` 将布尔 `_busy` 升级为可重入 `_busyDepth` 计数器，在账户锁定/切换/登出时执行 `_purgeSensitiveSessionState` 清空内存明文快照，并修复 UTF-16 代理对安全截断与多账号本地搜索隔离。

---

## 第 9 轮（Pass 9）：Flutter Material 3 全界面（`U01`–`U15`）防误触、草稿保护、无障碍与宿主进程收敛

### 修复与增强
- **防误删与草稿零丢失（`settings_view.dart` / `chats_view.dart`）**：“彻底擦除本地账户与密文库”操作新增显式高危二次确认弹窗（`confirm-wipe-account-dialog`）；PIN 设置/解除仅在底层校验成功后才同步写入或擦除系统生物识别密钥库；推送令牌注册自动绑定当前已注册设备 ID 与平台（`apns`/`fcm`）；消息发送失败（如对端已屏蔽或隔离）自动恢复输入框草稿；跨会话浏览时活跃通话栏提供一键“跳转通话会话”入口。
- **无障碍、启动自愈与 Linux 音频子进程收敛（`relaychat_app.dart` / `qr_code_view.dart` / `store.dart`）**：引擎启动异常页提供一键重试；`QrCodeView` 增加屏幕阅读器 `Semantics` 图像标签；全界面使用 Unicode Rune 安全截断消除 Emoji 代理对崩溃；Linux 音频播放采用 `Process.start(player, ['--', filePath])` 防止参数注入并由 `stopAudioPlayback` / `dispose` 统一回收子进程；BLE RSSI 缓存实施 512 节点上限保护。

---

## 第 10 轮（Pass 10）：设计契约同步、全栈多语言门禁验证、Linux Release 发行构建与仓库推送

### 完成工作与验证结果
- 同步更新 `api/native-bridge.json` 与 `api/native-types.schema.json`，补齐 `account_locked` / `invalid_pin` / `invalid_request` 错误码、`AccountRef` 锁状态字段以及通话媒体帧加解密与 GATT 入站命令契约。
- 全量通过 Python 设计契约与单元测试、Go `-race` 并发测试、Rust `clippy -D warnings` 与全套安全/互通集成测试、Dart/Flutter 静态分析与全部核心/FFI/UI 组件测试，并完成 `flutter build linux --release` 独立桌面生产包编译验证。
