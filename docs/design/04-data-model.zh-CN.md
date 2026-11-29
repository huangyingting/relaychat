# 数据模型、存储、同步和保留

## 1. 三种存储域

| 域 | 所有者 | 禁止事项 |
| --- | --- | --- |
| MDK MLS store | MDK runtime | 不直接修改内部表、不复制密码状态到 Flutter |
| 自有 client projection/mesh store | 本地原生宿主/应用层 | 不跨账号写入、不把明文 body/name 放到磁盘索引 |
| 辅助 service store | 自有 API | 不存聊天明文、nsec、mesh/MLS 私钥 |

Relay/blob/通话数据库是独立服务域，本辅助 DDL 不定义它们。
每个 account-device 的 MDK store 路径唯一，projection 以 account_id 隔离；
退出/锁屏使 native session generation 失效。

## 2. 实体关系

```mermaid
erDiagram
    accounts ||--o{ devices : owns
    accounts ||--o{ conversations : projects
    accounts ||--o{ peers : remembers
    conversations ||--o{ participants : contains
    conversations ||--o{ messages : contains
    conversations ||--o{ outbox : queues
    messages ||--o{ attachments : references
    messages ||--o{ receipts : receives
    outbox ||--o{ transport_attempts : records
    peers ||--o{ identity_bindings : links
    accounts ||--o{ mesh_seen : deduplicates
    accounts ||--o{ mesh_couriers : carries
```

执行定义以 `schema/client.sql` 为准。关键字段：

| 实体 | 字段与约束 |
| --- | --- |
| accounts | 本地 UUID；kind=nostr/local；nostr 必须有规范 64-hex pubkey，不绑定 relay |
| devices | account + 本地 device UUID；MDK device reference 可空；安全存储只有 key reference |
| conversations | account、plane、外部 ID、crypto_suite、privacy、encrypted title；唯一映射 |
| peers | account、plane、外部身份、fingerprint、信任级别、加密昵称 |
| participants | 成员投影；MLS 权限最终权威是引擎的 canonical state |
| messages | 本地 UUID、稳定 provider ID、sender、body_cipher、kind、时间、状态 |
| attachments | 加密 descriptor、encrypted cache path、大小/摘要；不存明文 file key |
| receipts | message + peer + receipt_type；认证来源单独保存 |
| outbox | 操作 UUID、client_id、plane、payload_cipher、owner、expiry、state |
| transport_attempts | 尝试 ID、radio/server acknowledgement、错误和时间 |
| identity_bindings | 本地、明确同意的身份链接；proof/有效期；自报 npub 不等于 verified |
| mesh_seen | plane + sender fingerprint + message ID；有过期/配额 |
| mesh_couriers | 仅 opaque sealed bytes、预算、expiry；可关闭 |
| settings | 非秘密设置 version，敏感偏好也加密 |

自有 DDL 的复合外键把 account_id 纳入消息、会话、peer 引用，
避免应用误把 A 账号的消息/回执挂到 B 账号。
删除账号级数据用受限 cascade；删除设备不顺带删除全账号历史。

## 3. 外部 ID 与幂等

Nostr rumor ID、outer wrap ID、MLS group/message ID、routing ID、device ID
各有作用，不能当作一个字段。client_id 在首次发送前持久化，重试不换 ID。

MLS 执行队列由 MDK 单独拥有；projection 中 `owner=mdk` 的操作
不能同时由应用 retry worker 再发送。NIP-17 owner 为 nostr，附近为 mesh。
引擎入队与 projection 的两库写入不是原子事务：
native adapter 必须提供恢复/重建映射；不确定结果显示 uncertain，
不能遇到崩溃就以新 event ID 自动重发。NIP-17 首次生成 rumor 和每位
收件人的 self/peer wrap 后持久化 bundle，向多个 relay 重发同一 envelope。
接收按认证后的 rumor ID 去重，不按随机时间的 outer wrap 排列聊天。
MDK 使用其本地 send token/操作恢复 API；opaque handle 不能随意序列化。

Mesh 去重键包含 plane、完整发送者指纹和 message ID；
短 8-byte peer ID 不能单独承担强唯一性或账号认证。
同一逻辑消息的分片、重试和 courier 副本保留同一个 message ID。

## 4. 加密与密钥引用

`*_cipher` 是不透明 BLOB：在运行时采用版本化 AEAD envelope。
密钥位于原生安全存储，AAD 至少绑定 account_id、表名、row ID 和 schema。
数据库只保存 key_ref，不保存私钥、恢复码或全局硬编码盐。

文件 descriptor 包括加密 key reference/nonce/摘要等，只在端点解密；
服务器仅持有 ciphertext 与必要大小/MIME 元数据。
NIP-17 附件使用其 kind-15 descriptor，MLS 附件使用固定 MDK 格式；
Blossom 只存密文 blob，不把 Mosavi 分块格式冒充标准。

索引只能使用必要的外部 ID/时间/状态或账号独立的 opaque 标识。
字段级加密仍暴露部分关系和大小；不承诺防止所有磁盘元数据分析。
SQLite journal/WAL、临时文件、截图、clipboard、crash dump 分别纳入策略。

## 5. 保留与清理基线

| 对象 | 初始策略 |
| --- | --- |
| 在线历史 | 用户控制；relay/blob 保留受各服务策略约束 |
| Mesh outbox | 24h TTL，最多 100 条/peer；过期可见，不静默丢弃 |
| RelayMesh 去重 | 24h 与消息有效期匹配；active window 配额 |
| 公共附近历史 | 默认本机最多 6h/1000 条，可不保存 |
| courier | 默认关闭；启用后 24h、文本、有限副本和配额 |
| 文件缓存 | 例如 256 MiB 默认配额；用户清理；下载前大小校验 |
| 诊断 | 默认本机；上传仅明确同意的计数/错误枚举 |
| 服务 challenge | 5 分钟、一次性消费 |
| 服务 access/refresh | access 15 分钟；refresh 最长 7 天、轮换与撤销 |

以上是我们选择的起始限制，不是从 BitChat/MDK 必须继承的全部默认值。
清除本机不会抹除其他设备、relay、blob 或 courier 已有副本。
“紧急清除”要区分钥匙销毁、文件 unlink、操作系统备份及物理介质恢复风险。

## 6. 迁移与恢复

按 `schema_migrations` 顺序迁移，修改前备份加密 store 的可恢复副本，
失败回滚事务。数据库结构版本与 AEAD envelope 版本分别管理。
账号种类/plane 不能靠迁移改名实现协议转换。

旧 0xchat 数据通过只读 adapter 导出并保留 crypto_suite/source；
不重发旧历史、不把自定义群改名为 MLS 群。
恢复 nsec 不自动恢复 MLS epoch、设备组或 mesh identity；
分别配对/恢复，避免克隆数据库造成并发设备 fork。

停用 app/MLS 设备不能令已泄露的 nsec 失效。若身份私钥泄露，
需要建立新身份、通知并重新核对联系人；不能声称远程撤销所有持钥副本。

## 7. 辅助服务数据

`schema/services.sql` 只定义 auth challenge、用户引用、app device、
hashed session token、偏好、脱敏诊断与加密 push token。
NIP-98 proof 实时验证；不记录 Authorization/JWS/body。
service_users 以 Nostr 公钥引用身份，app device 使用独立 Ed25519 key。
证明公钥控制权不等于证明现实身份或某个 MDK 设备已成功配对。

服务器时间控制 challenge/session expiry，不能信任客户端提供的有效期。
refresh 使用一次性轮换，旧 token 重放撤销整个 session family。
family 独立保存初始 expiry；后续 refresh 必须小于该 deadline，不能滚动延长。
幂等键按 user/device/operation 分域，结果与请求摘要一起保留有限时间。

`schema/calls.sql` 为独立 call service：call_sessions、allowlist、
participants、加密幂等缓存与 NIP-98 replay IDs。
owner/参与者是公钥，call admission 不依赖辅助 service_users。
最多 32 active devices、当前成员撤销、key epoch 严格递增、family expiry
不延长等动态规则由 service 事务执行，DDL 不能独自证明这些行为。
allowlist 要包含 owner；revoked 行不允许 join，历史行不等于当前权限。
SFU/JWT 失效不会自动断开已有媒体连接，必须实际 kick。
