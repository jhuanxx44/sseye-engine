# SSEye Engine 安全模型

> 审计范围：provider-specific reverse proxy、OpenAI Responses、Anthropic Messages、versioned IPC 和有界内存 pipeline。

## 数据路径

```text
调用进程
  -> loopback mitmdump reverse proxy（未脱敏 wire data）
  -> Python addon 捕获副本 + pre-IPC redaction
  -> 0600 Unix socket + 一次性 nonce + 1 MiB framing
  -> Swift IPC + CapturePipeline
  -> bounded in-memory repository
```

代理返回给 client 的 payload 与观察副本分离；redaction、解压和诊断不得回写观察路径。当前 Engine 不安装 CA、不修改系统代理/shell profile/SDK 配置，不包含 telemetry、capture database 或 pinning bypass。

## 已实现控制

| 控制 | 实现与证据 |
|---|---|
| provider allowlist | 精确 host/endpoint 识别；见 [allowlist.py](../sidecar/allowlist.py) 与 [test_security.py](../sidecar/tests/test_security.py) |
| pre-IPC 脱敏 | header/query/nested JSON/error 在 emit 前处理；见 [redaction.py](../sidecar/redaction.py) 与 [test_addon.py](../sidecar/tests/test_addon.py) |
| IPC 本地边界 | socket `0600`、父目录 `0700`、nonce handshake、单帧 1 MiB；见 [ipc.py](../sidecar/ipc.py)、[IPCMessage.swift](../Sources/SSEyeSidecar/IPCMessage.swift) 与对应测试 |
| 背压 | 默认 512 条非阻塞队列，淘汰最旧 observation 并报告 drop；不阻塞上游 |
| 内存上限 | 最多 100 calls；每 call 的 chunk/event/warning/payload 均有界；见 [InMemoryCallRepository.swift](../Sources/SSEyeCore/Domain/InMemoryCallRepository.swift) |
| gzip 隔离 | 只对捕获副本有界 streaming 解压；损坏/不支持编码产生 observation error，不伪造 SSE |
| secret corpus | 六类合成 credential 穿过 sidecar、IPC、pipeline/domain 后无明文；见 [SecretCorpusTests.swift](../Tests/SSEyeCapturePipelineTests/SecretCorpusTests.swift) |
| 供应链 | mitmproxy artifact 必须匹配 [artifacts.json](../scripts/artifacts.json) 固定版本/checksum；unknown checksum fail closed |

## 明确边界

- credential redaction 不是通用 DLP；prompt、response 和业务 PII 按产品用途仍可能进入内存。
- `0600 + nonce` 防止误连，不抵御已经控制当前用户账户的恶意进程。
- 当前 repository 仅为有界内存，不承诺 secure zeroization、swap 防护或持久化删除语义。
- HTTP/3、Local Capture、系统代理、CA 生命周期和 pinning 不在当前实现范围。
- 原始 capture、真实用户内容、证书/private key、crash body 和原始 benchmark 输出不得进入 Git。

安全问题不应通过包含真实 secret/capture 的公开 issue 报告。公开仓库启用前必须配置私密安全报告入口。
