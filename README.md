# PowerSavingPlan

Windows 动态省电与功耗目标调节工具，提供中文 WPF 功耗调节窗口、托盘常驻、后台省电 worker，以及 Lenovo Legion Toolkit（LLT）等外部工具箱可调用的显式命令行入口。

## 主要特性

- **纯手动控制**：只通过 `-On` 开启、通过 `-Off` 关闭并恢复原电源方案；不检测电源适配器插拔或供电模式，也不自动切换运行模式。
- **程序与数据分离**：程序文件与只读资源位于安装目录；功耗设置、联动设置、控制算法记忆、日志和运行状态位于用户数据目录 `%LocalAppData%\PowerSavingPlan`。
- **固定命令行入口**：安装版提供 `PowerSavingPlan.exe -On` / `PowerSavingPlan.exe -Off`，方便外部工具箱配置。
- **权限边界**：托盘与调节窗口以普通用户权限运行；后台 worker 按需请求管理员权限，不把界面进程提权。
- **协议入口**：新协议 `powersavingplan://adjust`，对应 `HKCU\Software\Classes\powersavingplan`。安装版写入协议和系统卸载信息；便携版不写注册表。
- **托盘菜单**：右键提供“调整功耗”和“关闭程序”。关闭程序时，如果后台省电仍在运行，会先写入停止请求让 worker 恢复原电源方案，再退出托盘。

## 版本记录

- **1.0.1（2026-12-18）**：托盘右键新增“关闭程序”，并统一为与主窗口一致的圆角卡片菜单；修正界面脚本未解析停止请求路径的问题。启动时仍沿用上次保存的功耗设置，从未保存过设置时使用 18W 默认值。

## 安装版

运行发布目录中的安装程序：

```text
PowerSavingPlan-Setup-1.0.1.exe
```

默认安装位置：

```text
C:\Program Files\PowerSavingPlan
```

用户数据位置（配置、日志、运行状态）：

```text
%LocalAppData%\PowerSavingPlan
```

安装程序会创建开始菜单快捷方式 `PowerSavingPlan.lnk`、应用图标、系统卸载入口和当前用户协议注册，桌面快捷方式为可选任务（默认不勾选）。安装时可选择旧版程序目录导入配置与日志；只导入目标位置尚不存在的稳定数据，不导入运行状态、事务或请求标记。覆盖安装只清理 `{app}` 程序目录，不会触碰用户数据目录；检测到运行状态或待恢复事务时会阻止安装并提示先执行 `PowerSavingPlan.exe -Off`。

## 便携版

发布目录同时提供解压即用的压缩包：

```text
PowerSavingPlan-Portable-1.0.1.zip
```

解压后进入 `PowerSavingPlan-1.0.1` 文件夹，直接双击 `PowerSavingPlan.exe` 打开界面，也可以使用同目录的 `PowerSavingPlan.exe -On` / `-Off`。便携版默认不写注册表、不创建快捷方式、不注册协议、不写卸载项，数据仍保存到 `%LocalAppData%\PowerSavingPlan`。

便携版限制：未注册协议时，系统通知（Toast）上的“调整功耗”按钮无法打开程序。需要该按钮时，可在当前用户下手动运行程序目录中的 `Repair.ps1` 做可选注册；注册后即不再属于零注册表状态，移动便携目录后需要重新运行 `Repair.ps1`。

## 命令行入口

```text
"C:\Program Files\PowerSavingPlan\PowerSavingPlan.exe" -On
"C:\Program Files\PowerSavingPlan\PowerSavingPlan.exe" -Off
```

不带参数运行 `PowerSavingPlan.exe` 会打开功耗调节窗口。CLI 模式等待 PowerShell 脚本完成并返回对应退出码；未知参数或同时使用 `-On` 与 `-Off` 返回 2。详细外部工具箱配置参见 [LLT_INTEGRATION.md](LLT_INTEGRATION.md)。

## 从源码运行与维护

- 运行环境：Windows 11 x64，Windows PowerShell 5.1，.NET Framework 4.x，WPF。
- 生产脚本：`PowerControlUi.ps1`（界面/托盘）、`PowerSavingWorker.ps1`（worker 与控制命令）、`PathConfig.ps1`（路径解析）。
- 安装/修复/卸载：`Install.ps1`、`Repair.ps1`、`Uninstall.ps1`，详见 [INSTALLATION.md](INSTALLATION.md)。
- 旧数据导入：`ImportLegacyData.ps1 -LegacyRoot "<旧程序目录>"`。
- 本地开发/测试可通过环境变量 `POWER_SAVING_PLAN_DATA_ROOT` 将数据目录临时指向绝对路径；提权进程会忽略该覆盖，始终使用当前用户的 `%LocalAppData%\PowerSavingPlan`。

## 构建安装包与便携包

需要先安装 Inno Setup 6，并确保已安装 .NET Framework 4.x。然后运行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\build\BuildPackage.ps1" -Version 1.0.1
```

脚本会使用 Windows 自带的 `csc.exe` 编译 `PowerSavingPlan.exe`，按固定白名单暂存运行文件，然后生成：

- `build\dist\portable\PowerSavingPlan-Portable-1.0.1.zip`
- `build\dist\installer\PowerSavingPlan-Setup-1.0.1.exe`
- `build\dist\SHA256SUMS.txt`

两种产物共用同一份白名单文件集合，不会包含测试脚本、历史备份 JSON、日志、优化大纲、工作台交接文档、快捷方式或构建源代码。

## 开源许可与代码签名

本项目使用 MIT License。

本项目使用 SignPath.io 提供的免费代码签名，证书由 SignPath Foundation 颁发（free code signing provided by SignPath.io, certificate by SignPath Foundation）。在签名接入完成前，已发布的安装包和便携版 exe 尚未签名，Windows SmartScreen 可能提示未知发布者。

## 安全说明

- 程序不会自动关闭应用、改变屏幕亮度或修改 LLT 配置。
- 所选瓦数是控制目标（软上限），不是硬件功耗墙；基础功耗高于目标时仅通知并继续使用其他可控手段。
- 安装和卸载不会自动执行 `-On` / `-Off`，检测到运行状态或待恢复事务时会提示先手动执行 `-Off`。
- 卸载保留用户数据目录 `%LocalAppData%\PowerSavingPlan`，除非用户另行明确清理。