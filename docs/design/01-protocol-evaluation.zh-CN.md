# 协议、生态与 bitchat 可行性评估

## 1. 选择标准

“去中心化”至少有三种不同含义：

| 模式 | 代表 | 现实边界 |
| --- | --- | --- |
| 联邦 | Matrix、XMPP | 多方运营服务器并互通；用户通常依赖自己的服务商 |
| 公钥身份 + relay | Nostr | 身份可脱离服务商；存储、同步、垃圾信息治理仍依赖 relay |
| 近距离 P2P | BLE mesh | 不需互联网，但覆盖范围、带宽、设备和系统生命周期受限 |

没有一个现成协议同时保证：无服务器、全球即时送达、低功耗后台、
无限群规模、任意大文件、高清视频和所有客户端互通。
因此把完整互联网聊天与离线附近通信分成两个平面。

没有使用非官方“用户数量统计站”的估计值作决策。Matrix 官方目录将
Rust 和 Dart SDK 列为 stable，Rust SDK 明确用于 Element X 等客户端；
这些是成熟度证据，**不是证明“绝大部分人正在使用 Matrix”**。

## 2. 路线比较

| 维度 | Matrix + BLE | Nostr + Marmot + BLE | 纯 bitchat |
| --- | --- | --- | --- |
| 完整聊天模型 | 已有标准房间、成员、设备、消息关系和同步 | 需要组合不同 NIP、MLS 与应用约定 | 面向近距离/位置聊天，不覆盖全部产品需求 |
| 群聊与多设备 | 成熟 SDK 处理大量状态和加密工作 | MLS 理论基础成熟，但具体生态/绑定需验证 | 源码中的私密群是 creator 管理，限制 16 人 |
| 身份可迁移 | MXID 绑定 homeserver；迁移不是换 relay | 公钥身份不绑定 relay | Noise、签名及 Nostr 身份不是同一个密钥 |
| 与其他客户端互通 | 标准 Matrix 功能可做跨客户端验证 | 标准 DM 与 Marmot 客户端分别验证 | BitChat-specific 私信不等于标准 NIP-17 |
| 通话 | MatrixRTC + SFU/TURN；仍需集成 | 需要额外确定信令、房间授权和媒体密钥 | 有 voice-frame 代码，不等于完整稳定视频会议 |
| 手机后台 | 在线 SDK + push；BLE 另受系统限制 | 同样需要 push 和后台策略 | 同样不能绕过系统限制 |
| 与原型的关系 | 更换 Nostr 适配/身份模型 | 更容易延续 0xchat 原型 | 仍需跨语言提取和协议适配 |
| 核心风险 | 原生 SDK 桥接、RTC、联邦运维 | 群状态、互通、产品协议组合 | 功能覆盖、无线质量、身份元数据、版本一致性 |

**最终采用 Nostr + Marmot + 原生 BLE。**用户明确选择 Nostr 方向，
因此身份可自主控制、relay 可替换和延续原型优先于现成聊天语义。
此前 Matrix 建议是完整聊天成熟度优先的评估，不是必须选择的技术结论。

采用 NIP-01、NIP-17/44/59、Marmot/MLS、Blossom 附件、
自有 WebRTC 通话授权/信令和原生 BLE。Matrix 只作比较，不实现双在线协议。
不承诺所有 Nostr 客户端自动具备群聊、通话和设备能力。

### 标准与实现不能混淆

NIP-17 支持 `kind 14` 文字、`kind 15` 文件、`kind 7` 反应以及可选删除；
没有群管理员/踢人语义。大群采用 Marmot，不用 NIP-17 扇出模拟完整权限。
NIP-17 的 disappearing/删除不能等同于持续密钥轮换或证明远端已擦除。

Marmot 当前规范把旧 MIP 文档标为 deprecated。实施固定 MDK 0.19.0
与对应协议 fixture，不根据旧博客硬编码 443/444/445 等事件编号。
MDK 的 direct conversation 本身也是 MLS 会话，**不是 NIP-17 DM**。
两者在 UI 中区分“标准 Nostr 私聊”和“MLS 私聊/群”，不偷偷转换。

## 3. bitchat 的已验证内容

本次以官方仓库固定提交为研究基线：

- iOS/macOS：`b763f1baa6793409009494fcddb4187fb2a4b25c`。
- Android：`cd9828afd6676a5e4f64e5d178f8624d7aac8eb9`。

| 内容 | 证据与实现含义 |
| --- | --- |
| 传输抽象 | `Services/Transport.swift` 和 `MessageRouter.swift` 把连接、可达、安全会话和消息回执分开 |
| BLE | 双角色 GATT central/peripheral、受控泛洪、去重、TTL、多跳、分片 |
| hop 上限 | 白皮书默认 TTL 7；不代表无限距离或七跳必达 |
| 在线 fallback | Nostr，但私信使用 BitChat 自定义 `v2:` XChaCha20-Poly1305 envelope |
| 私聊 wire 限制 | `Protocols/Packets.swift` 的 `PrivateMessagePacket.maxContentUTF8Bytes = 255` |
| 分片与媒体 | 测试覆盖约 469/482-byte 分片与 1 MiB 文件，不是所有设备的吞吐保证 |
| 私密群 | `Services/Groups/GroupProtocol.swift` 的 `maxMembers = 16`，creator 签名的群状态 |
| 离线 outbox | 每 peer 100 条、24h、有限重试；源代码区分 sent/carried/delivered |
| courier | 有副本预算、配额、有效期；最尽力送达，不是交付承诺 |
| 当前 prekeys | `BLEService+Courier.swift` 先尝试验证后的预密钥；不可用时回退静态 Noise X |
| 无线身份 | 长期 Noise 指纹与短 peer ID 可关联；不能宣传“完全匿名” |
| iOS 工程 | 当前 Package.swift 要求 iOS 17/macOS 14；不是任意旧系统可直接嵌入 |
| Android | 有 Kotlin/BLE foreground service 和 Wi-Fi Aware 实现；需硬件/系统验证 |

白皮书版本是 2026-07-06，而研究代码是 2026-11-29：
白皮书把 prekeys 作为未来工作，但代码已经存在 prekey 分支。
同样，当前代码有私密文件、认证 capability 和群聊扩展。
**不能只读 README/白皮书就宣称恢复了当前实现的全部行为。**

255 字节是 UTF-8 字节数，不是字符数。中文、emoji 可能很快触及上限。
如果做兼容模式，必须在 UI 校验；不能悄悄截断，也不能擅自扩大字段后
仍声称与 BitChat 客户端互通。

## 4. 许可与跨平台复用

| 组件 | 研究结果 | 决策 |
| --- | --- | --- |
| bitchat iOS 源码 | Unlicense；仍需检查 localPackages/依赖 | 可在许可核对后提取/参考，不整包塞进 Flutter |
| bitchat Android | README 声称 public domain，但 `LICENSE.md` 实际是 GPL-3.0 | 按许可冲突处理，不以 README 当授权 |
| MDK 0.19.0 / MarmotKit | MIT；Swift/Kotlin/C app-runtime 绑定 | 首选 MLS 引擎，先做双平台/跨客户端验证 |
| Matrix Rust SDK 0.20.0 | Apache-2.0；Swift/Kotlin 原生绑定 | 比较参考，不进入当前技术栈 |
| Matrix Dart SDK | 官方目录标 stable，AGPL-3.0-only | 若接受应用 copyleft 可降低桥接成本；不默认引入 |
| Synapse/lk-jwt-service | AGPL-3.0 独立服务 | 自托管时履行相应义务，不复制其业务代码进 MIT 客户端 |
| LiveKit / Flutter SDK | Apache-2.0 | 媒体候选；不等于已经完成信令、授权和 E2EE |
| Element X 原生 call 示例 | AGPL 或商业许可 | 阅读行为作为参考；不直接复制到 MIT 应用 |

Android 模块应从公开协议与 Android Bluetooth API 独立实现，
或在明确选择 GPL/AGPL 分发后复用。不得把“仅包一层 Flutter plugin”
当作消除许可义务的办法。现有仓库不因此自动重新许可。

## 5. 我们实际提供的离线能力

第一版目标：

1. 无登录、无互联网也可创建本地身份并进入附近频道。
2. 前台发现附近手机、公开广播、建立 Noise 私聊、受限多跳。
3. 加密持久 outbox、重复抑制、可见过期/失败状态。
4. 已验证的联系人可保存本地公钥；绑定 npub 需双方签名/现场确认。

随后才提供：小文件/语音留言、可选择的 courier、实验性小群、
Android Wi-Fi Aware 加速。BLE 的语音短帧不作为第一版通话承诺。

两个模式必须明确：

- **RelayMesh**：我们自己的版本化协议，允许更合理的文本限制；
  不宣称直接兼容 BitChat。
- **BitChat compatibility**：单独适配、单独 capability/测试矩阵；
  严格遵循固定版本的包、Noise、255-byte 私信和 peer-ID 规则。

第一版首先验证 RelayMesh。BitChat 的功能思想与可复用模块进入设计，
但实际与官方客户端互通必须在独立跨设备验收后开启。

## 6. 系统物理边界

Apple 官方说明：后台 scan duplicates 会合并，扫描更慢，后台广告的
local name 被忽略，UUID 进入 overflow 区，且系统可终止进程。
所以 iOS 后台到 Android 的持续发现尤其需要真机测试。

Android 官方说明：进程被杀连接会关闭；前台服务的启动/权限有版本限制。
Wi-Fi Aware 不代表所有 Android 支持，更不是 iOS 通用 fallback。

浏览器不能作为双角色 GATT mesh 的等价客户端。
Web 不提供与原生手机相同的 mesh。MDK WASM compile check 不证明浏览器
runtime/storage 可用；先完成移动端，不把当前离线 preview 当正式 Web 客户端。

“无互联网但有同一局域网”另属第三种环境，可未来评估本地服务/直连；
它不等于“完全没有可用网络只有 BLE”，不得混在宣传中。

## 7. 研究来源

固定代码和当前官方规范链接见
`research/decentralized-offline-evaluation.json`。关键来源：

- [Matrix SDK 官方目录](https://matrix.org/ecosystem/sdks/)。
- [Matrix Rust SDK 0.20.0](https://github.com/matrix-org/matrix-rust-sdk/tree/matrix-sdk-0.20.0)。
- [Matrix Client-Server 规范](https://spec.matrix.org/latest/client-server-api/)。
- [BitChat 固定版本](https://github.com/permissionlesstech/bitchat/tree/b763f1baa6793409009494fcddb4187fb2a4b25c)。
- [Android 许可文件](https://github.com/permissionlesstech/bitchat-android/blob/cd9828afd6676a5e4f64e5d178f8624d7aac8eb9/LICENSE.md)。
- [Apple 后台说明](https://developer.apple.com/library/archive/documentation/NetworkingInternetWeb/Conceptual/CoreBluetooth_concepts/CoreBluetoothBackgroundProcessingForIOSApps/PerformingTasksWhileYourAppIsInTheBackground.html)。
- [Android 后台说明](https://developer.android.com/develop/connectivity/bluetooth/ble/background)。
- [MatrixRTC 授权服务](https://github.com/element-hq/lk-jwt-service/tree/13b6d9c9f21f40025389f457f5f1e792b62efb91)。

未在本环境执行官方 bitchat 的 Xcode/Android 无线测试；
所述行为是代码与规范分析，不是我们产品的已实现能力。
