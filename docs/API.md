# COMSOL 导出 CLI · API 文档

> 最后更新：2026-12-14 · 对应 v1.23.0 · COMSOL 侧 API 见 [COMSOL-API.md](COMSOL-API.md)
> 接口与内部约定的参考手册，随版本持续更新。使用说明见 [README.md](../README.md)，配方写法见 [recipes/README.md](../recipes/README.md)。

## 1. 分层与调用链

```
run.bat  →  cli.ps1  →  job.properties  →  ExportDriver.java  →  handler  →  output/<模型名>/
             │                                    │
             └── queue.json（调度/状态）           └── output/<模型名>/log/{solved,exporting,exported}
```

| 层 | 文件 | 职责 | 不做什么 |
|---|---|---|---|
| 入口 | `run.bat` | `chcp 65001` + 调 `cli.ps1` | — |
| 同屏终端 | `driver/ConsoleUi.cs`、`driver/ConsoleUi.ps1` | 处理按键、滚动、CPU 采样与队列快照 | 不直接运行模型 |
| 作业准备 | `driver/Submission.ps1` | 共用模型、配方、输出名和选组校验 | 不写队列 |
| 编排 | `cli.ps1` | 选模型/配方、写作业文件、调度队列、画界面、核对进程身份 | 不碰模型内容 |
| 作业约定 | `job.properties` | 一次求解 + 若干导出块 | 不含逻辑 |
| 驱动 | `driver/ExportDriver.java` | 读取内存模型、按块导出、写交付清单和标记 | 不改参数/网格 |
| 导出块 | handler | 每类导出一种实现 | 互不知道彼此 |

## 2. CLI 接口（cli.ps1）

双击 `run.bat` 进入同屏终端。新建页和进度页右上角均显示当前版本。普通启动沿用当前窗口，不移动、不缩放。旧宿主不支持终端颜色控制时自动使用经典菜单。管道、重定向和已有的命令行调用继续使用原来的参数和编号。

### 2.1 参数

| 参数 | 类型 | 说明 |
|---|---|---|
| `-Models <dir>` | string | 模型目录，默认 `<根>\models`（不存在则回退 `<根>\model`） |
| `-Recipe "A,B"` | string[] | 接受单个名称、逗号分隔的多个名称或 PowerShell 字符串数组。重复名称只执行一次。 |
| `-ModelIndex <n>` | string | 直接指定第 n 个模型或 `a`（全部），默认空 = 交互 |
| `-ComsolPath <path>` | string | 指定 `comsolbatch.exe`，覆盖本机配置 |
| `-Setup` | switch | 配置菜单：COMSOL 路径 / 模型目录 / 重新扫描 |
| `-DryRun` | switch | 只打印作业与导出块；不写队列、不启动计算、不弹确认 |
| `-Resume` | switch | 跳过选择，直接调度队列里未完成的作业 |
| `-Mode` | string | `solve` 求解并导出，`solve-only` 仅求解，`export` 仅导出，`watch` 只读监视 |
| `-Classic` | switch | 作为第一个参数传入，保留原菜单和逐个分配 CPU 组等高级选项 |
| `-KillJob <ID>` | string | 按稳定作业目录名终止。纯数字沿用队列历史序号。 |
| `-ProgressStyle <1\|2\|3>` | string | 进度显示样式，默认 `2`；环境变量 `COMSOL_EXPORT_STYLE` 覆盖；配置 `ProgressStyle` 次之 |
| `-CpuCheck` | switch | 按 2 秒采样选组，一次编译探针，并行验证各组的求解子进程及直接导出进程。首轮限时 15 秒，仅超时项重试一次（30 秒），最终列出所有组的结果。PASS 表示实测组号、掩码和运行位置均匹配。无需 COMSOL 或模型。 |
| `-Cores <n>` | int | 默认使用 COMSOL 和 JVM 的核数设置。指定正整数时，求解传 `-np`，导出传 `-XX:ActiveProcessorCount`。 |
| `-Heap <6g>` | string | 指定导出 JVM 的最大堆，可用环境变量 `COMSOL_EXPORT_XMX`。两者均未设置时采用 JVM 默认值。 |
| `-WinWidth <n>` | int | 显式调整控制台宽度（列），经典菜单默认 `88`；高度自动按屏幕工作区占满。环境变量 `COMSOL_EXPORT_COLS` 覆盖；`COMSOL_EXPORT_NORESIZE=1` 关掉自动设尺寸 |
| `-Help` | switch | 帮助 |

新建页的 CPU 组默认选「自动」。单作业按启动时的负载选组，多作业用一份采样，按可用逻辑处理器数量排序并轮流分配。选定具体组时，整批作业在求解、导出及续跑时沿用该组。启动日志记录实际分配。按 `-Classic` 进入原菜单，还可以让全批共用一个自动选择的组，或逐个自动、手动分配。逐个分配时等前一个作业进入计算或加载完成，再等 15 秒启动下一项。

首次读取系统处理器组后，组号、逻辑处理器数量和掩码保存到 `%LOCALAPPDATA%\comsol-export\state\cpu-groups.conf`。配置缺失、内容无效或机器名改变时重新探测。硬件调整后可运行 `CPU-Check.bat` 强制刷新。两页每约 2 秒采样一次当前占用率，整机按各组的逻辑处理器数量加权。未取得读数时显示 `--%`。组的大小以这台机器为准，优先选占用率低于 80% 的最大组，再考虑空闲小组。全忙时回到最大组。

### 2.2 退出码

| 码 | 含义 |
|---|---|
| 0 | 正常结束（含用户取消、DryRun） |
| 1 | 未捕获错误（顶部 `trap` 打一行中文原因） |
| 2 | 用法/文件错误（模型不存在、研究不存在、作业文件缺块） |
| 3 | 求解失败 |
| 4 | 导出失败（表达式取不到数、配置非法） |

> 同屏终端的退出码表示界面是否正常退出，后台作业结果以进度页、日志和清单为准。以下作业退出码适用于命令行运行。
>
> 求解进程的原始退出码单独保存在作业目录的 `solve.exit` 中。批次含求解失败时 CLI 返回 3，仅含导出失败或主动终止时返回 4。run.bat 透传退出码。

### 2.3 交互键

| 按键 | 作用 |
|---|---|
| `M` / `Shift+M` | 正向或反向切换求解并导出、仅求解、仅导出 |
| `Tab` / `Shift+Tab` | 在同一屏切换分区。仅求解跳过配方 |
| `↑` `↓` / `W` `S` | 上下移动，首尾循环。模型、配方、CPU 组和进度作业通用 |
| `PgUp` `PgDn` / `Home` `End` | 翻页或直接到首尾。支持鼠标滚轮 |
| 空格 / `A` | 切换当前条目标记，或全选和清空。无标记时取当前行。模型和配方可分别多选 |
| 数字、逗号 / `Backspace` | 例如输入 `1,3`，按回车或 Tab 应用。越界时先修正 |
| `Enter` / `Ctrl+Enter` | 下一分区，CPU 组中直接提交。Ctrl+Enter 在任意分区提交 |
| `F5` | 重读列表并重置选择。新求解的文件在「仅导出」列表前面，带 `solved/` 前缀 |
| `P` / `N` | 查看进度或回到新建。进度页显示活动队列和最近 12 项历史 |
| `K` 后按 `Y` | 只终止当前运行作业。其他键取消，队列刷新不会改变终止目标 |
| `Q` | 关闭界面。已提交批次由后台独立调度，异常中断后可用 `run.bat -Resume` 接续 |

同屏终端先显示列表，提交导出时再核对 Java、驱动和插件。仅求解无需配方和导出驱动。`-Diag` 用于导出诊断，`-Mode watch` 与 `-KillJob` 直接读取队列。经典菜单继续使用原来的选择和确认步骤。

首启会编译控制台组件，按源码摘要缓存在本机状态目录的 `runtime/`，更新源码后自动重建。按键和占用率采样独立于日志读取。长列表只绘制可见行，空闲时跳过未变化的行。

### 2.4 内部函数（维护时定位用）

| 函数 | 作用 |
|---|---|
| `Read-Menu` | 上下键菜单（单/多选），返回 1-based 序号（多选为扁平 `int[]`）；`0`/`@()` = 取消；`-Quiet` 不打结论行 |
| `Read-Confirm` | 是/否菜单，返回 `$true`/`$false`；`-NoDefault` 默认停在「否」 |
| `New-MenuRows` / `ConvertTo-IndexList` | 菜单行渲染（`>` 游标、`●`/`○` 勾选、末行按键提示）/ 逗号输入解析 |
| `Cut-Text` / `Pad-Text` | 按显示宽度（中文两格）截断补省略号 / 右侧补空格对齐 |
| `Initialize-ConsoleWindow` | 启动时一次定好窗口：宽度按列数算、高度占满可用高度（像素级 `SetWindowPos`），收尾再钉一次 |
| `Resolve-Comsol` | 三步扫 COMSOL：桌面快捷方式 → 注册表 → 浅层磁盘 |
| `Read-Config` / `Save-Config` | 读写 `%LOCALAPPDATA%\comsol-export\state\config.psd1` |
| `Get-ModelFiles` / `Get-Recipes` | 扫描模型与配方 |
| `Format-JobName` | 用 NameTemplate 生成输出名 |
| `Save-Queue` / `Get-Queue` | 队列读写（JSON，无 BOM） |
| `Start-OneJob` | 分离启动 java 驱动，写 `pid`/`started` |
| `Test-JobAlive` | 进程存在 + 是 java.exe + 命令行含 ExportDriver 与该 jobDir |
| `Stop-OneJob` | 三重校验后 `taskkill /T /F`，写 `killed` 标记 |
| `Clear-JobLock` | 四道闸清 `.lock` |
| `Invoke-Scheduler` | 调度循环、界面刷新、统计 |
| `Write-Box` / `Write-BoxRows` | 画框（中文双宽对齐）；宽度统一由 `Get-BoxWidth` 定，内容超长交给 `Cut-Text`/`Trim-Row` 截断，框永不被撑宽 |
| `Get-BoxWidth` / `$script:BoxW` | 全部方框的统一内宽（默认 76，含标题框/菜单框/进度框/汇总框）；窄终端自动收缩 |
| `Trim-Row` | 按显示宽度截断一整行（多段、可带底色），用于菜单与进度框的动态内容 |
| `Write-Banner` / `Enable-VtColor` | 开场字标：6 行 ANSI 阴影块字，`Enable-VtColor` 用 `SetConsoleMode(ENABLE_VIRTUAL_TERMINAL_PROCESSING)` 打开 VT，逐字符发 24 位色；拿不到 VT（重定向/旧终端）自动退化成 DarkCyan 单色，字形不变 |
| `Get-ArtColor` / `$script:ArtRows` | 字标字模与对角渐变（竖向权重 0.62、横向 0.38，5 个色标插值）；字模里 C 自带 1 格尾空、O 自带 1 格首空，故 C-O 之间不再额外留空 |

## 3. 作业文件 job.properties

CLI 生成，驱动逐行 `key=value` 读（不用 `java.util.Properties`，避免反斜杠被当转义）。

| 键 | 说明 |
|---|---|
| `model` | 模型绝对路径 |
| `study` | 研究标签，空则取模型第一个研究 |
| `outdir / resultdir` | 输出根 `output` 与模型的独占目录 `output/<模型名>`。目录已占用时使用同层的 `<模型名> (2)`。旧规格沿用原路径和清单名。 |
| `solscope / solution` | study（默认）或 all（跨研究）。solution 可指定范围内的 Solution 数据集用于默认绘图。 |
| `solver / solvedfile` | 批求解写 `models/solved/<outname>.mph`，同名已占用时使用 `<outname> (2).mph`。导出凭 solved 标记读取记录的文件。 |
| `outname` | 输出文件名（不含扩展名） |
| `modelsdir` | 模型目录，用于存 `solved/` 下已求解模型 |
| `solve` | `1` 执行求解，`0` 直接用模型里已有的解 |
| `export` | 仅求解写 `0`，其余模式默认导出 |
| `blocks` | 导出块数量 |
| `recipes` / `recipe.N.*` | 多选时记录配方数，以及每份配方的 name、study、outname、solscope、solution、chunk 和 blocks。导出块从 1 连续编号，覆盖所有配方。旧作业继续使用原有规格。 |
| `block.N.<key>` | 第 N 个块的字段，key 为配方字段小写 |

块字段由 CLI 通用写入：数组用 `|` 连接，不做类型转换。

## 4. 导出块规格

### 4.1 公共

| 字段 | 说明 |
|---|---|
| `Type` | 必填，`global` `spectrum` `image` `eigenslice` `slice2d` `integral` `modes` `bigtable` `solverlog` |
| `Name` | 块名。日志与图像产物始终使用该名，多块导出的 CSV 也使用该名。 |

单块数值表写入 `<outname>.csv`，多块作业写入 `<outname>_<name>.csv`。图像与日志的文件名见对应类型。

### 4.2 global

| 字段 | 默认 | 说明 |
|---|---|---|
| `Expr` | — | `|` 分隔的表达式列表 |
| `Cols` | — | 列名，数量必须与 Expr 一致 |

对于外部参数扫描，驱动按 COMSOL 的外部解顺序定位每个参数点的存储节点，再按该节点实际解数分块读取。扫描汇总节点以及与存储点共享同一份解数据和保存点的工作节点只作为引用。模态数可以逐点变化。`sol_tag` 和 `sol_num` 标识实际存储节点及其局部解号，`solution_index` 跨参数点连续编号。

每行对应一个已存解。启用的扫描参数置于最前，后接表达式列、可取时的 lambda_nm，以及 study_tag、sol_tag、sol_num、solution_index。双精度写出，数值相同的解保留各自编号。Units 与 Expr 一一对应，空项沿用表达式单位。波长可写 `(c_const/real(freq))/1[nm]` 或指定 `Units=nm`，每列选一种换算写法。旧配方中 `c_const/freq` 或 `c_const/ewfd.freq` 配合 _nm 后缀也按 nm 输出。

### 4.3 spectrum

| 字段 | 默认 | 说明 |
|---|---|---|
| `Expr` | `(c_const/ewfd.freq)/1[nm]\|abs(ewfd.S21)^2\|abs(ewfd.S11)^2` | 一般不填 |
| `Cols` | `lambda_nm\|T00\|R00` | 一般不填 |
| `Plot` | `false` | `true` 时额外输出 T/R 曲线 PNG（1D Global 图） |

### 4.4 image — 场图（只出 1 张组合总表，v1.7.15 起）

**只产出 1 个文件**：`<outname>_<name>_all.png`。三维与三张二维切面先导到作业临时目录（`<作业目录>\render-work\img_N\`），拼完立即删除，模型的产物子目录里不会再留分面图。

总表 **300 dpi**（PNG 内写 `pHYs` = 11811 px/m；ImageIO 重编码会丢 dpi，驱动自己补写），带图题、色标、坐标轴刻度；默认画每个域的边界线，去掉了 COMSOL 徽标与三轴方向图标。

| 文件 | 内容 | 尺寸（示例：500×500×5080 nm 模型） |
|---|---|---|
| `<outname>_<name>_all.png` | 组合总表：每个分量一块，三维在左、右边上 x-y 下 x-z/y-z；二维不带 COMSOL 方框，坐标轴（左侧竖线+刻度）与竖色标由驱动自绘 | 约 5265×4065 |

分面图的中间尺寸（仅为排版服务，不落盘）：三维约 876×3492；x-y 约 3284×3284；x-z/z-y 约 600×4000。

`Expr` 写多个表达式（逗号分隔）时，**每个分量各占一块**拼进同一张总表，仍然只有一个 PNG。默认 `ewfd.Ex,ewfd.Ey`。

| 字段 | 默认 | 说明 |
|---|---|---|
| `Expr` | `ewfd.Ex,ewfd.Ey` | 场表达式，逗号分隔 = 逐分量各占一块（不用 `ewfd.normE` 模值） |
| `SolNum / SolTag` | 1 / 空 | 单填 SolNum 对应 CSV 的 solution_index。指定 SolTag 时 SolNum 对应该节点的 sol_num。清单记录实际选中的节点、序号和可用波长。 |
| `Width` | `1200` | 像素。`Height > 0` 时作为二维画布宽度 |
| `Height` | `0` | `0` = 按切面长宽比自动算（此时 `Width` 不参与）；写死数字则强制该像素高度 |
| `Title` | 空 | 自定义图题；空则用「平面 + COMSOL 自动量名」 |
| `Edges` | `on` | `on` 画域边界线（默认）；`off` 出纯净色块 |
| `Grid` | `off` | `on` 才画三维坐标框（栅格）；导出节点 `grid` 一关，刻度与数字也一起消失 |

分辨率：拼版由静态常量 `SCALE = 1.5` 统一缩放（`BLOCK_H=3600`、字号、边距、色标条全按它乘），改一个数即可整体升降。分面画布同步放大：二维短边 ≥1200、长边 ≥3600，三维长边约 3600。**COMSOL 单边像素硬上限 4096**（超了报 `The_width_must_not_exceed_X_pixels#4096`，`overrideresolutionlimit` 也不放行），所以更大的图只能由 Java 拼版产出。

画布比例不固定 4:3：三维按几何 bbox 长宽比给竖长/横长画布，二维按切面长宽比算；导出后按内容 bbox 裁白边（`cropWhite`），再去掉 COMSOL 那圈方框（`stripBox`，留左侧刻度与右侧色标）。
二维一律 **1:1 真实比例**，不做拉伸；色标竖排在右侧（拼图后正好落在两图中间）。

三个二维切面都过几何中心，位置由 `getBoundingBox()` 直接取（**单位就是几何单位**，不要乘米制系数）。



### 4.5 eigenslice

| 字段 | 默认 | 说明 |
|---|---|---|
| `Expr` | `ewfd.normE` | 同上 |
| `Planes` | `xy|zx|yz` | 每模态导出这些平面 |
| `At` | `0` | 同上 |
| `MaxModes` | `50` | 每个解节点最多导多少个模态 |
| `Width` / `Height` | `800` / `600` | 像素 |

命名：`<outname>_m<k>_<plane>.png`；模型里有多个解节点时插 `_s<j>`。

### 4.6 slice2d — 多切面二维正投影（2026-11）

字段：`Expr`（默认 `ewfd.normE`）、`Planes`（`xy|zx|yz`，默认三面全出）、`At`（米；`auto` = 该方向几何中心）、`Width`/`Height`（像素）、`Title`。
实现：每个平面建 `CutPlane` 数据集（`quickplane` + 偏移键）+ `PlotGroup2D`（`Surface` 节点），导出 `<outname>_<name>_<plane>.png`。
- 几何包围盒 `getBoundingBox()` 与 `CutPlane` 的偏移量**同一个单位（几何长度单位，如 nm）**，直接填即可；乘米制系数会把切面推出模型外、出空白图（v1.7.5 之前的错法）。
- 2D 图组 + CutPlane 才是真二维投影；用 3D 图组切片的透视投影，画面是斜看的长条。

### 4.7 integral — 线/面积分（2026-11）

字段：`Dim`（`surface`|`line`）、`Ents`（`all` 或编号列表 `3,4,17`）、`Expr`、`Cols`。
实现：`numerical().create(tag,"IntSurface"/"IntLine")`，`selection().all()` 或 `selection().set(int[])`；逐解节点、逐 `solnum` 取值并保留解身份（一行一个解）。编号不存在时报错并中止该块。

### 4.8 modes — 模态数值表（2026-11）

字段含 Expr、Cols、Units、MaxModes、Allownan。MaxModes 默认 50，整个 modes 块最多取前 N 个已存解。mode 与 solution_index 一致，简并模保留独立行。eigenslice 的 MaxModes 按节点计，任一请求切面缺失均标记失败。

### 4.10 bigtable — 通用原始大表（2026-11）

大表保留模型参数、功率、端口复振幅、相位、分域吸收及原解编号。`excited_port` 为激励端口号。驱动按启用的 `ewfd` 端口节点的 `PortName` 和 `PortExcitation` 判定方向，在导出清单记录所用系数。要求端口 1、2 都启用且只有其中一个激励。无激励、多激励、重复端口号、其他激励端口或启用内置端口扫描时，终止该块并提示原因。只导出已有解时，模型的激励设置应与求解时一致。

| excited_port | 透射复系数与相位 | 反射复系数与相位 | T00 / R00 |
|---|---|---|---|
| 1 | `S21_re S21_im phase_S21_rad` | `S11_re S11_im phase_S11_rad` | abs(S21)² / abs(S11)² |
| 2 | `S12_re S12_im phase_S12_rad` | `S22_re S22_im phase_S22_rad` | abs(S12)² / abs(S22)² |

- 每次只写对应激励的一组复系数。配方 01 对端口 1 和 2 都导出 `portN_kpar_over_k0`、`portN_kx_over_k0`、`portN_ky_over_k0`，N 为端口号。用激励端的列核对面内模波矢和入射方向。无对应变量的附加列留空。
- `phase_T_minus_R_rad` 为 arg(t × conj(r)) 的主值，t 和 r 取上表对应透射、反射复系数。绝对值列为 `abs_phase_T_minus_R_rad`。系数为零时对应相位和两列相位差留空，功率与解编号照常导出。
- 通过 `Expr`、`Cols` 成对追加全局求值列，用 `Units` 指定单位。附加列的非有限值留空，对应解行保留，清单逐列记录空值行数。
- 参数列来自 `model.param().varnames()`，模型参数变了列自动变（`Params=all|none|名单`）。
- 吸收域：`AbsDomains=auto` 时只收集已启用且名称含 ITO 的材料域，按 z 中心排序并在自动列名中保留域号。Component 指定组件，Material 可取启用材料的标签或完整名称，Selection 可取命名域选择；也可显式 `3:lower,5:upper`。
- `bigtable` 为每个解节点绑定数据集后重新设置并回读三维选域。在同一积分节点按解取热功率、体积和 z 一阶矩。选域不符、体积无效或自动识别的两层上下次序变化时导出失败，清单记录原因。体积有效但两层整组为零时保留原值并在清单提示核实。
- 配方 01 逐行保留模型的 `L_ITO_val`，积分使用当前解的几何。清单记录每个解节点首点的各域体积、z 中心及可用的厚度参数。
- 吸收百分比 = `100 × ∫AbsExpr dV / ewfd.Pin`；`T_total/R_total=ewfd.Ttotal/Rtotal`（含衍射级）。
- 表头全 ASCII，避免远程控制台/Excel 乱码。

Pin_W=0 时保留原值与绝对吸收功率，百分比留空。AbsDomains=none 时分域合计留空。Params 支持 all、none、逗号名单或数组，遇未知参数报错。宽谱表的 A_1-T-R = 1 − T_total − R_total。

### 4.9 预制模块系统（2026-11）

`script/modules/<id>.psd1` 每个文件一个模块：

```powershell
@{ Id='slice2d'; Kind='slice2d'; Title='多切面（二维视图）'
   Defaults=@{ Expr='ewfd.normE'; Planes=@('xy','zx','yz'); At='auto' }
   Keys=@('Expr','Planes','At','Width','Height','Title','Name') }
```

配方 `Use = @(@{ Module='slice2d'; Name='field'; Planes=@('xy') })` 由 `Expand-Blocks`（cli.ps1）解析：
1. 取模块 `Defaults`；2. 用调用里的键覆盖（`Name` 单独处理，其余必须在 `Keys` 里，否则报错）；3. 补 `Type=Kind`；4. 与老写法 `Export` 块合并。

现有模块：

| 模块 | Kind | 说明 |
|---|---|---|
| `bigtable` | bigtable | 通用原始大表（参数 + 谱线 + 各域吸收） |
| `integral` | integral | 线/面积分 |
| `modes` | modes | 模态数值表 |
| `slice2d` | slice2d | 多切面二维正投影 |
| `spectrum` | spectrum | 常规谱线 |
| `solverlog` | solverlog | 最近一次研究耗时与模型保留的运行日志 |
| `table` | table | 任意表达式表 |
| `image` | image | 单点场图：**只出 1 张组合总表**（三维+xy+xz+zy 拼好），300 dpi |

`image` 模块的关键字段：`SolNum`（取第几个解 —— 做"逐共振点各出一组场图"时就是各共振点的解号）、`Expr`、`Width`（`Height>0` 时的二维宽度）、`Height`（0 = 二维按切面长宽比自动）、`Title`（空 = 自动）、`Edges`。分辨率由驱动内 `SCALE` 常量统一放大，不需要在配方里写。

新增模块 = 加一个 psd1；新增能力 = `HANDLERS` 一行 + 一个 psd1。

### 4.11 solverlog — 求解器运行日志

配方 `99_求解器历史记录导出` 使用 `SolScope='all'`，读取模型中全部研究与求解器、作业节点保存的日志。单独使用时无需解向量或结果数据集。组合配方可加 `Use = @(@{ Module='solverlog' })`，`SolScope='study'`（默认）仅导出所选研究的记录。

| 产物 | 来源与口径 |
|---|---|
| `<outname>_<Name>.txt` | `Name` 默认 `solver_history`。每项研究最近一次计算的耗时（秒）、计算时间（UTC）、求解时的 COMSOL 版本，随后按节点路径列出保存的原文。缺失的元数据标为“未记录”。 |
| `<outname>_<Name>_batch.log` | 仅当本次 CLI 作业已完成原生批处理求解、且有非空 `solve.log` 时逐字节复制。含整个批处理作业的输出。 |

`Study.getLastComputationTime()` 以毫秒计。比较两种求解器时，用同一研究的耗时计算加速比 `T_PARDISO / T_cuDSS`。节点和扫描作业日志可能重复记录某一步；求解器名称、自由度、单步耗时和内存以原文为准。确认 cuDSS 实际参与求解需核对原文中的后端信息。GPU 利用率需在运行时另行采集。[COMSOL Study API](https://doc.comsol.com/6.4/doc/com.comsol.help.comsol/api/com/comsol/model/Study.html)

“存储完整的求解器历史记录”控制生成代码中的求解器配置记录。模型内的运行日志受日志缓冲区限制；需要保留长扫描全文时，可在求解前启用“首选项 → 用户界面 → 日志和消息 → 存储到文件”。“只导出”读取所选模型，若其中没有运行日志，作业报错并在交接清单写明原因。[求解器历史设置](https://doc.comsol.com/6.4/doc/com.comsol.help.comsol/application_programming_guide.15.27.html) · [COMSOL 日志窗口](https://doc.comsol.com/6.4/doc/com.comsol.help.comsol/comsol_ref_solver.36.113.html)

## 5. 扩展指南

### 5.1 新增一种导出类型（改两处）

1. 在 `ExportDriver.java` 写 handler：

```java
static void exportFoo(Job j, int i) throws Exception {
    String name = j.block(i, "name", "foo");       // 读块字段
    String expr = j.block(i, "expr", "ewfd.normE");
    Path target = j.outdir.resolve(j.outname + "_" + name + ".csv");
    // ... 取数 / 作图 / 写文件 ...
}
```

2. 注册：`HANDLERS.put("foo", ExportDriver::exportFoo);`

3. 配方直接写 `@{ Type='foo'; Name='x'; ... }` —— CLI 原样写入 job.properties，不用改 PowerShell。

### 5.2 Job 上下文成员

| 成员 | 说明 |
|---|---|
| `j.model` | 已加载的 `com.comsol.model.Model` |
| `j.dataset` | 第一个数据集标签 |
| `j.outdir` / `j.outname` | 输出目录（已含模型同名子文件夹）/ 文件名 |
| `j.pnames` | 研究的参数化扫描变量名（自动前置为 CSV 列） |
| `j.study` | 研究标签 |
| `j.block(i,key,def)` | 读字符串字段 |
| `j.blockArr(i,key)` | 读 `|` 分隔数组 |

### 5.3 复用的内部工具

| 方法 | 说明 |
|---|---|
| `buildSliceGroup(j, i, tag)` | 建 3D 绘图组 + 切片，按块字段设置平面与位置 |
| `exportPng(j, i, plotGroup, target)` | 导出 PNG（先写 `.part.png` 再改名） |
| `CsvStream.commit()` | 写 CSV（先写 `.part` 再改名） |
| `offsetKey(plane)` | 平面 → 偏移属性名映射 |

## 6. 运行时状态

### 6.1 队列 queue.json

`%LOCALAPPDATA%\comsol-export\state\queue.json`，数组，每项：

| 字段 | 说明 |
|---|---|
| `id` | 输出名 |
| `model` | 模型绝对路径 |
| `recipe` | 配方名 |
| `pid` | 驱动进程号，0 = 未启动 |
| `jobDir` | 作业目录 `output\<对应结果文件夹>\log`。结果文件夹同名顺延；纯数字模型名在作业显示 ID 前加 `job-`，供 `-KillJob` 区分历史序号。旧队列沿用已存路径。安装扫描日志在 `output\log\setup_scan_<日期>.log`。 |
| `outDir` | 输出目录 |
| `created` / `started` | ISO 时间 |
| `status` | `pending` `running` `done` `failed` `killed` `disconnected` |
| `duration` | 用时（秒），用于估算 |

新记录保存 resultDir、solvedFile、cores、heapMB、workerStartUtc、comsolBatch 和 driverDir。cores 或 heapMB 为 0 表示使用程序默认值。显式堆预留还记录 memoryPoolMB。旧记录按已存路径和额度续跑。状态变更先刷新临时文件至磁盘，再替换主文件并保留 .bak。主文件损坏时读最近的完整备份。两份都不可读时停止，只读监视不会触发修复。同一 Windows 账户下的窗口共享队列。提交、资源预留、启动工作进程、登记 PID 及状态交接由 `queue.write.lock` 串行保护。窗口在显示进度和等待期间释放写锁。`cli.lock` 允许新版调度窗口共享读取，兼容旧版独占写者。新窗口显示自己提交的作业，续跑窗口可接管已有作业。

### 6.2 标记文件

| 文件 | 写入方 | 含义 |
|---|---|---|
| `solved` | 驱动 | 研究跑完，`models/solved/<outname>.mph` 已存 |
| `exporting` | 驱动 | 正在写输出 |
| `exported` | 驱动 | 全部块完成 |
| `killed` | CLI | 被人工终止 |
| `counted` | CLI | 已计入历史累计，防重复 |

### 6.3 历史统计

`%LOCALAPPDATA%\comsol-export\state\stats.json`：`{ "exported": 12 }`。

### 6.4 求解与导出

仅求解将 `mode` 记为 `solve-only`，作业规格写入 `solve=1`、`export=0`、`blocks=0`。不指定 `-study`，使用模型保存的默认批处理行为。求解通过退出码、日志和文件检查后，结果保存在 `models/solved/`，作业直接完成。保留求解记录和清单，不启动导出、不写入 `exported` 标记、不增加导出计数。续跑也遵守这个边界。


选择「求解并导出」时，CLI 依次启动两个进程。

1. **求解阶段**：`comsolbatch.exe -inputfile <原模型> -outputfile <solvedfile> -batchlog <jobDir>\solve.log -batchlogout -alivetime 5`（配方给了 `Study` 就加 `-study`，显式指定 `-Cores` 时才加 `-np`）。
   - 不弹 COMSOL 窗口，headless；**不在原模型旁留 `.lock`**（实测只有它自己的输出模型会被写）。
   - `driver/Invoke-BatchSolve.ps1` 在后台启动并等待 `comsolbatch.exe`，原样转存标准输出和标准错误。求解阶段的队列 PID 指向这个后台进程。即使关闭 CLI，退出码仍会写入作业目录的 `solve.exit`。
   - CLI 核对退出码、求解日志、输出文件和完成标记。退出码为零、输出文件非空，且有 `Done` 或总时间记录时才交接导出。中英文求解错误或失败状态优先于完成标记。失败时窗口和 `EXPORT_MANIFEST.md` 记录原因，队列记录 `solveError` 和已取得的 `solveExitCode`。
   - 确认求解成功并写入 `solved` 标记后，CLI 将该模型的 `.mph.status` 与 `.mph.recovery` 原样移入作业目录，文件名为 `solve.status` 与 `solve.recovery`。未完成的求解保留原生恢复指针。`-Resume` 同时检查历史队列，只归档仍有解文件、成功标记、`Done` 状态且文件未被后续作业更新的记录。
   - 旧版本启动的作业可直接监视或续跑，结束时依据已有的日志、状态和输出文件判定。
2. **导出阶段**：直接导出用 solve=0，求解后按 solved 标记读取 solvedfile，流程为打开 → 清点解 → 分块导出。

作业目录里的 `phase` 文件记录当前在 `solve` 还是 `export`，重启 CLI 后据此续跑。

**GPU 与首选项**　`comsolbatch.exe` 按所选研究和模型中启用的求解器执行。默认核数、GPU 设备选择、精度和首选项目录交由 COMSOL 处理。同一 Windows 账户、同版本、默认首选项目录时，批处理沿用该账户已保存的 GPU 库设置。GUI 使用自定义 `-prefsdir` 或不同账户时需要核对目录。6.4 的 NVIDIA cuDSS 可加速稀疏线性方程求解，PARDISO 和 MUMPS 使用 CPU。6.3 起的部分时域显式声学求解也支持 GPU。公共电脑可在运行中的作业目录查看 `launch-solve.txt` 和 `solve.log`，并通过 `nvidia-smi` 核对对应 COMSOL 进程的显存使用。[Windows 批处理](https://doc.comsol.com/6.4/doc/com.comsol.help.comsol/comsol_ref_running.38.31.html) · [6.4 GPU 支持范围](https://www.comsol.com/release/6.4/gpu-acceleration) · [6.3 求解器说明](https://doc.comsol.com/6.3/doc/com.comsol.help.comsol/comsol_release_text.06.011.html)

### 6.5 进度显示（v1.7 起）

| 阶段 | 来源 | 口径 |
|---|---|---|
| 波长域、频域求解 | 所选研究的扫描设置与 `solve.log` | 进度条沿用 COMSOL 原生百分比。可核对扫描范围时按已完成点数估时，其他情况按原生百分比估时 |
| 含特征频率或特征值步骤的求解 | `solve.log` 的原生累计百分比、当前阶段及可选的 Iter、Nconv | 百分比已覆盖全部参数组；Nconv 仅表示已收敛特征值数，不作进度分母。不估算剩余时间。研究类型无法确认时仍只显示阶段 |
| 导出 | `jobDir\progress.txt`（驱动写 done / total / block / blocks / unit / label） | 当前块按解或图片计数，显示导出总进度 |

- 金色条表示求解，青色条表示导出。`+` 为作业累计时长，`~` 为本阶段剩余时长，统一显示天 `d`、小时 `h` 和分钟 `m`。短于一分钟显示 `<1m`。用采样时刻加未经取整的剩余秒数得到本阶段的预计完成时间，按本地 24 小时制显示到分钟。跨日用右上角标，例如 `@00:01⁺¹`。暂无估时显示 `--` 和 `@--:--`。
- 仅 `run.bat -Classic` 在 Windows Terminal 1.21 及以上为交互会话选用 `COMSOL Export CLI` 配置。字体顺序为 `Consolas, SimHei`，英文、数字及 U+007E 波浪号由 Consolas 绘制，中文回退至黑体。字体配置保存在当前账户的 `%LOCALAPPDATA%\Microsoft\Windows Terminal\Fragments\ComsolExportCli`。经典控制台沿用窗口原有字体和字符格。强制切换到 Consolas 后，在中文 Windows 上启动子 PowerShell 可能触发 Terminal 点阵回退，使整个窗口的字符和字标变扁。SSH 和重定向继续使用原宿主。[Windows Terminal 字体回退](https://devblogs.microsoft.com/commandline/windows-terminal-preview-1-21-release/) · [应用专用配置](https://learn.microsoft.com/en-us/windows/terminal/json-fragment-extensions)
- **扫描点计时。** 外层参数组的点数可能相差很大，例如 71 点的连续扫描与 1 点的对照可能各占相同百分比。监视器只读输入模型的全局参数和启用的研究步，逐组统计点数，再增量读取本作业日志。遇到下一个 `lambda0` 或 `freq` 才确认上一点完成，组末按稳态求解器的求解时间行确认末点。单点组可以省略参数行。原生进度条与按点估算的时间可能不成比例。
- **支持范围。** 单个波长域或频域步骤可带一层参数扫描。支持显式数值列表、指定组合、所有组合，以及端点对齐的单段 `range(下限,步长,上限)`。范围参数可以是数值、同单位参数或简单的嵌套 `if` 条件。只解析有限的数值表达式，不执行模型代码。复杂表达式、单位不匹配、扫描值与日志不符或日志截断时，退回百分比估时。
- **剩余时间。** 每个作业、阶段独立采样，至少需要 10 秒和正增量。连续监视从首点完成起计。中途打开会从日志恢复已完成点数，优先用首个稳态求解器的开始时刻，缺失时用本阶段开始时刻。以累计秒数除以已完成量，乘以剩余量。最近 120 秒内有至少 3 个不同进度样本且采样间隔至少 5 秒时，扫描点的单位用时取累计值的 75% 和近期值的 25%，百分比与导出使用近期值。两次进度变化之间倒计时，停滞超过 120 秒改用阶段累计耗时。计数回退、阶段或总量变化会重置采样。导出保留块内小数进度，各块等权。
- **时间边界。** 按点预测到最后一个求解器结束。保存模型、等待交接及下一阶段导出另计。几何变化、单点组切换和并发负载会改变每点用时。若尚无有效估计或倒计时已过而进度未更新，时间栏显示 `--`。
- 阶段名由日志里的短语归类：准备 / 网格与建模 / 编译 / 建立求解器 / 组装矩阵 / 矩阵分解 / 解方程 / 收尾。
- 监视窗口读取 `solve.log` 和 `solve.err`。发现求解错误便显示正文，进程收尾时保留该提示。文本输出在出现错误时也单独打印一行。升级后可在新窗口运行 `run.bat -Mode watch` 查看已有作业。

默认每个模型独立启动，CPU 和 Java 堆分别由 COMSOL 与 JVM 管理。指定 `-Cores` 或 `-Heap` 时，调度器跨窗口核算显式请求的份额。显式核数总和以本机可用逻辑核数为限。显式堆预留按可用物理内存的 70% 核算，等待中的作业在额度释放后启动。Java 堆上限只作用于导出 JVM。`-Mode watch` 只读，`-Resume` 接回原进程和待办。每个模型有一个固定位置的状态框，阶段、进度、完成、失败和终止均原地更新。

经典菜单的默认框含上下边线共九行。进度与三项时间、小阶段与参数或导出计数、模型简称、按键各占一行，内容行之间各留一行。窗口过矮时先收起空行，多个作业用 PgUp/PgDn 整框翻页。样式 3 在可量化求解阶段追加阶段链。样式 1 在单作业时显示单行，多作业使用完整方框。只读监视显示本窗口可用的按键。

#### 经典菜单与命令行进度样式

| 样式 | 形态 | 适合 |
|---|---|---|
| 1 | 单行：`▌【1/2：求解】[██░…] 42% 00:07:12 · 剩 约 10m · 矩阵分解 · sim_xy=501.0 · Q退出 K终止` | 长时间挂着，不滚屏 |
| 2（默认） | 九行进度框，百分比与三项时间同行，小阶段与参数同行 | 同时查看进度和预计完成时刻 |
| 3 | 八段阶段链 `√准备 √网格 √编译 … ▸收尾` + 解计数 | 一眼看出卡在哪一步 |

求解和导出时，窗口标题只显示百分比，例如 `42%`；多作业显示按各作业阶段折算的整体百分比。特征频率求解直接读取 COMSOL 日志的累计百分比（已覆盖全部参数组），显示进度条，但不估算剩余时间。

进度条是**同一种字形 `█`**（`▓`/`▒`/`░` 在 Consolas 里墨迹位置不同，混用会让"已完成"比"未完成"高），已完成用黄色、未完成用深灰，逐段 `Write-Host -NoNewline -ForegroundColor` 上色。

经典菜单开窗时自动把窗口设成 88 列宽、高度占满屏幕工作区（`SM_CYFULLSCREEN ÷ 字体单元高度`，字体高度取自 `GetCurrentConsoleFontEx`），并挪到左上角；Windows Terminal 之类不认字符尺寸的宿主会退化成直接最大化。输出被重定向时不改窗口尺寸。

### 6.6 经典菜单的状态框重绘与终止

- **差量重绘**：`Show-LiveBox` 把每帧算成「纯文本 + 段数组」，与上一帧逐行比较，只对变化的行 `SetCursorPosition` 后重写，其余行一个字符都不动（不闪、不滚屏、不重复输出）。首帧整框画一次，`Clear-LiveBox` 按行数擦除。
- **开窗尺寸（v1.7.3 改成按像素算）**：`Initialize-ConsoleWindow` 宽度取 `-WinWidth` / `COMSOL_EXPORT_COLS` / 配置 `WindowCols`（默认 88 列），高度取屏幕可用区（`SystemParametersInfo(48)`）的像素高。步骤：`ShowWindow(SW_RESTORE)` 先取消最大化 → 量当前窗口像素 `pixW/pixH` 与 `[Console]::WindowWidth/Height` 算出 `cellW/cellH`（125% 缩放下字体报 16px、实际 20.5px，按磅值算必偏矮）→ `SetBufferSize(cols, 4000)` → `SetWindowPos(top, 0, workTop, newW, workH, 0)` 按像素定尺寸 → 回读 `[Console]::WindowWidth`，差几列就按 `cellW` 补一次（滚动条会吃掉 ~17px）。仍不达标再退 `cmd /c mode con`，最后才最大化。
  - 两个坑：`GetWindowRect(GetConsoleWindow())` 恒返回 0，必须 `GetParent` 拿顶层窗口再量；conhost 下 `[Console]::SetWindowSize` 只改逻辑行列、不动像素，且不夹取到屏幕内。
  - `-WinDebug`（或 `COMSOL_EXPORT_WINDEBUG=1`）打印 `[窗口] 目标 88 列，实得 88x46（px）· 每列 9.99px，每行 20.53px，可用高 912px`；`COMSOL_EXPORT_NORESIZE=1` 关掉整段。
  - 本机实测（1536×960、125%）：`120x30 / 1199×616px` → `88x46 / 899×912px`，窗口高正好等于可用高 912。
- **终止**：K 选择活动作业，`-KillJob n` 兼容队列历史序号，推荐使用作业 ID。核对进程创建时间和启动命令中的作业专属路径。求解匹配后台脚本的 `-LaunchFile` 或 COMSOL 的 `-batchlog`，导出匹配 `ExportDriver` 的作业规格，再终止核实过的进程树。另一窗口可发起终止；队列由持有文件锁的 CLI 原子替换。恢复监视时按作业目录和阶段接回进程。

### 6.7 结果交接与安装

每个模型文件夹都直接包含 `EXPORT_MANIFEST.md` 与实际导出的 CSV、PNG 或求解记录。单选和多选采用相同结构，旧队列中的批次索引仅用于原批次。正常失败列出请求但缺失的产物；在驱动启动前失败或被外部终止时，调度器记录状态、规格和已落盘文件。作业目录各自独占；输入 MPH 不做手工整文件复制，导出通过 `ModelUtil.loadCopy` 读取。

`pack.ps1` 根据 `release.psd1` 在工具目录的 `dist/` 生成 `comsol-export-vX.Y.Z-<时间戳>-<标识>.zip`，包内含逐文件 SHA-256 清单。

双击 `update-offline.bat`（或调用 `update.ps1 -AutoOffline`）只扫描同级 `dist/`。支持上述文件名、`comsol-export-vX.Y.Z.zip`、旧版提交号后缀及 `COMSOL导出CLI_vX.Y.Z.zip`。旧式 `comsol-export-<时间戳>[-<标识>].zip` 从包内读取版本。按主、次、修订号的数值选最高版，同版本优先取修改时间较新的包，再按文件名降序。自动更新核对包内版本和文件清单，拒绝降级。校验失败时显示原因，保留原包。

安装前将有变动的原文件备份至 `_backup/`，安装失败时回滚。指定 ZIP 仍可用 `update.ps1 -Offline <zip>`，从其他目录部署时加 `-InstallDir <安装目录>`。在线更新入口为 `update.bat`。

## 7. 变更记录

| 版本 | 日期 | 内容 |
|---|---|---|
| v1.23.0 | 2026-12-14 | 默认同屏终端，模型和配方支持滚动、循环和多选。新增仅求解、后台调度、实时 CPU 占用和本机分组缓存。统一时间单位，两页显示版本号。同步配方改名，停用旧反向端口配方。 |
| v1.22.0 | 2026-12-13 | 波长域通用大表按激励端口选择 S21、S11 或 S12、S22，记录端口号及两端面内波矢。 |
| v1.21.0 | 2026-12-13 | 波长域和频域按各参数组的实际扫描点数估计剩余时间。重开窗口可从日志恢复计数，进度条保留原生百分比。两次进度变化之间按秒倒计时。 |
| v1.20.6 | 2026-12-13 | 修复波长域大表切换几何后电极热积分整组为零的问题。自动选域排除停用材料，支持去除 PMMA 和改变 ITO 厚度，逐解校验积分区域。 |
| v1.20.5 | 2026-12-11 | 窗口标题只显示百分比；特征频率求解显示 COMSOL 原生累计进度，不估算剩余时间。 |
| v1.20.4 | 2026-12-11 | 执行菜单按单/多作业分流；多作业支持初始空闲组分配、全体共组、逐个重采样与逐个手动选组。 |
| v1.20.3 | 2026-12-08 | 修正作业日志目录为 `output/<对应结果文件夹>/log/`；显示与终止仍按模型结果文件夹识别作业。 |
| v1.20.2 | 2026-12-06 | 发布包纳入特征频率通用大表与反向零阶端口配方，移除旧配方示例；更新配方与模块说明。 |
| v1.20.1 | 2026-12-06 | 作业日志和状态文件移至 `results/<对应结果文件夹>/`，与输出目录同名；安装扫描日志移至 `results/`。旧队列沿用原路径。 |
| v1.20.0 | 2026-12-05 | 导出确认新增手动处理器组选项，按实际组号绑定求解及导出，续跑保留选择。 |
| v1.19.1 | 2026-12-04 | 配方、CPU 配置与动态进度框之间各留一行；CPU 配置行增加对勾并对齐。 |
| v1.19.0 | 2026-12-03 | 新增双击离线更新，自动选择 dist 中版本最高的发布包并显示单行更新动画。 |
| v1.18.2 | 2026-12-03 | 2 秒采样，负载接近时优先容量大的组。自检并行覆盖各组及两条启动路径，超时项单独重试并回收专属探针进程树。 |
| v1.18.1 | 2026-12-03 | 修复多处理器组自检的缓冲区不足错误。工作进程开始执行前回读完整组掩码，探针在子进程内独立复核。 |
| v1.18.0 | 2026-12-03 | 按各组可用算力绑定求解和导出进程，进度框上方显示选组，新增无模型自检。 |
| v1.17.0 | 2026-12-03 | 波长域通用大表在同一 CSV 记录端口 1 的面内波矢与真空波数之比及 x、y 分量。缺少端口变量时对应列留空。 |
| v1.16.1 | 2026-12-02 | 经典控制台的剩余时长使用全角波浪号，按实际列宽排版。Windows Terminal 使用半角波浪号。 |
| v1.16.0 | 2026-12-02 | 调度窗口按 K 可多选作业，核对清单后一次确认终止。 |
| v1.15.3 | 2026-12-01 | 修复经典控制台中文字、数字和 COMSOL 字标一起变扁的问题。经典窗口使用宿主原有字体，Windows Terminal 使用黑体与 Consolas。 |
| v1.15.2 | 2026-11-30 | 剩余时间恢复半角 `~`。交互启动使用 COMSOL 专用终端配置，英文和数字用 Consolas，中文用黑体。 |
| v1.15.1 | 2026-11-30 | 求解与导出进度框增加行间留白，用居中的 ≈ 标记剩余时长。20h 至 300h 以上均显示总小时数，窄窗优先为三项时间留位。 |
| v1.15.0 | 2026-11-30 | 波长域大表增加零阶 S11/S21 的实部、虚部、反射相位、有符号透反相位差及其绝对值。 |
| v1.14.0 | 2026-11-30 | 默认六行进度框，分阶段预计完成时刻带跨日上标。菜单和进度框校准控制台字符宽度，右边线固定列，窄窗先缩进度条。 |
| v1.13.2 | 2026-11-27 | 模式菜单前直接核对安装和驱动文件，诊断预检同时限制进程与管道的等待时间。求解成功后归档批处理状态和恢复指针。 |
| v1.13.1 | 2026-11-27 | 修复外部参数扫描导出的解号越界及首末参数点重复计数。导出失败时 CLI 显示已保存模型的补导路径。 |
| v1.13.0 | 2026-11-27 | 单模型、多模型和只读监视共用完整进度框，按整框分页。配方支持菜单和命令行多选，每个模型复用一次加载，各配方独立选解和命名。 |
| v1.12.0 | 2026-11-27 | 单模型和多模型均按模型名平铺产物，移除自动批次标识。配方选择后直接确认，默认由 COMSOL/JVM 管理资源。 |
| v1.11.0 | 2026-11-26 | 新增 `99_求解器历史记录导出` 配方及 `solverlog` 模块，支持读取已存求解日志、研究耗时和本作业原始批处理日志。 |
| v1.10.1 | 2026-11-26 | 修复波长扫描进度停在 9%。监视显示求解报错，记录原生退出码，失败作业跳过导出并写明原因。 |
| v1.10.0 | 2026-11-26 | 启动驱动预检只加载必要库。多窗口共享队列和资源预算，可并行求解、独立取消及续跑。慢进度与重开窗口使用阶段累计估时。补充 GPU 批处理口径。 |
| v1.9.4 | 2026-11-26 | 阶段序号与名称之间使用中文冒号。 |
| v1.9.3 | 2026-11-26 | 移除启动前逐模型打印的 [作业] 行，进度框中的阶段序号置于名称前。 |
| v1.9.2 | 2026-11-25 | 交互启动在模式菜单前完成 COMSOL 安装和驱动预检。安装或驱动有误时立即报告，通过后直接选择模式、模型和配方。 |
| v1.9.1 | 2026-11-25 | 修复从 PowerShell 7 启动时 Windows PowerShell 5.1 漏读已有配置。模型列表和配方先于安装查找与驱动预检显示，预检增加状态提示和 60 秒超时。 |
| v1.9.0 | 2026-11-25 | 只读监视、续跑与终止、队列恢复、资源预算。修正研究范围、解身份、吸收与单位、模态上限及域选择。Java 11 驱动、离线校验、分块进度和 EXPORT_MANIFEST.md。 |
| v1.0 | 2026-11-12 | 首个可用版本：comsolbatch + Java 驱动、队列、锁、续跑、单实例守卫 |
| v1.0.1 | 2026-11-12 | 修首次运行 `state\` 目录不存在导致写配置失败 |
| v1.1 | 2026-11-12 | 驱动改 handler 分派；新增 `spectrum` / `image` / `eigenslice`；`-DryRun` 不再真正执行 |
| v1.2 | 2026-11-12 | 新增 `-Mode export`（只导出已求解模型，job.properties 的 `solve=0`）；模型列表支持 `.lnk` 快捷方式（显示快捷方式名、按其命名） |
| v1.3 | 2026-11-12 | 预制模块系统（`modules/*.psd1` + 配方 `Use`）；新增 `slice2d`（二维正投影切面）、`integral`（线/面积分）、`modes`（模态数值）三个 handler；`-Modules` 列出模块 |
| v1.4 | 2026-11-16 | 新增 `bigtable`（参数化大表：全局参数 + 谱线 + 相位 + 各 ITO 域吸收）；表头全 ASCII |
| v1.5 | 2026-11-17 | 修多步骤/多研究模型只导出第一步解：改为每个解节点建独立 `Solution` 数据集，取 `getReal()` 的全部解列；不再逐次 `set("solnum")` |
| v1.6 | 2026-11-18 | 修 651 解只导出 400 行：改按 `getSize()[1]` 逐块（`Chunk`，默认 200）显式取解编号，每块校验列数，取不满即报错；NaN 不再静默丢行（`Allownan=1` 才放行）；CSV 改流式写 `.part`；去重 O(n²)→哈希；`-Xmx4g` 改按物理内存自动（`-Heap`/`COMSOL_EXPORT_XMX` 可覆盖） |
| v1.7 | 2026-11-18 | 求解改走 `comsolbatch -batchlog` 的两阶段流程（headless、不留锁、求解完成自动交接导出），CLI 实时显示 求解百分比/导出 `已取 x/N`、已用（秒）、剩余（分钟）、预计完成时刻；新增 `-ProgressStyle 1/2/3` 三套样式、`-Cores`、`-Heap`；不再用历史耗时猜进度 |
| v1.7.1 | 2026-11-18 | 进度条改为同字形 `█` + 分段着色（黄=已完成、深灰=未完成），修「已完成比未完成高」；开窗自动设 88 列宽、高度按屏幕工作区占满并挪到左上角（`-WinWidth`/`COMSOL_EXPORT_COLS`/`COMSOL_EXPORT_NORESIZE`） |
| v1.7.2 | 2026-11-18 | 进度框改**差量重绘**（逐行比对，只重写变化的行，不再整框重画）；`Initialize-ConsoleWindow` 加回读校验与 `mode con` 回退；终止作业重写为「先写 killed 标记 → 按命令行标记扫 java/comsol 进程 → 最多 12 轮 taskkill /T /F → 复核」，调度器见到 killed 标记即收尾，杀不干净也不挂死 |
| v1.7.3 | 2026-11-18 | 窗口尺寸按像素定（量 `cellW/cellH` 后 `SetWindowPos`，先取消最大化），修「窗口没占满高度」；新增 `-WinDebug` 开关（不必再设环境变量） |
| v1.7.4 | 2026-11-19 | 求解失败不再只报 `solve-error`：从 `solve.log` 抠出 comsolbatch 的报错正文（方框后的行）并在 `[失败]` 行里直接打出来；现场清单补 `launch-solve.txt`/`solve.log` 并把 solve.log 尾部两行一起显示（原来只查 `launch.txt`，求解阶段永远显示"无"） |
| v1.7.5 | 2026-11-20 | 场图模块重做：`image` 一次出默认三维视图 + xy/xz/zy 三张真二维切面（`CutPlane`+`PlotGroup2D`），全部带图题/色标/坐标轴；修切面中心索引与偏移单位两个错误（原来切面位置算错、可能出空白图）；新增 `Stretch`（细长截面按画布比例拉伸）与 `Edges` |
| v1.7.7 | 2026-11-20 | 场图改 300 dpi；xz/zy 都出竖图（二维面从 zx 换到 xz）；竖图色标移到底部、标题只用平面名；画布按真实长宽比自动定尺寸 |
| v1.7.10 | 2026-11-20 | 场图改版：三维用 `view=auto`（GUI 同款默认视角）并按几何长宽比给画布；二维 xz/zy 改 `view=auto` 后左右拼成一张 `_xz_zy.png`（色标竖排落在中间）；默认 `Edges=on` 画域边界线；关 COMSOL 徽标与三轴图标；导出后按内容裁白边 |
| v1.7.11 | 2026-11-20 | 场图默认改分量 `Ex,Ey`（逗号分隔逐分量各出一套图）；三维色标移到下方、默认不画坐标框（`Grid` 字段）；三维恢复画域边界线 |
| v1.7.12 | 2026-11-20 | 六张图自动拼成 `_all.png` 总图（2 列 × 3 行，原分辨率）；二维裁掉 COMSOL 方框，只留左边一条轴 |
| v1.7.13 | 2026-11-20 | 场图总表改版：每分量一块（三维｜上 x-y、下 x-z 与 z-y），二维关掉 COMSOL 装饰、改为自绘竖轴+刻度+竖色标（COMSOL 二维的框去不掉）；尺寸改为等比例缩放排版 |
| v1.7.14 | 2026-11-20 | 总表按示意图对齐：左三维占满整块高度，右侧上 x-y（方形、宽=两张侧面+间隔）、下 x-z/z-y 并排铺满其余高度；每张二维各占一格（左轴+场+右色标），不再互相压字 |
| v1.7.15 | 2026-11-20 | 场图**只留组合总表**：分面图改写作业临时目录、拼完即删，`outdir` 不再出 `_3d/_xy/_xz/_zy`；补写 PNG `pHYs`=300 dpi（ImageIO 重编码会丢 dpi，改为 `writePng` 手插，拼版/裁白边/去框/拼图全部走它）；分辨率整体 ×1.5（`SCALE` 常量：`BLOCK_H` 2400→3600、字号边距色标同步、分面画布短边 1200/长边 3600），总表约 5265×4065 |
| v1.7.16 | 2026-11-20 | 产物不再平铺在 `output/`：驱动把 `j.outdir` 改为 `output/<模型文件名去 .mph>/`（`modelBase()`），CSV 与场图都落该子文件夹；`modelsdir` 默认值仍取 `output` 的父目录；驱动日志首行打印产出目录 |
| v1.7.17 | 2026-11-20 | 只改 `cli.ps1`（驱动仍是 v1.7.16，不用重编）：① 所有选择项改成上下键菜单（`Read-Menu`：`▸` 反色、`[n]` 标号保留、数字+Enter 仍可直选；选模型空格勾选、`a` 全选；无人值守重定向时退回输入序号）；② 窗口尺寸改为启动时一次定好、收尾再按像素钉一次高度，去掉 `mode con ... lines=46` 兜底——那是"高度先满足、随后又缩回"的原因；`run.bat` 先设 88×45 消除启动闪屏；③ 去掉结尾「（每个模型一个同名子文件夹）」等废话 |
| v1.7.18 | 2026-11-20 | 只改 `cli.ps1` + `run.bat`：① 修掉启动时 cmd 报的一段乱码——`run.bat` 改成 CRLF + 纯 ASCII 注释（UTF-8 中文注释 + LF 换行会让 cmd 把 rem 行和 powershell 行拼成一条乱命令）；② 菜单不用 `[x]` 了：游标 `❯`、勾选 `●`/`○`，勾选的白字、未选暗灰，不再和序号混淆；确定后清框只留 `✓ 已选` 一行；③ Y/N 提示全换成 `是`/`否` 菜单（`Read-Confirm`）；④ 模型列表直接显示快捷方式指向的模型名，不再写「链接名 → 目标」，也不标色；⑤ 新增 `Cut-Text`，菜单项与结论行按显示宽度截断，长名字不再撑破框 |
| v1.7.19 | 2026-11-21 | 只改 `cli.ps1`：① 所有方框统一内宽 `$script:BoxW = 76`（`Get-BoxWidth`）——标题框、菜单框、进度框、汇总框左右边缘现在对齐，原先进度框固定 74 而其它框随内容伸缩；② 新增 `Trim-Row`，动态内容（作业名、进度细节、模型名）超宽就截断加 `…`，框不再被撑宽；③ 状态条宽度跟方框右缘对齐；④ 窄终端（BufferWidth 偏小）自动等比收缩，不会折行打乱原地刷新的框 |
| v1.7.20 | 2026-11-21 | 只改 `cli.ps1`：开场加 6 行 ANSI 阴影字标 `COMSOL`（`Write-Banner`），对角渐变逐字符上色（白→亮青→深青，`Get-ArtColor` 5 色标插值）；颜色走 24 位 ANSI，靠 `Enable-VtColor` 打开 VT，重定向或拿不到 VT 时退化成单色 `DarkCyan`；字距统一，C 与第一个 O 之间不留额外空隙；标题框文字由「COMSOL 远程自动导出 CLI」改为「会话配置」（产品名已在字标里） |
| v1.7.21 | 2026-11-21 | 只改 `cli.ps1`：① 启动不再打印「模型目录/配方目录/模式」方框与 `COMSOL : <路径>` 一行，开头只有字标；② 字标前留一个空行；③ `Initialize-ConsoleWindow` 提前到函数定义后立刻调用（原来在解析完配置之后、字标之前才调，结果先出字再改窗口），现在窗口尺寸在任何输出之前就定好 |
| v1.8.0 | 2026-11-21 | 只改 `cli.ps1`（驱动仍 v1.7.16）：① 开跑前不再打印「日志 / 输出」两行路径；② `[入队]` 行只打模型名，不再接 `→ 输出.csv`；③ 新增第三种模式「监视」（`-Mode watch`）：不选模型、不建作业、不改队列，直接盯队列里在跑的作业（顺便把上次遗留的 pending 接着跑），窗口关掉后重开一个选它即可；④ 模式菜单去掉括号解释（`求解并导出` / `只导出` / `监视正在跑的任务`）；⑤ 进度框里 `按键 Q 退出监视（计算不受影响）` 去掉括号；⑥ 字标下新增版本行 `v1.8.0 远程批量求解与导出`（`$script:CliVersion`） |
| v1.8.1 | 2026-11-21 | 只改 `cli.ps1`：① 版本号并到字标末行右侧（`COMSOL …… v1.8.1`），不再单独占一行，也不再跟副标题；② 活动框渲染改成「相对锚定 + 整块重画」：`Show-LiveBox` 不再记绝对行号、不再按行做文字差量，改为每帧从 `CursorTop - LiveCount` 回退到框顶整块重写，`Clear-LiveBox` 同样按 `CursorTop - LiveCount` 擦除。修公共电脑（控制台滚屏/窗口较小/CPU 满载）上出现「框只剩顶边 + 第二三行被第一行内容覆盖」的错位 |
| v1.8.5 | 2026-11-24 | 新增 02_特征频率通用大表；global 块随表导出扫描参数。 |
| v1.8.8 | 2026-11-24 | 同批模型全部异步启动，移除并发数设置。每个模型独立状态框，共用行缓存，支持小窗口翻页。 |
| v1.8.7 | 2026-11-24 | 按所选研究的启用步骤区分特征求解，停止外推求解 ETA，单作业、并行和恢复监视使用同一口径。 |
| v1.8.6 | 2026-11-24 | 双作业独立取消、并列进度与逐项完成通知；队列单写者和恢复接管；近期速率 ETA；活动框仅刷新变化行。 |
| v1.8.4 | 2026-11-24 | 菜单在预留的屏幕行内刷新，方向键切换和退出时清除旧标题。 |
| v1.8.3 | 2026-11-24 | 修复远程控制台菜单空闲时重复打印标题。等待按键期间仅轮询键盘，保留方向键和序号选择。 |
| v1.8.2 | 2026-11-21 | 只改 `cli.ps1`：进度框「时间」行只留一个时间——`总时长`（从作业启动算起，到秒）+ `剩 …`（到分钟），删掉阶段用时、`（合计 …）` 括号、`预计 HH:mm 完成`；样式 1/3 同步；删掉 `Format-Finish` 与 `Finish` 字段。时间行长度从约 60 列降到约 35 列，不再被 74 列内宽截断 |
| v1.7.8 | 2026-11-20 | 修 image 块多解节点报 `Unknown feature`：`Solution` 数据集的 `solution` 只能绑单个解节点，改成按全局 `SolNum` 定位节点后取节点内序号；堆上限加 64GB 封顶（公共电脑几百 GB 内存时不会给到 300GB+） |
| v1.7.9 | 2026-11-20 | 诊断补强：驱动每次启动打 `驱动版本=` 与 class 路径/修改时间（缺这行就是旧 class）、块失败打 FlException 全文与自己的栈帧、场图每步打阶段日志；`cli.ps1` 比对 class 里的版本串（`ExpectedDriverVersion`），不一致时启动前警告并写进 launch.txt；`update.ps1` 新增 `Repair-Driver`：版本不一致时用 COMSOL 自带 javac 自动重编 |

## 8. 待验证 / 已知缺口

- COMSOL 6.2 音叉模型已有三个特征解节点，各含一个解。modes 限取前两行，eigenslice 的三个平面共交付 9 张 PNG。单节点包含多个特征模态的切片仍待独立样本验证。
- `spectrum` 曲线图横轴取默认（未强制设为波长），多条解曲线会画在同一张图上。
- 六作业并发、单项取消和旧队列恢复已通过 Windows PowerShell 5.1 替身进程测试。真实模型同时运行仍取决于公共电脑的许可和资源。

### v1.11.0 日志导出验收（2026-11-26）

Windows PowerShell 5.1 从 `run.bat` 只导出已有模型，逐段对照保存的日志原文。6.4 波长扫描模型导出 6 个节点和研究耗时 206.852 秒。6.2 瞬态模型导出 3 个节点和研究耗时 0.303 秒。6.2 教程模型清除了场解，仍成功导出 3 个日志节点。无运行日志的模型返回退出码 4，交接清单记录原因。复用一个已完成的批处理作业时，导出的 58,962 字节批处理日志与该作业原件逐字节一致。

### v1.9.0 本地验收（2026-11-25）

| 场景 | 结果 |
|---|---|
| 6.2 瞬态模型 | 25 个时步，限取两行，运行于自带 Java 11。 |
| 6.4 已解波长域模型 | 4 个解身份、3 个吸收域；单点场图按 sol3/1 导出。 |
| 空解和缺切面 | 空解返回非零。后一块切片失败时，前一块 CSV 可交付，清单列出 8 个缺件。 |
| 三作业恢复 | 关闭测试调度器，续跑接回第一个进程，按 ID 终止第二个，第三个独立完成。 |
| 离线更新 | 从干净发布目录打包，全量安装、原 ZIP 保留。删掉 image 模块的包在覆盖前被拒绝。 |

### 历史实现（v1.6；现行取数与预算见第 4、6 节）

- **先清点再取数**：驱动打开模型后先对每个解节点读 `model.sol(tag).getSize()`（`[自由度, 解数]`），日志打印 `解节点 solX: N 个解` 与 `待导出解数`。`getSize()` 抛错（未初始化的解）的节点记 0 个解并跳过。
- **按块显式指定解编号**：不再依赖 `innerinput=all` 一次取完——解数大（如 651 个 λ）时 COMSOL 会静默少给列。每块用 `innerinput=manualindices` + `solnumindices="1 2 …N"` 精确请求，块大小 `Chunk`（配方字段，默认 200）。
- **列数硬校验**：每块 `getReal()` 返回列数必须等于请求解数，否则抛错中止（提示可能是解没存全或堆不够）。整表行数不再可能比解数少而不报警。
- **NaN 不再静默丢弃**：解不出数（NaN/Inf）的解计数后默认**报错**，不写半截表；确认这些点本来就无定义时，在该块加 `Allownan=1` 才跳过。
- **流式写盘**：逐行写 `<outname>.csv.part`，全部成功才改名；中途失败不留半截 CSV。
- **去重**：整行做键进 `HashSet`（`RowKey`），替掉原先逐行线性比较（42 万行时跑不完）。
- 数据集仍按解节点各建一个 `Solution` 数据集 `dset_sol_<解节点>`；建失败时打日志并回退 `dset1`（不再静默）。
- **Java 堆**：`cli.ps1` 按物理内存自动给（默认 70%，最少 4GB），`-Heap 8g` 或环境变量 `COMSOL_EXPORT_XMX` 可覆盖。解数据总量约为 `解数 × 单解大小`（本仓模型约 8.25MB/解，651 解≈5.4GB），堆小于这个量级时取数会失败或短少。

### 本地回归（2026-11-18，只导出不求解）

- `ITO_LN_ITO_202611111720_波长域_(860,0.5,900).mph`（81 解，`chunk=40` → 3 块）：输出 81 行 × 29 列，与 v1.5 时代生成的 `output\ITO_LN_ITO_202611111720_波长域_(860,0.5,900).csv` **逐字节一致**。
- `ITO_LN_ITO_202611121701_sim_xy&r.mph`（5 个解节点 × 13 解 = 65，`chunk=5`）：逐节点 13/13、合计 65/65，去重合并 26 行（基解与参数组合节点本来就重复）。
- `ITO_LN_ITO_202611141149_宽谱波长域扫描.mph`（5.4GB，**651 解**，`chunk=50`，`-Xmx4g`）：`global` 与 `bigtable` 两块都 `期望 651 / 取到 651`，各写出 651 行（4 列 / 29 列）；λ 400→1050 步 1 完整、无 NaN；两个 handler 的 T/R 与 T00/R00 完全一致；与 2026-11-14 的参照表 `results\20261114_宽谱_400-1050nm_ITO无损\谱线_TRA相位_sim_xy500_r150_400-1050nm_步长1nm.csv` 逐行比对，**绝对差 ≤ 5e-6**（即参照文件 6 位有效数字的舍入量级）。导出全程约 12 min，其中取数约 8 min。




## 附：COMSOL 官方 API

驱动里用到的 COMSOL Java API、踩过的坑与验证记录单独成文：[COMSOL-API.md](COMSOL-API.md)。
