# SSEye Engine 兼容性矩阵

> 日期：2026-07-22。只有自动 fixture、合成 E2E 或真实 smoke 支持的项目才标为通过。

## 协议与 provider

| 能力 | 状态 | 证据范围 |
|---|---|---|
| WHATWG SSE 增量解析 | 通过 | BOM、UTF-8 跨 chunk、CRLF/LF/CR、comment、event/data/id/retry、多行、EOF pending、大小上限、任意 byte split |
| OpenAI Responses streaming | 通过 | request、text/function typed events、usage、failed/unknown、合成 contract fixtures |
| Anthropic Messages streaming | 通过 | system/messages/tools、text/tool block、`partial_json`、usage/cache revision、error/unknown fixtures |
| OpenAI Chat Completions | 未实现 | 无 contract fixture/adapter |
| Gemini | 未实现 | 无 contract fixture/adapter |

## Transport

| 路径 | 状态 | 限制 |
|---|---|---|
| loopback reverse HTTP/1.1 | 通过 | direct/proxied request/response payload equality 与 IPC observation |
| TLS MITM HTTP/1.1 | 通过 | 合成证书与 loopback upstream；不修改系统 trust |
| HTTP/2 | 通过 | 两段 ALPN `h2` 合成矩阵 |
| gzip observation | 通过 | client wire bytes 不变，捕获副本解压；invalid/unsupported 可见 |
| cancel/clean EOF/pending EOF/sidecar crash | 通过 | cancelled/unknown/truncated/IPC disconnect 分类，不伪造完成 |
| HTTP/3 | 未验证 | 不作支持声明 |
| Local Capture/系统代理/CA onboarding | 未实现 | 不属于 Engine 当前 gate |

## 已记录测量

- 30 对本地 HTTP/1.1 benchmark：代理 TTFT delta median/p95 约 0.992/1.202 ms；30/30 payload equality，IPC drop 0。
- 600 秒本地真实 sidecar slow stream：direct/proxy/upstream/IPC payload 相等，IPC drop/gap 0；范围不包含 App UI profile。
- 当前拆分后的 Engine 测试：XCTest 7 + Swift Testing 49，通过。

原始测量输出包含本机路径或运行环境信息，不提交 Git；仓库只保留 runner、口径和脱敏汇总。详见 [测量说明](measurements/README.md)。
