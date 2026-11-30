# 架构、技术栈与决策记录

## ADR-001：Nostr 是唯一在线主协议

状态：用户已明确选择。Matrix 只保留比较，不引入其账号/SDK/后端。

身份：secp256k1/BIP-340 公钥，UI 接受 npub，内部使用规范小写 64-hex。
NIP-05 仅辅助识别，不代替公钥信任。无手机号/服务器账号强制要求。
relay 可以自选/替换，但不是无服务器、无限保存或全网必达。

标准 NIP-17 DM 用 NIP-44/NIP-59；有权限/成员需求的群用 Marmot/MLS。
Marmot 的 direct conversation 也是 MLS 群，不伪装成 NIP-17。
旧 NIP-04 或 Mosavi/0xchat 扩展只作显式 legacy 模式/历史，禁止新私聊降级。

## ADR-002：Flutter 自有 UI + 分离在线引擎

| 层 | 选择 | 理由/约束 |
| --- | --- | --- |
| UI/domain | Flutter/Dart，自有 MIT package | 延续原型，隔离上游单例/实体 |
| NIP-17 起步 | 0xchat adapter，先验证实际 wire，再替换 Nostr engine | 未验证不能贴 NIP-17 标准标签 |
| 自有 Nostr 引擎 | nostr-sdk 0.45.7 / nostr 0.45.8 + 自有原生 binding | MIT；已有 NIP-17 构造器，不自写 BIP-340/NIP-44；signer 单独验收 |
| MLS 引擎 | MDK 0.19.0 / MarmotKit 原生 runtime | MIT，OpenMLS、收敛、Swift/Kotlin/C 绑定 |
| Flutter/native 桥 | 自有 typed channel/Pigeon 风格 | 秘密和原始 crypto state 不暴露给 widgets |
| iOS BLE | Swift + CoreBluetooth central/peripheral | 恢复/后台/权限必须真机测试 |
| Android BLE | Kotlin + Bluetooth GATT/advertiser | 独立实现，不默认复制许可冲突的源码 |
| 离线密码 | Rust Snow + 原生绑定，Noise XX | `Noise_XX_25519_ChaChaPoly_SHA256`；Snow 未正式审计 |
| 自有数据 | SQLite private 字段 AEAD + 独立加密文件 | 不误称整库已是 SQLCipher |
| MLS 数据 | MDK 自有 SQLCipher store，每 account-device 独立 | 以该版本真实配置/host secret store 为准 |
| 系统秘密 | Keystore / Keychain | Nostr、projection、Noise、签名密钥分域 |
| 在线基础设施 | 用户自选 relay；自托管 relay 作可替换入口 | P0 比较实现/固定镜像，支持 NIP-42 与 DM metadata 策略 |
| 媒体 | Blossom 密文 blob + NIP-17/MDK 加密 descriptor | 采用的 BUD/文件格式固定，不复制 Mosavi 私有格式 |
| 推送 | 可选受控 relay hook + APNs/FCM | 只传计数/提示；任意 relay 不承诺 push |
| 通话 | WebRTC + LiveKit/TURN + 自有 controller/授权 | Nostr 没有完整通用 call stack，后续独立交付 |
| 辅助服务 | Go + PostgreSQL 17，OpenAPI 3.1 | NIP-98 身份证明、非秘密偏好/设备/脱敏诊断 |

MDK 源码固定 `v0.19.0`，commit
`3fce95465cdea1edc8456dbd1c6691d1c8dc1f2e`；MarmotKit 对应同 cohort。
Flutter 暂沿用已验证原型 3.38.10。其余库/服务在 P0 build-lock 固定，
不编造这次尚未验证的构建版本。
rust-nostr 的历史研究来源为 `v0.45.0` /
`9ad7b273e7f4c460d07feea0077b3a4491dcbc6a`；该 crate 已 yanked。
当前实际构建固定 nostr-sdk 0.45.7 / nostr 0.45.8 和 Cargo.lock，
见[实施记录](../implementation/nip17-p0.zh-CN.md)。
Linux P0 使用 C JSON ABI + Dart Isolate FFI，不是完整的 typed mobile bridge；
自有 binding 不等于现成 Flutter 插件，P0 仍须验证双平台构建。

### MDK 集成门槛

MDK runtime 已提供 account、crypto、relay、队列、投影与附件能力；
宿主不另外开启一个 worker 重发同一 MLS 消息。
原生 constructor、secret-store、storage root 必须按固定版本文档配置。
默认 device groups 存在不等于所有外部客户端均支持多设备。

Swift/Kotlin binding 与 native library 同版本，扩展/后台 worker 也需一致。
不同 runtime 不能同时独占同一个 root。升级 0.19.0 的 schema/rollback
规则由 MDK 管理；我们的迁移不修改其表。

NIP-42 保护的 DM relay 不会无条件向第三方 watcher 提供消息。
优先在我们可控制的 relay 提供用户同意的 push hook；其他 relay 只承诺
前台同步/系统允许的后台任务。绝不把用户 nsec 交给通知服务器代做 AUTH。

P0 未通过前保留旧原型，不写一个“临时 MLS 加密群”绕过引擎。
MDK WASM compile check 不证明完整浏览器 runtime 可用；移动端先行。

## ADR-003：在线与附近分 plane

```mermaid
flowchart TD
    UI[Flutter 自有 UI]
    APP[领域/身份/策略]
    DM[NostrDmAdapter]
    MLS[MarmotAdapter]
    MESH[RelayMeshAdapter]
    COMPAT[可选 BitChatAdapter]
    NOSTR[原生 NIP-17 engine / 过渡 0xchat]
    MDK[MDK runtime]
    BLE[Swift/Kotlin GATT + Noise]
    RELAY[自选多个 Nostr relays]
    BLOB[可替换 Blossom 密文服务器]
    CALL[可选 call API + SFU/TURN]
    UI --> APP
    APP --> DM --> NOSTR --> RELAY
    APP --> MLS --> MDK --> RELAY
    APP --> MESH --> BLE
    APP --> COMPAT --> BLE
    NOSTR --> BLOB
    MDK --> BLOB
    APP -.明确授权的通话.-> CALL
```

plane：`nostr`、`marmot`、`relaymesh`、`bitchat`。
Nostr 是共同身份/在线传输，不代表四种会话使用相同密码或消息格式。
禁止跨 plane 自动重试/广播。绑定 npub 与附近指纹仅本地保存，
需要双向认证与同意，不自动建立公开身份目录。

RelayMesh 使用自己的 UUID/wire。BitChat 兼容严格固定其版本，
不借用 UUID 后扩展字段再声称互通。

## ADR-004：数据/队列所有权

MDK 独占 MLS 状态、commit 收敛、设备组、relay queue 和自身数据库。
NIP-17 自有 engine 独占该 plane 的 durable outbox；过渡期间由 adapter
记录 upstream 操作，不能同时开启新 worker。
附近 outbox 独立；每 plane 永远只有一个执行 owner。

projection 内容字段使用随机数据密钥、版本化 AEAD、唯一 nonce，
AAD 绑定 account/table/row/schema。长期 Nostr 私钥不是数据库密码。
身份/路由/时间等元数据仍可能可见；采用文件保护、备份排除和日志最小化。
长期 Nostr key/signer 由原生身份提供者统一管理；NIP-17/MDK 使用授权的
host handle/secret-store 接口。共享身份不意味着共享 MLS/Noise state。

第一版搜索限定在本机解密历史，不创建明文 FTS 文件。
密钥/恢复交互隔离在安全宿主，不给普通 widget 或诊断脚本导出 nsec。

## ADR-005：通话为自有扩展，不能冒充通用 Nostr 标准

采用 LiveKit 的媒体实现，不等于获得信令、邀请、成员权限或 E2EE。
用端到端加密聊天传递短期 invite 和媒体 key；服务只得到显式允许的
参与者公钥/room metadata、join-capability digest 和短期 SFU 令牌。
邀请 capability 与媒体 key 是两种不同秘密。

兼容的 RelayChat peer 才开启原生呼叫；其他客户端收到普通私密邀请链接。
扩展 wire、key epoch 和 LiveKit 媒体 E2EE 能力必须在 P0/R3 固定 fixture。
未知能力禁止自动降级。移除成员必须 kick、撤销 join、轮换 capability/
媒体 key，并停止向其发送新 key；服务器 epoch 数字不是 E2EE 证明。

CallKit/Android Telecom、锁屏来电、后台 push 与音频路由独立验收。
不复用 MatrixRTC 作为隐藏主协议，不复制 Mosavi `/calls` 实现。

## ADR-006：自有产品与许可

保留自有 MIT 领域包和现有上游 LICENSE。
MDK MIT、Snow Apache-2.0、BitChat iOS Unlicense 分别核对依赖；
0xchat 依赖的 LGPL 与 BitChat Android GPL/README 冲突仍是发布门槛。
adapter/FFI 不自动消除 copyleft。每阶段固定第三方清单与发布方式。

## 迁移 0xchat 的顺序

保留 npub/64-hex；扩充 AccountRef/ConversationRef 的 plane/crypto-suite。
先隔离账号、relay、消息、附件、群、call 接口，再逐项替换 upstream。
旧历史标注 source/crypto-suite，只读导入；NIP-04 不隐形转换为 NIP-17。
旧自定义群不能导入 MLS epoch。明确新建 MLS 群/邀请成员，不批量上传历史。
清除钱包/社交/上游服务配置是后续代码任务，不在本设计提交中假装完成。
