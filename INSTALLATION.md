# PowerSavingPlan：安装、修复与卸载说明

本项目所有运行脚本都根据自身所在位置定位程序目录；配置、日志、运行状态等可写数据统一放在用户数据目录 `%LocalAppData%\PowerSavingPlan`。安装包默认把程序放到 `C:\Program Files\PowerSavingPlan`。

## 脚本一览

- `Install.ps1`：安装集成，创建/更新开始菜单快捷方式和当前用户协议注册；可选创建桌面快捷方式。
- `Repair.ps1`：修复入口，与安装使用同一套幂等逻辑，适合修复快捷方式、协议或迁移程序目录后重建入口。
- `Uninstall.ps1`：移除指向当前程序副本的快捷方式和协议注册，不删除程序文件、用户配置或日志，也不修改电源方案。
- `InstallMaintenance.ps1`：以上三个入口共用的实现模块，日常无需直接运行。
- `ImportLegacyData.ps1`：从旧程序目录导入功耗设置、联动设置、控制算法记忆和日志；不导入运行状态、事务、请求标记或通知队列。
- `PathConfig.ps1`：统一解析程序目录与用户数据目录；本地测试可通过环境变量 `POWER_SAVING_PLAN_DATA_ROOT` 指向绝对路径，提权进程会忽略该覆盖。

## 安装版

运行 `PowerSavingPlan-Setup-1.0.0.exe`。安装程序会：

1. 在复制文件前检查 `%LocalAppData%\PowerSavingPlan\state.json` 和 `power-plan-transaction.json`；存在时阻止安装并提示先执行 `PowerSavingPlan.exe -Off`。
2. 清理 `{app}` 程序目录中的旧程序文件（不触碰用户数据目录），把白名单文件安装到 `C:\Program Files\PowerSavingPlan`。
3. 以原用户身份运行 `Install.ps1 -SkipProjectShortcut`，创建当前用户开始菜单快捷方式 `PowerSavingPlan.lnk` 并注册协议 `powersavingplan`。
4. 如安装向导中填写了旧版程序目录（或命令行传入 `/IMPORTFROM="<旧目录>"`），调用 `ImportLegacyData.ps1` 导入尚不存在的稳定配置与日志。
5. 在“设置 → 应用 → 已安装的应用”中注册卸载入口。

安装版仅保留最小注册表项：

1. `HKCU\Software\Classes\powersavingplan`：默认值 `URL:PowerSavingPlan`、`URL Protocol` 空字符串、`DefaultIcon` 指向 `PowerSavingIcon.ico`、`shell\open\command` 指向 `PowerSavingPlan.exe`（路径正确加引号）。
2. Inno Setup 写入的系统卸载信息。

开始菜单和桌面快捷方式是 `.lnk` 文件，不属于注册表项；桌面快捷方式默认不勾选。

用户数据位于：

```text
%LocalAppData%\PowerSavingPlan
```

文件包括 `settings.json`、`linkage-settings.json`、`control-memory.json`、`state.json`、`power-plan-transaction.json`、请求标记、`logs\power-saving.log`、`logs\current-status.txt`、`logs\sensor-samples.csv` 和 `notification-queue\`。程序目录只保留脚本、图标、说明文档和 `PowerSavingPlan.exe`，不写入配置、日志或状态。

快捷方式与协议命令优先指向 `PowerSavingPlan.exe`；如果程序目录中没有该可执行文件（例如从源码目录直接运行脚本），则回退指向同目录的 `OpenPowerControl.vbs`。两个 VBS 启动器保持 UTF-16 LE BOM + CRLF，通过 `WScript.ScriptFullName` 定位同目录的 `PowerControlUi.ps1`。

## 手动安装、修复与迁移

在程序目录打开 PowerShell：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\Install.ps1"
```

需要桌面快捷方式时增加 `-DesktopShortcut`；安装程序调用时带有 `-SkipProjectShortcut`（当前版本不再在程序目录创建快捷方式，该参数保留用于兼容安装器调用）：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\Repair.ps1" -DesktopShortcut
```

默认会创建/更新：

1. 当前用户开始菜单快捷方式 `PowerSavingPlan.lnk`。
2. 按需创建当前用户桌面快捷方式 `PowerSavingPlan.lnk`。
3. 当前用户协议 `HKCU\Software\Classes\powersavingplan`。

复制程序目录到新路径后，在新路径运行 `Repair.ps1` 会把开始菜单快捷方式、桌面快捷方式（如存在）和协议改指向新路径，并输出原指向路径。若存在指向其他程序的同名快捷方式或协议，脚本会保留并提示其由其他程序接管。

## 便携版

`PowerSavingPlan-Portable-1.0.0.zip` 解压到任意目录后直接使用，不写注册表、不创建快捷方式、不注册协议、不写卸载项。数据仍写入 `%LocalAppData%\PowerSavingPlan`。

已知限制：

- 未注册协议时，系统 Toast 的“调整功耗”按钮无法打开程序。
- 手动运行 `Repair.ps1` 会写入当前用户协议和开始菜单快捷方式，之后不再是零注册表状态；移动便携目录后需重新运行 `Repair.ps1`。
- 便携版需要快捷方式或协议入口时，可手动运行 `Repair.ps1`。

## 导入旧版数据

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\ImportLegacyData.ps1" -LegacyRoot "<旧程序目录>" -DataRoot "<可选：目标数据目录>"
```

映射关系：

| 旧文件 | 新目标 |
| --- | --- |
| `功耗设置.json` | `settings.json` |
| `联动设置.json` | `linkage-settings.json` |
| `控制算法记忆.json` | `control-memory.json` |
| `日志\省电日志.txt` | `logs\power-saving.log` |
| `日志\省电日志_旧.txt` | `logs\power-saving.old.log` |
| `日志\采样记录.csv` | `logs\sensor-samples.csv` |
| `日志\采样记录_旧.csv` | `logs\sensor-samples.old.csv` |

规则：

- 目标文件已存在时跳过，不覆盖新版本配置。
- 旧配置先通过统一校验；无效文件跳过并报告原因，不影响其他有效文件导入。
- 不导入 `state.json`、`power-plan-transaction.json`、停止/重联动/显示请求、界面就绪标记、状态文本或通知队列。

## 卸载

如动态省电正在运行，先手动执行 `-Off` 停止并恢复原电源方案，再卸载：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\Uninstall.ps1"
```

安装版卸载器会先检查 `%LocalAppData%\PowerSavingPlan\state.json` 和 `power-plan-transaction.json`，存在时阻止卸载并提示先执行 `PowerSavingPlan.exe -Off`；正常卸载时调用 `Uninstall.ps1 -DataRoot "%LocalAppData%\PowerSavingPlan"`，只删除确实指向当前程序副本的快捷方式和协议注册，然后由安装器删除程序目录，保留 `%LocalAppData%\PowerSavingPlan` 中的配置、算法记忆和日志。

安全边界：

- 卸载脚本不会自动停止省电或修改电源方案。
- 若快捷方式或协议已指向其他程序，则保留并明确提示。
- 不删除程序目录中的源码/文档（安装器卸载时由安装器处理），也不删除用户数据目录。
- 重复执行卸载不会报错，已不存在的项视为已清理。

## 权限边界

- 托盘界面和调节窗口保持普通用户权限；后台 worker 按需请求管理员权限。
- worker 需要启动托盘时，先通过 `explorer.exe` 桌面 Shell 启动普通权限的 `StartPowerTray.vbs`；若失败，则通过 Windows 任务计划的 COM 接口临时注册一个“当前用户、交互式令牌、最低权限（Limited）”任务来启动，启动后立即删除临时任务。
- 两种安全方式都失败时，worker 启动流程会报错并回滚，不会回退为从管理员进程直接启动 `wscript.exe`。
- 管理员自提权从安装目录内的 `PowerSavingWorker.ps1` 启动并只写入当前用户的 `%LocalAppData%\PowerSavingPlan`；测试用数据目录环境变量在提权进程中会被忽略。

## 排查

- 双击快捷方式提示找不到 `PowerControlUi.ps1`：说明快捷方式或启动器指向了不完整的程序目录，请重新安装或运行 `Repair.ps1`。
- 协议没有打开窗口：在当前程序目录运行 `Repair.ps1` 重新写入 `HKCU\Software\Classes\powersavingplan`；如果另一个副本最后执行过修复，协议会指向那个副本。
- 卸载或安装提示存在运行状态或事务：按提示先执行 `PowerSavingPlan.exe -Off`，确认活动电源方案已恢复后再继续。
- 手动安装/修复/卸载只操作当前用户目录（`HKCU` 和当前用户快捷方式）；安装程序安装到 Program Files 时需要管理员权限，快捷方式、协议注册和旧数据导入会以原用户身份执行。
- 通过系统“已安装的应用”卸载时，卸载器以管理员权限调用 `Uninstall.ps1` 清理快捷方式和协议；标准同账户 UAC 提权下 `HKCU` 与当前用户快捷方式路径一致。如果输入了另一个管理员账户的凭据完成卸载，原用户的快捷方式和 `HKCU\Software\Classes\powersavingplan` 可能需要手动清理。