# Qwen 模型刷新：区分 Token Plan 与 Coding Plan

核查日期：2026-12-01。此记录仅解释本机模型发现与推理端点的差异，不改变凭证、排除规则或额度配置。

- [阿里云百炼 Token Plan 个人版：支持的模型](https://help.aliyun.com/zh/model-studio/token-plan-personal-overview) 包含 `qwen4-max`、`deepseek-v4.1-flash`、`deepseek-v4.1-flash-1017`，也列出音频、图像与视频模型。用户提供的 24 个实际模型 ID 都能在该页找到；`auto` 另属自动选模。部分模型不是 OpenAI 兼容聊天端点的能力，按 [Token Plan 接口总览](https://help.aliyun.com/zh/model-studio/token-plan-integration-overview) 分别处理。
- [Coding Plan](https://help.aliyun.com/zh/model-studio/coding-plan) 是另一产品。其 `https://coding.dashscope.aliyuncs.com/v1/models` 实测不带 Key 也返回相同的 6 个模型（`hasMore=false`）。不能把该匿名响应当成 Token Plan 支持表，也不能据此推断具体 Key 可推理。
- 本机所选 Qwen 接入使用 Coding Plan 类型 Key（只确认类型，未记录值），推理却指向官方 Token Plan Base URL `https://token-plan.cn-beijing.maas.aliyuncs.com/compatible-mode/v1`。该 Key 请求 Token Plan 目录或推理遇到 HTTP 401；用同一 Key 直接请求 Coding Plan 推理，连目录里的 `qwen3.7-plus` 也返回 `401 invalid_api_key`。未完成 Token Plan 正常凭证的推理/目录验证；401 不是模型不支持的证据。
- 当前 Qwen 插件的目录选择会把这种混搭的发现请求引到 Coding Plan，但配置的推理地址不变。Manager 的所选接入模型「刷新」重读 Core 的 `/auth-files/models`，不触发该插件立即重新抓上游。当前凭证的 `excluded_models` 又排除了 Coding Plan 目录里全部 6 个模型，因此读回为空。

后续应先对齐所选接入的产品、凭证类型、目录来源和推理地址，再验证目标文本模型与排除规则。不得因为 Token Plan 官方表存在就把全部模型发布成当前 Key、当前路由可以调用的聊天模型。
