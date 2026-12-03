# COMSOL 批量求解与导出工具

## 计算红线

- 禁止用正式模型或其副本做计算测试。导出测试复用已有解。
- 确需求解时只用专用小模型，取最少验证点数。按完整参数组合核算点数、耗时和核数。求解、扫参、重划网格遵循工作区授权规则。

## 开发

- 面向公共电脑。改动接入 `run.bat` 调用的 `cli.ps1`，兼容 Windows PowerShell 5.1、远程控制台和不同 COMSOL 安装路径。
- `.ps1`、`.psd1` 用 UTF-8 BOM，`.bat` 用 ASCII、CRLF。
- 修改 `driver/ExportDriver.java` 后用 COMSOL 自带 JDK 编译为 Java 11，编译参数见 `update.ps1` 的 `Repair-Driver`。主类和内部类随源码提交。
- 新增运行文件时核对 `release.psd1` 清单、`pack.ps1` 打包和 `update.ps1` 安装。
- 离线发布包放在工具目录的 `dist/`，保留版本号。用 `update-offline.bat` 验证最高版本选择、校验失败退出和原包保留。

## 验证

- 用 PowerShell 5.1 解析脚本，从正式入口验证，优先用 `-Modules`、`-DryRun`。菜单须支持按键和重定向，空闲时不重画。队列须支持重开续跑。
- 本地通过后，仅请用户验证公共电脑特有行为，附版本、最短步骤和通过条件。

## 交付

- README 只写用途、入门步骤和文档入口。接口细节写入 `docs/API.md`，配方字段写入 `recipes/README.md`。
- 用户可见的改动同步 `CliVersion`、README 徽章和 `docs/API.md` 版本记录。
- 核对差异，只提交本次文件。默认推送 GitHub `origin/master`（公共电脑通过 `update.bat` 获取），回读远端提交号，交付版本、提交链接和实测范围。
