# RelayChat v3：十轮全栈深度审计、补全与加固记录（10-Pass Full-Stack Audit & Hardening）

本文档记录对 **RelayChat** 全栈（`schema/`、`api/`、`native/relaychat_nostr`、`services/relaychatd`、`packages/relaychat_core`、`packages/relaychat_native`、`packages/relaychat_ui`、`apps/relaychat_native_demo` 及 `deploy/`）连续执行的 **10 轮系统性查漏补缺与修复（Pass 1 – Pass 10）**。

---

## 十轮审计发现与修复总览

### Pass 1：数据模型、SQLite 持久化与 FFI 协议完备性
- **发现问题**：
  1. C-ABI `MAX_REQUEST_BYTES` 硬编码 `64 KiB` 导致超过 ~1.3 秒的 16kHz PCM 语音及携带 MLS 状态的便携备份被拒绝；
  2. SQLite 与 NIP-17 `kind 15` 附件元数据在重载/转发时丢失语音时长 `duration_ms` 与 32 柱 RMS 波形 `waveform`；
  3. 缺少会话归档（`archived`）、彻底删除会话（含密文/解密缓存清理）及本地 MLS 配对设备吊销接口；
  4. 跨平面（Nostr / Marmot / RelayMesh / BitChat）黑名单双向拦截存在遗漏。
- **修复内容**：
  - 将媒体/语音/备份/音频帧 FFI 通道放宽至 `4 MiB`，控制指令保留 `64 KiB` 防护；
  - 全链路持久化并传输 WAV `duration_ms` 与 32 柱归一化波形；
  - 新增 `conversations_set_archived`、`conversations_delete`、`devices_revoke_local`、`maintenance_sweep` 等引擎与 FFI 命令，并补齐跨平面黑名单双向拦截。

### Pass 2：密码学、NIP-46 远程签名器（`bunker://`）与 PIN 防暴力破解
- **发现问题**：
  1. NIP-46 账户此前使用临时 `client_keys` 代替远端 `user_pubkey` 签名，无法通过远端 Bunker 完成真实 NIP-44 加解密与 NIP-59 Gift-Wrap；
  2. Argon2id PIN 锁缺少指数退避防暴力破解限流；
  3. 便携备份未完整保存 NIP-46 会话元数据。
- **修复内容**：
  - 在 `nostr_ext.rs` 实现统一的 `AccountNostrSigner` 与 `spawn_nip46_bunker_daemon`（支持 `sign_event`、`nip44_encrypt`、`nip44_decrypt`、`ping`）；
  - 在 `store.rs` 为 PIN 验证增加失败计数与指数锁定窗口，并将 NIP-46 元数据纳入加密备份。

### Pass 3：Marmot / OpenMLS 群组状态备份恢复、PCS 自更新与退群
- **发现问题**：
  1. 账户便携备份缺少 OpenMLS key store 与群组 epoch 状态，跨设备恢复后无法继续群聊；
  2. `kind 445` 外层事件若使用静态公钥会暴露群成员元数据；
  3. 缺少 RFC 9420 `self_update`（Post-Compromise Security 叶节点轮换）、主动 `leave` 及异常 pending commit 恢复。
- **修复内容**：
  - 支持 OpenMLS 状态完整导入导出；`kind 445` 外层强制使用一次性临时密钥签名；
  - 新增 `self_update_group`、`leave_group` 与自身回显/陈旧 pending commit 容错恢复。

### Pass 4：RelayMesh v1 与 BitChat v1 LZ4 压缩、分片重组及离线信使自动投递
- **发现问题**：
  1. `bitchat_wire.rs` 虽解析了 `is_compressed (0x04)` 与 `0x20` 分片类型，但尚未实现真实 LZ4 编解码与多包分片重组；
  2. BitChat 平面缺少黑名单过滤；
  3. `PeerDiscovered` 发现邻居时未自动触发离线 Store-and-Forward Courier 队列冲刷。
- **修复内容**：
  - 实现纯 Rust 有界 LZ4 压缩/解压（含防压缩炸弹上限）及 `0x20` 分片发送与超时重组；
  - 补齐 BitChat 黑名单拦截，并在发现 BLE 邻居时自动投递匹配的离线信使密文包。

### Pass 5：WebRTC / SFrame 通话信令与离线 Mesh 加密语音帧
- **发现问题**：
  1. `calls.rs` 与辅助服务设备注册强依赖本地私钥，导致 NIP-46 账户无法发起 NIP-98 通话鉴权；
  2. 收到加密来电信令后接听时未自动复用已持久化的 `invitation_capability`；
  3. 缺少无网环境下的 RelayMesh 实时加密音频帧通道。
- **修复内容**：
  - 全面切换至 `AccountNostrSigner` 生成 NIP-98 证明；`join_call` 自动读取已保存的来电能力令牌；
  - 新增 `calls_send_mesh_frame`（`RCM1` 帧类型 `0x0A`）与 `callMediaFrame` 实时事件。

### Pass 6：Blossom 多镜像故障转移、SHA-256 校验与阅后即焚文件清理
- **发现问题**：
  1. `media.rs` 仅支持单 Blossom 服务器，且不支持 NIP-46 BUD-11 签名；
  2. 发送附件未自动继承会话级阅后即焚 TTL；
  3. `sweep_expired` 删除过期数据库记录时未同步删除本地解密缓存文件。
- **修复内容**：
  - 支持逗号分隔多 Blossom 镜像自动故障转移上传/下载及严格密文 SHA-256 校验；
  - 附件自动继承会话阅后即焚 TTL，`sweep_expired` 同步安全清理磁盘解密缓存与临时文件。

### Pass 7：Go `relaychatd` 生产级加固（CORS、BUD-02 列表、防重放、限流与优雅停机）
- **发现问题**：
  1. 缺少全局 CORS / `OPTIONS` 预检与 `X-Content-Type-Options: nosniff`；
  2. 缺少 Blossom BUD-02 `GET /list/{pubkey}` 端点，且文件写入非原子；
  3. Blossom BUD-11 `DELETE` 缺少防重放表校验；无请求体的 `GET`/`DELETE` NIP-98 兼容性过严；
  4. 缺少 `http.MaxBytesReader`、按 IP 令牌桶限流与后台过期记录定时清理。
- **修复内容**：
  - 增加全局 CORS、按 IP 令牌桶限流（`429` + `Retry-After: 1`）、`http.MaxBytesReader`、原子临时文件落盘、BUD-02 `GET /list/{pubkey}`、BUD-11 删除防重放（`409 replay_detected`）、无体 NIP-98 互操作及绑定 `SIGINT/SIGTERM` 的后台 `PruneExpired` 协程。

### Pass 8：Dart 响应式核心与双 Isolate 原生桥（`relaychat_core` & `relaychat_native`）
- **发现问题**：
  1. `WorkerIsolateEngineGateway._invoke` 残留 `64 KiB` 硬编码上限，拦截了 >64 KiB 语音与备份；
  2. 缺少 Worker Isolate 异常退出监听（`addOnExitListener`）与 30 秒命令超时恢复；
  3. Rust `list_local_devices` 返回了 `revoked_at_ms` 但缺少布尔字段 `revoked` 与 `current`；
  4. 缺少历史消息游标分页、归档/删除、本地设备吊销、MLS `self_update`/`leave` 等响应式方法。
- **修复内容**：
  - 对齐 `4 MiB` 媒体/备份通道与 `64 KiB` 控制通道，补齐崩溃监听与命令超时；
  - 修复 Rust `list_local_devices` 与 Dart `PairedDeviceSummary.fromJson` 布尔映射；
  - 补全全部响应式控制器 API，并优先加载最新 `release` 动态库使 Argon2id FFI 测试在 6 秒内完成。

### Pass 9：Flutter Material 3 全界面完备性与 `360x800` 窄屏零溢出（`relaychat_ui`）
- **发现问题**：
  1. 设置页对本地 MLS 设备误调了远端 `revokeAuxiliaryDevice` 而非 `revokeLocalPairedDevice`；
  2. 聊天页缺少会话归档/取消归档、已归档筛选、会话删除、加载更早消息、Marmot `self_update`/`leave` 按钮及离线 Mesh 实时音频帧发送按钮；联系人页缺少黑名单筛选与一键解除拉黑；
  3. 窄屏手机视口（`360x800`）下多处 `Row` 存在 `RenderFlex` 横向溢出风险。
- **修复内容**：
  - 区分本地 MLS 设备吊销与辅助服务设备吊销，补齐聊天/联系人/设置全部交互入口与格式化语音时长；
  - 采用响应式 `Wrap`、横向滚动栏与紧凑徽章重构顶栏及操作区，新增 `360x800` 全四栏窄屏 Widget 集成测试并零溢出通过。

### Pass 10：API 契约同步、Docker Compose 自托管栈与全栈回归验证
- **发现问题**：
  1. `api/` 下的 JSON / OpenAPI 契约仍标记 `design-not-implemented` / `x-implemented: false`，且未收录新增 v3 命令、事件及 `/v1/healthz`、`/v1/relays/bootstrap`、`/list/{pubkey}`；
  2. 缺少开箱即用的 Docker 自托管编排（`Dockerfile` + `PostgreSQL` + Blossom 持久化卷）；
  3. `scripts/build_mobile_native.sh` 缺少 `--macos` / `--windows` 桌面构建选项，`README.md` 启动参数写为 `-addr` 而非 `-listen`。
- **修复内容**：
  - 同步更新 `api/native-bridge.json`、`api/native-types.schema.json`、`api/relaychat-services.openapi.yaml`、`api/relaychat-calls.openapi.yaml`、`api/nostr-surface.json`，通过全部 19 项 Python 设计契约测试与 `tools/validate_design.py`；
  - 新增 `deploy/Dockerfile.relaychatd` 与 `deploy/docker-compose.yml`；扩展 `scripts/build_mobile_native.sh` 并修正 `README.md`；
  - 全量通过 Go `-race`、Rust `clippy -D warnings` + 25 项测试、Dart/Flutter 静态分析与全部单测/组件测试，并产出独立 Linux Release 桌面包 `build/linux/x64/release/bundle/relaychat_native_demo`（内含 `lib/librelaychat_nostr.so`）。
