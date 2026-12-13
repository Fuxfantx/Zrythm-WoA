<h3 align="center">WoA Overlay for Zrythm</h3>
<p align="center">在 Windows on ARM 上以原生 ARM64 构建 <a href="https://github.com/zrythm/zrythm">Zrythm</a>；<br>ARM64 映像加载不了的 x64 插件，走一层进程外桥接。</p>

<p align="center">
  <a href="#这个仓库是什么">是什么</a> ·
  <a href="#快速开始">快速开始</a> ·
  <a href="#需要些什么">需要准备</a> ·
  <a href="#构建出的是什么">构建产出</a> ·
  <a href="#本机实测">本机实测</a> ·
  <a href="#现状与边界">现状与边界</a> ·
  <a href="#文档">文档</a> ·
  <a href="#许可与商标">许可与商标</a>
</p>

<p align="center"><sub><a href="README.md">English</a> · <b>简体中文</b></sub></p>

---

这个仓库里没有 Zrythm 源码的副本，只有跟它并排放着的两样东西：

1. **`overlay/`** —— Windows on ARM 构建所需要的那些改动，锁定在上游某一个提交
   （`9997895e4d5`，也就是 tag `v2.0.0-alpha.10`）。里面有一份针对应用源码的补丁、一套给 vendored
   第三方源码树用的带哈希校验的替换规则，以及几个 Conan profile，分别描述可移植的 ARM64 构建和按本机调过的
   ARM64 构建。
2. **`tools/build.ps1`** —— 一个脚本走完全程：查机器、按锁定提交取源码、套 overlay、解依赖、探测这颗
   CPU 真正支持的指令集基线、以完整 link-time optimization 编译、打成安装包、把包里每个二进制都核一遍，
     最后只清掉这次运行自己造出来的东西，留下安装包和构建报告。

这里没有 fork：上游还是上游，构建过程也从不要求本仓库出现在源码树里面。

## 这个仓库是什么

| 部分 | 位置 | 作用 |
| --- | --- | --- |
| 源码 overlay | `overlay/windows-arm64/source.patch` | 相对锁定提交的 36 处文件改动：一层进程外插件桥接（客户端在 `src/plugins/`，宿主在 `tools/plugin-bridge/`）、若干 ARM64/MSVC 适配、新机器上缺一不可的 ASIO 与依赖源接线，以及配套的单元测试 |
| 第三方 overlay | `overlay/windows-arm64/overlay.json` | 按顺序执行、带哈希校验的文本替换规则，覆盖 `ext/soxr`、`ext/zita-resampler`、`ext/backward-cpp`、`ext/weakjack`，并附带 configure 期的复查 hook；NEON 靠它真正启用（包括那个决定内核是否被编进去的编译宏），几处只在 MSVC 上出的编译问题也靠它修掉 |
| Conan profile | `overlay/windows-arm64/files/conan/profiles/` | 分别是可移植 ARM64、ARM64EC，以及按本机调过的原生 profile —— 后者的 `/arch` 取值会在构建时用实测结果替换掉 |
| 构建脚本 | `tools/build.ps1` | 下面要讲的十一个阶段；带一份状态日志，所以中途被打断之后是接着跑，不是从头再来 |
| 几个小工具 | `tools/` | `probe-isa.c`（给 `/arch` 提供特性依据）、`probe-cpu.cpp`（核拓扑与每核速率，调度改善的那组数字就是这么测出来的）、`verify-pe-arch.py`（核对包里每个 PE 映像）、`apply-overlay.py`、`patch-asio-sdk.py`、`build-bridge.ps1`、`check-encoding.py` |
| 调度改善 | `tools/eco-launch/eco_launch.c` | 让每个编译进程在 Windows「后台执行效率模式」之外启动。在异构的 ARM64 芯片上，这一项大约影响三分之二的吞吐量 |
| 文档 | `docs/` | 构建流程、overlay 里每一条改动的由来、实测的插件支持矩阵，以及商标上的立场 |

## 快速开始

```powershell
# 只报告这台机器能做到哪一步，什么都不改
powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1 -Check

# 完整的原生构建：取码、套 overlay、解依赖、编译、打包、校验、清理
powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1

# 要做成可移植的包，而不是按本机调优
powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1 -Target portable

# 修好某一阶段的成因之后，单独重跑那几段
powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1 -Only build,package

# 装到官方安装包会放的位置，然后核实确实装进去了
powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1 -Install
```

安装包落在 `dist\`，旁边就是 `build-report.json`，里面记着路径、大小、SHA-256、锁定提交、
ISA 等级，以及用到的 ASIO SDK。跑完默认删的是**这次自己造出来的东西，而且删干净**：工作目录里只清
本流程创建的那些条目（其他文件原样保留并逐一列出），依赖缓存也一并删除 —— 既包括缓存根目录，也包括
本工程 Conan 配置放在系统盘根上的短路径包存储目录。要留着缓存做增量重建就用 `-KeepCache`，要整棵树
都不动就用 `-KeepWork`。每一项删除都会回头核验（Windows 对仍处于「待删除」状态的目录会先回报成功），
之后还会检查有没有本流程造出来却仍然在盘上的东西，有就判失败。本机一次真实运行释放了 42.8 GB 包
存储与 1.1 GB 缓存根，除了 `dist\` 与已安装程序，构建痕迹清零。

「删干净」这半边先前是缺的：旧版把缓存当作不可触碰，甚至看不见那个存储目录，于是在清理阶段
报告成功的机器上留下 42.8 GB；由此产生的磁盘压力又逼出一刀手动删除，把已配置好的构建树弄坏。现在
存储目录的名字由 Conan home 推导（与上游配置算的是同一个哈希），所以就算没有运行记录也能归属并清理。

工作目录默认**不是**仓库里的 `.work`。这不是洁癖：CMake 4.x 无法在带空格的路径下配置本工程
（`ext/soxr` 里的 `cmake_dependent_option` 是先把源码目录塞进字符串、再求值的，路径里的空格会把
条件劈成两半，报 `if given arguments: "EXISTS" …`）。脚本会挑第一个既短又没空格、并且写得进去的位置
——本机是 `<盘符>\woa-work`——并把选中结果打出来；`-WorkRoot` 可以覆盖。

`-Install` 安装时不带 `/DIR`，让安装器用自己默认的目录，也就是 `C:\Program Files\Zrythm 2.0\`：
这一点是把官方 alpha.10 ARM64 包装上再读注册表核实过的，不是照文档抄的。装完会核对
`InstallLocation`、`bin\zrythm.exe`、`--verify-installation`、缓存里的 `ZRYTHM_WITH_ASIO` 与
`ZRYTHM_ASIO_USE_EXTERNAL_SDK`，
以及注册表版本号**确实变了**——最后这条是踩过坑才加的：UAC 没点时旧安装原封不动，
而前面每一项检查照样全过。安装需要管理员权限，会弹一次 UAC。

每个阶段都可以重复执行，失败时会把它自己的日志文件名说出来。一旦失败，不会删掉任何东西。

## 需要些什么

| 条件 | 为什么需要 | 备注 |
| --- | --- | --- |
| Windows on ARM | 构建产物是原生 ARM64 | 放到 x64 机器上跑时脚本会直接停下。那种机器上「按本机调优」根本无从验证，与其交一个说不清的包，不如不交 |
| Visual Studio 2022 及以上，装好 ARM64 C++ 工具集 | 要用原生 `cl`/`link` | 通过 `vswhere` 定位；没有用 `Enter-VsDevShell`，因为环境变量里有大小写重复的项时它会抛异常 |
| Python 3 加一个 virtualenv 里的 Conan 2 | 解析依赖 | 脚本会在 `PATH` 和 `.venv`/`venv` 里找 `conan`；不会往你自己的 Python 环境里装东西 |
| Inno Setup 6.7 或更新 | CPack 的 `INNOSETUP` generator | 更老的版本不认识 ARM64 目标 |
| 约 40 GB 可用空间 | Release 构建树，加上 link-time optimization 的中间产物 | 空间往往到链接过半才耗尽，那时的症状是后面几个目标报「调试信息损坏」，而不是提示空间不足 |
| ASIO SDK | 音频后端要完整支持 ASIO | 可选，详见 [docs/BUILDING.md](docs/BUILDING.md)。只有加了 `-AcceptAsioLicense` 才会去下载 —— 接受一份许可协议不该由这个脚本替你决定 |

## 构建出的是什么

`-Target native` 情况下：

| 方面 | 取值 |
| --- | --- |
| 架构 | 全程原生 ARM64 |
| ISA 基线 | 由 `tools/probe-isa.c` 测出，再写进 profile；可移植构建的默认值是 ARM64 基线加 LSE |
| 优化 | 编译 `/O2 /Ob3 /GL`，链接 `/LTCG /OPT:REF /OPT:ICF` |
| 核验 | 脚本会去读 `build.ninja`：`/GL` 不在、任何规则带着 `/Od`、或者 `/arch` 根本没生效，构建就判定失败 |
| x64 插件 | 通过进程外的桥接宿主支持；它是包里唯一的 x64 二进制 |
| ARM64EC | 没有；交付的映像都是纯 ARM64 |

ISA 等级刻意不查 CPU 型号表。探针只报告操作系统对各项 `IsProcessorFeaturePresent` 查询答了「有」，
基线取到它的先决特性全都具备的最高一档。在我开发用的这台机器上，结果是 `/arch:armv8.6`（BF16 在；
EBF16 报的是没有，按仅供参考处理）。

有两样东西是故意排除的，而且理由都写在代码里，没有留给运气：**SVE/SVE2**，因为 MSVC 的 ARM64
后端不会自动向量化到 SVE，把基线抬到那一档换不来任何收益；**SME**，因为见过操作系统报 SME 可用、
而它本该一并具备的各项特性却全报没有，那样编出来的代码跑起来会直接撞上非法指令。

## 本机实测

一台笔记本，一轮测量。Snapdragon X2 Elite Extreme（18 个逻辑 CPU）、Windows 11 ARM64、
Visual Studio 2022（MSVC 14.51）、Conan 2.34、Inno Setup 6.7。请把下面这些当作那台机器上的数字，
别当成规格。

| 检查项 | 结果 |
| --- | --- |
| 安装包 | 47.0 MB，96 个 PE 映像：**95 个原生 ARM64**、1 个 x64（桥接宿主）、0 个 ARM64EC |
| `zrythm.exe --verify-installation` | 通过 |
| 单元测试，Release 且完整 LTO | **395/395**，没有跳过、没有禁用 |
| VST3 插件（arm64 夹具） | 9 个模块、9 个实例化成功、8 个参数、6 个出音频、0 次崩溃 |
| CLAP 插件 | 10 个模块、10 个实例化成功、5 个参数、6 个出音频、0 次崩溃 |
| LV2 插件 | 11 个模块、11 个实例化成功、9 个参数、5 个出音频、0 次崩溃 |
| x64 夹具走桥接 | VST3 4/4、CLAP 10/10、LV2 9/10 —— 全程没有关闭任何架构检查 |
| 桥接乐器在音频图里弹得响吗 | 往 MIDI 输入端口送一个音符，得到 0.25 × (101/127) = 0.198817；同一个 block 不送音符时是 0.0 |

插件那几行的数字来自本仓库自带的测试夹具，测的是加载、参数、状态、音频和 MIDI 这几件事，
不是一份商业插件清单。

## 现状与边界

如实说。一份漏掉缺口的支持清单，就不算支持清单。

* **LV2 早前经 x64 桥接只测到 9/10，原因是一个 `state-files.lv2` bundle。** 补上
  `state:makePath`/`state:freePath` 之后它能实例化、状态也能原样来回，arm64 那一栏现在是 11/11。
  桥接那条路径是拿 `bridge_verify.cpp` 测的，夹具集不大。
* **申报零音频输出的插件会被拒绝。** 但测试集里没有任何一个真实 bundle 走到这条拒绝路径 ——
  没有夹具申报零输出。所以这条分支是「没测到」，不是「坏了」。
* **VST3 在扫描期的端口几何仍是个占位值。** 总线布局要有实例才问得到，而在目录扫描过程中随意创建
  第三方组件有可能把整次扫描带崩，所以权威数字改到实例化之后再读。也就是说，插件在浏览器里还没加载
  时，显示的宽度可能是猜的。
* **不发布 `CLAP_EXT_AUDIO_PORTS` 的 CLAP 类**，扫描期会保留一个假定成立的立体声几何。这是假定，
  代码里也是按假投标的。
* **按本机调优的构建不是发布目标。** `/arch:armv8.6` 依赖探针在*这台*机器上查到的特性；换一台
  ARM64 电脑若缺这些特性，跑起来就是非法指令。给别人请用 `-Target portable`。
* **没有做性能基准测试。** 相对 x64 构建、或相对上游 ARM64EC profile 的吞吐量如何，这里不作任何说法。

## 文档

| 文档 | 内容 |
| --- | --- |
| [docs/BUILDING.md](docs/BUILDING.md) | 十一个阶段逐段讲、每个开关的用处、每种失败意味着什么、以及怎么接着跑 |
| [docs/OVERLAY.md](docs/OVERLAY.md) | 每条补丁和规则改了什么、为什么要改 |
| [docs/SUPPORT.md](docs/SUPPORT.md) | 实测插件矩阵、每一列统计的是什么、以及已知的缺口 |
| [docs/TRADEMARKS.md](docs/TRADEMARKS.md) | 本仓库怎么对待上游商标，以及哪一处没能照做 |

## 检查门禁

```powershell
python tools\check-encoding.py    # 只收 UTF-8：无 BOM、无 mojibake、无没替换掉的占位符
python tools\apply-overlay.py --root <clone> --overlay overlay\windows-arm64\overlay.json --mode check
```

写 `check-encoding.py` 是因为两件事都真实发生过：用 PowerShell 的 `>` 重定向出来的构建日志会变成
UTF-16，而从控制台复制过去的一张表到了下一台机器上就成了 mojibake。它第一版把自己那份匹配模式列表
也一并报了 —— 这正是它的用处：一个在自己仓库里跑不过的门禁，算不上门禁。

## 许可与商标

源码采用 **AGPL-3.0-or-later**，与上游程序一致；准备回提交给上游的那部分文件，另外受该项目
第 7 条附加条款约束。见 [NOTICE.md](NOTICE.md)、[LICENSE](LICENSE) 与 [LICENSES/](LICENSES/)。

本仓库**与 Alexandros Theodotou 及 Zrythm 项目没有隶属关系，也未获其背书**。「Zrythm」是
Alexandros Theodotou 在英国注册商标，这里只用它来指明本 overlay 针对的是哪个上游程序，并遵循该项目自己的
[商标政策](https://github.com/zrythm/zrythm/blob/master/TRADEMARKS.md)：不用 logo，不暗示背书，
不声称获得了授权。至于政策对*分发*的限制 —— 修改过的构建在取得书面同意之前不得以「Zrythm」之名发布 ——
后果写在 [docs/TRADEMARKS.md](docs/TRADEMARKS.md) 里，其中也包括本仓库从内部修不掉的一件事：
它自己的 GitHub 仓库名。

原始源码：<https://www.zrythm.org/>，仓库 <https://github.com/zrythm/zrythm>。
