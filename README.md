<h1 align="center">COMSOL 控制中台</h1>

<p align="center">
  一台电脑管理多台计算端，也能接收多台控制端的作业。按 Ctrl+D 选择提交目标。
</p>

<p align="center">
  <a href="docs/API.md#7-变更记录"><img alt="版本 v3.2.0" src="https://img.shields.io/badge/version-v3.2.0-70DCC5?style=flat-square"></a>
  <img alt="Windows PowerShell 5.1" src="https://img.shields.io/badge/Windows-PowerShell%205.1-87B7FA?style=flat-square">
  <img alt="COMSOL 6.1–6.4" src="https://img.shields.io/badge/COMSOL-6.1%E2%80%936.4-F2BE70?style=flat-square">
</p>

<p align="center">
  <a href="https://github.com/meaning-infinite/COMSOL-Control-Hub/archive/refs/heads/master.zip"><strong>下载 ZIP</strong></a>　·　
  <a href="https://github.com/meaning-infinite/COMSOL-Control-Hub/releases/latest">离线更新包</a>　·　
  <a href="docs/API.md#连接和进度">设备与线路</a>　·　
  <a href="recipes/README.md">配方指南</a>　·　
  <a href="docs/API.md">命令行参考</a>
</p>

![设备列表。光子实验室 01 是计算目标，光标停在 02。](assets/terminal-devices.png)

<p align="center"><sub>绿色勾选标记当前提交目标，蓝色箭头标记光标位置。图中设备、版本、延迟和进度均为模拟示例。</sub></p>

## 第一次运行

1. 解压下载的 ZIP。在工具文件夹的同级目录新建 `models/`，把 `.mph` 模型放进去。
2. 双击工具文件夹里的 **`run.bat`**。按 `M` 切换「求解并导出」「仅求解」「仅导出」。
3. 用 `↑` `↓` 或 `W` `S` 移动，空格多选。按 `Tab` 切换模型、配方和 CPU 组。仅求解会跳过配方。
4. 在任意分区按 **`Enter`** 提交并查看进度。要接着建下一批，按 **`Ctrl+Enter`** 提交并留在工作区。

提交成功后，已选模型会清空，配方和 CPU 组保留。

已求解模型保存在 `models/solved/`。工具旁会自动创建 `output/`，按模型名存放导出结果和日志。

## 连接多台设备

1. **添加设备**　在提交作业的电脑按 `F3`，选「本机作为控制端」，选择网卡，复制邀请。在运行 COMSOL 的电脑按 `F3`，选「本机作为计算端」并授权。每新增一条连接，两端重复一次。旧配对会自动加载。
2. **选择目标**　按 `Ctrl+D` 或点击右上角设备名。选本机或在线计算端，按 `Enter` 切换。回到工作区核对右上角名称，再按 `Enter` 提交。其他连接继续同步进度并自动取回结果。
3. **管理设备**　列表显示各端当前运行的中台版本。用方向键选中一行。按 `R` 改名，`M` 管理，`F4` 选线路，`F6` 管权限。控制端也有自己的条目，可单独授权和断开。

本机 Agent 可通过 MCP 比较已授权计算端的 CPU 占用、空闲逻辑核和排队情况。双方升级到 v3.2.0 或更高版本后，可在两端分别按 `F6` 授予对应设备更新权限，让 Agent 按设备 ID 更新计算端中台。

按 `F2` 可在联机时安装本机更新。后台作业继续运行，窗口短暂重启后自动重连并恢复原计算目标。

进度页按 `D` 下载、`O` 打开结果。选定在线计算端后，按 `F2` 手动收发文件。[远程目录和权限](docs/API.md#连接和进度) · [Agent 接入](docs/API.md#agent)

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

桌面窗口就绪后，双击启动时的命令行窗口会自动退出。桌面窗口默认最大化，保留任务栏。按 `F11` 还原或最大化。纯终端用 `run.bat -Console`，公共电脑可双击 `CPU-Check.bat` 验证 CPU 分组。面向 COMSOL 6.1–6.4，已在 6.2 和 6.4 实测导出。

[离线更新与安装](docs/API.md#67-结果交接与安装) · [全部快捷键](docs/API.md#23-交互键) · [更新记录](docs/API.md#7-变更记录)
