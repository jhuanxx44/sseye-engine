# 真实 sidecar 长流 benchmark

默认以两个并发 client 对同一 stdlib synthetic upstream 发起 direct/proxied
请求；每约 100 ms 发送一个 SSE chunk，持续 600 秒。proxied 路径必须使用固定
版本的真实 mitmdump 12.2.3 reverse mode。

```sh
python3 scripts/longstream-benchmark/run.py \
  --mitmdump "$PWD/local/artifacts/mitmproxy.app/Contents/MacOS/mitmdump" \
  --output /tmp/sseye-longstream-600s.json
```

快速真实自测：

```sh
python3 scripts/longstream-benchmark/run.py \
  --mitmdump "$PWD/local/artifacts/mitmproxy.app/Contents/MacOS/mitmdump" \
  --duration-seconds 2 --chunk-interval-ms 100 \
  --resource-sample-interval-seconds 0.2 \
  --output /tmp/sseye-longstream-self-test.json
```

JSON 保留 direct/proxy 客户端每次 `read1` 到达时间、IPC chunk 的 sidecar emit
和 harness receive 时间、ITL 汇总、headers→首 chunk IPC 延迟、sidecar RSS
时间序列、`ps utime/stime` integrated CPU、queue drop、sequence gap、三路 payload
相等性与退出清理状态。该工具不测 SwiftUI/MainActor，因此不能单独证明 UI 响应性。

原始 JSON 应写入本地 gitignored `results/` 或外部受控存储，不提交为仓库文件；它可包含开发机路径、进程信息和运行环境。公开文档只应引用经路径/用户标识扫描后的脱敏汇总。
