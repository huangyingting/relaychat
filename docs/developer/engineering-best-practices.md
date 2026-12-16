# RelayChat 工程实战经验与 Best Practices 指南

> **Back to Hub**: [Documentation Hub](../README.md) · **Related**: [Client Reactive Architecture](../architecture/client-reactive-and-design-considerations.md) · [Security Audit Summary](../security/audit-summary.md) · [Local Vault Threat Model](../security/local-vault-threat-model.md) · [Build & Release Guide](build-and-release.md)

本文档基于 RelayChat (`v0.2.3`) 全栈开发、10 轮移动端省电/渲染专项优化、3 轮深度安全与防社工穿透审计、以及多平台 CI/CD 与线上部署的真实迭代历史沉淀而成，记录**已验证的架构最佳实践、真实踩过的坑、量化基线指标与不可打破的工程红线**，供后续功能开发与代码评审直接对照使用。

---

## 一、UI 渲染与 Flutter / GPU 性能优化

### 1. 状态切片与零全树重绘（Fine-Grained Reactive Architecture）
- **根组件绝对隔离**：`MaterialApp` 只监听 `themeModeListenable`（`ValueListenable<ThemeMode>`）；主壳 `RelayChatAdaptiveShell` 只监听实现值相等（`==`）的 `RelayChatShellSlice`；高频率域拆分为独立 `ValueNotifier`（`conversations` / `timeline` / `calls` / `meshPeers` / `transfers` / `status` / `accountBusy`）。
- **核心教训**：曾经把 `Inbox` 和 `Timeline` 绑定到粗粒度 `statusListenable` 或根级 `ListenableBuilder(store)`，导致 50 Hz 通话音频帧或 10 Hz 上传进度每 tick 重绘整个 6000 行聊天页。拆出独立 `accountBusyListenable` 并用 `ControllerChangeTopics` 位掩码精准递进领域版本号后，无关子树重绘直接归零。
- **突发事件合并（Leading + Trailing Coalescing）**：高频到达的消息/状态事件使用“首帧立即响应 + 尾帧合并”节流，将 50 连发突发事件的 UI 重绘压到 **`<= 2` 次**。
- **派生选择器记忆化（Memoized Selectors）**：收件箱排序、筛选、未读数、双平面合并映射与消息 `byRef` 索引全部缓存并仅在源版本变更时重算，在 **1,000 个双平面配对会话**下热路径 p95 耗时 **`< 1 ms`**。

### 2. 消除 GPU 离屏合成与无效重绘（Zero `saveLayer` / Overdraw）
- **禁用 `Opacity` / `AnimatedOpacity` 包裹交互组件**：`Opacity` 会触发昂贵的 GPU 离屏 `saveLayer` 缓冲分配。需要禁用态或淡入淡出时，直接对颜色做 `.withValues(alpha: ...)` 或用 `ColorTween` 动画。
- **按需裁剪与 DPR 订阅**：无照片的文字/图标头像（`WeChatAvatar`）**禁止**开启 `Clip.antiAlias`（避免不必要的模板缓冲裁剪），也**不要**订阅 `MediaQuery.devicePixelRatioOf(context)`；仅当真实渲染图片时才开启裁剪和 DPR 计算。
- **双轴有界图片解码（Dual-Axis Texture Capping）**：所有 `Image`（头像、聊天缩略图、预览、灯箱）必须使用 `ResizeImage(..., width: px, height: px, policy: ResizeImagePolicy.fit)` + `FilterQuality.low` + `gaplessPlayback: true`，防止超宽或超长竖图把单轴未约束的纹理撑爆 GPU 显存。
- **自定义绘制优化（`CustomPainter`）**：
  - 二维码绘制（`QrCodeView`）合并为单个 `Path` + 单次 `canvas.drawPath`，替代数百次 `drawRect`。
  - 离线地图（`OfflineMap`）必须实现准确的 `shouldRepaint`（严禁无脑返回 `true`）、视口边界框裁剪（bbox culling）并缓存 `TextPainter`。
- **Flat 设计消除阴影开销**：全面采用无阴影扁平视觉语言（细分割线 + 表面层级），彻底消除 Android/iOS 上高开销的阴影高斯模糊层。

### 3. 长列表、构建期零同步 I/O 与弹窗生命周期
- **严禁在 `build()` 中做任何同步磁盘 I/O 或解码**：曾踩坑在 `WeChatAvatar` 与附件气泡 `build()` 中调用 `FileSystemEntity.typeSync()` 与 `base64Decode()`，直接造成滚动掉帧。改为统一经由有界 LRU `UiAssetCache` 异步探测与单次 `MemoryImage` 缓存。
- **列表铁律**：
  - 绝不在可滚动区域里使用 `shrinkWrap: true`（会强制一次性测量全部子项，破坏懒加载）。
  - 固定行高列表（如收件箱）使用 `SliverPrototypeExtentList`（O(1) 滚动布局测量）+ 行级 `RepaintBoundary` + `addAutomaticKeepAlives: false` + 适度 `scrollCacheExtent: const ScrollCacheExtent.pixels(280)`（注意 Flutter 3.41+ 已废弃 `cacheExtent`）。
- **弹窗 `TextEditingController` 生命周期铁律**：绝不要在 `try { await showDialog(...); } finally { ctrl.dispose(); }` 中释放弹窗控制器——Flutter 弹窗退出动画期间仍会访问控制器并抛出 `used after being disposed`。必须统一托管在 `DialogResourceScope<T>` 或独立 `StatefulWidget.dispose()` 中，确保在路由完全卸载后再释放。
- **自动化渲染回归门禁**：用 `packages/relaychat_ui/test/render_performance_test.dart` 固化检查（0 个 `Opacity` 离屏层、纯文字头像无 `Clip.antiAlias`、收件箱使用 `prototypeItem` 等），防止后续改动静默退化。

---

## 二、移动端极致省电、射频与内存优化

### 1. 量化实测成效（Android 16 模拟器 `scripts/benchmark_mobile_power.sh`）

| 指标 | 优化前（基线） | 10 轮优化后（`d7f5f15c`） | 收益 |
| :--- | :---: | :---: | :---: |
| 前台常驻内存（FG PSS） | `104.7 MB` | **`90.5 MB`** | **-13.6%** |
| 后台 30s 待机内存（BG PSS） | `94.1 MB` | **`54.8 MB`** | **-41.8%** |
| 后台 30s CPU 占用 | 持续轮询唤醒 | **`2 jiffies (0.067%)`** | 接近深度休眠 |
| 后台 30s Wi-Fi / BLE 流量 | 持续心跳/广播 | **`0 B` / `0 ms`** | 零无效射频唤醒 |
| 后台 App WakeLock & 错误 | 存在唤醒风险 | **`0` WakeLocks / `0` Errors** | 零后台漏电 |

### 2. 移动端省电 6 条黄金法则
1. **锁屏射频 Bug 是头号杀手（真实重大踩坑）**：`RelayChatMeshService.kt` 曾错误地把“锁屏状态”映射成高功耗 `"emergency"` SOS 模式（`SCAN_MODE_LOW_LATENCY` + `TX_POWER_HIGH`），导致息屏耗电极快！修正为：锁屏、系统省电模式（`PowerManager.isPowerSaveMode`）或未充电且电量 `<= 20%` 时，一律强制降档到 `"background"`（**4s 扫描 / 26s 休眠 = 13% 占空比**）；前台正常模式用 `BALANCED`（比 `LOW_LATENCY` 省电 ~65%）+ 硬件去重过滤（`MATCH_MODE_STICKY` + `MATCH_NUM_ONE_ADVERTISEMENT`）；`LOW_LATENCY` 仅保留给用户主动触发的紧急 SOS。
2. **让蜂窝/Wi-Fi 基带彻底休眠（Modem RRC Tail 治理）**：
   - App 进入后台后启动 **20 秒宽限计时器**（通话期间豁免），到期后调用 `engine_set_power_state(backgrounded: true)` 优雅断开持久 Nostr WebSocket；同时暂停 Android NSD、空闲 Wi-Fi Direct 与前端倒计时/语音轮询定时器；回到前台再瞬时重连并刷新 Outbox。
   - Android 后台同步使用 `JobScheduler` 30 分钟周期 + 10 分钟 Doze Flex 窗口 + `setRequiresBatteryNotLow(true)`。
   - iOS 通话/录音/播放结束必须显式调用 `AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)` 释放音频硬件电源；CoreBluetooth 后台使用 `DispatchSourceTimer`（4s/26s + 2s leeway 方便系统对齐唤醒），并接入 `MetricKit`（`MXMetricManagerSubscriber`）采集真实功耗遥测。
3. **100× 削减跨语言 FFI 空转唤醒**：
   - EventPump 阻塞超时从 `250 ms`（14,400 次唤醒/小时）提升到 **前台 `5,000 ms`（20×）/ 后台 `25,000 ms`（100×，仅 144 次/小时）**，依赖 Rust `tokio::sync::Notify` 实现新事件 `0 ms` 零延迟唤醒，并在 `shutdown()` 通过 `EventBus::close()` 实现 `< 5 ms` 瞬时退出。
   - 批量返回 `List<BridgeEvent>`、复用零化 64 KiB 共享缓冲、在 worker isolate 中直接执行 `jsonDecode`，减少主线程 GC 抖动。
   - 后台 BLE GATT 空闲抽取退避拉长到 `60s`（发送消息时通过 `wakeOutbound()` 零延迟唤醒）。
4. **Rust 引擎与 SQLite 移动端调优**：
   - 移动端 Tokio 工作线程从 `4 -> 2` + `15s` keepalive；Rust `sweeper_task` 从固定 `5s` 轮询改为基于 `ClientStore::next_expiry_ms()` 的 **自适应休眠（最长 `60s`）**。
   - SQLite WAL 移动端专用 PRAGMA：`synchronous = NORMAL`（WAL 下崩溃安全且减少 2× NAND `fdatasync`）、`journal_size_limit = 4194304`（4 MiB）、`cache_size = -4096`（4 MiB）、`mmap_size = 0`（防止 Android/iOS PSS 虚高）；进后台调用 `compact_for_background()`。
   - GiftWrap 同步游标做 30s 写合并；中继列表（`kind 10002/10050`）按内容摘要去重，避免每次切回前台重复做 Schnorr 签名和广播。
5. **主动内存回收与设备感知降级**：
   - 移动端延迟按需启动 Media isolate（启动仅开 `4` 个而非 `5` 个），进后台回收；LRU 驱逐非活跃会话时间线；移动端 `PaintingBinding.instance.imageCache` 限制为 **48 MiB / 120 张**；后台与 `didHaveMemoryPressure` 时调用 `cohereNanoService.releaseIdleModels()` 释放 228–339 MB 离线语音模型内存。
   - 离线自动语音转写仅在**充电状态**下触发；蜂窝网络、低电量或过热降频（`thermalState`）时自动把图片压缩参数降为 `1280px / q75`。
6. **评测方法论注意事项**：
   - Android 基准使用 `dumpsys batterystats`、`dumpsys meminfo`、Perfetto Power Rails 和 `scripts/benchmark_mobile_power.sh`。
   - **重要踩坑**：Flutter 在 Android 上通过 `SurfaceView` / Impeller / GLES 渲染，软件模拟器下的 `dumpsys gfxinfo` 仅统计 Android 原生 HWUI 视图帧（会显示 `0 frames`）；真实渲染帧率必须使用 `flutter run --profile` DevTools 或真机 Perfetto `SurfaceFlinger` Frame Timeline 评测。

---

## 三、并发、FFI 与 Rust 后端性能工程

1. **4 语义通道 + 1 EventPump 隔离队头阻塞**：将 FFI 固定拆分为 `command`（交互收发）、`media`（上传/下载/备份/配对）、`sync`（中继/NIP-46/诊断）、`realtime`（本地读/BLE/SFrame）与 `event-pump`，彻底杜绝 20 MiB 媒体上传或慢网络 RPC 卡死文字发送；所有独立只读查询合并在单次 `Future.wait([...])` 中，避免并发锁账号时未捕获的异步区异常泄漏。
2. **乐观发送（Optimistic UI）与作用域忙态**：绝不使用单一全局 `ctrl.busy` 锁死跨 Tab 按钮；发消息瞬间插入本地 `optimistic-$clientId` 气泡并按 `clientId` 幂等对齐，仅区分“瞬时网络失败（保留气泡一键重试）”与“永久安全拒绝（移出气泡并还原草稿）”。
3. **纯 Rust `relaychatd` 高可靠性模式**：
   - 合并为单进程纯 Rust（`axum` + 内置 SQLite WAL），所有幂等键检查与写入放在单个 SQLite 事务内，所有 `tx.execute` 错误显式检查；`is_user_disabled` 与权限校验一律 **fail-closed**。
   - 所有 HTTP JSON 读取强制上界限制（`read_bounded_json`），Blossom 临时分片通过异步 `tokio::fs` 以 `0o600` 写入；`livekit_secret.len() >= 16` 启动强校验。
4. **原生瘦身最佳实践**：Rust release 启用 `opt-level = "z"` + `strip = "symbols"`，Android 启用 `useLegacyPackaging = true` + `--split-debug-info --obfuscate` + 按 ABI 拆分 APK（`arm64-v8a` / `armeabi-v7a` / `x86_64`），单包体积从 **71 MB 降至 30.5 MB（-57%）**。

---

## 四、移动端与全栈安全加固（3 轮 35 项深度审计经验）

### 1. 加密存储与硬件密钥绑定（严禁伪锁定与旧版后门）
- **真双因子 `PIN1` 密文封装**：仅靠 SQLite `engine_account_locks` 表做软件校验毫无抗取证价值（删行即可解锁）。必须用 `HKDF(vault_subkey || Argon2id(PIN, wrap_salt))` 真实加密 `engine_account_secrets.secret_bundle_cipher`（`PIN1` 前缀），锁屏瞬间内存 `zeroize`，且锁屏列表仅读取非敏感 `engine_account_meta`。
- **Android Keystore 严格双轨隔离**：
  - 保险箱 KEK（`io.relaychat.vault.kek.v3`）：独立 AES-256-GCM 密钥，启用 `setUnlockedDeviceRequired(true)` + StrongBox（不可用时降级 TEE）。
  - 生物识别 PIN（`io.relaychat.vault.biopin.v3`）：独立 RSA-2048 OAEP-SHA256 密钥对，每次解密强制绑定 `BiometricPrompt.CryptoObject`（`AUTH_BIOMETRIC_STRONG` + `setInvalidatedByBiometricEnrollment(true)`），绝不能仅在 UI 层“弹出指纹成功回调后再读未受保护的 SharedPreferences”。
- **iOS Keychain 与 APFS Class A 递归保护**：
  - KEK 使用 `kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly`（防 AFU 取证提取）；生物识别 PIN 使用 `SecAccessControl([.biometryCurrentSet])` 并通过 `kSecUseAuthenticationContext` 原子绑定。
  - **关键踩坑**：APFS 上仅对父目录设置 `FileProtectionType.complete` **不会**改变目录内已有文件的保护级别！必须在 `getVaultDir` 中递归遍历目录对每个子文件/子目录应用 `FileProtectionType.complete` + `0o600`/`0o700`。
- **开发期零旧版兼容包袱（Zero-Legacy Principle）**：在无存量正式用户阶段，**直接删除**一切旧版回退路径（旧 Keystore/Keychain 别名、未封装 `vault.key`、明文端点读取、明文附件缓存回退、Pairing v1、无签名 LoRa v1、空密钥 Wi-Fi Direct 旁路），避免兼容性代码变成降级攻击后门。移动端严格启用 `require_kek: true`（fail-closed）。

### 2. 全链路零明文落盘与反取证一致性
- **静态附件与头像全加密**：本地缓存强制 `RCAT1 || ChaCha20-Poly1305` 加密（拒绝读取任何非 `RCAT1` 文件），通过 `MemoryImage` / `MediaDataSource` / `AVAudioPlayer(data:)` 纯内存解码；头像压缩后以 `vault-b64:` 存入加密 `settings`；语音消息在 Rust 内存中用 `Zeroizing<Vec<u8>>` 直接编码上传（零 `voice_staging/` 落盘）。
- **临时文件覆零擦除与防竞态**：
  - Linux 严禁使用全局可读 `/tmp`（`0644`），改为 `XDG_RUNTIME_DIR/relaychat-tmp`（`chmod 0700`）+ `Random.secure()` 随机文件名（`0600`）+ 退出立即覆零删除。
  - iOS `UIDocumentPicker` 复制进 `tmp/relaychat_pick_*`（Class A）并立即覆零擦除 Inbox 原件；取消发送、GPX/GeoJSON 导入、替换头像均在 `finally` 擦除。
  - **关键踩坑**：Dart 侧必须 `await scrubTempFile(path)`（Android 端也在 `ioExecutor` 覆零完毕后再回传 `result.success(true)`），绝不能 `unawaited(scrubTempFile)` 后下一行立刻 `await f.delete()`，否则会在覆零前抢先 unlink！账号擦除与胁迫擦除同时触发全量 `scrubAllPickedTempFiles()`。
- **反取证恒定体积设计（Uniform Indistinguishability）**：
  - 胁迫 PIN 存放在恒定 50 字节密文槽 `duress_slot_cipher`（不建单独表）；胁迫 `decoy` 持久化状态存放在**创库即初始化**的中性固定键 `'vault_state_v1'`（恒定 80 字节密文槽）。**真实踩坑**：第二轮曾只在触发 `decoy` 时写入 `'duress_decoy_account_id'` 键，直接暴露了胁迫模式的存在——第三轮立刻修正为全库恒定键与恒定字节数。
  - 胁迫擦除后执行 `wal_checkpoint(TRUNCATE); VACUUM;`、轮换 `vault.key` 主密钥、清除所有生物识别 PIN、日志与内存图像缓存。

### 3. 网络隔离、Tor/SOCKS5 单一熔断与防 SSRF
- **单一真相源熔断**：启用 Tor/SOCKS5 代理时（含运行时热切换），必须原子关闭全部直连旁路：`Sentry.close()`、阻断 `sendSentryEvent`、停止 Android NSD、终止 Rust UDP 局域网组播 `discovery_task`、断开 LiveKit WebRTC，以及**立即取消进行中的 HuggingFace ASR 语音包下载（`cancelAsrModelDownload()`）**。
- **RFC 级完整 SSRF 过滤**：服务端（`relaychatd`）、Rust 引擎、Android（UnifiedPush）和 Dart 深度链接校验统一阻断 IPv4 私有/CGNAT/链路本地/回环/保留/`192.0.0.0/24`/`198.18.0.0/15`、混淆十进制/十六进制/八进制 IPv4，以及 IPv6 过渡网段（`::ffff:0:0/96`、IPv4-compatible `::a.b.c.d`、IPv4-translated `::ffff:0:a.b.c.d`、NAT64 `64:ff9b::/96` & `64:ff9b:1::/48`、6to4 `2002::/16`、Teredo `2001::/32`、Discard `100::/64`、ULA `fc00::/7`、link-local `fe80::/10`）、`localhost.` 与 `*.localhost`；UnifiedPush 仅允许 HTTPS `443` 端口；`/v1/push/wake` 要求活跃注册用户 + 按调用方限流 + 恒定 `202 {"accepted": true}` 响应防匿名枚举。
- **近场与平台边界**：Wi-Fi Direct 强制 `>= 8` 位共享配对口令 + TXT 门禁 + 双向 HMAC-SHA256 握手；LoRa 仅接受 Ed25519 签名 v2 帧；Android 通知点击路由用进程内随机 `INTERNAL_NAV_NONCE` + 屏蔽外部 `relaychat://open`；Android/iOS 来电界面均脱敏主叫 pubkey；敏感剪贴板使用 Android 13+ `EXTRA_IS_SENSITIVE` 与 iOS `.localOnly` + `.expirationDate`；敏感操作（备份导出、设备配对、改 PIN、覆写服务器）一律要求主 PIN 二次验证。

---

## 五、防社工与安全优先交互设计（Security by Design）

核心原则：**不要指望用户永远警惕——通过架构与交互防呆（Poka-Yoke），让攻击者最省力的社工剧本在机制上直接失效。**

| 社工攻击剧本 | 根除性的产品与协议设计 |
| :--- | :--- |
| **陌生人混充可信好友发审批卡片 / 语音** | 严格 4 级信任阶梯：`unknown`（未接受）→ `pinned`（仅同意收发文本，**绝不等同验真**）→ `verified`（当面扫码/核对安全码）→ `changed`（密钥突变隔离）。`isTrustedSender` 仅认 `verified`；缺失 peer 记录一律 fail-closed 进消息申请；`ApprovalActionCard` 固定语义前缀（`批准/拒绝`）并强制二次确认展示精确待签名原文；禁止未接受陌生人触发对讲自动外放或内联附件自动缓存。 |
| **陌生人零点击强塞群聊 / 频道 / 来电** | 隐私策略（`privacy.dm_policy`）必须在 **Rust 引擎层**强制执行：未知陌生人的 OpenMLS Welcome（`kind 444`）绝不自动入群或订阅 `kind 445`；NIP-28 仅订阅用户显式加入的频道；未验证陌生人来电静默丢弃；消息申请内禁止 Skia 解码 `thumb`（且 Rust 校验 JPEG/PNG/WebP/GIF 魔数）并禁用链接点击。 |
| **扫码 / 邀请链接夹带劫持服务器** | 设置页扫码、引导页扫码与系统深度链接全部收口到同一高摩擦确认弹窗（`showProvisioningReviewDialog`）：统一移动端回环拦截、逐项对比解析后的 `toEndpointConfig()` 新旧 Diff 并标出 `service -> blossom/call` 隐式继承、邀请链接夹带改服务器弹出红色高危警告、有 PIN 时强制主 PIN 二次验证。 |
| **MITM 换钥冒充利用“弹窗疲劳”洗白** | 密钥突变（`trust == 'changed'`）绝不轻描淡写成“更换设备”或放单个蓝色主按钮“确认是本人”。强制明确警示潜在中间人冒充攻击，主按钮设为安全的「保持隔离」，必须打开弹窗完整展示新指纹 + 60 位安全核验码并二次确认后方可重新信任。 |
| **把明文公开广播误当成加密私聊** | 标题栏优先判定 `conv.isPublicBroadcast`（早于 `plane == 'relaymesh'` 判断），明文近场/全网广播常驻红色警示横幅与图标，发帖免责确认按 `(accountId, conversationId)` 独立记录而非全账号一次放行。 |
| **视觉钓鱼链接（`trusted@evil` / 同形异义域名）** | 直接拒收带 `userInfo@` 的欺骗链接；剥离零宽字符与 BiDi 隐形控制符（`\u200B-\u200F\u061C\u202A-\u202E\u2066-\u2069\uFEFF`）；外链弹窗独立加粗显示真实目标 `host`，遇到非 ASCII 或 Punycode（`xn--`）自动亮红警告。 |

---

## 六、CI/CD、供应链与发布工程 Best Practices

1. **三流水线精简架构**：
   - `ci.yml`：基于纯 git 路径过滤的增量检测（`dev` 上按改动层快速跑，`main` 与 PR 全 5 平台跑）+ 自动同步维护 `dev -> main` 滚雪球 Release PR。
   - `deploy-vm.yml`：可独立触发也可被 `release.yml` 复用的容器构建 + `Trivy` CRITICAL 漏洞扫描 + VM 部署 + 线上实时冒烟验证（`x-request-id`、健康检查、受保护接口 403 守卫）+ `rollback_image` 秒级回滚。
   - `release.yml`：单一 DAG 自动计算 SemVer、同步 `pubspec.yaml` / `Cargo.toml` / `Cargo.lock` / `CHANGELOG.md`、打 `v*` tag、fast-forward 回写 `dev`、并行构建 5 平台签名产物并发布 GitHub Release + `SHA256SUMS.txt` + 同步部署服务端。
2. **机器强制契约与防退化守门员**：
   - `tools/validate_design.py`：强校验 OpenAPI 路由与 `server.rs` 一致、Rust `BridgeEvent` 发射与 `api/native-bridge.json` & `native-types.schema.json` 一致、SQLite/PostgreSQL 16 真库 DDL 可执行，以及 `docs/README.md` 零孤立文档。
   - 阻塞式 `cargo-audit`（已实战拦截并修补 `snow` / `serde_json` 4 个真实 CVE）+ `gitleaks`（测试用假密钥保持低熵或按路径精准排除，绝不全局关停）。
   - 双语零遗漏静态检查（`relaychat_app_test.dart` 自动扫描 `packages/relaychat_ui/lib/src/`，保证 0 处硬编码中文）。
3. **跨平台构建真实踩坑备忘**：
   - **Android NDK CMake**：Bionic 已内置 `pthread`，交叉编译第三方 C++（如 `sherpa-onnx`）需避免显式 `-lpthread` 链接失败；生产签名密钥用 `umask 077` 子 shell 解码，绝不进 git；R8 规则仅保留清单入口与 `io.sentry.**`。
   - **iOS / macOS Xcode 16 SDK**：第三方插件升级可能引入新 SDK API 回归，通过锁定 `connectivity_plus` / `device_info_plus` 兼容版本 + Apple Silicon `macos-15` runner 保障零回归。
   - **Linux `sentry-native`**：编译依赖 `libcurl4-openssl-dev`，需同步写入开发机、CI 与 Release 镜像环境；本地高频跑 Rust `cargo test` 优先注意 `/data` 盘 `target/debug` 占用。
   - **闭源 Cargo 规范**：私有软件在 `Cargo.toml` 中使用 `publish = false` + `license-file = "..."`，勿在 `license = "..."` 中填写非 SPDX 字符串。
