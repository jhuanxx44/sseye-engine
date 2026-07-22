# SSEye Engine

SSEye Engine 是 SSEye 的可审计协议与 capture 核心，负责把经过最早期脱敏的 LLM HTTP streaming 流量转换为 provider-neutral domain events。

当前包含三个 Swift products：

- `SSEyeCore`：WHATWG SSE parser、OpenAI Responses/Anthropic Messages adapters、domain model 与有界内存 repository。
- `SSEyeSidecar`：versioned IPC codec、Unix socket client 与 mitmdump subprocess lifecycle。
- `SSEyeCapturePipeline`：IPC → SSE → provider adapter → domain repository 的无 UI 数据路径。

Python `sidecar/` 包含 allowlist、pre-IPC redaction、framing/backpressure 和 thin mitmproxy addon。完整 macOS App、SwiftUI、高级诊断、diff/replay、存储和分发不属于本仓库。

> 许可证状态：本仓库正在按候选开源边界整理。在项目所有者加入正式 `LICENSE` 前，不应将当前源码解释为已经获得开源授权。

## 开发

要求 macOS 14+、Swift 6 和 Python 3。基础验证不需要真实 API key：

```sh
swift test
PYTHONDONTWRITEBYTECODE=1 PYTHONWARNINGS=error::ResourceWarning \
  python3 -m unittest discover -s sidecar/tests -t .
python3 scripts/scan-secrets.py
```

完整本地 gate：

```sh
scripts/test-all.sh
```

若要运行真实 mitmdump transport gate，先把 artifact 放入 gitignored `local/`，通过固定 checksum 校验，然后显式提供路径：

```sh
scripts/verify-artifacts.sh /absolute/path/to/mitmproxy-12.2.3-macos-arm64.tar.gz
SSEYE_REAL_MITMDUMP=/absolute/path/to/mitmdump scripts/test-all.sh
```

所有 fixtures 必须为合成或已脱敏数据。不得提交 API key、cookie、signed URL、真实 capture、证书/private key、数据库、构建产物或原始 benchmark 输出。

## 当前边界

- 支持：OpenAI Responses、Anthropic Messages、HTTP/1.1、TLS MITM/H2 的已记录合成测试路径。
- 未承诺：OpenAI Chat Completions、Gemini、HTTP/3、系统代理、CA 生命周期、Local Capture、certificate pinning bypass。
- 观察路径不修改业务 payload；gzip 只对捕获副本有界解压。
- 未知 provider event 保留为 redacted unknown，不使整条 call 失败。

详见 [安全模型](docs/security.md)、[兼容性矩阵](docs/compatibility.md)、[开发说明](docs/development.md) 和 [IPC schema](sidecar/schema/README.md)。
