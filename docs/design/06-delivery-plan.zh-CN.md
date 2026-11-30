# 最可能的实现路径、风险与验收

## 1. 顺序

**0xchat 隔离起步 → 验证 NIP-17/MDK/BLE → 自有在线聊天 →
附近离线 → 通话 → BitChat 互通/高级离线。**
最终自有实现不意味着重写密码算法或弃用开源 SDK。
Matrix 不进入当前产品，Mosavi 私有后端不作为必须兼容的目标。

## 2. P0：2–3 周技术门槛

已开始：[NIP-17 原生切片](../implementation/nip17-p0.zh-CN.md)建立了实际
WebSocket、AUTH、私密路由、self-copy、ACK/unknown、重试和跨语言验证。
这是 memory-only Linux 切片，未通过下面的全部手机/持久化/MDK/BLE 门槛。

| 验证 | 必须产出的证据 | 未通过时 |
| --- | --- | --- |
| 0xchat 实际 wire | 两端发信捕获 event kind/封装/relay route，确认 NIP-17 或标 legacy | 不宣传标准；先补 adapter capability |
| NIP-17 互通 | 独立客户端、两个 relay、self-wrap、kind-10050、AUTH、缺列表 | 不退回 NIP-04，不硬编码 Mosavi 扩展 |
| MDK Flutter 桥 | iOS/Android 密钥宿主、创建/邀请/收发、成员更改、恢复 | 暂不交付自造 MLS 群 |
| MLS 收敛 | 乱序/重放/并发 commit、离线重连、设备配对、版本混用 | 不承诺多设备/群稳定性 |
| BLE 真无网 | Android/iPhone 飞行模式开 BLE，公网禁止，双角色/Noise | 缩小平台范围，不以服务器失联代替无网 |
| 生命周期 | 账号切换、进程重启、锁屏/后台、nonce 与 queue 恢复 | 停止错误重发/密钥复用，不保证后台必达 |
| 许可/依赖 | 固定 MDK/native/0xchat依赖、BitChat Android 冲突处理 | 不合入来源不明代码 |

需要 macOS/Xcode、Android 构建环境与至少两台 iPhone/两台 Android；
模拟器不能代替 BLE RF。P0 不等于全产品完成。

## 3. R1：在线聊天与上游替换

1. 保留公钥模型，扩展 AccountRef/ConversationRef/crypto_suite，逐项隔离上游。
2. 安全创建/导入/备份身份；relay list 与 DM list、NIP-42、重连/限流。
3. NIP-17 标准 DM，Marmot 私聊/群分区；成员权限用 MDK canonical state。
4. 图片/文件/语音、Blossom 密文、回复/反应/可选删除、无法解密 UX。
5. 本机搜索、缓存、屏蔽、通知；push 需显式同意元数据策略。
6. 单一 queue owner、stable rumor/wrap IDs、崩溃恢复、跨客户端分项验收。

核心文字聊天不依赖我们的辅助服务。新 Nostr engine 可以逐步替换 0xchat，
但每项先满足相同协议/行为测试，再去掉上游实现。
不能以删掉所有 upstream import 作为完整聊天的验收代理。

## 4. R2：附近离线

1. Swift/Kotlin host：双角色、权限、实际 MTU、有界 fragment/reassembly。
2. Noise XX vectors、stateless sequence/replay、身份固定、QR、认证 capability。
3. 公开频道明确提示；私聊 fail-closed、受控多跳/去重/TTL。
4. 加密 outbox、恢复、认证 ACK、过期/uncertain/取消。
5. 三设备链路测多跳，Android↔iOS 后台发现单独记录。
6. 显式本地 npub↔Noise 指纹链接，绝不自动公开身份关联。

不自动把在线 MLS 群变成 BLE 群。Marmot 的 transport-agnostic 设计是
未来共用加密群的可行基础，不是现成 BLE adapter 或离线 admission 方案。

## 5. R3：通话/增强

LiveKit/WebRTC/TURN + 自有 NIP-98 call API 与私密邀请。
明确 server metadata、参与者 allowlist、短期 token、端点媒体 key。
验证移除成员的 kick/rekey、重连、多设备接听、CallKit/Telecom、
锁屏 push、音频路由和 E2EE capability；不以一个视频 widget 代替完整验收。
call extension 与外部 Nostr 客户端不默认原生互通。

## 6. R4：兼容和高级离线

固定 BitChat iOS/Android 版本，分别测试私信 255-byte、公告、分片、
Noise、群、prekeys/courier 与 Wi-Fi Aware。能发一个包不等于完成兼容。
可评估 MLS-over-mesh，但先解决 KeyPackage/Welcome 送达、并发 epoch、
成员失联、路由与历史恢复，不能让 relay 到达顺序决定群权限。

## 7. 最大风险

| 风险 | 处理 |
| --- | --- |
| Nostr 功能组合不等于统一聊天协议 | 分开 NIP-17/MLS/call capability，建立外部客户端 fixtures |
| 旧 MIP 与当前 Marmot 版本错配 | MDK/bindings/spec cohort 固定，升级读官方 migration |
| iOS 后台 RF/进程终止 | 首版前台可靠范围，报告真机耗电/发现率，不写必达 SLA |
| MLS 设备配对/收敛 | 原生 runtime 独占状态、故障注入与跨设备 tests |
| 消息重复/nonce 复用 | 一个 owner、stable IDs、显式 sequence/replay、重启换 session |
| relay spam/metadata | kind-10050、AUTH、配额/过滤、自选多个服务 |
| 通话授权与媒体 E2EE | 分离 token/key，明确参与者元数据，成员移除必 rekey |
| BitChat Android 许可 | 不依 README；独立实现或明确 copyleft 分发 |
| 自有产品扩大范围 | 钱包/社交/跨协议自动桥不进入 MVP |

## 8. 人力/时间

规划假设：3–5 名熟悉移动/后端工程师、四台手机、macOS/Android 构建环境。
P0 2–3 周，R1 6–8 周，R2 4–6 周，R3 6–8 周，可部分并行；
首轮较完整可用版本按 **16–24 周**规划，R4 另算。
不是交付保证；单人、SDK 桥/互通失败或严格后台要求会延长。
Nostr 相较 Matrix 的额外协议组合工作已经计入，而不是说趋势会消除成本。

## 9. 发布门槛与本次边界

固定依赖、镜像 digest、NIP/Marmot/call fixtures；测试 relay/blob 可替换。
验证 NIP-98 replay/body/URL、push 隐私、Blossom 下载/上传配额、
本地秘密/WAL/temp/log、call admission/revocation、BLE 权限。
应用包名、签名、APNs/FCM、隐私政策与原型分离。

设计阶段提供文档、OpenAPI、native DTO、SQLite/PG DDL 和线框图；
一致性/SQL/schema 检查不证明 endpoint、手机无线或真实 E2EE 已运行。
实施阶段已有独立 NIP-17 引擎与真实 WebSocket/跨语言测试，但仍无生产存储、
移动 packaging、MLS/BLE/call，不能把第一切片当完整产品验收。
静态 Mosavi 研究仍不能等同完整服务端/运行时恢复。
