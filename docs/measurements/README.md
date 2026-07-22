# SSEye Engine 测量证据

真实 sidecar 长流入口为 [longstream benchmark](../../scripts/longstream-benchmark/README.md)。runner 输出包含 payload hash、ITL、IPC drop/gap、CPU/RSS、清理状态和环境限制。

原始 JSON 不进入 Git，因为其中可能包含开发机绝对路径、进程信息和运行环境细节。保留规则：

1. 原始结果写入 gitignored `scripts/**/results/` 或外部受控存储；
2. 公开文档只记录单位、样本量、环境边界和二次脱敏汇总；
3. 汇总前执行 secret、绝对路径、用户名、内部 endpoint 和 process metadata 扫描；
4. Engine 测量只证明 sidecar/IPC/pipeline，不外推到私有 App 的 UI 响应性或发布质量。

2026-07-22 的已审计摘要见 [兼容性矩阵](../compatibility.md)。
