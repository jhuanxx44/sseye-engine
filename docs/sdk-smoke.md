# 官方 SDK 本地 smoke

本 smoke 只验证官方 SDK 通过 SSEye provider-specific reverse proxy 访问本地合成 upstream 的兼容性。它不会读取真实凭据，也不会访问 OpenAI 或 Anthropic 的真实 endpoint。

## 固定依赖与用途

记录日期：2026-07-22。版本来自当日 PyPI/npm registry 的可获取版本查询，并以精确版本写入 `requirements.txt` / `package.json`。

| 依赖 | 固定版本 | 许可证 | 用途 |
|---|---:|---|---|
| `openai` Python | 2.46.0 | Apache-2.0 | OpenAI Responses `stream=true` 客户端 |
| `anthropic` Python | 0.117.1 | MIT | Anthropic Messages `stream=true` 客户端 |
| `openai` Node | 6.48.0 | Apache-2.0 | OpenAI Responses `stream=true` 客户端 |
| `@anthropic-ai/sdk` Node | 0.112.5 | MIT | Anthropic Messages `stream=true` 客户端 |
| `undici` Node | 7.28.0 | MIT | smoke-only local DNS dispatcher；保证 Node 请求只连接 loopback |

这些依赖仅用于开发 smoke，不进入 App 或 release artifact。Python venv、npm lockfile 和 `node_modules` 都创建在 `mktemp` 目录，脚本退出时删除；不全局安装。顶层官方 SDK 已固定，传递依赖由 registry 在每次 smoke 时解析，因此该脚本不是可复现的 release dependency lock，也不能替代 SBOM/license gate。

## 运行

只有显式设置以下两个环境变量才会下载并执行：

```sh
SSEYE_SDK_SMOKE_INSTALL=1 \
SSEYE_MITMDUMP=/absolute/path/to/verified/mitmdump \
scripts/sdk-smoke/run.sh
```

`SSEYE_MITMDUMP` 必须是绝对路径，并且 executable 必须报告 mitmproxy 12.2.3。脚本不自行下载 mitmdump；应先按 `scripts/artifacts.json` 校验 artifact。

默认策略：

- 未设置 `SSEYE_SDK_SMOKE_INSTALL=1`、未提供 mitmdump、或缺少 Python/Node/npm 时，以 exit 77 明确跳过。
- 设置 `SSEYE_SDK_SMOKE_REQUIRE=1` 后，上述条件改为 fail（exit 2），适合需要此 gate 的 CI job。
- 一旦显式允许安装，registry 下载失败、版本不可安装、SDK 断言失败或 mitmdump 异常都 fail，不降级为 skip。
- 安装命令分别为 `python -m pip install --requirement requirements.txt` 和临时目录中的 `npm install --ignore-scripts --no-audit --no-fund`。

## 安全与断言

四个 case 分别启动独立的真实 mitmdump reverse 实例和 loopback synthetic upstream，凭据固定为合成值 `sk-test-redacted`。runner 断言：

- OpenAI 收到 `Checking weather.`、`response.completed` 和 20/7/27 reported tokens。
- Anthropic 收到 `Sunny`、`message_stop` 和 12/9 reported tokens。
- sidecar IPC 包含 request、response header、response chunk 和 flow end，且 provider allowlist 分类正确。
- 合成 credential 不出现在 IPC、mitmdump stdout/stderr 或 SDK stdout/stderr。
- synthetic upstream 每个 case 只收到一个预期 endpoint 请求；sidecar 和 socket 均被清理。

Python SDK 使用 loopback `base_url` 并在 request option 设置 provider Host。Node 20 的 Undici 会重写受限 `Host` header，因此 Node case 使用 provider-host base URL 和自定义 `undici` fetch dispatcher，把所有 DNS lookup 强制映射为 `127.0.0.1`；这既保留 allowlist 所需的 wire Host，也从连接层禁止触达真实 provider。该 workaround 是 smoke harness 的约束，不是 App 运行时依赖。

## 2026-07-22 实跑证据

环境：macOS arm64、Python 3.14.6、Node 20.20.0、真实 mitmdump 12.2.3 arm64 verified artifact。四个 case 全部通过：OpenAI case 各捕获 16 条 IPC / 12 个 response chunks；Anthropic case 各捕获 15 条 IPC / 11 个 response chunks；四个 case 均确认文本、完成事件、usage 和 secret absence。

限制：只覆盖 loopback HTTP/1.1 合成 fixture，不代表真实 provider、TLS、HTTP/2、重试、超时或 SDK 其他版本兼容；它不能替代 contract fixture matrix。
