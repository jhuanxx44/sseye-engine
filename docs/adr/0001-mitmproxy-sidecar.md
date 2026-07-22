# ADR 0001：mitmproxy sidecar、IPC 与分发边界

- 状态：已接受（技术 MVP）；分发方案仍受 Spike 0A gate 约束
- 日期：2026-07-22
- 决策范围：技术 MVP 的网络内核、进程边界、IPC framing 与 macOS artifact

## 背景

SSEye 需要观察 LLM HTTP(S) streaming，同时保持业务模型、存储和 UI 可独立于具体代理内核演进。mitmproxy 已提供 HTTP 协议栈、reverse proxy 和公开的 addon hooks；但没有找到其内部 Python embedding 对象（例如 `DumpMaster`）具有稳定兼容性承诺的证据。macOS 官方独立包还包含 Python runtime、native framework、签名组件与许可证文件，不能把它当成一个可随意拆出的单文件工具。

技术 MVP 首先验证 provider-specific base URL/reverse proxy，不修改系统代理，不安装或信任 CA，也不启用 Local Capture、transparent、WireGuard 或 certificate-pinning bypass。

## 决策

### 受管 CLI subprocess

固定使用 mitmproxy/mitmdump **12.2.3**。Swift host 以受管 subprocess 启动官方包内的 `mitmdump`，只使用公开 CLI 和 documented addon hooks。thin Python addon 负责 allowlist、最早期 secret stripping、原始 chunk 的单调时钟时间戳与自有 IPC；provider 解析和诊断留在 SSEyeCore。

host 不 import 或持有 mitmproxy Python 对象。sidecar crash、升级或未来替换网络内核时，自有 domain contract 不随之变化。升级固定版本前必须更新 artifact manifest，并通过 contract、透明性和生命周期测试。

### Unix domain socket + length-prefixed JSON

IPC v1 使用仅当前用户可访问的 Unix domain socket。每帧为 4-byte unsigned big-endian payload length，随后是该长度的 UTF-8 JSON。选择理由：

- JSON 便于 Swift/Python 两端检查和保留未知字段；
- 长度前缀不会把换行或 chunk 内容误当成消息边界；
- 读取 payload 前即可拒绝超过 1 MiB 的帧；
- framing 与 provider/SSE 语义分离，未来可以版本化替换编码。

每条消息必须含 `schema_version`；同一 flow 的 `sequence` 单调递增，缺口可观测。handshake 使用 host 生成的一次性 nonce，并返回 mitmproxy、addon、schema version、mode 与 listen address。未知字段忽略，未知 message type 记录 warning。发送队列有界；拥塞时记录 dropped/gap，不能阻塞上游转发。

T1 实测若证明 length-prefixed 实现复杂度或故障率不可接受，允许退回 NDJSON，但必须保持 1 MiB 单消息上限、禁止未转义换行破坏 framing，并以新 ADR 修订本决定。

## 备选路线

1. **Python embedding API**：进程更少，但 Swift host 会依赖未承诺稳定的内部生命周期和 Python ABI；拒绝用于 MVP。
2. **NDJSON IPC**：调试直观，但 framing 更容易和 payload 换行混淆；保留为有上限的回退方案。
3. **原样嵌套官方 `mitmproxy.app`**：供应链出处清晰、最快验证，但体积大，嵌套签名/notarization 尚未证实；作为 0A 首选实验。
4. **自建单用途 sidecar（例如固定依赖的 PyInstaller 构建）**：可能减小产品表面积，但增加可复现构建、native dependency、许可证和签名责任；仅在官方 app 嵌套 gate 失败后比较。
5. **开发期要求 Homebrew/用户 Python**：不能成为发布方案；只可作为签名资源不足时的暂时开发入口，并明确延期分发。
6. **自研代理内核或提前使用 Network Extension**：范围、权限和协议风险过高，不进入技术 MVP。

## Pass/fail gates

### Spike 0A：sidecar 分发

通过必须同时满足：

- arm64（后续发布前也包括 x86_64）artifact URL、版本和 SHA-256 均固定且脚本验证；未知 checksum 一律失败；
- host 可启动嵌套 sidecar，完成 readiness 和限时 shutdown；连续 10 次启动/停止无 orphan process/socket；
- archive → nested code verification → notarize → staple → DMG 可脚本复现，并在干净用户或另一台 Mac 上通过 Gatekeeper；
- 记录 app/DMG 体积、冷启动、RSS 和卸载残留；release 不在运行时下载 executable。

任一签名、Gatekeeper 或可重复供应链要求无法满足即为 0A fail，不能宣布可分发。失败后必须实际比较“原样嵌套官方 app”“自建单用途 sidecar”“仅开发环境、延期发布”三条路线，并修订 ADR。

### Phase T1：sidecar 与 IPC

通过必须同时满足：

- handshake 返回并校验 nonce、mitmproxy/addon/schema version、mode 和 listen address，不以固定 sleep 代替 readiness；
- 端口冲突、IPC 断线及 sidecar crash 有分阶段、可行动错误，host 保持运行；
- 连续 10 次启动/停止无 orphan；
- 合成 Authorization、Bearer、`x-api-key`、cookie 和 signed query 在 IPC 前已脱敏；
- socket 权限、1 MiB 帧上限、有界队列及 sequence gap/dropped 标记有自动测试。

任一 secret 穿过 IPC、上游因背压被阻塞、消息上限可绕过或生命周期不稳定，即为 T1 fail；先修正协议/sidecar，不进入 parser 和 UI 扩展。

## 安全与分发边界

- 只解析明确 allowlist 中的 OpenAI Responses 和 Anthropic Messages endpoint；其他流量 passthrough 或拒绝解析。
- secret 必须在 stdout/stderr、IPC、日志和 UI 之前走同一 redaction pipeline；技术 MVP 使用有界内存，不持久化 raw capture。
- socket 位于当前用户私有目录，创建后验证权限；nonce 只认证本次本地握手，不将 IPC 描述成跨用户安全通道。
- 不自动安装 CA、不修改系统代理、shell profile、SDK 配置或 `/etc/hosts`；CA 生命周期和正向代理不属于本 ADR 的技术 MVP 范围。
- 不提交或复用证书、private key、capture、artifact 和本地配置。artifact 只能由显式构建步骤下载到 gitignored 目录，且使用前必须通过 manifest SHA-256。
- 官方签名不替代 SSEye 的 release 验证。嵌套包的签名保留/重签、hardened runtime、notarization 和许可证 notices 均由 0A 实测决定。

## 后果

优点是网络内核可替换、crash 隔离、跨语言契约可测试，且供应链失败会在构建阶段显式暴露。代价是多进程生命周期、framing、背压和嵌套签名都需要专项测试，官方完整 app 也可能显著增加包体。

## 依据

- [mitmproxy Proxy Modes](https://docs.mitmproxy.org/stable/concepts/modes/)
- [mitmproxy Event Hooks](https://docs.mitmproxy.org/stable/api/events.html)
- [mitmproxy Addon Examples](https://docs.mitmproxy.org/stable/addons/examples/)
- [mitmproxy Installation](https://docs.mitmproxy.org/stable/overview/installation/)
- [mitmproxy LICENSE](https://github.com/mitmproxy/mitmproxy/blob/main/LICENSE)
- 仓库内 `findings.md` 的 2026-07-22 artifact、streaming 与签名调研记录
