# RelayChat 自有产品设计包

> **文档状态**：**设计基线与契约参考（Reference）** —— 本设计包保留 2026-11-29 立项阶段的原始协议选型、领域边界与机器校验契约定义。  
> **当前全栈实现（`v0.2.1`）**：已完成 Rust 多平面核心、Go 辅助服务、Flutter 跨端客户端与多轮安全审计，请优先查阅 [文档总览](../README.md)、[系统架构与详细设计](../architecture/system-architecture.zh-CN.md) 与 [安全模型与审计总结](../security/audit-summary.md)。

原始基线记录：2026-11-29。早期里程碑记录见 [历史实施与审计归档](../implementation/README.md) 与 [自有原生 NIP-17 P0 实施记录](../implementation/nip17-p0.zh-CN.md)。

## 已确定的产品方向

**Nostr 为在线主协议：NIP-17 私聊、Marmot/MLS 加密群聊；
原生 BLE/Noise 提供附近离线通信。Flutter 自有 UI，0xchat 快速起步，
逐步替换为自己的领域、存储和协议适配实现。**

这是根据用户明确选择的方向，不将“趋势”表述为已证实的市场份额。
公钥身份不绑定 relay/手机号；互联网通信仍需要 relay、附件和通话基础设施。
Matrix 保留为比较方案，不进入当前实现依赖。

互联网和附近会话默认分开。Marmot 在设计上可采用其他传输，但把 MLS
搬到 BLE 仍需密钥分发、历史同步和并发 commit 验证，不是免费 fallback。
BitChat 兼容也是独立能力；用了 Nostr 不代表与 Mosavi/BitChat 私信互通。

## 阅读顺序

| 文档 | 解决的问题 |
| --- | --- |
| [协议评估](01-protocol-evaluation.zh-CN.md) | Nostr 选择与 Matrix 对比；bitchat 能复用什么 |
| [产品范围](02-product-scope.zh-CN.md) | 全部目标聊天能力、在线/离线矩阵、版本范围 |
| [架构和技术栈](03-architecture-and-stack.zh-CN.md) | 已选择的实现、许可边界、模块、迁移 |
| [数据设计](04-data-model.zh-CN.md) | 实体关系、字段、索引、保护、迁移和保留 |
| [API 和协议](05-api-and-protocol.zh-CN.md) | 标准接口、自有 OpenAPI、原生桥接、状态机 |
| [UI 设计](07-ui-design.zh-CN.md) | 页面地图、流程、线框图、视觉规范、异常状态 |
| [实现路径](06-delivery-plan.zh-CN.md) | 先后顺序、关键验证、风险、验收和估算 |

机器可读契约：

- `api/relaychat-services.openapi.yaml`：**可选辅助服务**，Nostr 身份证明/偏好。
- `api/relaychat-calls.openapi.yaml`：后续通话服务的授权、成员和令牌契约。
- `api/nostr-surface.json`：NIP 采用范围、事件/relay 消息及兼容边界。
- `api/native-bridge.json`：Flutter 到原生引擎的命令、事件和类型。
- `api/native-types.schema.json`：共享 DTO JSON Schema；不是已生成的原生 binding。
- `schema/client.sql`：自有客户端投影/离线数据，不是 MDK 内部表。
- `schema/services.sql`：可选辅助服务 PostgreSQL DDL，不是 relay 内部表。
- `schema/calls.sql`：独立通话授权/参与者/防重放数据，不存媒体 key。
- `research/decentralized-offline-evaluation.json`：固定版本的研究来源与限制。

## 与之前文档的关系

`docs/mosavi-reverse-engineering.md` 仍是 Mosavi 静态事实与证据的来源。
`docs/architecture.zh-CN.md` 是早期 Nostr 方案；
本设计包补齐协议选择、API、数据、UI 和离线规划，不改写逆向事实。

当前保留 0xchat 原型，另有自有原生 NIP-17 内存模式入口。没有集成 MDK、
Bluetooth mesh、自有通话/辅助服务或本设计包的数据库；
尚未证明原有 0xchat adapter 的实际 wire 是 NIP-17。
不能根据本次契约校验结果宣称已经验证设备无线通信或 E2EE。

## 决策假设

优先级：Nostr 公钥身份/生态、完整聊天能力、附近离线能力、可靠性。
接受它比 Matrix 需要更多功能组合、互通验证和自己的通话实现。

自有领域代码保留 MIT；MDK 为 MIT。现有 0xchat 依赖和 BitChat Android
许可分别核对；不用 adapter/FFI 假装消除 copyleft 义务。

## 契约检查

```sh
python3 -m venv .venv-design
.venv-design/bin/pip install -r tools/requirements-design.txt
.venv-design/bin/python tools/validate_design.py
.venv-design/bin/python -m unittest discover -s tools/tests
```

检查 OpenAPI/JSON/DTO、文档本地链接、SQLite migration/约束、
PostgreSQL 语法与 SVG。PostgreSQL 是解析检查，不是实际数据库迁移；
也不验证密码实现、跨客户端、BLE 或 endpoint。
