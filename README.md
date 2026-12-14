# COMSOL 批量求解与导出工具

<p align="center"><img src="assets/banner.png" alt="COMSOL" width="640"></p>

在 Windows 终端里批量求解 COMSOL 模型，导出数据表、光谱和场图。可以只求解并保存模型，也可以直接导出已有解。

[![版本](https://img.shields.io/badge/version-v1.24.0-2AA0B0)](https://github.com/meaning-infinite/comsol-export-cli/releases) · 运行环境：Windows PowerShell 5.1，面向 COMSOL 6.1–6.4（6.2、6.4 已实测导出）。

## 快速开始

1. 下载并解压本仓库，在工具文件夹旁创建 `models/`，放入 `.mph` 模型。
2. 双击 `run.bat`。按 `M` 切换「求解并导出」「仅求解」「仅导出」。
3. 用 `↑` `↓` 或 `W` `S` 移动，空格多选。按 `Tab` 切换模型、配方和 CPU 组，在 CPU 组按 `Enter` 启动。仅求解会跳过配方。
4. 按 `P` 看进度，`H` 看历史，`N` 回到新建。完成项可按 `Del` 移出列表，按 `U` 撤销。`Q` 退出后作业继续运行，重开自动接回未结束的作业。
5. 已求解模型在 `models/solved/`，导出结果在 `output/`，运行日志在 `output/<模型名>/log/`。

[新建页示例](assets/terminal-create.png) · [进度页示例](assets/terminal-progress.png) · [设置页示例](assets/terminal-settings.png)（模拟作业与更新）

公共电脑验证自动选组，双击 `CPU-Check.bat`。自检使用短时探针，无需模型或 COMSOL 许可证。

## 更新

按 `F2` 或点击右下角打开设置。默认先查离线包，再查 GitHub。有新版时右下角高亮，选择「安装并重启」即可。自动安装默认关闭。更新后自动回到原作业列表。

将发布 ZIP 原样放进工具文件夹下的 `dist\`（首次可新建），双击同级的 `update-offline.bat`。窗口显示所选版本和单行更新动画，看到「完成」即可关闭。

v1.18.2 及更早安装首次使用时，先将本版的 `update-offline.bat` 和 `update.ps1` 复制到旧工具文件夹，替换旧的 `update.ps1`。以后只需复制 ZIP。

[配方说明](recipes/README.md) · [命令行参考](docs/API.md)
