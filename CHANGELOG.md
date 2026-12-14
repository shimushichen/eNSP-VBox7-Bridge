# Changelog

## 1.1.0 - 2026-12-14

新增驱动隔离工作流与免重启热启动支持。

- 新增 `scripts/Set-VBoxDriverState.ps1` 与桌面端「驱动隔离」页面，独立管理 Oracle VirtualBox（5 项：`VBoxSup`、`VBoxNetLwf`、`VBoxNetAdp`、`VBoxUSBMon`、`VBoxSDS`）与可选 MuMu（`MuMuVMMDrv`）驱动组
- 停用时仅通过 `sc.exe config` 设为 `Start=4`（下次开机不加载，不强行热卸载内核驱动，保留 `oracle_VBoxNetLwf` 桥接绑定），恢复时按 `%ProgramData%\eNSP-VBox7-Bridge\driver-baseline.json` 还原并自动免重启热启动（含 `VBoxNetAdp` PnP 设备重启与 `VBoxNetLwf` 桥接过滤加载）
- 补齐基线防污染护栏、运行中 VM/业务进程拦截、空载 `VBoxSDS`/`VBoxSVC` 温和停止与失败逆序回滚
- 联动 `Install.ps1`：修复重复卸载误判原始 `.orig.bak` 文件的幂等 Bug；卸载兼容层自动停用 VBox 驱动组，重新部署时自动按基线恢复并热启动
- 联动 `Check.ps1`、`Set-VBoxComMode.ps1`、`Use-HCL.ps1`：追加驱动状态摘要并在驱动停用时提前给出清晰提示
- 优化宿主 `Program.cs`：`SendStatus()` 改为异步执行并彻底移除启动时的 COM 激活调用，避免打开工作台自动拉起 `VBoxSVC.exe`

## 1.0.0 - 2026-11-04

首个公开版本。

- eNSP 32 位 `VBox52.dll` 兼容层部署、检查和卸载
- HCL 5.10.3 的 VirtualBox 7.2 `gen_py` API Shim
- Oracle / eNSP(MuMu) COM 模式手动切换
- HCL 启动工作流：自动切换 Oracle、启动 HCL、退出后恢复 eNSP
- 单文件 .NET 8 + WebView2 图形安装器
- 中文日志翻译、环境检测、备份与回滚
