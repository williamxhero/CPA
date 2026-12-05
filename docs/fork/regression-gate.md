# Fork 回归门禁（合并上游后）

本流程保证 CPA 五个 Ex 子库的自有行为在合并 upstream 后仍可被点名验证。实现入口：

| 阶段 | 命令 | 作用 |
| --- | --- | --- |
| blast | `ops/run-fork-regression.ps1 -Stage blast -Repos all` | 合并前：`upstream...HEAD` 与注册表保护文件求交，点名受影响需求 |
| l1 | `ops/run-fork-regression.ps1 -Stage l1 -Repos all` | 静态溯源：注册表、测试标记、forbid、渲染视图 |
| l2 | `ops/run-fork-regression.ps1 -Stage l2 -Repos all` | 各库全量测试；失败映射回需求 ID；输出 `runtime/regression/<UTC>/summary.*` |
| l3 | `ops/verify-fork-guards.ps1 -RepoPath <repo> -Priority P0` | 回退证明：优先 `git revert` 引入提交；不可分离时用 `upstream-washout` / `targeted-mutation` 替代证明，映射测试必须 assertion RED（基础设施失败不算） |

也可：`ops/run-fork-regression.ps1 -Stage all`（顺序 l1 → blast → l2）。L3 独立执行，避免与全量抢工作树。辅助探测：`ops/probe-fork-guard-commits.ps1`。

## 合并后固定步骤

1. `git fetch` 对应 upstream。
2. **合并前**跑 blast，阅读受影响需求。
3. 合并 upstream。
4. 跑 **l1 + l2**；红则按 summary 中的需求 ID 修复，或写入 `ops/regression-baseline.json`（必须含 `issue` + `reason`，不得用基线掩盖真回退）。
5. 对变更波及的 P0 跑 **verify-fork-guards**（或定期全量 P0）；`invalid-guard` 必须当场修测试/实现并重验，不得写假的 `guard.verified`。
6. `ops/update-versions.ps1 -BumpChanged` 后 `-Check`。
7. **全绿才 push**。

## 基线与 SKIP

- `ops/regression-baseline.json` 默认 `failures: []`。仅登记「本机不可跑」类失败，并引用 issue。
- L2 中显式 SKIP（如 Playwright/e2e、缺 Core SDK 的 Qwen 检查）写入 summary，**SKIP 不是通过**。
- Antigravity 专项按 #104 范围裁定排除：不计 PASS，单独报告排除。

## 注册表

每子库 `docs/fork/requirements.json` 为权威；`REQUIREMENTS.md` 由 `ops/check-fork-requirements.ps1 -Render` 生成。字段约定见 [requirements-schema.md](./requirements-schema.md)。

`guard.verified` 只由 L3 成功证明写入（`verify-fork-guards.ps1 -WriteGuard`），L1 不把空 `guard` 当成已证明。写入时附带 `proof_method`（`revert` / `upstream-washout` / `targeted-mutation`）、`command`、`result`；替代证明另写 `reason` 与 `upstream_ref`。历史不可干净 revert 时不得伪造 revert 证据。
