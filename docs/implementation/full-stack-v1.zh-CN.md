# RelayChat 全栈完整实现报告（v1.0）

本文档记录 `RelayChat` 从架构契约到完整可运行系统的工程落地结果，涵盖客户端最优分层架构、最新稳定版工具链、在线 Nostr 全功能平面、离线 RelayMesh/BitChat 近场网格平面以及 Go 后端服务。

---

## 1. 最新稳定版技术栈（Verified Latest Stable Toolchains）

| 层级 | 框架 / 语言版本 | 核心职责 |
| --- | --- | --- |
| 跨端声明式 UI 与宿主桥接 | **Flutter `3.50.1` / Dart `3.14.0`** (`material_ui: ^1.11.1`, `ffi: ^2.2.0`) | Material 3 自适应四栏壳层（U01–U15 全视图）、Android Kotlin 与 iOS Swift 双角色 BLE GATT 原生插件 |
| 纯响应式领域状态层 | **`packages/relaychat_core` (`0.2.0`)** | 零平台依赖不可变领域模型、`RelayChatEngineGateway` 抽象契约、单向数据流 `RelayChatController` 与 `session_generation` 跨会话隔离保护 |
| 零卡顿双 Isolate 原生桥 | **`packages/relaychat_native` (`0.2.0`)** | 常驻后台命令工作 Isolate（`relaychat-ffi-worker`）+ 独立阻塞事件泵 Isolate（`relaychat-event-pump`），主 UI Isolate 零 FFI 阻塞、零定时器轮询 |
| 多平面密码学与存储核心 | **Rust `1.100.0` (`edition = "2024"`)** (`native/relaychat_nostr`) | 加密 SQLite 保险箱、NIP-17/44/59/42/28/49、`openmls 0.8` Marmot RFC 9420 群组、Blossom AES-256-GCM 密文附件、通话媒体帧端到端加密与棘轮、`snow 0.10` Noise XX 近场网格与 BitChat 兼容层 |
| 在线辅助、密文存储与通话准入 | **Go `1.27.4`** (`services/relaychatd`) | NIP-98 HTTP 验签、Ed25519 JWS Bearer 访问令牌、一次性 Refresh 令牌轮换与重放吊销、Blossom 密文对象存储（BUD-01/02/06/11）、LiveKit SFU JoinGrant 与群纪元权限校验 |

---

## 2. 为什么这是该类型应用的最优客户端架构？

即时通信同时兼具 **高频异步网络流**、**重计算密码学（MLS 树棘轮、Argon2id、AEAD 媒体加解密）**、**高频 SQLite 落盘** 与 **平台低功耗蓝牙无线电生命周期限制**。若将协议栈或轮询逻辑放在主线程/Dart 层，会导致严重的掉帧（UI Jank）、多端协议行为分叉或切换账号后的串号写入。

`RelayChat` 采用五层单向响应式引擎驱动架构：

1. **声明式渲染层 (`packages/relaychat_ui`)**：仅订阅不可变快照并发送用户意图（Intent），自适应宽屏 `NavigationRail` 双栏布局与移动端 `NavigationBar` 单栏栈。
2. **单向状态控制器 (`RelayChatController`)**：统一管理当前激活身份、`session_generation` 令牌校验、会话列表、时间线游标、Marmot MLS 群纪元、近场雷达与加密通话状态。
3. **双后台 Isolate FFI 网关 (`WorkerIsolateEngineGateway`)**：
   - **Command Worker Isolate**：持久持有 `DynamicLibrary` 绑定，通过异步请求号多路复用所有命令调用，避免每次操作重复 `Isolate.run` 的启动开销与主线程阻塞。
   - **Event-Pump Isolate**：独立阻塞在 Rust `Condvar` 驱动的 `events_wait` 上，底层收到 Nostr WebSocket 事件、OpenMLS 群状态演进或 BLE Mesh 分片重组完成后**毫秒级主动推送** `BridgeEvent` 至 Dart `Stream`，彻底消除 UI 轮询。
4. **Rust 统一核心引擎 (`RelayChatEngine`)**：单一事实源（Single Source of Truth），严格执行 `schema/client.sql` 约束（平面隔离、套件绑定、跨账号外键防护、阅后即焚定时清理、应用层密文全文检索）。
5. **超薄平台无线电宿主插件 (`RelayMeshBlePlugin.kt` / `RelayMeshBlePlugin.swift`)**：宿主原生代码仅负责 Android 12+ `neverForLocation` BLE 扫描/广播/GATT 服务与 iOS `CoreBluetooth` 状态恢复（State Restoration），收发原始字节分片直通 Rust `MeshSubsystem`，不在 Kotlin/Swift 中重复实现任何密码学或路由逻辑。

---

## 3. 已完成功能矩阵对照

- **身份与安全保险箱 (U01–U03, U13, U15)**：创建统一 Nostr+Mesh 身份、导入 `nsec1` / 64-hex / NIP-49 `ncryptsec1`、纯离线本地 Mesh 身份、多账号热切换、Argon2id + XChaCha20-Poly1305 全量加密备份与恢复、会话锁定及本地彻底擦除。
- **在线 Nostr 消息平面 (U04–U06)**：
  - **NIP-17 私信**：NIP-44 v2 + NIP-59 礼物封装、随机化元数据时间戳、`kind 10050` 收件箱中继路由、NIP-42 认证、引用回复、表情回应（Reaction）、消息编辑、撤回（Redaction）与阅后即焚（TTL）。
  - **NIP-28 公共频道**：`kind 40/41/42` 公开签名频道创建、订阅与实时发言。
  - **Marmot / OpenMLS 加密群组 (U08)**：基于 `openmls 0.8` (RFC 9420)，发布/拉取 `kind 443` KeyPackage、`kind 444` Gift-Wrapped Welcome 入群欢迎包、带临时路由公钥匙隐匿真实 GroupID 的 `kind 445` 群密文提交与应用消息、添加/移除成员、主动自更新密钥棘轮（Self-Update Ratchet）以及移除成员后的前向保密（Forward Secrecy / Post-Compromise Security）。
- **端到端加密附件与音视频通话 (U07, U09)**：
  - **Blossom 密文附件**：客户端本地生成随机一次性 `AES-256-GCM` 密钥加密文件，按密文 `SHA-256` 上传至 Blossom 服务（服务端零明文可见），接收端拉取校验哈希后本地解密缓存。
  - **端到端加密通话**：通过 NIP-98 / Ed25519 设备会话向 Go 通话准入服务申请 `JoinGrant` 与 `InvitationCapability`，客户端本地维护媒体帧 `AES-256-GCM` 密钥轮次（Key Epoch Ratchet）、静音/摄像头开关与密钥指纹核验。
- **无网近场 RelayMesh v1 与 BitChat 兼容平面 (U10–U11)**：
  - **RelayMesh v1**：GATT MTU 自适应分片与乱序重组、LRU 去重、最高 3 跳 TTL 受控洪泛中继、占空比功耗档位（`off / foreground / balanced / emergency`）、`Noise_XX_25519_ChaChaPoly_BLAKE2s` 1:1 近场私聊、离线信使缓存转发队列（Store-and-Forward Courier，严格执行容量与跳数上限）以及面对面签名二维码核验与密钥固定（Key Pinning）。
  - **BitChat 兼容频道**：原生编解码 `<= 255B` 紧凑帧格式，支持与周边 BitChat 公共近场广播互通。

---

## 4. 全链路自动化验证清单

1. **架构契约与数据库不变量**：`python3 tools/validate_design.py` 与 `python3 -m unittest discover -s tools/tests -v`（19 项契约与安全红线测试全通过）。
2. **Go `1.27.4` 后端并发竞态测试**：`cd services/relaychatd && go vet ./... && go test -race ./...`（NIP-98 验签、Refresh 重放吊销、Blossom 密文完整性、通话准入权限全通过）。
3. **Rust `1.100.0` 多平面与跨语言联调测试**：`cargo clippy --all-targets -- -D warnings && cargo test`（17 项集成测试全通过，含真实启动 Go `relaychatd` 进程的跨语言端到端联调测试 `go_services_interop.rs`）。
4. **Dart `3.14.0` / Flutter `3.50.1` 全包静态分析、单测、组件测试与 Release 打包**：
   - `packages/relaychat_core`：零警告 + 7 项控制器测试通过；
   - `packages/relaychat_native`：零警告 + 5 项真实双 Isolate C-ABI FFI 联调测试通过；
   - `packages/relaychat_ui`：零警告 + U01–U15 全流程端到端组件测试通过；
   - `apps/relaychat_native_demo`：零警告 + 真实 `librelaychat_nostr.so` 加密保险箱联调测试通过 + `flutter build linux --release` 原生 AOT 产物构建通过。
