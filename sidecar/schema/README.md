# SSEye IPC v1

本地 IPC 使用 Unix domain socket。socket 文件权限固定为 `0600`；每条消息是
`4-byte big-endian payload length + UTF-8 JSON object`，payload 硬上限为
1 MiB。接收端必须忽略未知字段，并对未知 `type` 记录 warning。

Host 连接后首先发送一次性握手：

```json
{"schema_version":1,"type":"hello","nonce":"per-launch-random-value"}
```

sidecar 校验成功后返回 `ready`，回显本次 `nonce`，并包含 `addon_version`、
`mitmproxy_version`、`mode` 和 `listen_address`。nonce 只允许成功使用一次。

启动环境契约：

- `SSEYE_IPC_SOCKET`：必填，绝对 socket path。
- `SSEYE_IPC_NONCE`：必填，每次启动重新生成。
- `SSEYE_CAPTURE_MODE`：建议显式设为 `reverse`。
- `SSEYE_LISTEN_ADDRESS`：建议设为实际 `host:port`。
- `SSEYE_MITMPROXY_VERSION`：可选；固定发布构建设为 `12.2.3`。

upstream 只有一个权威来源：mitmdump 的
`--mode reverse:<upstream>` 参数，不通过环境变量重复配置。

发送队列有界且 addon 只使用非阻塞入队。队列满时淘汰最旧观测消息，当前消息
立即携带 `dropped_since_last` 和 `dropped_total`；同一 flow 的 sequence 缺口
也是丢失证据。保留最新消息可确保最终 `flow_end` 仍能报告此前淘汰。payload 超出 capture 上限时只截断 IPC 副本并设置
`truncated=true`，绝不修改转发给 client 的 bytes。

`Content-Encoding: gzip` 的响应只在 observation 副本中逐 flow 流式解压；stream
callback 返回原始 wire bytes。解压失败或其他 encoding 发送一次
`observation_error(category=content_encoding)`，不把压缩 bytes 伪装成 SSE event；
Host 将其显示为 SSE observation warning，flow 的 HTTP 转发仍独立完成。当前不支持
`br` observation。
