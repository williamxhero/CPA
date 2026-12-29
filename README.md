# CPA

CPA 是用于统一发布和管理 SPEC 的主库。实现阶段，再将 SPEC 分配到对应的独立 `CPA-*` 子库；本库不包含源码、不使用 submodule，也不建立 sub-repository 关系。

## CPA 自恢复原则

关于重试、换号、等待和返回错误的条件，见[统一术语表](UBIQUITOUS_LANGUAGE.md#cpa-自恢复原则)。错误分类见[瞬时错误](UBIQUITOUS_LANGUAGE.md#瞬时错误)和[终态错误](UBIQUITOUS_LANGUAGE.md#终态错误)。

**Codex 对话恢复**　从 Core `8.1.27+1.23.0` 起，遇到网关提示“对话上下文校验失败”时，CPA 会在可安全重放的情况下尝试清理请求副本中的推理密文并重发一次，保留原对话。见 [#240](https://github.com/williamxhero/CPA/issues/240)。

**非流式长请求必修项**　排查超时或调整上游传输时，先回看 [#225](https://github.com/williamxhero/CPA/issues/225) 的[接入矩阵](docs/ops/issue225-matrix.md)和[验收与回退步骤](docs/ops/issue225-20261216.md)。保活和自恢复基线见 [#224](https://github.com/williamxhero/CPA/issues/224)、[分段耗时对照](docs/ops/chat-idle-20261216.md)和[长请求自恢复验收](docs/ops/issue224-20261216.md)。

## 子库

| 子库 | GitHub 地址 | 一句话描述 |
| --- | --- | --- |
| CPA-Core-ex | [williamxhero/CPA-Core-ex](https://github.com/williamxhero/CPA-Core-ex) | 提供兼容 OpenAI、Gemini、Claude 和 Codex 协议的统一 API 服务，并负责多 provider 凭证路由。 |
| CPA-Manager-Plus-ex | [williamxhero/CPA-Manager-Plus-ex](https://github.com/williamxhero/CPA-Manager-Plus-ex) | 提供 CPA/CLIProxyAPI 管理面板，以及请求、用量、成本、额度、失败和账户健康度观测。 |
| CPA-OpenCode-ex | [williamxhero/CPA-OpenCode-ex](https://github.com/williamxhero/CPA-OpenCode-ex) | 提供 OpenCode Go 计划模型的 CLIProxyAPI 插件，统一支持多种请求协议。 |
| CPA-Qwen | [williamxhero/CPA-Qwen](https://github.com/williamxhero/CPA-Qwen) | 维护 Qwen 推理凭证插件、百炼额度 CLI 和阿里云 BSS 只读余额插件；构建不再依赖旧额度仓库。 |

新的 SPEC 统一提交到本库的 GitHub Issues；实现时再关联到具体子库。

## Fork 回归门禁

合并任一 Ex 子库的 upstream 之后，按 [docs/fork/regression-gate.md](docs/fork/regression-gate.md) 跑 blast → L1 → L2，并对 P0 做回退证明（`ops/verify-fork-guards.ps1`）。SKIP 与基线不是通过；全绿才 push。

> 各子库的已完成大功能与 issue 去重索引已写入各自 README.md。归档更新时间：2026-11-09 08:34:40 SGT（UTC+08:00）。

## 当前重点大项

- [SPEC：Hermes 兼容官方最新 GPT 模型与 Responses/Image 能力](https://github.com/williamxhero/CPA/issues/28)：由 CPA 内部完成 Chat Completions 到官方 Responses 的协议适配、工具超过 128 个时的延迟工具搜索、能力一致的凭证回退，以及 `gpt-image-2.6` 的图像专用路由。Hermes 无需修改；目标模型包括 `gpt-6.1-sol`、`gpt-6-astra`、`gpt-6.1-terra` 和 `gpt-image-2.6`。
- [SPEC：CPA 错误分类、Provider 不可用与统一自动重试](https://github.com/williamxhero/CPA/issues/35)：统一管理可恢复传输错误、provider overload、429/5xx、凭证轮换、等待/backoff、重试预算和最终脱敏聚合错误；Codex TLS EOF 容错为子 SPEC [#34](https://github.com/williamxhero/CPA/issues/34)。
