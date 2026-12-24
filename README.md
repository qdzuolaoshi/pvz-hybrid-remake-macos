# pvz-hybrid-remake-macos

把 Windows 版「植物大战僵尸杂交重制版」（Godot + C#/.NET 的同人重制游戏）做成 **Apple Silicon Mac 原生应用** 的构建脚本和补丁。最近测试的游戏版本是 **0.35.0**。

> 本仓库**不包含任何游戏文件**（资源包、程序、图片、音效）。你需要自己合法获得 Windows 版游戏，脚本只在本机读取它，生成仅供个人使用的 Mac 应用。游戏版权归原作者所有。

## 思路

这个游戏不是在原版 PvZ 程序上改的，而是用 Godot 引擎重新做的，而 Godot 本身支持 macOS。所以不需要移植游戏代码，只需要：

1. 保留游戏自己的资源包（`.pck`）和 C# 程序集；
2. 把 Windows 版的 Godot 引擎和 .NET 运行库，换成官方的 macOS 版；
3. 修正只在 Mac、Apple 芯片或 120 Hz 屏幕上出现的问题。

所有补丁都打在应用里的副本上，你的原始游戏文件只读不改。

## 已解决的 Mac 问题

### 启动与加载

| 问题 | 原因 | 处理 |
|---|---|---|
| Mac 解压不了 Windows 打的压缩包 | 用了 Deflate64 压缩 | `tools/deflate64/`（带 GBK 文件名和 CRC 校验） |
| 启动报错「Failed to get GodotPlugins initialization function pointer」 | Windows 发布时把游戏程序集标成了「只能在 x64 上运行」 | 程序集是纯 IL，把架构标记改成 ARM64 |
| 从 0.35 起，程序集里还带有 Windows x64 的机器码（ReadyToRun），Mac 的 .NET 拒绝加载 | 作者发布时做了预编译 | `strip_r2r.py` 去掉 x64 机器码，只留 IL；再用微软的 crossgen2 预编译成 Apple 芯片的机器码 |
| .NET 加载组件失败 | 依赖清单是 win-x64 的 | 把 `deps.json` 改成 osx-arm64 |
| 进主界面前卡好几秒 | 资源包里约一万个资源是文本格式，要在主线程逐个解析 | `binres/`：构建时转成 Godot 的二进制格式，并把转换前后的资源逐个导出比对，有差异的保留文本格式。0.32.1 的加载时间从约 10 秒降到约 3.5 秒 |

### 画面与流畅度

| 问题 | 原因 | 处理 |
|---|---|---|
| 角色缺部件（普通僵尸的领带和手臂、坚果本体等） | 角色着色器用浮点运算解码「部件是否可见」，苹果 GPU 算错 | `shader_intmask.py` 改成整数位运算 |
| 120 Hz 屏幕上，僵尸和子弹一顿一顿 | 帧率设成 120 时，动画每秒仍只推进 30 步，子弹位置每秒只更新 60 次 | `dll_patch.py` 修改应用里那份 `PlantsVsZombies.dll`（只认识 0.34.0 和 0.35.0，其他版本保持原样）：僵尸和子弹每帧都移动，碰撞等逻辑不变；实测行走速度与原版相差不到 0.6% |
| 动画卡顿 | 游戏「选项 > 动画帧率」默认 30；垂直同步关闭 | 打开垂直同步；在游戏里把动画帧率调到屏幕的刷新率（60 或 120） |

### 窗口与全屏

| 问题 | 原因 | 处理 |
|---|---|---|
| 窗口可以被拉成任意比例，每次打开都回到默认位置 | Godot 不锁定比例，也不记住窗口 | 启动器 `launcher.c` 加载注入库 `PvzHybridMac.m`：窗口保持 9:5、没有黑边，下次打开时恢复大小和位置。`PVZH_NO_ASPECT_LOCK=1` 可关闭 |
| 全屏后把鼠标移到屏幕顶端，菜单栏和标题栏要停很久才出现，有时完全不出现；最小化按钮是灰的 | 从 macOS 26 起，全屏时的菜单栏由系统的另一个进程控制，鼠标每动一下就重新计时，有时还会漏掉；AppKit 在全屏时禁用最小化。早期版本的游戏还会把菜单栏完全隐藏 | 注入库让菜单栏和标题栏（关闭、最小化、退出全屏）在鼠标移到顶端约 0.15 秒后出现；最小化会先退出全屏再收进程序坞。`PVZH_NO_FULLSCREEN_TITLEBAR=1` 可关闭 |
| 用绿色按钮进出全屏后，下次启动又回到原来的模式 | 只有点游戏选项里的「全屏」时，游戏才保存这项设置 | `mac_system.gd` 在窗口稳定后保存这项设置 |
| 菜单是英文；游戏在后台时屏幕不休眠 | Godot 的模板没有中文菜单，引擎运行时一直保持屏幕唤醒 | `zh-Hans.strings`；`mac_system.gd` |

### 鼠标指针

| 问题 | 原因 | 处理 |
|---|---|---|
| 游戏里的白色大箭头几乎不出现，移动时和 Mac 黑色指针交替闪烁 | 游戏只在指针形状变化时设置一次自定义指针；macOS 的跟踪区域、窗口激活会换回系统箭头，窗口服务器有时还会绕过 App 直接换回箭头；游戏还会在多个外观相同的指针对象之间来回切换 | 注入库：指针在游戏画面内时，把系统换指针的请求直接替换成游戏指针；监视窗口服务器的指针序号（`CGSCurrentCursorSeed`），被换掉就立刻补回；外观相同的指针合并成同一个对象。`PVZH_NO_CURSOR_KEEP=1` 可关闭 |
| 有程序在录屏并操作电脑时，指针仍会闪 | 每次移动后，窗口服务器都会换回系统箭头，App 里没有任何调用 | 注入库的守护线程立刻补回；连续被换掉时，改为隐藏系统指针，在透明窗口里画出游戏指针。`PVZH_NO_SOFT_CURSOR=1` 只关闭画出的指针，`PVZH_NO_CURSOR_GUARD=1` 两者都关闭 |

### 声音、提示与退出

| 问题 | 原因 | 处理 |
|---|---|---|
| 有些按钮没有音效 | 游戏数据里本来就没配（Windows 版同样） | `ui_sfx_patch.gd` 接上游戏自带的按键音 |
| 鼠标停在卡槽上不显示植物名 | 重制版没有这个功能（Windows 版同样） | `packet_name_tooltip.gd` |
| 注销或重启 Mac 时被游戏取消 | Godot 对系统的退出请求回答「取消」，之后才自己关闭 | 注入库接管退出请求，游戏存档后正常退出 |
| 0.35 在加载途中退出时偶尔崩溃 | Godot 4.8 退出时先拆掉 C# 一侧，.NET 的终结线程可能还在使用它 | `mac_system.gd`：游戏存完档、所有节点离开场景树后，直接结束进程。全屏时除外，仍走引擎的正常退出 |

表里的 `PVZH_NO_…=1` 是游戏运行时读取的环境变量。先退出游戏，再从终端启动，例如：

```bash
open --env PVZH_NO_CURSOR_KEEP=1 -a 植物大战僵尸杂交版
```

详细原理和排查方法见 [docs/PORTING_GUIDE.md](docs/PORTING_GUIDE.md)（英文）。

## 需要准备

- Apple Silicon Mac；Xcode Command Line Tools（`clang`、`codesign`）；Python 3（命令行工具自带的 3.9 就够用）。0.35 的应用需要 macOS 13 或更高；在 macOS 26 和 27 上测试过。
- Windows 版游戏，解压后的文件夹里有一个 `*.pck` 和 `data_PlantsVsZombies_windows_x86_64/`。
- 与游戏版本对应的官方文件：

| | 游戏 0.31 到 0.34 | 游戏 0.35 |
|---|---|---|
| Godot mono 导出模板 | [4.7-stable](https://github.com/godotengine/godot-builds/releases/tag/4.7-stable) | [4.8-stable](https://github.com/godotengine/godot-builds/releases/tag/4.8-stable) |
| .NET 运行库 | 9.0.x | 10.0.x |
| crossgen2 | 可选，9.0.x | 推荐，10.0.x |

- **Godot 模板**：下载 `Godot_v<版本>-stable_mono_export_templates.tpz`，用同一页的 `SHA512-SUMS.txt` 校验。它是 zip 格式，只需要其中一个文件：`unzip -j <文件>.tpz templates/macos.zip`，再解压 `macos.zip`，得到 `macos_template.app`。
- **.NET 运行库**：`https://builds.dotnet.microsoft.com/dotnet/Runtime/<版本>/dotnet-runtime-<版本>-osx-arm64.tar.gz`，解压到一个文件夹。`<版本>` 是完整的版本号，0.35.0 的构建用的是 10.0.16；其他版本号见 [.NET 10](https://dotnet.microsoft.com/download/dotnet/10.0) 和 [.NET 9](https://dotnet.microsoft.com/download/dotnet/9.0) 的下载页，SHA-512 见 [.NET 10](https://builds.dotnet.microsoft.com/dotnet/release-metadata/10.0/releases.json) 和 [.NET 9](https://builds.dotnet.microsoft.com/dotnet/release-metadata/9.0/releases.json) 的发布清单。
- **crossgen2**：NuGet 包 [microsoft.netcore.app.crossgen2.osx-arm64](https://www.nuget.org/packages/microsoft.netcore.app.crossgen2.osx-arm64)，版本与运行库相同（页面默认显示最新版，要在版本列表里选）。把 `.nupkg` 当作 zip 解压，再执行 `chmod +x <解压目录>/tools/crossgen2`；如果是用浏览器下载的，还要执行 `xattr -d com.apple.quarantine <解压目录>/tools/*`，去掉隔离标记。不用它也能运行，但启动会慢一些，新内容第一次出现时会有小卡顿。

现在的脚本用 0.35.0 做过完整构建；0.31 到 0.34 是用较早的脚本构建的。

## 构建

先下载本仓库（`git clone`，或网页上的 Code > Download ZIP），在终端里 `cd` 到仓库文件夹，再执行下面的命令。路径里有空格时要加引号。

```bash
# 1) 如果压缩包是 Deflate64 格式，先用自带工具解压
clang -O2 -o tools/deflate64/inflate64 tools/deflate64/inflate64.c
python3 tools/deflate64/unzip64.py <游戏压缩包.zip> <解压目录> tools/deflate64/inflate64

# 2) （可选）取出游戏自带图标
python3 hybrid_mac/pck_patch.py extract <游戏目录>/*.pck icon.png icon.png

# 3) 构建（加 --install 会装进「应用程序」）
CROSSGEN=<crossgen2 解压目录>/tools/crossgen2 ICONPNG=icon.png \
  zsh build_hybrid_app.sh <游戏目录> <macos_template.app> <dotnet-runtime 目录> <输出目录> [--install]
```

脚本会先核对 Godot 和 .NET 的版本，再组装引擎、运行库和游戏程序集，生成打过补丁的资源包副本，编译启动器和辅助库，最后做 ad-hoc 签名，整个过程约需几分钟。转换文本资源时，后台会打开几个游戏窗口，完成后自动关闭；设置 `PVZH_BINARY_RESOURCES=0` 可以跳过这一步，代价是启动变慢。

存档位置：`~/Library/Application Support/Godot/app_userdata/植物大战僵尸杂交版/`。

## 更新到游戏新版本

先备份存档，再用新的游戏目录重新运行构建脚本。脚本遇到不认识的内容时会这样处理：

- Godot 或 .NET 版本不对，或者文件夹里不止一个 `.pck`：停下并说明原因。
- 角色着色器被作者改过：停下。先确认修复是否仍然适用，再把修复前后的两个 md5 加进脚本。`PVZH_SHADER_FIX=0` 可以先不修着色器，但角色会缺部件。
- `dll_patch.py` 不认识游戏程序集：跳过它并给出警告。游戏照常运行，只是僵尸和子弹保持原来的步进。如果文件名写着 0.34.0 或 0.35.0、代码却不同，脚本会停下。
- `strip_r2r.py` 不认识程序集的格式，或者资源转换后核对不一致：停下。后一种情况可以用 `PVZH_BINARY_RESOURCES=0` 跳过转换。

## 已知限制

- 断头、阳光和金币仍是每秒更新 60 次；有四张地图被游戏数据限制在 60 帧。
- 没有在外接显示器和 60 Hz 屏幕上测试过。
- 有程序录屏并操作电脑时的指针处理，只用强制开启的方式测试过。

## 许可

本仓库中的代码和文档以 [MIT](LICENSE) 许可发布。例外：`tools/deflate64/inflate64.c` 改写自 zlib 的 puff.c（Mark Adler），沿用 zlib 许可，许可全文在该文件开头。Godot（MIT）、.NET（MIT）和游戏本身不包含在本仓库中，各自遵循其原有许可。

---

## English summary

Build scripts and fixes that turn the Windows release of the fan remake *植物大战僵尸杂交重制版* (Godot with C#/.NET) into a native Apple Silicon macOS app. Last tested with game version 0.35.0 (Godot 4.8, .NET 10). Versions 0.31 to 0.34 need Godot 4.7 and .NET 9; they were built with earlier versions of these scripts. **No game files are included**; you need your own copy of the game. The game belongs to its authors, and the app you build is for personal use only. The game's pack and managed assemblies are reused; the Windows engine and .NET runtime are replaced with the official macOS ones. All patches are applied to the app's own copies.

What the scripts fix:

- **Startup:** Deflate64 archives, x64-only and ReadyToRun assemblies, `deps.json`, and slow loading of text resources (converted to Godot's binary format at build time and compared with the originals).
- **Picture:** a float bit-decoding bug in the character shader on Apple GPUs, zombies and bullets that did not move in every frame at 120 Hz (0.34 and 0.35), and vsync.
- **Window:** a 9:5 aspect lock without black bars, remembered size and position, a menu bar and title bar at the top edge in fullscreen, and Chinese menus.
- **Cursor:** the game's white arrow stays on screen instead of flickering with the system arrow.
- **Sound and hints:** silent buttons, and a tooltip with the plant's name on seed packets.
- **Quitting:** logging out is no longer cancelled by the game, and Godot 4.8 no longer crashes when the game is quit in a window while it loads.

See [docs/PORTING_GUIDE.md](docs/PORTING_GUIDE.md).
