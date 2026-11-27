# 资源身份阻断：付费接入余额列不显示金额

**读者**：没有参与过这次排查、但要在同一台机器上接手的人。
**一句话结论**：付费接入整表余额列为空，说明余额读取链路在第一环就断了——没有宿主签发绑定，Core 就不会被查询，面板也不报错。判定靠守卫的退出码，修复靠 `ops\catalog-seal-repair.ps1`，修完必须再跑一次守卫。

所有命令都在仓库根目录执行；工具打印的是绝对路径，文中按仓库根的相对写法示意，实际输出会带上仓库根的完整路径。

## 1. 症状

- 付费接入管理页的每一行，余额列都没有金额：只有占位符，或者“未验证资源身份关联”一类的措辞。
- 没有错误提示，没有失败请求，凭证也不出现在认证阻断里。
- 同一张表里的接入名称、模型、用量记录通常都还在，所以看起来“面板只是读不到余额”，而不是“接入坏了”。
- 一次性出现，不分接入：连昨天还有读数的接入也一起变空。

## 2. 先判断：是资源身份阻断，还是余额真为零

余额单元格本身分不清“零”和“读不到”，不要用它判断。唯一可信的判据是 `ops\catalog-identity-guard.ps1` 的退出码和它列出的 `drift:`／`blocked` 行。

| 判据 | 资源身份阻断 | 余额真为零／额度已用尽 |
| --- | --- | --- |
| 余额列范围 | 整表为空，所有付费接入都读不到 | 通常只缺个别接入，其余仍有读数 |
| 单元格内容 | 占位符，或“未验证资源身份关联” | 金额，或明确的耗尽读数 |
| 调度表现 | 接入按 readiness 报不可用；不产生耗尽类暂停 | 相应凭证自动暂停 |
| 守卫退出码 | `exit=1`，输出含 `not ready in-use records:`（非零）、`drifted records:`、`blocked in-use records:` | `exit=0`，输出 `catalog identity healthy: ...` 且末尾 `not_ready=0` |
| 额度复查 | 复查也取不到数，因为没有宿主签发绑定可查 | 复查会命中上游，只是结果没钱 |
| 时间线 | 刚做过部署、回滚、同步或恢复，或有人手工动过 `config.yaml`／`auths\*.json` | 上游确实欠费 |

守卫是只读的，服务在跑也能随时跑。

## 3. 机制：一条因果链

1. Core 的资源目录按**源文件**记录物理身份。源文件是 `runtime\CPA-Core\config.yaml` 加上 `oauth.auth-dir` 下每个 `*.json`。
2. 物理身份由文件句柄读出，形如 `volume:fileIndexHigh:fileIndexLow:creationTimeHigh:creationTimeLow`（各段都是无符号十进制），再用状态目录里的 `seal.key` 做一次 HMAC-SHA256，得到该文件的 `file_seal`（小写十六进制）。
3. 每条目录记录的 `file_seal` 与当前文件重算出的封不一致时，Core 判定这个源文件的物理身份变了。
4. 于是 Core 把该文件下的**所有**记录标 `blocked`，资源身份记为 `ambiguous`，catalog readiness 记为 `not_ready`。
5. Core 只为身份有效、且 readiness 为 `ready` 的接入签发宿主签发绑定。
6. CPAMP 只为拿到宿主签发绑定的接入发起余额查询；没有绑定就不查、不报错，余额单元格留空。
7. `config.yaml` 是全部 API key 凭证的唯一来源，所以替换一个 `config.yaml`，一次就把整个库存压成 `not_ready`。

物理身份看的是“这个文件在磁盘上是谁”，不是内容。Core 自己的写路径之外产生的替换——复制、改名、从备份还原、同步工具覆盖、部署时整目录拷贝——新文件的文件索引和创建时间都会变，即使内容一模一样，身份也变了。这就是为什么凭经验看“配置没改”并不能排除本故障。

## 4. 恢复步骤

### 可恢复维护窗口（实际执行方式）

从仓库根目录运行 `powershell -NoProfile -File ops\repair-catalog-identity-window.ps1`，默认只预演，不写盘、不停服务。经批准后加 `-Apply`：先在 `.catalog-repair-windows` 下备份目录状态、闸门锚点、配置和 `auths` 下的 JSON，再按 `LocalCPAManagerPlus` → `CPAUsageKeeper` → `LocalCPA` 停服务，执行修复，按 Core → Keeper → Manager 启动，待就绪后运行守卫。

**这个窗口也会停止 Manager 和 Keeper，不是只停 Core。** 窗口内失败会自动尝试还原目录状态和闸门锚点并重新启动服务，结果记在备份目录的 `window.json`。配置和 `auths` 只备份，不由脚本改写或自动还原。脚本没有从已有备份恢复的模式；事后恢复只能按 §5 手工复制原文件（窗口备份的目录状态在 `state\` 下，闸门锚点在备份根目录）。

### 手工修复

以下是单独运行修复工具的手工流程。工具默认干跑，写盘要先停服务。按顺序执行，每步比对“应看到”。

### 步骤 1：确认服务状态

```powershell
Get-Service LocalCPA | Select-Object Name, Status
```

应看到：

```text
Name     Status
----     ------
LocalCPA Running
```

服务名不是 `LocalCPA` 时，步骤 4、步骤 5 的修复命令加 `-ServiceName <服务名>`。

### 步骤 2：用守卫确认是资源身份阻断

```powershell
powershell -NoProfile -File ops\catalog-identity-guard.ps1
```

不带参数时读 `runtime\CPA-Core\config.yaml`。确诊时的输出形状：

```text
catalog identity drift detected
catalog: <仓库根>\runtime\CPA-Core\.resource-catalog\catalog.json
auth directory: <仓库根>\runtime\CPA-Core\auths
source files sealed: 2
records total: 4
in-use records: 3
drifted records: 3
drift: <仓库根>\runtime\CPA-Core\config.yaml recorded=ffffffffffff current=ddf9c56fdbd8 records=2
drift: <仓库根>\runtime\CPA-Core\auths\example-credential.json recorded=ffffffffffff current=c8e281bc0f90 records=1
  drifted record: a1000000-0000-4000-8000-00000000000a -> <仓库根>\runtime\CPA-Core\config.yaml
  drifted record: a1000000-0000-4000-8000-00000000000b -> <仓库根>\runtime\CPA-Core\config.yaml
  drifted record: a1000000-0000-4000-8000-00000000000c -> <仓库根>\runtime\CPA-Core\auths\example-credential.json
blocked in-use records: 3
  blocked: a1000000-0000-4000-8000-00000000000a provider codex -> <仓库根>\runtime\CPA-Core\config.yaml
  blocked: a1000000-0000-4000-8000-00000000000b provider openai-compatibility -> <仓库根>\runtime\CPA-Core\config.yaml
  blocked: a1000000-0000-4000-8000-00000000000c credential codex -> <仓库根>\runtime\CPA-Core\auths\example-credential.json
deleted in-use records: 1
not ready in-use records: 7
summary: in_use=3 drift=3 blocked_in_use=3 deleted_in_use=1 ambiguous_in_use=0 not_ready=7 exit=1
```

`$LASTEXITCODE` 应为 `1`。记录数、ID、密封前缀都以现场为准（上面 `recorded=` 后的值是旧封的前 12 位，干跑样本里取的占位值，现场各不相同）；判断只看三点：`drift:` 行指向的是哪个文件、`blocked in-use records:` 是否非零、`summary:` 末尾是否 `exit=1`。

健康态的对照输出只有一行，退出码 `0`：

```text
catalog identity healthy: in_use=3 source_files=2 drift=0 blocked_in_use=0 deleted_in_use=0 ambiguous_in_use=0 not_ready=0
```

### 步骤 3：停 Core 服务

```powershell
Stop-Service LocalCPA
Get-Service LocalCPA | Select-Object Name, Status
```

应看到 `Status` 为 `Stopped`。工具在服务运行时拒绝写盘，会直接返回 `2`：

```text
precondition failed: Windows service 'LocalCPA' is Running; stop it before repairing the catalog
```

### 步骤 4：干跑，看清要改哪些记录

```powershell
powershell -NoProfile -File ops\catalog-seal-repair.ps1
```

应看到（形状相同、数量不同）：

```text
catalog: <仓库根>\runtime\CPA-Core\.resource-catalog\catalog.json
auth directory: <仓库根>\runtime\CPA-Core\auths
source files sealed: 2
mode: dry-run
records total: 4
records to patch: 3
records unchanged: 1
  a1000000-0000-4000-8000-00000000000a provider codex -> <仓库根>\runtime\CPA-Core\config.yaml
  a1000000-0000-4000-8000-00000000000b provider openai-compatibility -> <仓库根>\runtime\CPA-Core\config.yaml
  a1000000-0000-4000-8000-00000000000c credential codex -> <仓库根>\runtime\CPA-Core\auths\example-credential.json
unresolved (no owner, left untouched): 1
  a1000000-0000-4000-8000-0000000000ff
summary: mode=dry-run records=4 to_patch=3 unchanged=1 unresolved=1 writes=0
```

退出码 `0`。干跑不写任何文件（`writes=0`）。

`unresolved` 行是找不到唯一归属源文件的记录：任何源文件里都没有它的 id，或多份源文件都提到它而无法唯一归属；工具永远不碰它们，也不可能由修复恢复。前者不在使用中，后者是面板 `未验证资源身份关联` 在目录里的对应状态，两者都不要用修复去改。

### 步骤 5：执行修复

```powershell
powershell -NoProfile -File ops\catalog-seal-repair.ps1 -Apply
```

应看到：

```text
catalog: <仓库根>\runtime\CPA-Core\.resource-catalog\catalog.json
auth directory: <仓库根>\runtime\CPA-Core\auths
source files sealed: 2
mode: apply
records total: 4
records to patch: 3
records unchanged: 1
  a1000000-0000-4000-8000-00000000000a provider codex -> <仓库根>\runtime\CPA-Core\config.yaml
  a1000000-0000-4000-8000-00000000000b provider openai-compatibility -> <仓库根>\runtime\CPA-Core\config.yaml
  a1000000-0000-4000-8000-00000000000c credential codex -> <仓库根>\runtime\CPA-Core\auths\example-credential.json
unresolved (no owner, left untouched): 1
  a1000000-0000-4000-8000-0000000000ff
backup: <仓库根>\runtime\CPA-Core\.catalog-backups\20261126-155122
self-check: ok (3 patched records sealed and unblocked)
summary: mode=apply records=4 patched=3 unchanged=1 unresolved=1 backup=<仓库根>\runtime\CPA-Core\.catalog-backups\20261126-155122 exit=0
next: start the LocalCPA service, then verify the catalog identity with:
  powershell -NoProfile -File "<仓库根>\ops\catalog-identity-guard.ps1" -ConfigPath "<仓库根>\runtime\CPA-Core\config.yaml"
```

退出码 `0`。四个必须核对的地方：

- `backup:` 有值——写盘前会把整个状态目录和闸门锚点复制进这个时间戳目录。
- `self-check: ok`——写回后重新读盘，确认 `file_seal` 与 `source_seal` 已一致、记录不再 `blocked`。
- `summary:` 末尾 `exit=0`。
- `next:` 里那条守卫命令就是要执行的下一步（默认路径下等价于步骤 6 的命令）。

工具只改三样：记录的 `file_seal`、`blocked`、`deleted`，外加目录级 `source_seal`。记录目标、incarnation 与版本字段、实例身份、闸门账本、闸门锚点、`seal.key` 都不动。

若 `self-check failed:` 出现、退出码为 `1`，不要继续，直接按第 5 节回滚。

### 步骤 6：起服务并复验

```powershell
Start-Service LocalCPA
Get-Service LocalCPA | Select-Object Name, Status
powershell -NoProfile -File ops\catalog-identity-guard.ps1
```

前两条应看到 `Running`，最后一条应只输出这一行并以 `0` 退出：

```text
catalog identity healthy: in_use=3 source_files=2 drift=0 blocked_in_use=0 deleted_in_use=0 ambiguous_in_use=0 not_ready=0
```

### 步骤 7：核对部署日志里的守卫结论

两个部署脚本在服务起来之后都会自动跑一次守卫，并把命令、退出码和原始输出追加进各自的日志：

| 脚本 | 日志 |
| --- | --- |
| `ops\deploy-local-cpa-core.ps1` | `ops\local-core-redeploy-20261107\deploy.log` |
| `ops\deploy-local-cpa-stack.ps1` | `ops\local-stack-redeploy\deploy.log` |

日志块形状（时间戳为 UTC，`o` 格式）：

```text
2026-11-26T07:51:22.1234567Z catalog identity guard after start
2026-11-26T07:51:22.1234567Z command: "<...>\powershell.exe" -NoProfile -File "<仓库根>\ops\catalog-identity-guard.ps1" -ConfigPath "<仓库根>\runtime\CPA-Core\config.yaml"
2026-11-26T07:51:22.1234567Z exit code: 0
2026-11-26T07:51:22.1234567Z output:
catalog identity healthy: in_use=3 source_files=2 drift=0 blocked_in_use=0 deleted_in_use=0 ambiguous_in_use=0 not_ready=0
2026-11-26T07:51:30.7654321Z end catalog identity guard
```

`exit code: 1` 会在部署输出上同时打一条 `WARN: catalog identity guard exit=1; see <日志路径>`。这条 WARN 就是“部署本身成功了，但它把库存写成了身份阻断”的信号——正是本故障在部署侧的表现。

### 参数表

`-BackupRoot`、`-ServiceName`、`-Apply` 只属于修复工具；守卫只有前三个路径参数，且从不写盘。

| 参数 | 默认 | 什么时候要显式写 |
| --- | --- | --- |
| `-ConfigPath` | `<仓库根>\runtime\CPA-Core\config.yaml` | 配置文件不在默认位置 |
| `-StateDir` | `<config 所在目录>\.resource-catalog` | 状态目录被挪到别处 |
| `-AuthDir` | `config.yaml` 的 `oauth.auth-dir`，否则 `<config 所在目录>\auths` | 凭证目录不在配置声明的位置 |
| `-BackupRoot` | `<config 所在目录>\.catalog-backups` | 备份要落到别的盘 |
| `-ServiceName` | `LocalCPA` | Core 的 Windows 服务名不同 |
| `-Apply` | 关闭（干跑） | 确认干跑结果后才加 |

非默认位置的一次完整写法：

```powershell
powershell -NoProfile -File ops\catalog-seal-repair.ps1 -ConfigPath runtime\CPA-Core\config.yaml -Apply -BackupRoot runtime\CPA-Core\.catalog-backups
powershell -NoProfile -File ops\catalog-identity-guard.ps1 -ConfigPath runtime\CPA-Core\config.yaml
```

### 退出码速查

| 工具 | `0` | `1` | `2` |
| --- | --- | --- | --- |
| `ops\catalog-seal-repair.ps1` | 完成（干跑也算完成） | 写回后的自检失败 | 前置条件不满足，未写盘 |
| `ops\catalog-identity-guard.ps1` | 健康 | 有漂移，或有在用记录被标 `blocked`／`deleted`，或有记录无法唯一归属（`ambiguous`） | 前置条件不满足（含缺闸门锚点） |

### 前置条件失败对照

| 输出 | 含义 | 处理 |
| --- | --- | --- |
| `precondition failed: Windows service 'LocalCPA' is Running; ...` | 服务还在跑 | `Stop-Service LocalCPA` 后重跑 |
| `precondition failed: gate anchor missing: ...\config.yaml.gate-floor-v1` | 闸门锚点没跟配置一起过来 | 见第 7 节；不要自己造一个 |
| `precondition failed: catalog state missing: ...\catalog.json` | 状态目录不全 | 不要重建空目录，回滚或找人核对 |
| `precondition failed: seal key missing: ...\seal.key` | 状态目录不全 | 同上：`seal.key` 丢了就再也算不出原封，换新钥会让全部记录作废 |
| `self-check failed: ...` 且退出码 `1` | 写回后不一致 | 立即按第 5 节回滚 |

## 5. 回滚

修复前，工具已经把整个状态目录和闸门锚点复制到 `<config 所在目录>\.catalog-backups\<yyyyMMdd-HHmmss>`。回滚就是把这个备份原样还回去。目录内容：

```text
Name                      Length
----                      ------
catalog.json                2946
config.yaml.gate-floor-v1    230
gate-floor-v1                 20
seal.key                      32
```

步骤（仍然先停服务）：

```powershell
Stop-Service LocalCPA
$backup = 'runtime\CPA-Core\.catalog-backups\20261126-155122'
Copy-Item -LiteralPath "$backup\catalog.json", "$backup\seal.key", "$backup\gate-floor-v1" -Destination 'runtime\CPA-Core\.resource-catalog' -Force
Copy-Item -LiteralPath "$backup\config.yaml.gate-floor-v1" -Destination 'runtime\CPA-Core\config.yaml.gate-floor-v1' -Force
Start-Service LocalCPA
powershell -NoProfile -File ops\catalog-identity-guard.ps1
```

备份目录里还有别的文件时，用同样的方式一起还原。回滚后守卫会回到 `exit=1`（原状就是身份阻断），这是预期结果，不是回滚失败。

回滚的边界：

- 只允许整文件还原**工具自己写出的备份**。不要编辑 `catalog.json` 的字段，也不要凑一份新的。
- 回滚把记录目标、incarnation 和版本字段一起带回旧值，所以它会撤销修复后新增的一切目录状态。修完又做过管理操作的话，回滚等于把这些操作一起丢掉。
- 回滚不解决身份问题。它只把你送回到“修之前”，可以重跑干跑再试，或先按第 7 节把闸门锚点核对清楚。

## 6. 纪律

下面这些路径是本故障的唯一来源，绕开 Core 写路径碰它们就会重演：

- `runtime\CPA-Core\config.yaml`（以及它的闸门锚点 `config.yaml.gate-floor-v1`）
- `runtime\CPA-Core\auths\*.json`
- 资源目录状态目录本身（默认 `runtime\CPA-Core\.resource-catalog`）

规则：

1. **不要复制、改名、还原、重写**上面任何文件。改配置、改凭证走 Manager 面板，或走 Core 的 v8 管理写接口——这两条路径由 Core 自己落盘，物理身份由它自己控制。
2. 确实必须整目录搬迁、部署、回滚、同步或从备份恢复时，操作完必须立刻跑守卫，并把退出码记下来。**部署成功但守卫 `exit=1` 等于没修好。**
3. 两个部署脚本已经内置这一步（`ops\lib\CatalogGuardHook.ps1` 调 `ops\catalog-identity-guard.ps1`，把命令、退出码、原始输出追加进各自的 `deploy.log`），走这两个脚本时不要跳过。手工部署、手工同步、手工恢复不在此列，必须自己补跑。
4. 守卫退出码非 `0` 时，先当作资源身份阻断处理，再谈余额。
5. 不要为了让守卫变绿而删掉状态目录重建。空目录意味着全部记录重来，全部接入重新登记，代价远大于一次修复。

## 7. 闸门锚点必须跟着配置走

闸门锚点是 `<config 的完整路径>.gate-floor-v1`，即默认部署下的 `runtime\CPA-Core\config.yaml.gate-floor-v1`。它不是配置文件的附属注释，而是资源目录的初始化前置：

- 缺了它，Core 拒绝初始化资源目录，整个库存不可用；两个工具都会直接返回 `2`：
  ```text
  precondition failed: gate anchor missing: <仓库根>\runtime\CPA-Core\config.yaml.gate-floor-v1
  ```
- 任何搬动 `config.yaml` 的操作（部署、回滚、同步、换机恢复、改目录结构）都必须同时搬 `config.yaml.gate-floor-v1`，并且放在配置文件的同一目录、用同一个文件名拼法。
- 不要手工生成或修改锚点内容。它和状态目录里的 `gate-floor-v1` 账本是配套的，凭空造一个只会让两边对不上。
- 源文件封印只覆盖 `config.yaml` 和 `auths` 下的 `*.json`，锚点不参与 `file_seal` 计算；但工具的前置检查会检查它在不在，所以“搬配置不搬锚点”是本故障之外最容易踩的第二个坑。

## 8. 修完的重新登记

修复只重算封印并解除 `blocked`，不改任何凭证或配置内容。Core 起来之后会按磁盘上的实际内容重算凭证版本和配置版本：

- 内容确实变过的接入，会得到新的凭证/配置版本，它们此前登记的官方余额接入不再对得上，余额列仍会空——这需要在面板里为这些接入各重新登记一次官方余额登记。
- 内容没变的接入（例如只是被同步工具原样覆盖了一遍）版本不变，余额会直接恢复读数。

因此：修完先看守卫是否 `0`，再看余额列。若有行仍为空，先数一下这些行——**把数量报出来**（例如“重新登记 2 条”），再逐条重新登记官方余额登记。这个数量是内容变更的条数，不是修复漏掉的条数；只要守卫是 `0`，就不是修复失败。

## 9. 版本说明

本仓库不携带 `VERSION` 文件，`ops\` 下的脚本和本文档都不做版本号递增，也没有需要同步的版本常量。相邻子库的版本由各自的发布流程管理——管理面板仓库按自己的补丁号递增版本。改动本文档或 `ops\` 脚本时，不要顺手抬任何版本号。
