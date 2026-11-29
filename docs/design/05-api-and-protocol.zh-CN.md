# API、原生接口、协议和状态机

## 1. 接口分层

| 层 | 契约 | 谁实现 |
| --- | --- | --- |
| Nostr 在线 | `api/nostr-surface.json` + 固定官方 NIPs | 原生 Nostr engine/relay |
| MLS 群/私聊 | 固定 Marmot spec + MDK 0.19.0 | MDK runtime |
| 密文附件 | Blossom BUD + NIP-17/MDK descriptor | 客户端与可替换 blob server |
| 通话 | `api/relaychat-calls.openapi.yaml` | 自有控制器/API + LiveKit/TURN |
| 辅助 API | `api/relaychat-services.openapi.yaml` | 可选 Go 服务 |
| Flutter/native | `api/native-bridge.json` | 自有 Kotlin/Swift 宿主 |
| 附近 wire | 本文 RelayMesh v1；BitChat 独立 adapter | 自有 BLE/Noise |

本次契约都是设计，不代表已经部署。标准部分引用原规范，不复制 Mosavi
154 个业务路由来重建中央聊天服务。

## 2. Nostr 与 MLS 采用范围

NIP-01 的 event ID 是规范序列化 `[0,pubkey,created_at,kind,tags,content]`
的 SHA256；BIP-340 签名和 ID 都验证，不能只调用签名检查就忽略 ID。
解析前限长度、数组数量、嵌套深度和内容大小；未知可选扩展不默认可信。

NIP-17：文字 rumor 14、文件 15、反应 7，seal 13、wrap 1059。
验证 seal pubkey == rumor pubkey、rumor ID、tag/recipient 与时间规则。
只向收件者 kind-10050 指定 relay 发布；列表缺失显示“尚未配置私信接收”，
不偷偷使用 kind-4/NIP-04。发送者也有 self-wrap。
NIP-65 relay list 不能代替 kind-10050。

时间线按已认证的内层消息时间/ID排序；同步要覆盖外层随机回拨的两天窗口。
同一逻辑消息先持久化 rumor 与各 recipient wrapper，重试不重新包裹出新 ID。
relay `OK true` 只表示服务接受，不证明对方在线/解密/已读。
kind-14 content 保持 plain text；不用私有 JSON 破坏基础客户端显示。

Marmot 当前固定规范使用 KeyPackage 30443、Welcome rumor 444、
group transport 445 和 recipient wrap 1059；旧 443 编号不是该规范依据。
这些是规范快照，MDK release 与 fixture 的匹配仍须 P0 验证。
MDK 独占 KeyPackage/Welcome/commit/application/group-state 流程，
重复/乱序/并发 commit 由引擎处理；成员投影不是授权权威。
NIP-17 与 MLS 的身份同为 Nostr 公钥，但历史密钥/群 ID/设备配对不同。

附件 descriptor、reply/反应/删除采用对应协议支持的格式。
未知 receipt/edit/typing/call capability 不启用；本地 read state 不冒充远端回执。

### Blossom 与文件安全

固定 BUD-01/06/11/12/13；优先 `PUT /<ciphertext-sha256>`，
能力发现后才允许 legacy BUD-02 `PUT /upload`。读取 GET/HEAD，删除按
BUD-12；不启用服务器 fetch/mirror，也不把密文送 `/media` 做优化。
Blossom 使用 BUD-11 **kind 24242、base64url 无 padding**；
我们的辅助/call API 使用 NIP-98 **kind 27235、base64**，不能混用。
token 限 server/action/x/expiry，签名前展示用途；不签通用长效删除授权。

NIP-17 kind-15 采用 AES-GCM、每 blob 新 32-byte key/12-byte nonce、
密文 SHA256，key/nonce/URL descriptor 只在 gift wrap 内传输。
固定规范的 optional thumb 描述有复用 key/nonce 的风险：
首版省略 thumb，不对不同 plaintext 重用 GCM nonce；fallback 只能引用同一密文。
MLS media 使用 MDK 自有格式，不能强行当 NIP-17 文件解释。

## 3. 自有辅助 API

示例域 `https://api.relaychat.example` 不是真实服务。
health/capabilities 公共；发 challenge 公共且限流；
session 建立用 NIP-98，其他私有 API 用短期 app bearer。

服务器验证 kind-27235 event ID/签名、60 秒时间窗、**精确** URL/method，
以及 exact HTTP body bytes 的 SHA256 `payload` tag。
反向代理 canonical origin 由可信配置指定，不信任任意 Host/forwarded header。
拒绝重复关键 tags、超大 Authorization header、未知算法/无效编码。
NIP-98 是 draft/optional；这里强制 body binding 是我们选定的安全策略。

challenge 绑定 Nostr pubkey、独立 app-device Ed25519 public key、
nonce digest、audience、5 分钟 expiry。请求 body 带 challenge ID，
device JWS 签署相同身份/nonce/audience/expiry；Nostr proof 认证完整 body。
只用标准库处理 Schnorr/JWS/Ed25519，不手写密码。
证明公钥控制权不等于真实身份、MDK 配对或联系人已核对。

服务不 fetch 任意身份提供商；relay watcher、Blossom 下载等网络请求
另有 URL/SSRF/redirect/私网地址与大小策略，不因去掉 OpenID 就忽略这些风险。

access 最长 15 分钟，refresh family 最长 7 天；digest 存储、一次性轮换。
相同 Idempotency-Key/body 返回同一加密缓存结果；
验证当前 proof 后查缓存，再判断 challenge 消费/refresh replay。
异 key 重放 refresh 撤销 family，同 key 不同 body 409。
偏好/device label 用 If-Match，冲突 412；cursor 绑定 principal/filter，
limit 1..100；429 带 Retry-After，401 不无限重试。
日志不保存 tokens、proof、昵称或消息。diagnostics 只接收白名单计数。

## 4. 通话/API 与安全边界

先建立私密聊天，再发送兼容邀请链接/原生控制消息。
call API 用 NIP-98 验证身份；显式 invitee allowlist + 短期 join capability
双重授权，不以“知道 call ID”或自报 MLS group ID 放行。
服务看到参与者/时间/连接元数据，UI 与隐私政策明确说明。

媒体 key 由端点生成，仅在已认证加密聊天中分发；
invite capability、SFU JWT、media key 不相同。服务从不接收 media key。
服务控制 admission/踢人/令牌 TTL，客户端控制媒体 E2EE/key epoch。
成员变更必须撤销 join、kick 移除者、轮换媒体 key/capability，
验证剩余设备成功获取新 key 后恢复私密媒体。

Nostr 没有在本设计中假定的通用呼叫规范。原生来电只对已协商 RelayChat
call capability 开启；外部客户端可显示普通私密链接，但不是原生互通证明。
邀请链接 secret 放 fragment，避免进入 URL query/referrer/server logs；
打开前显示域/受众，不能自动请求未知链接。
媒体算法/LiveKit 版本、控制消息 fixture、重连与多设备接听在 R3 固定验证。

## 5. Native bridge

所有已登录命令/事件带 account_id、session_generation、request_id；
创建/list/import 等 bootstrap 例外在 JSON 列明。
原生在异步操作前后检查 generation，防止旧账号结果进入新 UI。

会话引用含 plane、crypto_suite 与 external ID；peer 由对应 adapter 解析。
长操作支持取消/timeout/订阅；取消等待不意味着引擎已取消发布，
需要操作 token 查询最终状态。事件 sequence gap/overflow 触发 snapshot。
不导出 nsec、Noise 私钥、MLS store 或恢复秘密给任意 widget。
经过授权的备份 UX 在隔离安全界面完成。

## 6. RelayMesh v1：自有 wire 草案

独立 GATT UUID，不是 Bluetooth SIG Mesh，也不是 BitChat wire。
首版 Android/iOS central/peripheral 双角色。协议未知版本/critical flag 拒绝。

### 分片层与逻辑消息层分离

每个 GATT value：`stream_id:uint32 + index:uint16 + count:uint16 + chunk`，
8-byte fragment header，network byte order。实际 write payload 由 OS/MTU
协商决定，不假设 512。最多 512 fragments；重组上限
`min(64 KiB, 512 * negotiated_chunk_bytes)`，30 秒 timeout。
默认 ATT MTU 23 的 20-byte value 仍有 12-byte chunk，能容纳 4096-byte
文本及有界协议开销，但需要更多分片，不承诺相同吞吐。
每连接最多 32 streams；未认证握手流最多 4 个，严格限内存/速率。
完整/分片重复、index/count 不一致、溢出和 unknown stream 都有拒绝规则。

逻辑 frame：

| 字段 | 长度/规则 |
| --- | --- |
| magic/version/type/flags | `RCM1` 4 bytes + 各 uint8 |
| network_id | 16 bytes |
| sender/recipient route ID | 各 8 bytes；recipient=0 仅公开广播 |
| message_id | 16 random bytes；所有重试/副本不变 |
| created_at/expires_at | 各 uint64 milliseconds |
| session_id/sequence | 16 bytes + uint64；public/handshake 为约定零值 |
| hops_remaining | uint8，接收 0..7；0 只可本机交付，不再转发 |
| payload_length | uint32，检查实际长度/上限 |
| payload | 有界 CBOR；private 为 Noise transport ciphertext |

Discovery 不是身份认证。Noise XX 的 prologue 绑定协议/network/session；
长期 X25519 与 Ed25519/Nostr key 不复用。短 route ID 不作为认证身份。
Noise transport 使用经验证的 stateless API 与每方向显式 sequence：
同 key 不复用 nonce，乱序有限 replay window，认证成功后才推进 replay bitmap。
Snow transport 的默认 AAD 不能随意改写：不可变 logical context 放入
加密 plaintext，解密后与外层比较；可减 hop 和 fragment header 不参与身份证明。
重新握手换 transport keys/session ID，不能从数据库恢复旧 nonce 为 0。

公开 frame 用独立签名覆盖不可变 context 与完整 payload hash，
不签可减 hop/分片字段。先限长再验证/分配，广播不证明距离/送达。
private payload ACK/read 也在 Noise 内，按完整 sender fingerprint +
message ID 去重。禁止加密失败后转 public。

文字上限 4096 UTF-8 bytes；caption/CBOR 开销有界，最终仍受重组预算。
文件是后续独立 capability，不把 1 MiB 文件塞进首版 text frame。
UUID、CBOR 字段编号、signature test vectors 和 replay-window 参数在 P0
冻结 fixture；本文件不声称已经有可互通实现。

## 7. BitChat 兼容

严格遵循固定官方 packet/Noise/TTL/签名和 255-byte 私信字段。
超过限制显示字节计数；多条消息必须用户确认，不擅自扩大 TLV。
prekey courier 与静态 fallback 安全属性不同，不能统一称前向保密。
首版 RelayMesh 只承诺现场私聊和本机 outbox；courier 默认关闭、后续 opt-in。

## 8. 状态机/时序

```mermaid
stateDiagram-v2
    [*] --> queued
    queued --> sending: one plane owner
    sending --> accepted: relay OK / link acknowledgment
    sending --> uncertain: timeout without terminal proof
    sending --> failed: explicit rejection
    queued --> carried: opt-in sealed courier copy
    accepted --> delivered: authenticated remote content receipt
    carried --> delivered: authenticated remote content receipt
    uncertain --> delivered: late authenticated receipt
    delivered --> read: supported remote read receipt
    queued --> expired: TTL
    carried --> expired: TTL
    failed --> queued: explicit retry with stable ID
```

只有支持/认证 receipt 的协议才进入 delivered/read；NIP-17 不默认生成。
public 广播没有全员送达状态；late accepted 不覆盖已 read。

```mermaid
sequenceDiagram
    participant UI
    participant Engine
    participant Relay
    participant Peer
    UI->>Engine: sendText(account/generation/client_id)
    Engine->>Engine: persist rumor + peer/self wraps once
    Engine->>Relay: publish exact recipient wrapper
    Relay-->>Engine: OK(event_id, true)
    Engine-->>UI: relay accepted only
    Relay-->>Peer: authorized gift wrap
    Peer->>Peer: unwrap, verify seal/rumor, deduplicate
```

Mesh：disabled → permissionRequired → discovering → connecting →
authenticating → established → reconnecting/closed；身份变化进入 quarantine。
Call：idle → inviting/ringing → connecting → active → reconnecting → ended；
拒绝/忙线/超时可见，后台通知不越过私密媒体认证。

## 9. 通知注册与限制

`POST/DELETE /v1/devices/{device_id}/push` 仅操作自有 app device；
明确同意后保存加密 APNs/FCM token，30 天到期/轮换，撤销设备立即停止投递。
受控 relay hook 只传可见 envelope/count metadata，不把用户 nsec
交给服务器代做 NIP-42 AUTH。非兼容 relay 不承诺实时后台通知。
app bearer 的可选辅助服务故障不影响前台 Nostr/附近收发。

call allowlist 是独立资源，不是验证 MLS 成员的 oracle。客户端必须监视
canonical group membership；自己失去权限或无法确认新 epoch 时结束/暂停旧 call。
新会话排除被移除成员并使用新媒体 key；不声称能强迫恶意客户端擦除旧 key。
