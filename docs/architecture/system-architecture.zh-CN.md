# RelayChat 系统架构与详细设计说明书

> **文档总览**：[全部文档目录](../README.md) · **语言切换**：[English](system-architecture.md) | **简体中文**  
> **关联文档**：[客户端响应式架构与设计权衡 (EN)](client-reactive-and-design-considerations.md) · [终端用户图文使用手册](../user-guide/README.zh-CN.md) · [开发者入门指南](../developer/getting-started.md) · [自托管与部署指南](../operations/deployment.md) · [安全模型与审计总结](../security/audit-summary.md)

---

## 1. 架构愿景与核心设计原则

**RelayChat** 是从零构建的生产级全栈去中心化通信系统，深度融合全球在线加密协议（Nostr `NIP-17/44/59` 与 IETF `OpenMLS RFC 9420`）与零网络近场蓝牙/局域网多跳通信（`RelayMesh v1` 与 `BitChat v1`）。

### 五大架构基石

1. **零知识主权身份（Self-Sovereign Identity）**：用户身份完全由客户端自持密钥定义（在线平面使用 **secp256k1**，离线近场平面使用 **Ed25519 / X25519**），彻底摆脱手机号、邮箱与中心化账号目录依赖。
2. **有网全球中继 + 无网近场 Mesh 无缝协同**：有互联网时通过 **Nostr 中继网络**（`NIP-17/44/59` 私聊、`OpenMLS` 群聊、`NIP-28` 公共频道）全球互通；断网、飞行模式或灾害现场自动切换至 **`RelayMesh v1`（Noise XX）** 与 **`BitChat v1`**，通过蓝牙低功耗（BLE GATT）、Wi-Fi Direct / MultipeerConnectivity 与局域网 UDP 实现零网络多跳通信。
3. **单一内存安全密码学内核（Rust Core）**：100% 的加解密算法、二进制帧编解码、OpenMLS 棘轮树演进、防重放校验与加密 SQLite 持久化均收敛在单一 **Rust** 原生引擎（`native/relaychat_nostr`）中，彻底消除多端重复实现带来的安全偏差。
4. **无阻塞 5-Isolate / 4 通道并发与细粒度响应式 UI**：Flutter 主 UI Isolate 零同步磁盘 I/O、零 `build()` 重复 Base64 解码与零阻塞 FFI；`WorkerIsolateEngineGateway` 将跨语言调用拆分为 **Command / Media / Sync / Realtime 四条并行通道** + 独立 **EventPump 推送 Isolate**，`RelayChatController` 执行**内存增量 Patch 与乐观并发发送**，并按领域修订号精准驱动 `RelayChatStore` 的细粒度 `ValueNotifier` 切片（详见 [客户端响应式架构与设计权衡](client-reactive-and-design-considerations.md)）。
5. **零明文不可信中继与纯 Rust 可选辅助服务**：无论是外部 Nostr 中继、Blossom 媒体对象存储、LiveKit WebRTC SFU 转发节点，还是可选自建的纯 **Rust** 辅助服务（`services/relaychatd`，`axum` + 内置 SQLite WAL），在架构上均被视为**不可信基础设施**，永远无法接触消息明文或用户私钥。

![RelayChat 全栈系统架构与密码学数据流图](system-architecture.svg)

---

## 2. 仓库目录与全栈工程拓扑

| 路径 | 技术栈 | 核心职责 |
| :--- | :--- | :--- |
| `native/relaychat_nostr/` | **Rust `1.100+` (`edition = "2024"`, `cdylib` + `staticlib`)** | 核心密码学与协议引擎：完整实现 Nostr（`NIP-00/02/05/17/28/42/44/46/49/59/65/98`）、Marmot（`openmls 0.9.2` RFC 9420, `kind 443/444/445`）、`RelayMesh v1`（`Noise XX` + CBOR + 512 GATT 分片 + 离线信使）、`BitChat v1`（`13B/14B` + `LZ4`）、Blossom `AES-256-GCM` 媒体加解密、实时通话 `AES-256-GCM` SFrame 媒体棘轮、加密 SQLite 存储与 C-ABI 接口。 |
| `packages/relaychat_core/` | **Dart `3.14+`** | 纯领域模型、ISO 18004 二维码编码器（`QrCodeMatrix`）、统一错误码分类、`RelayChatEngineGateway` 抽象契约、增量 Patch + 乐观发送 `RelayChatController`（带 `ControllerChangeTopics` 修订号与代数围栏），以及内存仿真网关 `InMemoryMultiPlaneGateway`。 |
| `packages/relaychat_native/` | **Dart `dart:ffi` + 五后台 `Isolate`** | 跨平台动态库加载器、C-ABI 指针安全绑定，以及后台常驻 `WorkerIsolateEngineGateway`（四条并行工作通道：`relaychat-ffi-command` / `media` / `sync` / `realtime` + 零轮询阻塞推送通道 `relaychat-event-pump`）。 |
| `packages/relaychat_ui/` | **Flutter `3.50+` (微信 4.0 极简扁平 UI)** | 去阴影、去渐变的微信风格（`微联`）客户端组件库：细粒度 `ValueNotifier` 切片（`RelayChatShellSlice` / `timeline` / `calls` / `transfers` 等）、零同步 I/O `UiAssetCache`、`RepaintBoundary` 隔离、轻量化 SIL OFL 1.1 字体栈（内嵌 `Inter` + `JetBrainsMono` 仅 ~1.5 MB + 系统原生中文）、中性灰浅/炭黑深色模式与中英双语切换、语音波形播放、锁屏/应急密码与原生宿主桥接。 |
| `apps/relaychat/` | **Flutter + Kotlin + Swift + C++** | 多平台可发布宿主工程（`io.relaychat.app`）：覆盖 Android（`RelayMeshBlePlugin.kt`、`RelayChatHostPlugin.kt`、`RelayChatConnectionService.kt`）、iOS（`RelayMeshBlePlugin.swift`、`RelayChatHostPlugin.swift`）、Linux、macOS 与 Windows 桌面端。 |
| `services/relaychatd/` | **Rust (`axum` + 内置 `rusqlite` WAL)** | 可选自托管单二进制零明文守护进程：`NIP-98` 签名鉴权、严格 `Ed25519` JWS 与原子事务刷新令牌轮换、AES-256-GCM 静态加密盲推送唤醒（FCM v1 / APNs / UnifiedPush）、Blossom 密文存储网关（`BUD-01/02/06/11`）、LiveKit `HS256` JoinGrant + Twirp 强踢/销毁房间、团队 NIP-05、`/invite` 邀请页与一键扫码配置。 |
| `api/` | **OpenAPI 3.1 & JSON Schema** | 机器校验契约：`api/native-bridge.json`、`api/native-types.schema.json`、`api/nostr-surface.json`、`api/relaychat-services.openapi.yaml`、`api/relaychat-calls.openapi.yaml`。 |
| `schema/` | **SQL DDL** | 标准数据库结构定义：`schema/client.sql`（客户端本地加密库）、`schema/services.sql`（辅助服务库）、`schema/calls.sql`（通话房间与能力凭证库）。 |
| `tools/` | **Python 3** | 架构契约与文档链接自动化校验器（`tools/validate_design.py`）及洁净室 APK 逆向分析工具。 |

---

## 3. 客户端 5-Isolate 非阻塞并发模型与 C-ABI 边界设计

### 3.1 四工作通道 + 推送 Isolate 职责划分

```text
┌──────────────────────────────────────────────────────────────────────────────┐
│ 1. Flutter 主 UI Isolate（60/120fps 渲染线程）                               │
│    细粒度 ValueListenableBuilder -> RelayChatStore（状态切片 + UiAssetCache）│
│    -> RelayChatController（增量事件引擎 + 乐观发送）                         │
│    • 零同步磁盘 I/O、零 build() 重复 Base64 解码、零阻塞 FFI                 │
│    • MaterialApp 与外框彻底隔离聊天消息、50Hz 通话帧与上传进度刷新           │
│    • 基于 (account_id, session_generation) 自动丢弃锁库/切号后的陈旧异步事件 │
└───────────────────────────────┬──────────────────────────────┬───────────────┘
                 SendPort/ReceivePort                 MethodChannel/EventChannel
                                ▼                              ▼
┌───────────────────────────────────────────┐  ┌───────────────────────────────┐
│ 2. 专用 5-Isolate / 4 通道 FFI 桥接层     │  │ 3. 原生操作系统宿主桥接层     │
│    (WorkerIsolateEngineGateway)           │  │    Android Kotlin / iOS Swift │
│    • relaychat-ffi-command (聊天/通话)    │  │    / Linux C++ GTK            │
│    • relaychat-ffi-media (Blossom/备份)   │  │    • 硬件密钥库与生物识别解锁 │
│    • relaychat-ffi-sync (NIP-46/发件箱)   │  │    • BLE GATT 广播扫描与外设  │
│    • relaychat-ffi-realtime (读/SFrame)   │  │    • 16kHz 单声道 PCM 录放音  │
│    • relaychat-event-pump (零轮询推送)    │  │    • LiveKit WebRTC 与防截屏  │
└─────────────────────┬─────────────────────┘  └───────────────────────────────┘
                      │ C-ABI (UTF-8 指针)
                      ▼
┌──────────────────────────────────────────────────────────────────────────────┐
│ 4. Rust 主权密码学内核 (librelaychat_nostr.so / .dylib / .a / .dll)          │
│    Tokio 异步运行时 + OpenMLS + secp256k1 + Snow Noise XX + rusqlite WAL     │
└──────────────────────────────────────────────────────────────────────────────┘
```

关于四通道路由矩阵、增量事件零全量重拉机制、乐观发送对账与失败重试、`ValueNotifier` 切片隔离、`UiAssetCache` 缓存策略以及无阴影扁平视觉与轻量化 `Inter + JetBrainsMono` + 原生中文字体选型权衡，请查阅专项设计文档：[**客户端响应式架构与设计权衡**](client-reactive-and-design-considerations.md)。

### 3.2 极简内存安全 C-ABI 接口（`api/native-bridge.json`）

为了避免跨语言结构体内存对齐风险与指针悬垂漏洞，`native/relaychat_nostr/src/ffi.rs` 仅暴露 4 类最小化 C-ABI 符号：

- `relaychat_engine_new(config_json)`：初始化引擎句柄与本地加密 SQLite 连接池；
- `relaychat_engine_invoke(handle, request_json)`：统一分发 40+ 个强类型引擎方法并返回结构化 `{ ok, result, error }` 信封；
- `relaychat_engine_poll_events(handle, max_events)`：按单调递增 `sequence` 批量拉取底层网络/蓝牙/通话状态变更事件；
- `relaychat_string_free(ptr)` / `relaychat_engine_free(handle)`：由 Rust 分配器精确回收堆内存。

**边界安全加固**：
- **8 MiB 硬性载荷上限**：在 JSON 反序列化前拦截超过 `8 MiB` 的异常输入并返回 `payload_too_large`，杜绝内存耗尽攻击；
- **全量 `catch_unwind` 异常隔离**：确保任何极端异常都不会跨越 C-ABI 栈帧导致宿主进程崩溃；
- **会话代数围栏（`session_generation`）**：每次账户锁定、登出或密钥擦除均原子递增 `session_generation` 并立即清零内存密钥（`ZeroizeOnDrop`），彻底阻断跨账号竞态污染。

---

## 4. 四大通信平面与媒体密码学协议设计

### 4.1 平面一：Nostr 元数据隐匿私聊与公共频道（`nostr`）

| 能力模块 | 协议标准 | 密码学构造与隐私机制 |
| :--- | :--- | :--- |
| **主权身份与签名** | `NIP-01` / `BIP-340` / `NIP-19` | `secp256k1` 椭圆曲线与 Schnorr 签名；支持 `npub1` / `nsec1` Bech32 编码。 |
| **1v1 礼物封装私聊** | `NIP-17` + `NIP-44 v2` + `NIP-59` | 未签名 `kind 14` 明文谣言 → `NIP-44 v2`（ECDH + HKDF-SHA256 + 分块填充 `XChaCha20-Poly1305` + HMAC）加密为 `kind 13` 密封层 → 使用一次性随机公私钥封装为 `kind 1059` 礼物事件，并注入 `±48 小时` 随机时间戳混淆，中继无法获知真实发送者与通信时序。 |
| **公共讨论频道** | `NIP-28` (`kind 40–44`) | 公开签名频道创建、元数据更新与公共发言；UI 层内置公开广播二次确认护栏。 |
| **中继鉴权与路由表** | `NIP-42` / `NIP-65` (`kind 10002`) | 严格绑定中继域名与会话挑战字的 `AUTH` 握手；基于 Outbox 模型的读写中继自动寻址。 |
| **远程签名与密文私钥** | `NIP-46` (`kind 24133`) / `NIP-49` | 支持 `bunker://` 远程硬件/隔离签名器加密 RPC；支持 `ncryptsec1` 口令保护私钥导入导出。 |

### 4.2 平面二：Marmot 大规模前向安全群聊（`marmot` / OpenMLS RFC 9420）

针对传统点对点扇出加密群聊复杂度高（$O(N)$）且缺乏密钥自愈的痛点，RelayChat 基于 `openmls` 实现标准 **IETF MLS（RFC 9420）**：

- **密码学套件**：`MLS_128_DHKEMX25519_CHACHA20POLY1305_SHA256_Ed25519`；
- **异步离线拉群**：客户端预先向中继发布签名一次性 `KeyPackage`，群管理员无需等待被邀请人在线即可构造 `Welcome` + `Commit` 完成安全入群；
- **Epoch 棘轮演进（FS + PCS）**：每条群消息在解密后立即销毁对应发送链密钥（**前向保密 FS**）；成员增删或执行叶节点 `SelfUpdate` 时自动推进 `mls_epoch`（**后向自愈 PCS**）；
- **隐匿路由标识**：发往 Nostr 中继的群密文仅携带不可关联的 `routing_id` 标签，隐藏真实内部 `GroupID` 与群成员名单。

### 4.3 平面三：零网络近场网状网协议（`RelayMesh v1`）

专为无互联网、无基站、无路由器环境设计，统一运行于 BLE GATT、Wi-Fi Direct、Apple MultipeerConnectivity 与局域网 UDP 之上：

```text
RelayMesh v1 固定二进制帧头 (100 Bytes) + 确定性 CBOR 载荷
┌──────────┬─────────┬──────────┬─────────┬────────────┬────────────────────┬────────────────────┬────────────┐
│ 魔数 4B  │ 版本 1B │ 类型 1B  │ TTL 1B  │ 标志位 1B  │ 数据包 ID 16B      │ 发送方指纹 32B     │ 接收方指纹 │
│ "RMSH"   │ 0x01    │ Beacon/  │ 最大 7  │ Courier /  │ 随机防重放唯一标识 │ Ed25519 公钥摘要   │ 32B (全0广 │
│          │         │ Noise/App│ 跳      │ 分片标志   │                    │                    │ 播或单播)  │
├──────────┴─────────┴──────────┴─────────┴────────────┴────────────────────┴────────────────────┴────────────┤
│ 分片序号 2B (u16 BE)   │ 总分片数 2B (u16 BE)   │ 载荷字节长度 4B (u32 BE) │ 帧头 CRC32C 校验 4B           │
└────────────────────────┴────────────────────────┴──────────────────────────┴───────────────────────────────┘
```

- **双向认证加密会话**：采用 **`Noise_XX_25519_ChaChaPoly_BLAKE2s`** 三次握手协议，对被动监听者隐藏通信双方静态公钥，并在握手载荷内校验 Ed25519 静态身份签名；
- **带外二维码固定与跨平面身份绑定**：通过面对面扫描 ISO/IEC 18004 二维码（`relaychat.mesh.id.v1`）固定近场静态公钥，并可选通过 Schnorr + Ed25519 双重签名将在线 Nostr 公钥与离线 Mesh 指纹密码学绑定；
- **密钥变更自动隔离熔断（Quarantine）**：一旦已核验节点广播了不一致的静态公钥，引擎立即将其信任状态降级为 `quarantined` 并硬性阻断向其发送任何私密消息，彻底防御近场伪基站/中间人劫持；
- **离线信使存储转发（Store-and-Forward Courier）**：支持开启受配额约束（上限 **256 帧 / 8 MiB**）的密文缓存队列，通过人员走动实现“数据骡子（Data-Mule）”延迟容忍多跳投递。

### 4.4 平面四：`BitChat v1` 极简蓝牙帧兼容层（`bitchat`）

- 严格对齐开源 **BitChat** 二进制广播帧结构（`13/14 字节紧凑头部`，空中单包严格 `≤ 255 字节`）；
- 内置自适应 **LZ4 无损压缩**（最高可容纳约 460 字节 UTF-8 文本压缩进单帧），并在解压端实施严格输出缓冲区上限校验，彻底免疫压缩炸弹（Zip-Bomb）攻击。

### 4.5 Blossom 端到端加密附件与实时音视频帧级加密（Call E2EE）

- **Blossom 客户端加密媒体与语音消息**：附件与 16 kHz PCM 语音在客户端本地生成随机一次性 `AES-256-GCM` 密钥加密，计算密文 `SHA-256` 后上传至 Blossom 存储节点；接收端下载后先进行常量时间 `SHA-256` 完整性核验再解密，杜绝存储节点篡改密文。
- **实时通话帧级端到端加密（`native/relaychat_nostr/src/calls.rs`）**：
  - 通话信令复用 NIP-17 或 OpenMLS 加密通道；
  - 音视频媒体流采用独立轮次的 **AES-256-GCM SFrame 媒体棘轮**与 64 位单调帧序号防重放窗口加密，LiveKit / WebRTC SFU 仅做盲转发；
  - **发起者绑定的密钥棘轮授权（Owner-Bound Rekey）**：`ActiveCallState` 在建连时记录 `owner_pubkey`，非授权参与者伪造的 `rekey` 轮换信令将被底层状态机直接拒绝。

---

## 5. 客户端本地加密数据库设计（`schema/client.sql`）

客户端所有持久化状态均存储在开启 WAL 模式的本地 SQLite 数据库中，主密钥由 **Argon2id** 口令派生密钥与 **XChaCha20-Poly1305** 信封加密保护，并支持封印在操作系统硬件安全模块中：

- **身份与设备域**：`accounts`、`key_envelopes`、`paired_devices`、`settings`（多账户严格主键隔离、Argon2id PIN 校验器、OpenMLS 叶节点配对表）；
- **会话与群组棘轮域**：`conversations`、`participants`、`mls_group_states`（隐匿路由标识、`mls_epoch`、序列化 OpenMLS 状态树）；
- **消息、反应与发件箱域**：`messages`、`message_reactions`、`attachments`、`outbox_queue`（基于 `(account_id, client_id)` 的幂等防重发件箱、阅后即焚 `expires_at_ms` 定时清扫索引）；
- **信任图谱与近场缓存域**：`peers`、`identity_bindings`、`courier_packets`、`seen_packets`（四态信任机、跨平面双向绑定、信使缓存配额与重放去重表）；
- **加密通话域**：`call_sessions`（通话状态机、`owner_pubkey`、`key_epoch` 与安全核验指纹）。

---

## 6. 零明文纯 Rust 辅助后端服务架构（`services/relaychatd`）

RelayChat 默认无需任何自建后端即可通过公共中继与蓝牙 Mesh 完整运行；针对需要移动端后台推送唤醒（APNs / FCM / UnifiedPush）、Blossom 密文存储、多设备密文设置同步、团队 NIP-05、`/invite` 邀请页或自托管 LiveKit 通话令牌分发的场景，仓库提供单二进制纯 **Rust** 守护进程 **`relaychatd`**（`axum` + 内置 `rusqlite` WAL，运行内存仅 ~12 MiB；契约定义见 `api/relaychat-services.openapi.yaml`、`api/relaychat-calls.openapi.yaml`、`schema/services.sql` 与 `schema/calls.sql`）：

1. **`NIP-98` 零口令签名鉴权与严格 `Ed25519` 会话**：客户端对精确 HTTP 方法、规范公网 URL、时间戳窗口（`±60s`）与请求体 `SHA-256` 进行 Schnorr 签名；服务端执行 `verify_strict` Ed25519 校验与 SQLite 单事务原子刷新令牌轮换（检测重放即整族吊销）；
2. **Blossom 密文对象存储（`BUD-01 / BUD-02 / BUD-06 / BUD-11`）**：基于 `SHA-256` 内容寻址流式存储加密附件与语音，支持 HTTP `Range`、`X-Content-Length` 强校验与 `0600` 异步临时文件落盘；
3. **AES-256-GCM 静态加密盲推送唤醒（`/v1/push/*`）**：推送令牌与幂等缓存在 SQLite 中以 AES-256-GCM 静态加密存储；唤醒仅发送 `call` / `sync` 无明文信标（支持 FCM HTTP v1、APNs 与防 SSRF 的 UnifiedPush）；
4. **密文偏好同步、团队目录与一键扫码配置（`/v1/sync/preferences`, `/v1/devices`, `/v1/provision`, `/invite`, `/.well-known/nostr.json`）**：基于 `revision` 乐观锁同步客户端密文设置、吊销设备，并提供终端/API 一键 `relaychat://provision?...` 扫码配置；
5. **通话房间能力令牌经纪人（`/v1/calls/*`）**：签发 LiveKit `HS256` JoinGrant（启动强校验 `livekit_secret.len() >= 16`）并支持 `If-Match` 乐观锁与 LiveKit Twirp `RoomService` 主动踢人/销毁房间，全程不接触端到端媒体密钥；
6. **单机一键部署与 WebStack CI/CD**：配套 `deploy/docker-compose.yml`（`relaychatd` + `nostr-rs-relay` + `livekit` + `caddy`）及 `.github/workflows/deploy-vm.yml` 自动构建与滚动部署（详见 [自托管与部署指南](../operations/deployment.md)）。

---

## 7. 安全威胁模型与纵深防御矩阵

| 攻击面 / 威胁场景 | RelayChat 架构级防御措施 |
| :--- | :--- |
| **恶意或被监控的 Nostr 中继节点** | 仅可见 `NIP-59` 一次性随机公钥封装的 `kind 1059` 密文及打乱时间戳，或无关联 `routing_id` 的 OpenMLS 密文；无法获知真实通信双方、群成员列表与消息明文。 |
| **不可信 Blossom 存储或 LiveKit SFU 服务器** | Blossom 仅存储 `AES-256-GCM` 密文块且客户端解密前强校验密文 `SHA-256`；SFU 仅转发 `ChaCha20-Poly1305` 端到端加密帧且无法伪造发起者绑定的 `rekey` 轮换信令。 |
| **近场蓝牙 / Wi-Fi 中间人伪装攻击** | `Noise XX` 双向握手认证 + 面对面 ISO 18004 签名二维码公钥固定；一旦对端静态密钥异常变化立即触发 **`quarantined` 隔离熔断**，自动阻断私信发送。 |
| **SSRF 内网探测与恶意中继重定向** | URL 校验器默认拦截环回、私网、链路本地与 IPv4 映射 IPv6 地址（`127.0.0.0/8`、`10.0.0.0/8`、`169.254.0.0/16`、`::1` 等），阻断通过恶意 NIP-05 或 Blossom 地址探测内网。 |
| **物理设备丢失、偷窥与离线暴力破解** | Argon2id 内存硬派生主密钥 + 系统级生物识别硬件密钥库封印 + 连续输错 PIN 指数退避冷却 + 内存密钥自动清零（`ZeroizeOnDrop`）+ Android `FLAG_SECURE` 防截屏与 iOS 后台模糊遮罩。 |
| **跨账号切换异步竞态与大包内存耗尽** | 全链路强制校验 `(account_id, session_generation)`；FFI 8 MiB 上限、BitChat LZ4 解压硬上限、Courier 256 包/8 MiB 配额及滑动窗口限流。 |

---

## 8. 全栈质量验证与自动化回归体系

RelayChat 由全套自动化 CI/CD 工作流（`.github/workflows/relaychat.yml`、`.github/workflows/deploy-vm.yml`、`.github/workflows/relaychat-release.yml`）持续守护：

- **设计契约与文档静态校验**：`python3 tools/validate_design.py` 与 `python3 -m unittest discover -s tools/tests`（校验 OpenAPI 3.1、JSON Schema、SQL DDL、Rust 路由一致性、Markdown 链接与截图完整性及 SVG 安全 XML）；
- **Rust 核心密码学与协议测试（`native/relaychat_nostr`）**：`cargo fmt --check`、`cargo clippy --all-targets --locked -- -D warnings` 与 `cargo test --locked`（18 套集成与回归测试，覆盖 NIP-17/44/59、OpenMLS 乱序缓冲、Noise XX、BitChat LZ4、Blossom AEAD、通话 `rekey` 授权、NIP-42 重订、代理 SSRF、SQLite 零明文加密与 `relaychat_bot`）；
- **纯 Rust 辅助守护进程测试（`services/relaychatd`）**：`cargo fmt --check`、`cargo clippy --all-targets --locked -- -D warnings` 与 `cargo test --locked`（覆盖 SQLite 原子事务幂等、严格 Ed25519 验签、NIP-98 防重放、Blossom 流式校验、禁用账号 fail-closed 拦截与 LiveKit 准入控制）；
- **Dart / Flutter 跨平台测试与原生构建**：`dart format`、`dart/flutter analyze` 与全量单测/组件测试（`relaychat_core` 12 项含增量事件零重拉与乐观并发重发、`relaychat_native` 3 项含真实 4 通道并发 FFI、`relaychat_ui` 23 项含细粒度切片隔离/`UiAssetCache`/内嵌字体栈/U01–U15 旅程、`apps/relaychat` 2 项及 Linux x64 Release 构建）。
