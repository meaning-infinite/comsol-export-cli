<h1 align="center">COMSOL TUI</h1>

<p align="center">
  本机或远程批量求解，实时跟踪进度，取回结果。F3 配对，Ctrl+D 切换计算位置。
</p>

<p align="center">
  <a href="docs/API.md#7-变更记录"><img alt="版本 v2.13.0" src="https://img.shields.io/badge/version-v2.13.0-70DCC5?style=flat-square"></a>
  <img alt="Windows PowerShell 5.1" src="https://img.shields.io/badge/Windows-PowerShell%205.1-87B7FA?style=flat-square">
  <img alt="COMSOL 6.1–6.4" src="https://img.shields.io/badge/COMSOL-6.1%E2%80%936.4-F2BE70?style=flat-square">
</p>

<p align="center">
  <a href="https://github.com/meaning-infinite/comsol-export-cli/archive/refs/heads/master.zip"><strong>下载 ZIP</strong></a>　·　
  <a href="assets/terminal-create.png">工作区</a>　·　
  <a href="assets/terminal-archive.png">模型归档</a>　·　
  <a href="assets/terminal-settings.png">更新设置</a>　·　
  <a href="recipes/README.md">配方指南</a>　·　
  <a href="docs/API.md">命令行参考</a>
</p>

![作业进度页。金色为求解，绿色为导出，右侧显示本阶段预计完成时刻。作业与 CPU 数据为模拟示例。](assets/terminal-progress.png)

<p align="center"><sub>金色为求解，绿色为导出。顶部显示整组 CPU 占用率，作业行显示平均占用的逻辑核数。界面预览使用模拟数据。</sub></p>

## 第一次运行

1. 解压下载的 ZIP。在工具文件夹的同级目录新建 `models/`，把 `.mph` 模型放进去。
2. 双击工具文件夹里的 **`run.bat`**。按 `M` 切换「求解并导出」「仅求解」「仅导出」。
3. 用 `↑` `↓` 或 `W` `S` 移动，空格多选。按 `Tab` 切换模型、配方和 CPU 组。仅求解会跳过配方。
4. 在任意分区按 **`Enter`** 提交并查看进度。要接着建下一批，按 **`Ctrl+Enter`** 提交并留在工作区。

提交成功后，已选模型会清空，配方和 CPU 组保留。

已求解模型保存在 `models/solved/`。工具旁会自动创建 `output/`，按模型名存放导出结果和日志。

## 远程计算

- **控制端**发起作业。按 `F3` 复制邀请，在**计算端**按 `F3` 选择「计算端」并授权一次。
- **控制端**按 `Ctrl+D` 选择「远程计算」，按 `Enter` 提交。导出后自动取回，进度页按 `D` 可单独下载。
- 两端按 `F4` 选线路。**校园直连**先在控制端恢复，再在计算端恢复。**飞连 / VPN** 先在计算端选接收网卡、复制线路，再由控制端粘贴。两端需有可互访的网络。
- `F6` 管理权限。计算端可关闭本窗口进度共享，其他窗口的作业保持隔离。
- 联机后按 `F2` 可手动发送或接收单个文件。仅人工可用，Agent 不可操作；流式传输，不设单文件大小上限，两端显示进度条；重名自动加序号，不覆盖已有文件。
- [Agent 接入与权限](docs/API.md#agent)默认关闭。

## 常用操作

| 想做什么 | 怎么操作 |
| --- | --- |
| 切换页面 | `N` 工作区，`P` 作业进度，`G` 模型归档。进度页按 `H` 查看历史 |
| 刷新工作区 | 点击「工作区」或按 `N`，自动重新读取模型、已求解模型和配方，保留未变动项的选择 |
| 排查核数波动和等待 | 在结果目录的 `log/` 查看 [作业日志](docs/API.md#610-作业日志)。`performance.csv` 记录逐秒采样，`events.jsonl` 记录排队、启动和结束等事件 |
| 排查掉线、延迟和传输慢 | 在两端各自的 `%LOCALAPPDATA%\comsol-export\logs\software\` 查看[软件日志](docs/API.md#软件日志) |
| 查看作业数量 | 进度页按提交时间从新到旧排列。右侧显示累计提交数，底栏「历史」显示已结束作业数 |
| 移除已完成、已终止的作业 | 进度页按 `Del` 移除，`U` 撤销。保留历史、模型和结果 |
| 归档源模型 | 在工作区选择模型（可多选），或在进度页选择已结束的作业。按 `R` 再按 `Y`，移至 `models/archive/` |
| 恢复到工作区 | 按 `G`，选择归档模型，按 `Enter` 再按 `Y`。同名文件自动加编号 |
| 求解后自动归档 | 按 `F2` 开启「自动归档已求解完成的模型」。默认关闭。快捷方式只移动链接，解文件仍在 `models/solved/` |
| 关窗口，稍后再看 | `Q` 退出，后台继续计算。重开后自动接回未完成作业 |
| 检查更新 | `F2` → 立即检查。优先用 `dist/` 里的离线更新包，联网默认直连 GitHub，可切换为镜像优先 |

Windows 窗口默认最大化，保留任务栏。按 `F11` 还原或最大化。纯终端用 `run.bat -Console`，公共电脑可双击 `CPU-Check.bat` 验证 CPU 分组。面向 COMSOL 6.1–6.4，已在 6.2 和 6.4 实测导出。

[离线更新与安装](docs/API.md#67-结果交接与安装) · [全部快捷键](docs/API.md#23-交互键) · [更新记录](docs/API.md#7-变更记录)
