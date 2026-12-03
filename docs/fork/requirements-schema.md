# Fork 需求注册表约定与 L1 溯源校验

每个子库用 `docs/fork/requirements.json`（UTF-8 无 BOM）登记该库自己的、合并上游后不得回退的需求。`docs/fork/REQUIREMENTS.md` 是生成视图，不允许手改。主库的 `ops/check-fork-requirements.ps1` 是 L1 校验器：只做静态检查，不编译 Go、不跑测试、不依赖 CGO 或外部环境。

```powershell
powershell -File ops\check-fork-requirements.ps1 -RepoPath CPA-Core-ex
powershell -File ops\check-fork-requirements.ps1 -RepoPath all -Render
powershell -File ops\check-fork-requirements.ps1 -SelfTest
powershell -File ops\check-fork-requirements.ps1 -RepoPath all -Json
```

退出码：`0` 全部通过；`1` 至少一项检查失败；`2` 缺少参数。`-Render` 先重写 `REQUIREMENTS.md`，再跑同一套检查。普通检查要求 `REQUIREMENTS.md` 存在且与 JSON 渲染结果逐字节一致（统一按 LF 比较），过期即失败。

## 1. 顶层结构

```json
{
  "requirements": [
    {
      "id": "CORE-01",
      "title": "组合版本标识",
      "priority": "P0",
      "contract": "VERSION、生成常量与检查命令三者一致。",
      "surface": ["cmd/server", "ops"],
      "files": ["VERSION", "cmd/server/version_generated.go"],
      "tests": ["./internal/version::TestGeneratedVersionMatchesFile"],
      "forbid": ["(?i)const\\s+generatedVersion\\s*=\\s*\"\\d+\\.\\d+\\.\\d+\""],
      "guard": {
        "verified": "2026-12-02",
        "revert_commits": ["abc1234"]
      },
      "notes": "CORE-15 的部署契约实现在主库 ops 目录。",
      "retired": false
    }
  ]
}
```

`requirements` 必须是非空数组。数组顺序就是渲染顺序；同一 ID 不得重复。ID 稳定、不复用；需求退役时保留条目并标记 `retired: true`。

## 2. 字段语义

| 字段 | 类型 | 必填 | 语义 |
| --- | --- | --- | --- |
| `id` | string | 是 | 稳定标识，必须是大写 ASCII 字母、连字符和两位 ASCII 数字（`\A[A-Z]+-[0-9]{2}\z`），例如 `CORE-01`、`CPAMP-24`。退役后也不删除、不复用。 |
| `title` | string | 是 | 一句话名称，给人看的短标题。 |
| `priority` | string | 是 | `P0`、`P1` 或 `P2`。退役条目也保留原优先级。 |
| `contract` | string | 是 | 行为契约：合并上游后必须仍然成立的可观察结果。写结论，不写实现步骤。 |
| `surface` | string[] | 是 | 公开入口或模块边界，例如 HTTP 路由、CLI 子命令、导出函数、前端页面。用于合并前评估爆炸半径。 |
| `files` | string[] | 是 | 保护文件（仓库相对路径）。L1 只检查存在；文件被上游整块删除时立即失败。退役条目可省略实际检查。 |
| `tests` | string[] | 是 | 映射测试节点。P0/P1 至少一条；P2 可以为空，但必须在 `notes` 写明 `manual:` 理由。 |
| `forbid` | string[] | 是 | 反回退正则（.NET 正则），表示上游原形态或已删除形态。命中说明需求可能被回退。 |
| `guard` | object | 是 | 守卫证明。L1 只校验它是对象，并渲染 `guard.verified` 状态；revert-proof 证据写在这里。 |
| `notes` | string | 是 | 补充说明。P2 无测试时写 `manual: <可执行的人工验证>`；退役条目写删除证据；跨库耦合写指针。 |
| `retired` | bool | 否 | 仅退役条目使用。为 `true` 时不再要求 `tests`/`files` 指向现存目标，但 `notes` 必须包含删除/退役措辞和提交号。 |

`guard` 建议结构：

```json
{
  "verified": "2026-12-02",
  "revert_commits": ["abc1234"],
  "command": "go test ./internal/version -run TestGeneratedVersionMatchesFile",
  "result": "revert -> red; restore -> green"
}
```

`verified` 为空或缺失时，渲染视图的守卫状态是 `unverified`；有日期/描述时为 `verified <值>`；退役条目为 `retired`。修改 `guard` 后必须重新 `-Render`。

## 3. `tests` 节点写法

测试节点固定为两段，用 `::` 分隔。L1 用文本搜索确认节点存在，不执行测试。

### Go

```text
<包路径>::<TestName>
./internal/scheduler::TestNoAvailableRoute
internal/credentialassociation::TestSelectedCredentialWins
```

- 包路径是仓库相对目录，可带 `./`；L1 在该目录的 `*_test.go` 中搜索 `func <TestName>(`（允许 `func` 与函数名之间有空白）。
- `TestName` 必须与源码中的函数名完全一致；表驱动子测试不单独登记，登记父测试函数。
- 带有构建标签（`//go:build`）的测试也算存在；L1 不判断标签是否能在当前平台编译，这是 L2 的职责。

### 前端

```text
<文件路径>::<describe> > <test>
web/src/features/quota/QuotaPage.test.tsx::QuotaPage > renders the fork window list
web/src/routes/accessNavigation.test.ts::accessNavigation > keeps the fork grouping
```

- 文件路径是仓库相对路径，必须以 `.ts`、`.tsx`、`.js`、`.jsx`、`.mjs`、`.cjs` 或 `.vue` 结尾，或测试描述中包含 ` > `。
- L1 取 ` > ` 后的最后一段作为测试名，在文件中搜索 `it('<name>'`、`it("<name>"`、`test('<name>'` 或 `test("<name>"`。
- `describe` 只用于阅读和报告，不参与搜索；嵌套描述用 ` > ` 连接，最后一段必须是测试名。

### `fork-requirement` 标记

每个被映射的测试文件内必须有一行（Go 注释或前端注释均可）：

```go
// fork-requirement: CORE-06
```

```ts
/* fork-requirement: OCODE-09 */
```

标记按 ID 精确匹配；`CORE-06` 不会匹配 `CORE-060`。同一个文件映射多条需求时，每条 ID 各写一个标记。标记可以放在文件头或测试函数上方，位置不限。L1 只要求“映射测试文件内存在标记”，不要求标记紧挨测试函数。

## 4. `forbid` 怎么写

`forbid` 是“如果再次看到这个形态，说明需求被回退了”的正则。写上游原来的代码形态、旧路由、旧字段或旧默认值，不要写宽泛的业务词。

好的例子：

```json
"forbid": [
  "(?i)no_available_route\\s*:\\s*upstream_fallback",
  "zen/go/v1",
  "\\bofficial_balance\\b"
]
```

原则：

- L1 直接运行所写的 .NET 正则（多行模式、单次匹配有超时），不从正则推导字面量预筛。
- 用 `(?i)` 处理大小写；用 `\\b` 防止子串误伤。
- 不要写会匹配注册表自身的模式：校验器已排除 `docs/fork/requirements.json` 和 `docs/fork/REQUIREMENTS.md`，但其他 fork 文档仍会被扫描。
- 表格型回退必须靠 `forbid` 兜底：上游把 fork 加的那几行整块覆盖时，行为测试可能随表一起消失，静态模式仍能命中。
- 在役 P0 至少 1 条有效且非空的 `forbid`；退役 P0 可用空数组。`forbid` 字段仍必填。
- 正则使用 .NET 语法；无效正则会作为该需求的失败报出。扫描范围是 `git ls-files` 跟踪的文件（非 git 夹具则递归现有文件），跳过 `.git`、`node_modules` 和常见二进制扩展名。命中报告仓库相对路径与行号。

## 5. `retired` 怎么标

退役条目保留在数组中，不删除：

```json
{
  "id": "CPAMP-10",
  "title": "官方余额优先源（已退役）",
  "priority": "P0",
  "contract": "该能力已从 fork 删除，不得重新引入。",
  "surface": ["apps/manager-server"],
  "files": [],
  "tests": [],
  "forbid": ["(?i)official[-_]balance"],
  "guard": {},
  "notes": "retired in commit bbb23bc3a; deleted route, panel and tests",
  "retired": true
}
```

L1 对退役条目的要求：

- 不要求 `tests` 非空，也不要求 `files` 指向现存路径；
- `notes` 必须同时包含退役/删除/移除类措辞（`retired`、`deleted`、`removed`、`删除`、`退役`、`移除`）和 7–40 位提交号；
- 若仍写了 `forbid`，L1 仍会扫描，防止旧能力被重新引入。

## 6. 为什么用 grep 而不是 `go test -list`

L1 的定位是合并后 30 秒内回答“注册表指向的测试和文件还在不在”，因此必须免编译：

- `go test -list` 需要先编译包，还要处理 CGO、构建标签、平台专属文件、缺失的环境变量和测试 `init` 副作用；任一条件不满足，L1 就会把环境问题误报成需求回退。
- 测试文件被上游整块覆盖时，源码中的函数已经消失，grep 能立即发现；`go test -list` 可能在编译失败时给出无法归因到需求 ID 的错误。
- 前端测试没有统一的 `test -list` 命令；文本搜索是唯一跨 Go/TS 的一致做法。
- L1 只证明“节点存在且带标记”，不证明“测试会红”。后者由 L2 全量测试和 L3 revert-proof 负责。

grep 的已知局限（必须在评审时接受）：

- 只按字面函数名/测试名搜索，重命名测试会失败，这是有意的（注册表也必须更新）。
- 不解析构建标签；跨平台专属测试可能“存在但当前平台不跑”，由 L2 报告。
- 前端只识别 `it('...')`、`it("...")`、`test('...')`、`test("...")` 四种直接调用；变量拼接、模板字符串或自定义包装器不会被识别，应改成字面量测试名或另建可搜索节点。
- `forbid` 只扫描文本文件，跳过二进制和 `.git`/`node_modules`；大仓库的扫描时间取决于跟踪文件数量，后续 L1 运行器可缓存或并行化，但不能缩减检查项。

## 7. 渲染视图

`docs/fork/REQUIREMENTS.md` 只由工具生成：

```powershell
powershell -File ops\check-fork-requirements.ps1 -RepoPath CPA-OpenCode-ex -Render
```

表头固定为 `ID | Priority | Contract | Tests | Guard`。测试节点用 `<br>` 连接；无测试的 P2 显示 `manual`；退役条目显示 `retired`。普通检查会比较整份文件，任意字段变化后忘记 `-Render` 都会失败，并在第一处差异行点名需求 ID。

## 8. 校验器自测

`-SelfTest` 在临时目录构造假子库，覆盖 5 类必红和 1 类必绿，并断言退出码、ID 与原因：

| 场景 | 期望 |
| --- | --- |
| `test-node-missing` | 非零，`FIX-01`，`test node not found` |
| `fork-requirement-marker-missing` | 非零，`FIX-01`，`fork-requirement marker missing` |
| `protected-file-missing` | 非零，`FIX-01`，`file missing` |
| `forbid-match` | 非零，`FIX-01`，`forbid pattern matched` |
| `render-stale` | 非零，`FIX-01`，`rendered view is stale` |
| `valid-registry` | 零，无失败 |

自测夹具全部在 `$env:TEMP` 下创建并在 `finally` 中删除，不读取工作区子库、不联网、不编译。Pester 包装在 `ops/tests/ForkRequirements.Tests.ps1`，已加入 `ops/tests/run-tests.ps1` 默认集合。
