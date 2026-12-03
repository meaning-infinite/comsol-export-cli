# COMSOL 批量求解与导出工具

<p align="center"><img src="assets/banner.png" alt="COMSOL" width="640"></p>

在远程或公共电脑上批量运行 COMSOL 模型，自动导出数据表、光谱和场图。已有求解结果的模型可以直接导出。关闭窗口后，后台求解仍会继续，重新打开即可查看进度。

[![版本](https://img.shields.io/badge/version-v1.18.1-2AA0B0)](https://github.com/meaning-infinite/comsol-export-cli/releases) · 运行环境：Windows PowerShell 5.1，面向 COMSOL 6.1–6.4（6.2、6.4 已实测导出）。

## 快速开始

1. 下载并解压本仓库，在工具文件夹旁创建 `models/`，放入 `.mph` 模型。
2. 双击工具文件夹里的 `run.bat`，选择「求解并导出」或「导出模式」，再选择模型和配方。配方决定要导出哪些结果。
3. 完成后，打开与工具文件夹同级的 `output/`，按模型名称取回结果。

<p align="center"><img src="assets/progress-compact.png" alt="控制台显示各模型的求解进度与预计剩余时间" width="780"></p>

公共电脑验证自动选组，双击 `CPU-Check.bat`。自检使用短时探针，无需模型或 COMSOL 许可证。

[配方说明](recipes/README.md) · [命令行参考](docs/API.md)
