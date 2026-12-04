# Local CPA-Core deployment task

This is the local-only elevation bridge for Codex. It never targets yosef-server or any other host.

Register it once from an elevated PowerShell in `D:\WILL\AGENT\CPA`:

```powershell
& .\ops\register-local-cpa-core-deploy-task.ps1
```

The task is named `CPA-Local-Core-Deploy`, runs as the current user with the highest available run level, and launches the runner hidden and non-interactively. The runner delegates replacement to `deploy-local-cpa-core.ps1`, which verifies the backup, restarts the services, checks readiness, and restores the old Core on deployment failure. The Windows scheduler owns the run independently of the caller or the CPA connection.

After registration, Codex can trigger and wait for a deployment without its own process being elevated:

```powershell
& .\ops\invoke-local-cpa-core-deploy-task.ps1
```

For a Core-only release, pin the reviewed binary and its SHA-256 rather than selecting the newest build. The binary must be a regular file at `CPA-Core-ex\local-deploy-output-*\cli-proxy-api.exe`. This path ignores unrelated staged Manager, panel, Keeper, and plugin artifacts.

```powershell
& .\ops\invoke-local-cpa-core-deploy-task.ps1 -CoreBinary $reviewedCore -ExpectedSHA256 $reviewedSHA256 -QueueOnly
```

The wrapper result is written to `ops\local-cpa-core-deploy-task-result.json`; match `requestId`, `mode` and `source` with the queued request. The underlying deployment receipt, including a rollback result on failure, remains under `ops\local-core-redeploy-20261107\deploy-result.json`. After an interrupted trigger or wait, read the scheduler state and receipts before retrying. An orphaned `.claimed` request blocks another run until its outcome has been checked. The task does not resume Pi or Codex conversations.

## Full-stack mode

Without a pinned Core request the runner still selects the newest `CPA-Core-ex\local-deploy-output-*\cli-proxy-api.exe`. When `local-deploy-artifacts\manager\` holds a freshly built `cpa-manager-plus.exe` or `management.html`, or `local-deploy-artifacts\keeper\` holds a newer `cpa-usage-keeper.exe`, the runner switches to full-stack mode and calls `deploy-local-cpa-stack.ps1` instead. That script stops Manager → Usage Keeper → Core, replaces only the artifacts whose hash differs (Core, Manager, live panel, Usage Keeper), then starts them in the reverse order and health-checks 8317 / 8318 / 18317. A failed health check restores every replaced binary from the backup.

The panel file matters: `runtime\CPA-Manager-Plus\config.json` sets `panelPath` to `panel\management.html`, so the panel served by the live service comes from that file and not from the copy embedded in the binary. Deploy both or the UI silently keeps the old bundle. To deploy the same build at both Manager and Core panel entry points, pass `-PanelSource <management.html> -SyncCorePanel` to `deploy-local-cpa-stack.ps1`. It updates both panel files with rollback and compares both served HTTP bodies against the artifact hash. Receipts land in `ops\local-stack-redeploy\deploy-result.json` with backups under `ops\local-stack-redeploy\backup-<timestamp>\`.

Plugin DLLs follow the same staging rule: a rebuilt `local-deploy-artifacts\opencode\cpa-credential-opencode.dll` or `local-deploy-artifacts\qwen\cpa-credential-qwen.dll` that differs from the live copy under `runtime\CPA-Core\plugins\windows\amd64\` switches the runner to full-stack mode, so the services restart and Core loads the new plugin. Build the Qwen DLL with `python scripts\build-artifacts.py --core-source D:\WILL\AGENT\CPA\CPA-Core-ex` in `CPA-Qwen`. Do not copy a staged artifact by hand: the stack script backs up each replaced file and restores it when a health check fails.

Rebuild steps for a Manager change:

```powershell
cd D:\WILL\AGENT\CPA\CPA-Manager-Plus-ex
npm run test:web
npm run build
Copy-Item apps\web\dist\index.html apps\manager-server\internal\httpapi\web\management.html -Force
Copy-Item apps\web\dist\index.html D:\WILL\AGENT\CPA\local-deploy-artifacts\manager\management.html -Force
# rebuild cpa-manager-plus.exe into local-deploy-artifacts\manager\ too
& D:\WILL\AGENT\CPA\ops\invoke-local-cpa-core-deploy-task.ps1
```

Rebuild steps for a Usage Keeper change:

```powershell
cd D:\WILL\AGENT\CPA\CPA-Usage-Keeper-ex
npm --prefix web run build
$env:CGO_ENABLED = '1'
go build -trimpath -ldflags '-s -w' -o D:\WILL\AGENT\CPA\local-deploy-artifacts\keeper\cpa-usage-keeper.exe ./cmd/server/main.go
& D:\WILL\AGENT\CPA\ops\invoke-local-cpa-core-deploy-task.ps1
```

The live Keeper binary is `runtime\CPA-Usage-Keeper\cpa-usage-keeper.exe`; `CPAUsageKeeperService.exe` is only the service wrapper and must not be replaced. Vite clears `web\dist`, so restore the tracked `web\dist\.gitkeep` after a build.

## Versions

Every child repository derives its version from `VERSION` at its root: forks of a source project use `{source}+{own}` (Core `8.0.76+1.0.0`, Manager `1.14.10+1.0.0`, OpenCode plugin `0.2.2+1.0.0`, Usage Keeper `2.1.1+1.0.0`), while self-owned repositories use the plain own version (Aliyun Quota `0.1.1`, Qwen `0.1.1`). The generated Go constant is compiled into ordinary builds, so no `-X ...Version` flag belongs in local build commands.

Run `ops\update-versions.ps1 -BumpChanged` before committing a change and `ops\update-versions.ps1 -Check` before reporting completion; after merging a source repository a plain `ops\update-versions.ps1` refreshes the source part. Rebuild and deploy only when a shipped artifact changed, so the running services report the version that was actually delivered.
