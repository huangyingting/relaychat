# NIP-17 P0：自有原生引擎实施记录

这是第一个可验证的在线文字私聊切片，不是“全部聊天能力已经完成”。
保留 0xchat 默认入口；新增 `apps/relaychat_native_demo` 独立 Linux 应用，
复用我们已有的 inbox/chat UI，不调用 0xchat 的账号、消息或数据库单例，
也不引入其 Tor、钱包或 WebRTC 原生插件。根目录原生入口只保留兼容包装。
离线 browser preview 仍不联网、不加密，与本实现不是同一运行模式。

## 代码与依赖

| 路径 | 当前职责 |
| --- | --- |
| `native/relaychat_nostr/src/session.rs` | NIP-17、路由、订阅、验证、去重、outbox 状态 |
| `native/relaychat_nostr/src/ffi.rs` | 有界 JSON 请求、原生 runtime、整数 session handle |
| `native/relaychat_nostr/include/relaychat_nostr.h` | C ABI 与内存释放契约 |
| `native/relaychat_nostr/src/bin/relaychat-nostr.rs` | 同一 API 的逐行 JSON CLI |
| `packages/relaychat_native` | 纯 Dart FFI gateway，Isolate.run 避免阻塞 UI |
| `packages/relaychat_ui/lib/native_demo.dart` | relay 配置、临时身份、结束 session、明确风险提示 |
| `packages/relaychat_ui/lib/relaychat_home.dart` | 共享自有 UI，新增 unknown 状态 |
| `apps/relaychat_native_demo` | 自有开发 application ID、独立 Flutter/Linux runner 与入口 |
| `lib/relaychat_native.dart`、`lib/relaychat/presentation/relaychat_home.dart` | bootstrap 的薄入口与兼容 export，不是独立打包目标 |

使用 MIT 的 `nostr-sdk = 0.45.7` 与 `nostr = 0.45.8`，
显式启用 NIP-44/NIP-59；提交 Cargo.lock 固定全部依赖与 checksum。
研究时参考的 v0.45.0 仍保留来源 commit，但该 crate 版本已 yanked，
新依赖解析失败，不能把它当作本次实际安装版本。原因未作推断。
不重写 BIP-340、ECDH、NIP-44 密码算法，不使用 Mosavi APK 代码或秘密。

## 当前运行流程

1. 原生生成密钥；Flutter 只获得 public key、npub 和 session handle。
2. 连接自选 discovery/inbox relay，配置 NIP-42 signer，订阅自己的 1059。
3. 向 discovery 和自己的 inbox 发布 kind 10050；至少一个 relay OK
   才算 session 创建成功。这不保证每个配置的 inbox 当前都可用。
4. 发信前仅从 discovery 查询收件人的有效签名 kind 10050。
   按时间和 event-ID tie-break 选最新事件；最新为空、过期或未来时间异常
   不使用旧列表、不用 NIP-65 或 NIP-04 顶替。
5. 创建 kind-14 unsigned rumor；添加私密 `relaychat:client_id` tag。
   同一 rumor 分别包成收件人和自己的 13/1059 envelope。
6. 私信仅发送到收件人指定的最多三个 inbox relay；self-wrap 仅发送到
   自己的 inbox，discovery 不因其 discovery 角色收到私信。
7. 校验外层 ID/签名、目标 p-tag、kind-13 seal 签名与结构、
   seal/rumor sender 相同、rumor 必须具有正确 ID、kind-14 单一 recipient、
   字节数、时间和各层 expiration。MLS/旧 kind-4 不当作文字私聊。
8. 本地以 rumor ID 去重，两个 wrap 或重新 wrapping 不变成两条消息。
   读取订阅使用最近 48 小时 overlap；这不是完整历史归档方案。

所有外部 relay 必须 `wss://`；仅直接 loopback IP 可用 `ws://` 测试。
P0 禁止 URL credentials/query/fragment，避免把 query token 自动发布到
公开的 inbox 列表；UI 明示 inbox URL 是公开信息，不应含秘密。
HTTPS 证书使用 SDK/rustls 默认信任根。
这是 E2EE envelope，不是匿名通信：relay、网络地址、10050 和 AUTH
仍有元数据，relay 也不能提供统一的 delivered/read 保证。

## 数据、状态与重试

当前 **没有实现设计包的 SQLite/SQLCipher 数据库或 Keychain/Keystore**。
身份、消息、peer index、rumor/self/peer wraps、ACK evidence 全在原生内存。
关闭/进程终止丢失密钥和历史，不能恢复该身份或解密后续来信。
没有秘密导入/导出接口；不声称已具备生产级内存擦除、备份或安全审计。

| 状态 | 当前含义 |
| --- | --- |
| `pending` | 原生已构造消息，等待本次发布结果 |
| `relay_accepted` | 至少一个实际收件人 relay 对该 peer-wrap 返回正 OK |
| `failed` | 当前收件人 relay 都返回负 OK；不是“全局证明未送达” |
| `unknown` | 没有确认；消息可能已经到达，UI 保留 draft |

self-wrap 成功不提升 peer 的状态；入站 self-copy 不伪造确认。
正 OK evidence 单调保留，之后负 OK 不撤销既有“曾接受”事实。
迟到的 OK 可以提升 unknown，包括之前尝试过的收件人 relay。
重试清除之前的负 OK，不将旧失败冒充本次尝试的结果；
network await 期间收到的正 OK 不被旧 outbox snapshot 覆盖。
self-copy 是 best-effort，不等于备份；其失败不伪造收件人失败。

原生同一 client_id 必须保持 peer/text 相同，否则 idempotency_conflict。
重试保留 rumor 和两个 wrap 的 ID/ciphertext，重新读取当前 relay list，
不重新加密同一 envelope。Dart 对相同 peer/text 的 unknown/rejected
操作保留 client_id；成功确认后移除，下一次同文发送是新消息。
用户改变 draft 后仍保留原有不确定操作，不自动重发。
关闭立即拒绝新操作并等待 in-flight send 再 shutdown；无法撤回已发出的包。

有界原型：每条文字 4096 UTF-8 bytes，packet/event 262144 bytes，
最多 128 tags，1000 条本地消息/peer，100 个 send bundle，
32 个连接 relay，C ABI 全进程最多 8 个 session。已确认 bundle 暂不回收，
因此发送 100 个不同操作后也会触及上限，**不适合长期使用**。
历史返回最多 100 条。尚未交付 spam 管理、自动 durable retry、
多设备、身份恢复、附件、反应、群、BLE、推送或通话。
expiration 当前只做入站格式/过期校验，尚未实现缓存到期删除；
因此不提供阅后即焚功能，不能用这个原型满足消失消息保留要求。

## 实际 C JSON API

这是一层 P0 的同步 C JSON ABI，不是设计包中完整的 Pigeon/typed
event-stream API。调用必须离开 UI 线程。ABI 返回 UTF-8 JSON allocation，
宿主读取后必须且只能调用 `relaychat_nostr_free` 一次，不能用 Dart allocator
释放。请求上限 65536 bytes；serde 拒绝未知字段。

| command | 请求字段 | result |
| --- | --- | --- |
| `open` | config: relays[], inbox_relays[] 可省略, timeout_seconds=1..30 | handle, public_key, npub, crypto_suite=nip17, storage=memory-only, session_generation=1 |
| `resolve_peer` | input: npub 或 64 hex | public_key |
| `identity` | handle | public_key |
| `contacts` | handle | 已观察到的 peer 公钥数组；不是 NIP-02 address book |
| `history` | handle, peer, limit=1..100 | message 数组 |
| `send_text` | handle, peer, client_id, text | event_id, delivery=relay_accepted |
| `close` | handle | 空对象；重复关闭无害 |

成功为 `{"ok":true,"result":...}`，失败为 `{"ok":false,"error":"code"}`。
code 包括 invalid_request/invalid_recipient/invalid_relay/empty_message/
payload_too_large/recipient_not_ready/relay_rejected/delivery_unknown/
crypto_failure/session_closed/idempotency_conflict/resource_limit/internal_error。
不把内部异常、解密文本或私钥放入错误响应。
handle 在进程内单调分配；关闭移出 registry，旧 handle 不指向新身份。

message 为 `{id,sender,recipient,text,created_at,delivery}`；
created_at 是 Unix 秒，id 为 **rumor ID**。
send_text 返回的 event_id 是 **发布到收件人 relay 的 1059 ID**，
与 history.id 不同，不能把 SendReceipt.eventId 当本地消息缓存主键。
暂不返回设计中的完整 AccountRef/ConversationRef，也没有 watcher API；
原生订阅持续更新内存，现有 UI 每两秒 polling。

## 已建立的验证与边界

Rust tests 使用真实 localhost TCP/WebSocket 测试 relay，而不是 mock gateway：
NIP-42 challenge/签名/relay URL 检查、按 authenticated p-tag 保护私信读取、
独立 discovery/两端 inbox、负 OK、丢 OK、迟到 OK、重试、重新 wrapping、
malformed ID/seal/sender 与资源输入边界。测试 relay 支持 Ping/Pong，
但不是生产服务器、未提供持久化或公网运营能力。

Dart gateway tests 调用真实 cdylib：不同 Isolate 共享 session registry、
双向发送、npub、同文新消息、失联 inbox 的安全重试、UTF-8 上限、
结束 session/新身份隔离。Flutter widgets 验证 unknown 不显示“已接受”。
另一个 Flutter test 通过现有 Dart Nostr library 与 Rust 两边互发，
分别验证 NIP-17/NIP-44 envelope；不是只用同一个 Rust SDK 自测。

独立应用的 Linux release bundle 已构建，包含另行编译的 Rust `.so`；
在专用 Xvfb display 下启动并确认 GTK 应用窗口存在，运行依赖无缺失。
这只是桌面启动检查；真实协议收发和跨语言互操作由上述测试覆盖，
不声称完成 GUI 自动收发验收。独立应用启动 widget test 验证不会自动联网
或创建身份；结束 session 控件位于 inbox app bar，有单独回归验证。

这些验证 **不证明 0xchat 实际 app adapter、Mosavi、bitchat、移动端、MLS、
公网部署或密码审计通过**。Linux 构建/运行方法及检查命令见仓库 README；
CI 保留旧 browser preview 并加入 native checks。

## 下一阶段的先后顺序

1. 安全身份创建/导入/备份、OS secret store、持久 encrypted projection 与
   单一 outbox owner；进程崩溃后恢复同一操作，不能复用 nonce 生成不同密文。
2. Android/iOS packaging、typed/session-generation bridge、生命周期与真机
   NIP-17 收发；保留 0xchat 作为独立迁移入口，不静默导入旧账号数据。
3. 同版本 MDK/Marmot bridge 和 MLS 群收敛；通过后再替换旧群功能。
4. 原生 Swift/Kotlin BLE/Noise，先做真无网两端，再做多跳与 BitChat 兼容。
5. 附件/Blossom、通知/屏蔽、LiveKit 通话，按设计包逐项验收。

第一阶段消除关键的“自有 UI 仍绑定旧聊天引擎”风险；
不是跳过存储/密钥门槛直接宣称完整自有 messenger。
