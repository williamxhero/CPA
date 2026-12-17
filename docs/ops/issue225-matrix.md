# #225 内部流式接入矩阵

按 [CPA 自恢复原则](../../UBIQUITOUS_LANGUAGE.md#cpa-自恢复原则) 执行。清点依据为 Core 的 `sdk/cliproxy/service_executors.go`、各执行器的 `Execute` 和 `ExecuteStream`、两个插件的 `internal/plugin/executor.go`。先确定实际执行器。显式 OpenAI 兼容配置可以覆盖同名插件，未声明兼容接入时由插件保留协议翻译和会话处理。表中计费列描述凭证可能对应的结算方式，实际归属以已选账户、凭证、计费方案和本次路线为准。测试只用合成数据，未核实任何账户的真实账单或额度。

## 客户端请求与上游协议

表中的“对照”指 `TestIssue225NativeAndAggregate` 的子测试。对照测试在本机为同一份请求分别使用 off 和 auto，每次各发一次。其余测试名列出该路径的回归检查，不能据此推断其经过付费实测或已支持新增聚合。HTTP 非流式客户端始终收到一份原格式响应。流式客户端使用原生交付，不经新增聚合。

|实际接入与结算来源|客户端入口及上游|非流式选择、已有聚合与限制|测试或检查点|
|---|---|---|---|
|OpenCode 插件，所选服务或账户付费、套餐或免费额度|受插件支持的源格式 → Chat Completions、Responses 或 Messages HTTP SSE|插件通过 Core 协商，由插件调用共享聚合器。协议不明、能力不符或旧配置显式排除时保留原路径|OpenCode 的 `TestAggregateChatRequest`、`TestAggregateProviderOutputBudget` 以及 Core 的 `TestPluginStreamingNegotiation`|
|Qwen 插件，账户额度或付费|受插件支持的源格式 → Chat Completions HTTP SSE|同一协商机制，只声明 Chat 能力，保留旧配置限制|Qwen 的 `TestAggregateChatRequest`、Core 的 `TestAggregateBridge`|
|OpenAI 兼容直连、第三方中转及刷新凭证包装，密钥或额度|Chat、Responses、Messages、generateContent 经既有翻译 → 明确配置的 Chat 或 Responses HTTP 接口|已声明上游协议或显式启用该接入时可自动聚合。未知中转默认走原路径。Chat 增加用量尾帧选项。Responses 使用完整终帧和增量合并|对照 chat、responses，`TestIssue225AdapterRejectRequiresCoreCommit`|
|Kimi 及注册别名，订阅或密钥|Chat、Responses → 各自 HTTP SSE。Messages 委派 Claude|标准 Kimi Chat 和 Responses 自动聚合。定制 URL 需显式启用。Messages 由实际接手的 Claude 执行器判定，保留历史思考重放和工具转换|对照 kimi、kimi-responses，`TestKimiExecutorResponsesStreamPassthrough`|
|Claude，Anthropic 密钥或 OAuth 额度|原生 Messages → Messages HTTP SSE|标准 Anthropic 主机或显式启用的同协议接入可自动聚合。助手专用请求、压缩摘要及不兼容工具保留原路径。先收集原生消息，再走原有签名和用量处理|对照 claude，`TestMessagesBlocksUsageAndProgress`、`TestMessagesFailureAndTruncation`|
|Claude，所选账户|翻译至其他客户端格式 → Messages HTTP SSE|已有聚合，保留事件流交给原转换器校验，增加进展观察，不再拼接第二次|`TestIssue225ExistingAndNativeNoReadAhead` 检查通用旁路，跨协议仍依赖执行器原回归|
|Gemini API，密钥或项目额度|generateContent 或兼容入口 → Google generateContent|标准主机或显式启用的兼容主机仅为可还原的文本请求切到 streamGenerateContent 的 SSE 形式。工具、图像、音频、非标准编码保留原方法|对照 gemini，`TestIssue225GeminiCandidateAssembly`|
|Vertex，项目计费、服务账户或 API 密钥|Gemini 入口与兼容翻译 → Vertex generateContent|两种认证共用 Gemini 选择与聚合器。Imagen、predict、countTokens 不切换。服务账户的真实令牌交换未验证|对照 vertex 使用本地 API 密钥替身，`TestGeminiAndVertexOpenAIStreamTruncationReturnsError`|
|Vertex OpenAPI，项目计费|OpenAI 兼容入口 → 已有 OpenAICompatExecutor|委派给兼容执行器，未明确协议或启用时走原路径，避免重复转换|见 `gemini_vertex_executor.go` 的 `executeOpenAPI`，兼容执行器对照 chat、responses|
|Gemini Interactions、Vertex Interactions、Google Ultra，项目或个人额度|Interactions 和兼容入口 → HTTP JSON 或原生 SSE|保留原有步骤、工具、会话和配额协议。Ultra 已能从上游返回的 SSE 提取终态，不主动改写非流式请求。原生 SSE 增加进展观察|`TestCustomMagicHeaders_GeminiInteractions`、`TestGoogleUltraExecutor_ExecuteStreamHeadersPayloadAndBarrier`|
|Codex，套餐或密钥|Responses 和兼容入口 → HTTP Responses SSE 或 WebSocket|HTTP 已聚合，原有翻译、签名、终态与启动缓冲继续生效。WebSocket 沿用会话、确认和重连语义，不套 HTTP 聚合器|`TestCodexExecutorUseSIWCExecuteAndStream`、`TestCodexWebsocketsExecutorUseSIWCExecuteAndStream`|
|xAI，账户额度或密钥|Responses 和兼容入口 → HTTP Responses SSE 或原生 WebSocket|HTTP 已聚合。WebSocket 非流式方法委派 HTTP，流式连接保留会话 ID 映射与原协议|`TestXAIWebsocketsExecuteStreamSendsResponseCreateWithPreviousResponseID`、`TestApplyPatchXAIWebsocketFailureMatrix`|
|Meta，账户额度或密钥|Responses 和兼容入口 → HTTP Responses SSE|已有聚合，保留订阅事件过滤、拒答合成与首字节统计。新增进展观察独立于首包计时|`TestMetaExecutorTTFT`、`TestMetaExecutor_SynthesizesUnstreamedRefusalAcrossFormats`|
|Copilot，订阅及按量额度|Chat、Responses、Messages、Decisions → 实际选择的 HTTP 路线|保留原路径。自动多阶段选路、私有历史、用量归属及特定输出上限依赖非流式语义，Decisions 无原生流式|`TestCopilotChatCrossProtocolReplay`、`TestCopilotMessagesTransportLimit`、`TestCopilotResponsesRoutesArePrivate`|
|Antigravity，常规及 credits 额度|Gemini、Claude 或翻译入口 → 自有 HTTP unary 或 SSE|原有多段续写和 SSE 归并负责签名、额度及结束原因。原有 HTTP 请求和恢复路径不加第二层重放|`TestAntigravityExecuteClaudeNonStreamContinuationResumes`、`TestIssue8699_AntigravityPreserveStreamUsageMetadataZeroOutputEOFFails502`|
|Devin，账户额度|兼容入口 → 二进制帧及 Interactions 转换|已有帧聚合，工具构建、每日及每周额度由原执行器判定，不能交给 SSE 解码器|`TestConsumeDevinFramesToInteractions`、`TestDevinQuotaExhaustedError_StreamDailyUsesDailyReset`|
|AI Studio，浏览器账户额度|Gemini 或兼容入口 → WebSocket 中继|保留中继的单次与流式协议，原生分帧依赖中继重组|`TestAIStudioStreamReassemblesFragmentedFrames`、`TestAIStudioStreamTranslatesEveryFrameOfAChunk`|
|其他插件、非标准接口、图片、计数、压缩、管理与探测|执行器自有入口或非推理入口|未声明无损能力，保留原路径。此类调用不因模型名称进入内部聚合|`TestIssue225ConservativeShapes`，其他第三方插件需各自验收|

## 可验证边界

- Core 内建新增路径先检查入口、原请求和上游请求，跳过无法无损转换的输入、服务端执行工具、有状态续接及涉及流式参数或能力变更的用户载荷规则。Gemini 在业务载荷规则后只改变 RPC 方法。自动聚合的模型无需另加白名单。旧插件显式限制仍由插件协商。
- 新增聚合每次尝试最多读取 64 MiB。原有聚合和原生流式不增加响应总量限制。HTTP 看门狗使用语义进展，原生非流式无法看见推理进展，日志中的负数表示未知。无新增 HTTP 总截止。不同协议重复事件只有在具备序号等可用标识时才能可靠识别。没有序号的相同文本可能是合法相邻增量。
- 使用 `TestChatChoicesToolsAndUsageTrailer`、`TestChatEOFAndEmptyLength`、`TestResponsesMergeTerminalAndSnapshots`、`TestMessagesBlocksUsageAndProgress` 和 `TestIssue225GeminiCandidateAssembly` 核对索引、工具、签名、终帧和累计用量。Gemini 等待所有已见候选的结束原因和干净 EOF，以保留独立用量尾帧。用量沿用实际执行器的统计发布，未返回的费用和额度不进行推算。
- `TestIssue225FramingAndErrors`、`TestIssue225NativeIdle`、`TestIssue225SemanticIdle`、`TestIssue225ExistingAndNativeNoReadAhead` 检查缺帧、错误、仅心跳、序号重复、取消和终帧后不额外读取。兼容性证据只来自明确拒绝新增参数的真实 HTTP 错误。适配器只登记证据，Core 核实发送、重放安全和预算后裁决是否提交及回退。SSE 错误不学习。
- 可通过 `requests.internal-streaming.mode` 设为 `off` 停用新增聚合，或仅对指定接入关闭及排除模型。原本就需要流式上游的执行器继续其原协议。停用新增聚合不会将 WebSocket、原生流式或已有聚合变为原生 JSON。
- 未对专用 WebSocket、Copilot 多阶段任务、Antigravity 续写和 Devin 二进制帧增设通用 SSE 进度时钟。这些路径继续依赖执行器原有时序及取消处理。完整业务计费、全部组合的等价性和生产状态均不在本地协议对照的证明范围内。

## 本地执行器回归

`go test ./internal/runtime/executor ./internal/runtime/executor/helps -count=1` 在 Core 子仓库通过。七组协议对照各发送两笔独立请求，off 和 auto 各一笔，合计 14 次本机 HTTP 请求。模拟正文均为 `hello`，协议所报输出用量均为 3。保留模拟上游请求 ID，客户端未收到 SSE 媒体类型。测试仅覆盖本机 API 响应和原有用量解析入口，不为真实消费金额背书。

`TestIssue225AdapterRejectRequiresCoreCommit` 单独覆盖首笔 HTTP 400 后适配器不自发补发、封存前拒绝提交、Core 确认后仅可提交一次，以及独立配置中用户指定非流式时不残留用量选项。拒绝 `stream` 时后续请求按缓存走原路径。仅拒绝 `stream_options.include_usage` 时后续请求仍用内部流式，只省去被拒选项，不推算缺失的用量。该测试直接调用执行器，未经过路由器，不产生调度等待或重试跟踪。由 Core 统一预算驱动的同一请求降级顺序应使用调度层测试核实。

`TestIssue225InternalTiming` 检查内建执行器的 `internal_stream` 日志。以 `request_id` 关联整笔请求，`attempt` 计实际进入 HTTP 调用的尝试，`send_count`、`wait_ms` 来自 Core 共享预算。调度前后的准备耗时由 `before_ms` 反映，`pick_ms` 仅记录其中的选路时间。连接、发出请求、首字节、响应头、首段正文与协议终态的毫秒数均从本次 HTTP 操作起点计算，不能直接相加。HTTP 200 后若收到 SSE 错误，`status` 保留 200，同时记录失败的 `result` 和 `result_status`。

