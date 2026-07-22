# SSEye Engine 开发说明

## 环境

- macOS 14+
- Swift 6 / SwiftPM
- Python 3
- 可选：固定版本 mitmproxy 12.2.3，用于真实 transport/E2E gate

仓库不在运行时下载 release executable。下载的 mitmproxy artifact、`.app` 和本地测试结果必须放在 gitignored `local/` 或临时目录。

## 快速验证

```sh
swift test
PYTHONDONTWRITEBYTECODE=1 PYTHONWARNINGS=error::ResourceWarning \
  python3 -m unittest discover -s sidecar/tests -t .
python3 scripts/scan-secrets.py
```

统一 gate：

```sh
scripts/test-all.sh
```

启用真实 mitmdump：

```sh
scripts/verify-artifacts.sh /absolute/path/to/mitmproxy-12.2.3-macos-arm64.tar.gz
SSEYE_REAL_MITMDUMP=/absolute/path/to/mitmdump scripts/test-all.sh
```

启用完整耗时 gate：

```sh
SSEYE_FULL_DURATION_GATES=1 \
SSEYE_REAL_MITMDUMP=/absolute/path/to/mitmdump \
scripts/test-all.sh
```

## 变更规则

- parser/provider adapter 变更先增加合成 fixture 或失败测试。
- 任意网络 chunk 切分必须保持 SSE 解析结果一致。
- 所有 body/header/error 在 IPC 前经过同一 redaction pipeline。
- 公开 API、IPC schema 与 fixture 变更不得依赖 App 仓库。
- commit 前运行 secret scan，并检查暂存区不存在绝对用户路径、cache、原始结果或构建产物。
