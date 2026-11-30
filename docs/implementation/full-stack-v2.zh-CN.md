# RelayChat 全栈完整收口实现报告（v2.0 — 零残余缺口完整版）

本文档记录在 `v1.0` 全栈主干基础上，针对所有在线协议扩展、二进制线格式对齐、真实 WebRTC 信令媒体栈、离线多媒体分片、Go 生产级 PostgreSQL/推送/SFU 驱逐以及 Android/iOS 原生宿主工程的完整收口结果。

---

## 1. v2.0 完整闭合能力清单

### 1.1 离线二进制线协议 100% 规范对齐 (`native/relaychat_nostr`)
- **`RelayMesh v1` 严格二进制线协议 (`src/mesh.rs`)**：
  - 固定 **100 字节 Big-Endian 二进制包头**（Magic `"RMSH"` + Version `1` + PacketType + Flags + HopTTL + PacketID `16B` + SenderPeerID `32B` + RecipientPeerID `32B` + CreatedAtMs `8B` + PayloadLen `4B` + CRC32 `4B`）+ **`ciborium` CBOR** 结构化载荷。
  - GATT 分片上限提升至 **512 Chunks**（支持 ~90KB+ 离线缩略图与加密语音消息无网直传），乱序重组、LRU 去重、显式 Opt-In 信使转发（`mesh_set_courier_policy`）以及密钥变更隔离告警（`identityChanged` -> `quarantined` 阻断发送，需用户通过 `mesh_resolve_quarantine` 核验放行）。
- **真实 `permissionlesstech/bitchat` v1 二进制协议互通 (`src/bitchat_wire.rs`)**：
  - 完整实现 **13 字节（v1）/ 14 字节（v2）Big-Endian 二进制包头**、8 字节 SenderID/RecipientID 路由前缀、**64 字节 Ed25519 签名附加与验签**、**LZ4 载荷透明解压**、严格 `≤ 138 UTF-8 字节` 公开广播载荷守卫，以及 **`0x10` (`noiseHandshake`) / `0x11` (`noiseEncrypted`) `Noise_XX_25519_ChaChaPoly_BLAKE2s` 私聊互通**。
  - Android / iOS BLE GATT 插件同时扫描并订阅 `RelayMesh` (`6E400001-...`) 与官方 `BitChat` (`F47B5E2D-4A9E-4C5A-9B3F-8E1D2C3A4B5C`) UUID。

### 1.2 在线 Nostr 全生态扩展、MLS 多设备配对与 PIN 保险箱锁定
- **Nostr 社交与路由 NIPs (`src/nostr_ext.rs`)**：
  - `NIP-00` (`kind 0` 个人资料元数据发布与解析)、`NIP-02` (`kind 3` 关注/联系人列表双向发布与同步)、`NIP-05` (`/.well-known/nostr.json` HTTPS 域名身份验证)、`NIP-65` (`kind 10002` 读写分离中继策略发布与发现)。
  - **`NIP-46` 远程签名器 (`bunker://` / `Nostr Connect`)**：支持 `kind 24133` NIP-44 加密 RPC 会话连接（`connect`、`get_public_key`），私钥零落盘驻留外部硬件/签名器。
- **Marmot / OpenMLS 同账号多设备叶子节点配对 (`src/mls.rs`)**：
  - 主设备签发短期 `KeyPackage` 授权令牌二维码（`mls_export_device_pair_bundle`），从设备扫码完成同身份多叶子入群与前向安全同步（`mls_complete_device_pair`、`mls_list_paired_devices`）。
- **应用层 Argon2id PIN 保险箱锁 (`src/store.rs`, `src/lock_screen.dart`)**：
  - 使用独立 `Argon2id + XChaCha20-Poly1305` 对本地 SQLite 主密钥进行二次包裹（`account_set_pin`、`account_unlock_pin`、`account_lock`、`account_clear_pin`），配合 Android KeyStore / iOS FaceID Keychain 生物识别快速解锁。
- **全量客户端辅助接口直连 (`src/aux_client.rs`)**：
  - Rust 内置 NIP-98 授权签名与 JWS 令牌自动续期客户端，完整打通设备推送令牌注册/注销、跨设备加密偏好同步（`PUT/GET /v1/preferences`）与脱敏诊断上报（`POST /v1/diagnostics/report`）。

### 1.3 加密语音消息与真实 WebRTC + NIP-17/MLS 通话信令栈
- **端到端加密语音消息 (`src/media.rs`, `src/chats_view.dart`)**：
  - 16kHz 单声道 16-bit PCM 录音封装标准 RIFF/WAVE，自动计算多段峰值包络波形（Waveform），在线走 Blossom `AES-256-GCM` 密文上传 + `BUD-02` 签名远端销毁，无网走 `RelayMesh` `Noise XX` 多分片内联加密直传。
- **真实 WebRTC ICE/DTLS-SRTP SDP 协商 + 加密带内信令 (`src/calls.rs`)**：
  - 原生实现 ICE/DTLS-SRTP SDP Offer/Answer 协商与 ICE 候选收集，并通过 **NIP-17 礼物封装（1:1）或 Marmot OpenMLS `kind 445`（群聊）** 发送加密信令消息（`call_offer` / `call_answer` / `call_ice` / `call_hangup`）。
  - 被叫端实时推送 `callInviteReceived` 来电横幅与系统级 `CallKit` / Android `Telecom ConnectionService` 响铃通知，媒体帧继续叠加独立 `AES-256-GCM` SFrame 轮换棘轮密钥。

### 1.4 Go `1.27.4` 服务端生产级升级 (`services/relaychatd`)
- **PostgreSQL + SQLite 双存储驱动 (`pgx/v5`)**：通过 `-postgres-dsn` 零代码切换至生产级 PostgreSQL 连接池与并发事务，默认保留 SQLite WAL 单机轻量部署。
- **Blossom 完整路由覆盖**：同时支持 `PUT /upload` 与 `PUT /{sha256}`、`GET /{sha256}`、`HEAD /{sha256}`、`DELETE /{sha256}`（BUD-01/02/06/11 完整合规）。
- **零明文唤醒推送网关 (`POST /v1/push/wake`)**：支持 FCM HTTP v1 与 APNs HTTP/2 生产分发，严格执行零发送者、零正文、零群标识的纯 `{"type":"wake","version":1}` 载荷策略。
- **LiveKit SFU 实时服务端驱逐**：成员被移出群组或通话结束时，同步调用 LiveKit Twirp `RoomService` (`RemoveParticipant` / `DeleteRoom`) 强制切断已发令牌对应的媒体流。

### 1.5 Android 与 iOS 完整原生工程与构建脚本
- **Android (`apps/relaychat_native_demo/android/`)**：完整 Kotlin DSL Gradle 工程（`settings.gradle.kts`、`build.gradle.kts`、`app/build.gradle.kts`、`AndroidManifest.xml`）、双协议 BLE 插件 `RelayMeshBlePlugin.kt`、系统多媒体/扫码/KeyStore 生物识别插件 `RelayChatHostPlugin.kt` 与自托管来电服务 `RelayChatConnectionService.kt`。
- **iOS (`apps/relaychat_native_demo/ios/`)**：完整 `Podfile`、`Debug/Release.xcconfig`（自动 `-force_load` 链接 `RelayChatNostr.xcframework`）、`Info.plist`、CoreBluetooth 状态恢复插件 `RelayMeshBlePlugin.swift` 与 AVFoundation/CallKit/FaceID 插件 `RelayChatHostPlugin.swift`。
- **跨平台原生交叉编译脚本 (`scripts/build_mobile_native.sh`)**：一键构建 Linux `.so`、Android `arm64-v8a/armeabi-v7a/x86_64` JNI 库与 iOS 真机+模拟器通用 `RelayChatNostr.xcframework`。
