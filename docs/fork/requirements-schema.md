# Fork 需求注册表约定与 L1 溯源校验

每个子库用 `docs/fork/requirements.json`（UTF-8 无 BOM）登记该库自己的、合并上游后不得回退的需求。`docs/fork/REQUIREMENTS.md` 是生成视图，不允许手改。主库的 `ops/check-fork-requirements.ps1` 是 L1 校验器：只做静态检查，不编译 Go、不跑测试、不依赖 CGO 或外部环境。

```powershell
powershell -File ops\check-fork-requirements.ps1 -RepoPath CPA-Core-ex
powershell -File ops\check-fork-requirements.ps1 -RepoPath all -Render
powershell -File ops\check-fork-requirements.ps1 -SelfTest
powershell -File ops\check-fork-requirements.ps1 -RepoPath all -Json
powershell -File ops\check-fork-requirements.ps1 -RepoPath D:\worktrees\CPA-Core-ex -HubPath D:\workspace\CPA
```

退出码：`0` 全部通过；`1` 至少一项检查失败；`2` 缺少参数或 `all` 在 `-HubPath` 下找不到子库。`-Render` 写入 `REQUIREMENTS.md` 并检查结果。`all` 和显式仓库路径都拒绝经过 reparse point 的仓库根或父路径，`-HubPath` 也如此；目标路径的每一级都必须留在真实目录内。普通 Git worktree 的 `.git` 文件不是 reparse point，可以正常使用。普通检查要求视图与渲染结果逐字节一致，只把 CRLF 当作 LF；不忽略 BOM 或尾部空行。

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
| `files` | string[] | 是 | 保护文件（仓库相对路径；仅 CORE-15 有 `hub:` 例外）。L1 只检查文件存在；退役条目可省略实际检查。 |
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

测试节点固定为 `<路径>::<节点>`，以第一个 `::` 分隔。L1 只检查源码声明，不执行测试。`tests`/`files` 的路径默认相对 `-RepoPath`（可带 `./`）；不接受绝对路径、`..`、链接/reparse point、嵌套仓库或任意跨库路径。唯一跨库例外见下文。

### Go

```text
<包路径>::<TestName>
./internal/scheduler::TestNoAvailableRoute
internal/credentialassociation::TestSelectedCredentialWins
```

- 包路径是仓库相对目录，可带 `./`，根包写 `.`；L1 在该目录的 `*_test.go` 中匹配 `func <TestName>(` 声明行。
- `TestName` 必须与源码中的函数名完全一致；表驱动子测试不单独登记，登记父测试函数。
- 带有构建标签（`//go:build`）的测试也算存在；L1 不判断标签是否能在当前平台编译，这是 L2 的职责。

### 前端

```text
<文件路径>::<describe> > <test>
web/src/features/quota/QuotaPage.test.tsx::QuotaPage > renders the fork window list
web/src/routes/accessNavigation.test.ts::accessNavigation > keeps the fork grouping
```

- 映射实际的 Vitest 测试文件（`.ts`、`.tsx`、`.js`、`.jsx`、`.mjs` 或 `.cjs`），不映射 `.vue` 组件。顶层节点可只写 `<test>`；套件内节点必须写完整且区分大小写的 `describe > … > test` 路径，` > ` 是分隔符，不用于标题。给定路径在该文件中必须唯一。
- 支持直接的 `describe('suite', () => { … })`（也可用无参 `function () { … }`，均可 `async`），以及带函数体的 `it('case', …)` / `test('case', …)`。标题用单引号或双引号，不用转义或模板字符串；允许直接嵌套的同形 `describe`。注释、字符串、JSX 纯文本以及其他代码块中的同名文本不替代对应节点。
- `.skip`、`.only`、测试上的 `.todo` 仍可定位**源码声明**，不是运行证据。动态名称、`.each`、条件/包装注册不展开；无法确认的映射报缺失/不支持，不从别的 suite 借节点。
- 只用 TypeScript 的语法树和注释 token，不编译、不加载映射文件或 Vitest 配置。Web 映射需要 `node.exe` 和可信的 TypeScript 安装。默认使用 checker 所在主库下 `CPA-Manager-Plus-ex/node_modules/typescript/lib/typescript.js`；独立 worktree 可通过 `CPA_L1_TYPESCRIPT` 指定受信任的已安装 `typescript/lib/typescript.js` 的绝对路径。不会从被检查的 checkout 自动加载模块或安装依赖；解析器不可用时报告失败。运行 `ForkRequirements.Tests.ps1` 同样需要这个解析器及下文的 `python.exe`。

### Python unittest 与 PowerShell

```text
ops/windows/test_deploy_plugin.py::unittest:DeploymentTests.test_rollback_restores_hash_and_records_result
ops/tests/Example.Tests.ps1::pester:restores the old binary
ops/tests/refresh-qwen-quota.test.ps1::case:BudgetMaximum
```

- `unittest:` 指向 `.py` 文件内顶层 `class Name(unittest.TestCase):` 下直接声明的 `def test…(...)`。使用 `python.exe` 的标准库 AST 和 tokenizer，不导入脚本、不解析别名/继承或求值装饰器。
- `pester:` 指向 `.Tests.ps1` 内唯一的 `It 'literal title' { … }`（也可用无插值双引号）。用 PowerShell 源码解析器找命令，不加载脚本、不导入 Pester，也不做实际收集。
- `case:` 指向独立 `.test.ps1` 脚本的顶层 `param` 中 `$Case` 的 `[ValidateSet(...)]` 字面量选项。Qwen 各选项仍需按实际 `-Case` 参数执行并核对结果，不以出现选项名或脚本退出代替该 case 的执行证据。

### CORE-15 跨库锚点

```text
files: hub:ops/deploy-local-cpa-core.ps1
files: hub:ops/tests/DeployLocalCpaCore.Tests.ps1
tests: hub:ops/tests/DeployLocalCpaCore.Tests.ps1::pester:<It 标题>
```

仅 `CORE-15` 可使用这两个精确路径；`tests` 只允许上述 Pester 文件和 `pester:` 节点。`hub:` 默认在 checker 所在的可信主库 checkout 下解析；可通过 `-HubPath <可信主库路径>` 显式指定，不依据 `-RepoPath` 的相邻目录猜测。测试标记同样必须位于主库被映射的测试文件。在役 `CORE-15` 必须在 `files` 中登记上述部署脚本；其 `forbid` 正则只检查该文件，不扫描 Pester 文件、主库其他文件或 Core 源码。命中报告 `hub:ops/deploy-local-cpa-core.ps1:<行号>`。不会沿链接或 reparse point 读取该文件，也不会跟随其他 `files` 或 `tests` 锚点。

### `fork-requirement` 标记

每个被映射的测试文件内必须有一行，使用对应语言注释：

```go
// fork-requirement: CORE-06
```

```ts
/* fork-requirement: CPAMP-15 */
```

```text
# fork-requirement: OCODE-13
```

标记按 ID 精确匹配；`CORE-06` 不会匹配 `CORE-060`。同一个文件映射多条需求时，每条 ID 各写一个标记。标记可以放在文件头或测试函数上方，不必紧挨测试函数。前端、Python 和 PowerShell 标记按语言注释识别，字符串、文档字符串、here-string 和 JSX 纯文本不算。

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
- 正则使用 .NET 语法；无效正则会作为该需求的失败报出。除上述在役 `CORE-15` 的单文件检查外，扫描范围是本仓 `git ls-files -z` 跟踪且存在的文本文件（路径按 UTF-8 解码，不依赖 `core.quotePath`）（非 Git 夹具则递归现有文件），不跟随 reparse point 或嵌套仓库，跳过 `.git`、`node_modules` 和常见二进制扩展名。命中报告仓库相对路径与行号。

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
- L1 只检查约定范围内的源码声明与标记；不解析构建标签、不保证测试被运行，也不证明守卫在回退后会变红（后者由 L3 revert-proof 证明）。
- **交接给 #125（L2）**：必须用实际执行证据逐一对账注册表映射的节点（包括跨库 Pester 与每个独立脚本的 `-Case`），区分已运行通过、失败、跳过、未收集及已收集但未运行；未运行、跳过、缺失不能计为通过。显式登记允许的环境排除并单独报告，未解释的映射缺口应点名仓库、ID 和节点并判为失败。不能用 L1 命中、runner 退出 0 或套件汇总绿替代节点执行证据。实际收集和对账不在 #119 实现。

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
