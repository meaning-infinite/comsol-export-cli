# 导出配方

配方是一个 PowerShell 数据文件（`.psd1`），**必须存成 UTF-8 带 BOM**，否则 PowerShell 5.1 读不了。

常用的 `01_波长域通用大表` 通过 `Use` 调用 `bigtable` 模块。`02_特征频率通用大表` 直接写 `Export`。两种写法可以混用，作业只展开选中的配方。仅求解跳过配方。离线升级后，列表会隐藏内容未变的旧文件名配方和已停用的反向端口配方。自行修改过的旧文件仍可选择。

## 结构

```powershell
@{
    Task         = '任务名'          # 只用于命名
    Study        = 'std1'            # 要跑的研究标签（GUI 里研究节点右键可看到）
    NameTemplate = '{model}'
    Export = @( <块1>, <块2>, ... )
}
```

## 两种写法

**写法 A（推荐）：调用预制模块**

```powershell
@{
    Task = 'ITO-LN-ITO'; Study = 'std1'
    NameTemplate = '{model}'
    Use = @(
        @{ Module = 'spectrum'; Name = 'spectrum' }
        @{ Module = 'slice2d';  Name = 'field'; Planes = @('xy','zx','yz') }
        @{ Module = 'integral'; Name = 'flux'; Dim = 'surface'; Ents = 'all' }
        @{ Module = 'image';    Name = 'field'; SolNum = '1' }
    )
}
```

模块定义在 `script/modules/*.psd1`，`run.bat -Modules` 可看清单。调用时写的键必须在模块的 `Keys` 里，否则报错（防拼错）。不写 `Name` 时用模块名。

**写法 B：直接写导出块**（老写法，仍然可用，可与 A 混写）

```powershell
Export = @( @{ Type='spectrum'; Name='spectrum'; Plot='true' } )
```

`NameTemplate` 里的占位符：`{task}` 配方 Task、`{model}` 模型文件名、`{stamp}` 时间戳 yyyyMMddHHmm，仅在配方主动写入该占位符时加入文件名。
一份配方有多个导出块时，文件名是 `<outname>_<块 Name>`。

## 同时使用多份配方

在配方菜单用空格勾选，或用 `-Recipe "配方A,配方B"`。每个模型只加载一次，各配方使用自己的 `Study`、`SolScope`、`Solution`、`Chunk` 和命名模板，结果平铺在模型目录里。产物重名时，后一个配方的文件名前缀追加该配方名，实际名称记录在 `EXPORT_MANIFEST.md`。

多选配方时，求解副本按模型名保存。一次求解作业运行一个研究。配方可使用同一研究或留空，留空者沿用本次求解研究。若配方指定不同研究，请分别提交求解。使用“只导出”时可以一起读取不同研究的已有解。

## 解范围与取数预算

| 字段 | 默认 | 用途 |
|---|---|---|
| `Chunk` | `200` | 每次向 COMSOL 要多少个解。解数上千、内存紧时调小（如 `Chunk = 100`）；机器内存富余可调大 |
| `Heap`（命令行 `-Heap`） | JVM 默认值，可用 `-Heap` 或 `COMSOL_EXPORT_XMX` 指定 | Java 堆。解数据总量 ≈ 解数 × 单解大小（本仓约 8.25MB/解，651 解≈5.4GB），堆不够会取数失败 |

```powershell
@{
    Task = 'ITO-LN-ITO'; Study = 'std1'
    NameTemplate = '{model}'
    Chunk = 100
    Use = @( @{ Module = 'bigtable'; Name = 'bigtable' } )
}
```

导出块里还可以写 `Allownan = 1`：默认解不出数的点（NaN/Inf）会报错中止，确认这些点本来就没定义时才开这个开关跳过它们。

`SolScope` 默认 `study`，只查指定研究已启用步骤对应的非空解。缺少步骤绑定且与已停用步骤归属冲突的存储解会在清单中列出。显式设置 `SolScope = 'all'` 可读取模型的所有非空解节点。表末的 `study_tag,sol_tag,sol_num,solution_index` 标识原解。`lambda_nm` 记录可用波长；没有频率的研究留空。数据按双精度写出。

## 导出块

### global — 任意表达式的表

```powershell
@{ Type='global'; Name='TR'
   Expr = @('(c_const/ewfd.freq)/1[nm]','abs(ewfd.S21)^2','abs(ewfd.S11)^2')
   Cols = @('lambda_nm','T','R') }
```

启用的 Parametric 研究步中，每个扫描参数各占一个前置列。数值相同的解保留独立行。`Units` 可与 Expr 一一对应，例如 `Expr=@("c_const/ewfd.freq","1"); Units=@("nm","")`。已写 `/1[nm]` 的表达式留空单位。

### spectrum — 透射/反射谱

```powershell
@{ Type='spectrum'; Name='spectrum'; Plot='true' }
```

默认量为 `lambda_nm,T00,R00`（零阶透射、零阶反射）；`Plot='true'` 再导一张 T/R 曲线 PNG。

### slice2d — 多切面二维正投影（推荐）

```powershell
@{ Type='slice2d'; Name='field'; Expr='ewfd.normE'
   Planes=@('xy','zx','yz'); At='auto'; Width='1200'; Height='900' }
```

每个平面单独出一张 **二维** 图：`xy` 是俯视、`zx` 是侧视、`yz` 是正视，不是三维透视图。
`At` 是切面沿法向的位置（m），`auto` = 该方向几何中心（按几何长度单位自动换算）。

### integral — 线积分 / 面积分

```powershell
@{ Type='integral'; Name='flux'; Dim='surface'
   Ents='all'; Expr=@('ewfd.normE'); Cols=@('E') }
```

`Dim` 取 `surface` 或 `line`；`Ents` 写 `all` 或实体编号 `3,4,17`（编号在 GUI 的几何/选择里看）。
编号不存在会报错并停止该块。输出 CSV：一行一个解。

### modes — 特征频率数值

```powershell
@{ Type='modes'; Name='modes'; Expr=@('ewfd.freq'); Cols=@('freq') }
```

`MaxModes` 默认 50，限制整个 modes 块的解数。`mode` 与 `solution_index` 对应，完全相同的简并模保留独立行。

### bigtable — 通用原始大表（推荐给谱线类需求）

```powershell
@{ Type='bigtable'; Name='bigtable'; Params='all'; AbsDomains='auto'; AbsExpr='ewfd.Qh' }
```

上方或下方单端口入射都选 **01_波长域通用大表**。启用端口 1、2，只打开其中一个波激励。内置端口扫描须关闭。只导出已有解时，保留求解时的激励设置。每次只写入本次激励对应的系数。清单记录激励端、透射与反射的名称。

| CSV 的 excited_port | 透射 | 反射 |
|---|---|---|
| 1 | `S21_re S21_im phase_S21_rad` | `S11_re S11_im phase_S11_rad` |
| 2 | `S12_re S12_im phase_S12_rad` | `S22_re S22_im phase_S22_rad` |

- `<参数名>_val` 按模型全局参数自动成列。
- `lambda_nm freq_THz T00 R00 T_total R_total A_1-T-R Pin_W` 在两个方向都保留。T00、R00 为当前方向的零阶透射、反射复振幅模方。
- `phase_T_minus_R_rad` 为透射减反射的最短有符号相位差（−π 至 π）。画绝对相位差谱时，横轴用 `lambda_nm`，纵轴用 `abs_phase_T_minus_R_rad`（0 至 π），角度制乘 180/π。任一系数为零时，对应相位和两列相位差留空。
- `Qrh_ITO_<layer>_W` / `A_ITO_<layer>_pct`：每个吸收域一组；`<layer>` 由 `AbsDomains` 决定
- `Qrh_ITO_total_W` / `A_ITO_total_pct`

配方 01 按每个解节点的实际几何对 `ewfd.Qh` 做体积分。切换数据集后重新选择电极域，检查选域、体积与两层的上下顺序。改变周期、孔半径或单层厚度 `L_ITO` 时无需修改配方。CSV 的 `L_ITO_val` 跟随各解，单位沿用模型。当前模型几何以 nm 为单位。

在现有无 PMMA 模型中，启用的 ITO 是下电极域 3、上电极域 5，合计只包括这两层。域 8 是空气孔，停用材料中残留的选域不会生成 `hole_d8` 列。含 PMMA 的两电极模型通常为域 3、6。域号以本次模型为准。清单列出材料、域号和每个解节点首点的体积、z 中心及厚度参数。

读取新旧大表时，按实际表头提取上下电极，避免依赖旧表的空气孔列或固定厚度。对孔内确有 ITO 的早期模型，自动选域仍保留第三个域。

配方 01 在同一行保留两个端口的模波矢。对平行于 xy 平面的端口，`port1_kpar_over_k0` 为面内波矢模长与真空波数的比，`port1_kx_over_k0`、`port1_ky_over_k0` 为归一化分量的实部。端口 2 对应 `port2_kpar_over_k0`、`port2_kx_over_k0`、`port2_ky_over_k0`。按 `excited_port` 选择激励侧核对入射面。缺少相应端口变量时，该项留空。

在 `bigtable` 块中用 `Expr`、`Cols` 成对追加全局量，`Units` 可指定各项单位。附加列按列顺序写在吸收合计之后。非有限值留空，清单记录各列空值行数。配方 01 用 `try_catch(表达式,NaN)` 兼容缺少这些变量的模型。

`AbsDomains` 三种写法：
| 写法 | 效果 |
|---|---|
| `auto`（默认） | 只取名称含 ITO 的启用材料域，按首解 z 中心从低到高命名，多于三个域使用 `d<域号>` |
| `3:lower,5:upper` | 显式指定域号与名字（域号在 GUI 里看） |
| `none` | 不做吸收分解 |

`Params` 三种写法：`all`（默认，全部参数）/ `none` / `sim_xy,r` 或 `@("sim_xy","r")`（指定名）。未知名报错。多组件模型指定 `Component`；`Material` 可填启用材料的标签或名称，`Selection` 可填命名域选择，两者择一。Pin_W 为零时保留绝对功率、归一化百分比留空；AbsDomains=none 时吸收合计留空。

### image — 场图（只出 1 张组合总表）

```powershell
@{ Type='image'; Name='field'; Expr='ewfd.Ex,ewfd.Ey'; Width='1200'; Edges='on'; Grid='off' }
```

`Expr` 默认 `ewfd.Ex,ewfd.Ey`：**逗号分隔就逐分量各占一块**，拼进同一张总表（不再每分量各出一套分面图），300 dpi：

| 文件 | 内容 |
|---|---|
| `<名>_field_all.png` | 组合总表（唯一产物）：每分量一块（三维｜x-y 上、x-z/z-y 下），二维自己画竖轴与竖色标 |

分面图只在作业临时目录里存在（`<作业目录>\render-work\`），拼完即删，不会再散落到 `results`。


二维图按切面真实长宽比出图（`Height` 不写就自动算），不做拉伸；分辨率按 300 dpi 的像素密度给足（总表约 5200×4000）。
`Edges`（默认 `on`）画域边界线；`Grid`（默认 `off`）画三维坐标框；`Title` 空 = 「平面 + COMSOL 自动量名」。
`SolNum` 默认 1。按 CSV 的 `solution_index` 选全局序号，或同时填 `SolTag` 和节点内的 `sol_num`。即使某些行通过 Allownan 跳过，编号仍指向同一个解。

也可以走模块写法（推荐）：

```powershell
Use = @( @{ Module='image'; Name='res739'; SolNum='88' } )
```

### eigenslice — 每个特征频率三张切面图

```powershell
@{ Type='eigenslice'; Name='eigen'; Expr='ewfd.normE'
   Planes=@('xy','zx','yz'); At='0'; MaxModes='20'
   Width='1000'; Height='800' }
```

对每个节点的前 MaxModes 个解导出各请求平面，文件名含块名、模态号、平面，多节点时额外含节点序号。缺少任一请求切片时，EXPORT_MANIFEST.md 列出缺件；模型里有多个解节点时文件名带 `_s<j>` 以免互相覆盖。
要求模型里的特征频率研究已经求解过（驱动跑的是配方的 `Study`，特征频率那一步必须在同一个研究里）。

## 常用配方

| 配方 | 适用解 | CSV 内容 |
|---|---|---|
| 01_波长域通用大表 | 端口 1 或 2 单独激励的波长域 | 参数、方向、复系数、功率、相位、吸收及两端波矢 |
| 02_特征频率通用大表 | 复特征频率 | 研究扫描参数、实频率 THz、带符号虚频率 GHz、波长 nm、Q |
| 99_求解器历史记录导出 | 已求解的研究 | 求解日志及耗时 |

02 默认研究标签 std1，已有特征解选择「只导出」。用 Study 选择目标研究。波长取 c/Re(f)，Q 取 Re(f)/(2|Im(f)|)。虚部为零会产生非有限 Q，默认导出报错。参数列沿用驱动的求值单位。global 块保留简并模及其原始解编号。该表用于频率与 Q 对照，场型需单独导出。

## 例子

- `01_波长域通用大表.psd1`：导出波长域参数、透反射、相位和吸收。
- `example_多模块全导出.psd1`：四种类型各一个块，抄字段用。
- `example_模块.psd1`：只用模块调用的写法（推荐从这里抄）。
- `80_20261119_候选共振细扫_共振场图导出.psd1`：7 个共振点各调用一次 `image` 模块，一次出 7 组场图（`SolNum` 就是各点在解序列里的序号）。
