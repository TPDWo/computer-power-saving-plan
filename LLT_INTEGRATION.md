# PowerSavingPlan：外部工具箱联动说明

本文说明如何把 PowerSavingPlan 与 Lenovo Legion Toolkit（以下简称 LLT）等外部工具箱配合使用。程序只提供两个显式控制入口：`-On` 和 `-Off`，**不会**自动读取或修改 LLT 配置，也不会根据插拔电源适配器或供电模式自动启停、自动切换运行模式。

## 1. 先选择运行模式

打开“调整功耗”窗口，在“运行模式”卡片中选择：

- **纯手动（默认）**：只使用 `-On` / `-Off` 开关。运行中如果外部程序切换电源方案，仍会重新应用“动态省电”方案。
- **工具箱联动**：启动或重新联动时先等待显卡、显示参数和电源方案稳定，再进入反馈控制；运行中如果外部程序切换电源方案，主动让出并退出，不抢回方案。

模式保存在用户数据目录 `%LocalAppData%\PowerSavingPlan\linkage-settings.json`（架构版本 1）。文件不存在、损坏或模式值非法时，一律按纯手动处理并在日志中提示。保存使用原子写入，运行中修改后 worker 会在下一轮读取并切换规则。

## 2. 在 LLT 中手动配置调用

安装版推荐使用固定命令行入口 `PowerSavingPlan.exe`（安装目录默认 `C:\Program Files\PowerSavingPlan`）。在 LLT 的自动化（Automation）中，把调用本程序的 Run script 步骤放在对应流程的**最后**，确保电源模式、分辨率、DPI、刷新率、触控板、GPU/混合模式等所有切换步骤都已经执行完毕后再调用：

| LLT 流程 | 末尾调用的命令 | 说明 |
| --- | --- | --- |
| 电源连接（AC 接入） | `"C:\Program Files\PowerSavingPlan\PowerSavingPlan.exe" -Off` | 放在流程最后，关闭省电并恢复原电源方案 |
| 电源断开（使用电池） | `"C:\Program Files\PowerSavingPlan\PowerSavingPlan.exe" -On` | 放在流程最后，进入工具箱联动模式并等待环境稳定 |
| 外部显示器连接/断开（可选） | `"C:\Program Files\PowerSavingPlan\PowerSavingPlan.exe" -On` | 是否追加由用户决定；不追加时，联动模式检测到工具箱切走方案会主动让出并退出 |

如果 LLT 的 Run script 步骤只接受 PowerShell 脚本路径，也可以直接调用脚本（路径与安装目录一致）：

```text
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\Program Files\PowerSavingPlan\PowerSavingWorker.ps1" -On
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\Program Files\PowerSavingPlan\PowerSavingWorker.ps1" -Off
```

建议做法：

1. 先确认 LLT 中所有切换步骤已完成，再新增 Run script 步骤，并选择静默运行（RunSilently）。
2. 如果不希望等待脚本结束，可关闭“等待完成”（WaitUntilFinished），本程序仍会在后台完成启动或让出。
3. 便携版解压位置不固定，需要在 LLT 中重新配置当前解压目录下的 `PowerSavingPlan.exe` 路径；移动便携目录后同样需要更新。
4. 外部显示器流程如果不调用 `-On`：当电池流程启动的联动模式检测到电源方案被切走时，会保留外部当前方案、删除专用“动态省电”方案并退出，等待下一次显式 `-On`。

## 3. 联动模式运行规则

- **启动等待稳定**：worker 启动后先进入“等待环境稳定”阶段，不调整 CPU 上限、不做反馈调节、不在环境变化时反复重应用方案。每 5 秒检查一次环境快照（活动电源方案、独显状态、显示器数量/分辨率/刷新率/DPI/工作区），任意变化都会重置计时；连续 15 秒无变化后应用一次省电方案并开始反馈控制。最长等待 60 秒，超时记录一次警告并按当前状态启动。
- **重复 `-On` 重新联动**：联动模式运行中再次执行 `-On` 不会只提示“已在运行”，而是写入用户数据目录下的 `linkage-rearm.request`，worker 收到后清空旧样本并重新进入等待稳定阶段；若 worker 不健康则按正常流程启动。
- **运行中外部切换方案**：进入反馈控制后，如果检测到活动电源方案被外部程序切走，不再抢回；保留外部当前方案、删除专用“动态省电”方案、清理运行状态与事务、记录日志并发送一次通知，然后 worker 退出，等待下一次显式 `-On`。
- **独显或显示参数变化**：活动方案仍是省电方案时，重新进入等待稳定阶段，暂停反馈调节，连续 15 秒稳定后继续。
- **启动通知**：联动模式下“动态省电已开启”通知延迟到真正进入反馈控制后再发送。
- **可观测状态**：用户数据目录下的 `state.json` 包含 `LinkageMode`、`LinkagePhase`、`LinkageQuietUntilUtc`、`LinkageWaitReason`、`AppliedLinkageMode` 等字段；`logs\current-status.txt` 增加“运行模式”和联动等待/让出状态；等待时界面运行文案末尾显示“联动等待稳定”。

## 4. 约束与排查

- 程序不检测电源适配器插拔，也不读取供电模式来决定启停或切换模式；所有联动都由 LLT 显式调用 `-On` / `-Off` 触发。
- 正式配置 `settings.json` 与联动设置 `linkage-settings.json` 相互独立，修改运行模式不会改写功耗设置架构版本或修订号。
- 若执行 `-On` / `-Off` 提示需要管理员权限，会按原有机制请求提升。
- 如果运行状态异常，先执行 `-Off` 完成恢复；例如“工具箱联动已让出控制”通知出现后，需要省电时再显式执行 `-On`。
- 日志位于用户数据目录 `%LocalAppData%\PowerSavingPlan\logs\power-saving.log`，包含模式切换、等待稳定、超时、重新联动和让出记录。