# 调试工具

面向 Flutter 应用开发与协作的桌面控制台，集成实时日志、离线日志分析、设备连接、日志共享与镜像，以及翻译编辑、审核、提交和代码同步。
每位同事在自己电脑上运行，互不影响。

[项目目录与模块边界](docs/project_structure.md) · 快速定位功能入口、共享代码与测试命令。

## 使用

1. 运行桌面应用（`flutter run -d macos`，或打包后的 `调试工具.app` / `调试工具.exe`）。
2. 在 App 端日志左侧面板查看、刷新或复制本机 `IP:端口`。点击顶部服务状态可展开地址菜单，查看各网卡地址、主机名和端口。
3. 左侧输入监听端口（默认 `8787`，范围 `1024–65535`），点击「开启」；监听期间端口锁定，点击「关闭」后可修改端口。
4. App 端（悬浮球 → 日志(远端)）填写相同的 IP 和端口并开始推送，连接成功后悬浮球变绿，实时日志直接展示在右侧分析器页面。
5. 不开始监听也可直接使用右侧分析器，点击「导入日志文件」查看外部 `.jsonl` 日志。

手机和电脑需要在同一个局域网。首次监听时 macOS 可能弹出防火墙提示，请选择允许。

## 在线设备交互能力

左侧「连接」卡片实时显示在线设备数量、设备名称、IP、App 版本、环境标识及连接时间，支持以下操作：

- **本地日志**：列出设备内全部 `.jsonl` 日志，支持 **直接打开**（加载到右侧分析器分析）与 **下载到本地**（预览并记住保存目录）。
- **截屏**：截取 App 原图画面（顶部自动叠加环境标识、设备型号与时间戳水印），预览弹窗支持拖拽、按钮缩放与 `Ctrl + 滚轮` 缩放，支持保存到本地。
- **主题 / 语言切换**：一键远程切换 App 深浅色模式与中英文（内测包与 Debug 包均支持）。
- **UI 调试控制**（仅 Debug 构建支持，非 Debug 设备按钮置灰）：
  - 官方 UI 绘制开关：布局边界与尺寸、文字基线、点击区域高亮、图层边界、重绘彩虹边框。
  - 慢速动画倍率（`1x` / `2x` / `5x` / `10x`）与一键恢复默认（断开连接时自动恢复）。
  - 远程打开白名单调试页：调试配置、日志助手、App键值、BaseWidget。
- **主动断开**：支持桌面端主动断开指定设备（发送 `disconnect` 控制帧，App 收到后不再自动重连）。

## App 端协议约定

连接地址：`ws://<电脑IP>:<端口>/ingest`，无需配对码。

- **日志数据帧**：
  ```json
  { "v": 1, "session": "<本次运行的唯一会话标识>", "entries": [ { "id": 1, "time": "...", "type": "...", "level": "...", "message": "..." } ] }
  ```
  - `session`：同一次 App 进程运行使用唯一标识（含平台、机型、日期时间与随机短码），重连沿用；分析器按 `session` 分组并用 `session:id` 去重。
  - `entries`：与 App 磁盘日志（`.jsonl`）每行同格式；HTTP 日志以同一 `id` 更新响应状态，分析器原地合并。
  - 单帧不超过 4 MB；无效帧或未知控制帧静默丢弃，不影响既有连接与日志记录。
- **双向控制帧**：`hello`、`disconnect`、`list_files` / `files`、`download_file` / `file_chunk` / `file_done`、`capture_screen` / `screenshot_chunk` / `screenshot_done`、`get_debug_state` / `debug_command` / `debug_state`、`error`。

## 安全说明

- 同一局域网内的设备可连接 `/ingest` 推送日志；分析器页面和读取日志的通道仅监听本机回环地址，局域网其他设备无法访问。
- 连接服务默认最多缓存 512 MB 回放数据，超出后丢弃最旧的帧。

## 开发调试

```bash
# 不打开界面，只运行连接服务（默认 8787）
dart run tool/dev_relay.dart [端口]

# 模拟手机，把一份 jsonl 推送到连接服务
dart run tool/fake_phone.dart <jsonl路径> [端口] [会话名]

flutter analyze
flutter test
flutter build macos --debug
```

分析器页面源码在 `assets/viewer/index.html`。Windows 保留实时日志、本地日志、设备控制、共享和镜像，并提供独立翻译协作面板，可接受主端邀请、查看和编辑翻译、提交修改；不开放本地翻译维护和打包上传。macOS 保留全部功能。

Windows 发布请在 PowerShell 执行 `./tool/windows/build.ps1`（需要 Flutter、Visual Studio 2022 C++ 工具及 Inno Setup）。脚本使用 `WORKSPACE_TOOLS_DISABLED=true`，保留协作使用的 maintenance.html，临时排除打包 HTML、Excel 和源码写回 Python 资源，构建后恢复 `pubspec.yaml`；普通 `flutter build windows` 会隐藏功能，但不负责资源裁剪与运行库交付，不作为发布方式。

Windows 默认打轻量包。安装器检测到缺少 WebView2 时，会通过微软签名的引导程序联网安装。便携版可直接启动，若提示缺少 WebView2，请运行同目录的 `INSTALL_RUNTIME.cmd`。两个版本均在 EXE 同目录附带与编译器匹配的 VC++ DLL，避免加载旧版 System32 运行库。需要在未装 WebView2 的电脑上断网安装时，用 `./tool/windows/build.ps1 -Offline` 构建完整离线版。

翻译提取、同步和 Excel 导出统一使用 UTF-8 子进程输入输出，避免 Windows 系统编码导致中文乱码。Windows 原生安装及 WebView2 交互仍须在 Windows 实机验收；macOS 上的单元测试不替代实机验证。

## 日志共享、镜像与导出

- 共享文件先落盘到应用数据目录 `received_logs`，写入成功后才回复发送端；打开失败不会丢文件，可在App端日志左侧栏点“已接收日志”重试。该目录不会自动清理，请按需要管理。
- 新版桌面端之间的镜像使用帧序号和回执，等待确认与意外断线期间保留待补发数据，重连只补发尚未确认的帧。主动关闭不重连；意外断开仍仅重试一次。
- 初次镜像携带最近缓存片段，最多 16 MB / 4000 帧；后续补发同样有界。新版每次最多 32 个未确认帧，慢接收端不会无限堆积；超出缓存明确提示日志缺失。旧桌面端可继续连接，但会提示无法确认补发完整性。进程退出后的断点续传不在此范围。
- 顶栏「导入日志文本」可粘贴别人复制的日志（JSONL、JSON、「复制选中日志」的文本或每行以时间开头的普通日志），导入后作为单独来源可视化查看。
- 顶栏「复制当前筛选」把列表筛选结果复制为 JSONL；「导出 / 共享」菜单可导出当前筛选、导出全部日志或共享当前日志。
- 列表中点击选中一条日志，按住 Shift 点击可连选，Cmd / Ctrl 点击可追加或取消；⌘C / Ctrl+C 复制选中的日志（含数据与 HTTP 内容），Shift+↑/↓ 扩展选择。

## 翻译维护与协作（Dart 单一来源）

macOS「翻译维护」读取项目 Dart 翻译，提供模块筛选、中英对照、参数与单复数预览、代码引用搜索、风险检测及 JSON/Excel 导出。编辑已有文案后，本地草稿自动保存；单条或全部保存需确认差异，再通过 AST 写回 Dart，遇到外部修改停止覆盖。旧 JSON 编辑、代码生成与旧协作协议已删除。

主端点击「邀请协作」，输入对方 IP/端口及只读或编辑权限。接收方开启连接服务，接受邀请后自动进入独立「翻译协作」面板。Windows 和 macOS 均支持协作端，不需要 Flutter、Python 或完整项目；引用搜索按需由主端执行。

协作使用 `/dart-translations`，与 `/ingest` 共用连接服务端口。提交先在主端落盘后回执，主端查看三栏对比、解决冲突并合入草稿，最后确认保存到源码。断线保留草稿，主端重新邀请可恢复。仅用于网络可达的可信局域网/VPN，不提供公网转发或离线推送。

顶部连点「翻译协作」8 次显示「协作者测试」。测试窗口只展示协作页，独立进程、随机回环端口及独立草稿目录，避免覆盖主窗口数据。

详见 [翻译维护与协作说明](docs/translation_maintenance.md)。翻译公共逻辑位于 `lib/translation/`，维护与协作页面位于 `lib/translation_maintenance/`。WebView 在 `lib/webview/`，共享 Python 环境和目录授权在 `lib/core/`。

验证命令：
- `python3 tool/tests/web/test_maintenance_html.py`：维护与协作页面交互。
- `flutter test test/translation/translation_support_test.dart test/translation/translation_unused_test.dart`：引用扫描、目录授权、Git 分支和公共持久化。
- `flutter test test/translation_maintenance/dart_translation_collaboration_test.dart test/translation_maintenance/dart_translation_editor_test.dart`：协作协议、合并冲突、草稿恢复。

## 品牌与本机数据

调试工具集成 App 端日志、设备连接、日志共享/镜像，以及翻译编辑和协作。「日志服务已开启」表示可以接收连接，不代表当前正在收到日志；设备数另行展示。

应用展示名和产物名为 `调试工具`，Dart 包名为 `flutter_app_console`。macOS Bundle ID 和 Windows 安装标识统一为 `com.biqu.flutterAppConsole`，macOS 测试包为 `com.biqu.flutterAppConsole.RunnerTests`。本机数据目录为 `FlutterAppConsole`（macOS Application Support / Windows APPDATA），MethodChannel 与 WebView 桥接均使用 `flutter_app_console` / `__fac*` 前缀，不迁移旧版 `biqu_logs` 数据。手机 App 导出目录若仍为 `BIQU_Logs`，看板中按真实路径展示。

Logo 母版：`assets/branding/app_logo.svg`。macOS 可运行 `swift tool/generate_brand_icon.swift "$PWD"` 重建 PNG、macOS AppIcon 与 Windows ICO；Windows 使用仓库中的成品图标，无需 Swift。

工程目录为 `FlutterAppConsole`。

### 翻译工具与参数预览

本地 Dart 提取和写回使用项目的 `tool/l10n/dart_source.py` 与 Flutter SDK，Python 需 3.12+；显式配置的解释器失效会提示，不静默回退。macOS 构建关闭 App Sandbox，隐私目录仍受系统授权控制。协作端不执行这些本地工具。

参数来自 Dart 方法签名及插值表达式，编辑时用 `{{name}}` 标记插入，提交／保存时校验参数。单复数直接读取 `L10n.plural`，不再维护旧 JSON 的 `pluralOf` 关系或 `%s` / `@name` 兼容元数据。

### 手动构建日期标识

每次打包前修改 `lib/core/build_metadata.dart` 中的 `DesktopBuildMetadata.buildTime`（例如 `2026-12-09`）。顶部版本后固定显示该字符串；Debug、macOS、Windows 共用，不随启动时间自动变化。

### 两端统一版本号

只修改 `pubspec.yaml` 的 `version`，例如 `1.2.0+12`，然后重新构建对应平台：

```bash
flutter build macos --release
# Windows PowerShell 默认构建轻量安装版和便携版
./tool/windows/build.ps1
```

macOS 应用版本为 `1.2.0`、构建号为 `12`；Windows EXE 数字版本为 `1.2.0.12`，安装器读取同一 EXE 的版本资源。应用内显示 `v1.2.0+12`，后面附加手动构建日期。热重载不能更新原生版本信息；如显式传入 `--build-name` / `--build-number`，以命令参数为准。

## 分发给其他人（本地自备环境）

打包产物不要求对方安装 Flutter 或拿到源码；串口日志与烧录所需的 Python 桥接脚本已内置在 App 资源里，启动时自动解包到本机数据目录并覆盖更新，对方无需单独放置脚本。对方机器只需自备下列运行环境：

| 依赖 | 用途 | 安装方式 |
| --- | --- | --- |
| Python 3.12+ | 运行桥接脚本，全部功能的前提 | macOS：`brew install python@3.12` 或 python.org 官方 pkg；Windows：python.org 安装包勾选 `Add Python to PATH`（也可选 `Install for all users`） |
| pyserial | 串口枚举与实时日志 | 优先用串口页「环境设置 → 一键安装」，或 `python -m pip install pyserial` |
| esptool | 芯片检测、擦除与烧录 | 自动匹配本机已安装的工具，也可在串口页「环境设置」中选择工具路径 |
| USB 转串口驱动 | 让系统识别开发板 | CH340/CH341、CP210x 等按开发板芯片安装；macOS 安装后需在系统设置里允许加载 |

点击窗口右上角的「配置 Python 环境」或版本号，可浏览可执行文件、粘贴路径或自动查找，验证通过后所有工具共用该解释器。首次启动会沿用唯一明确的旧路径；路径冲突或失效时需重新选择。切换时正在运行的任务继续使用原环境，结束后再切换。Windows 的 pyserial 请安装在选中的环境内。固件烧录默认检测共享解释器、PATH、ESP-IDF、PlatformIO 和系统常用安装目录。也可点击「硬件设备 → 环境设置 → 选择工具路径」，浏览或粘贴可信的 esptool、esptool.exe 或 esptool.py 完整路径。应用通过 version 验证后记住选择。手动路径失效时请重新选择或点击「恢复自动查找」。选择烧录工具不会修改共享 Python。

「通信参数」设置电脑端的波特率、数据位、校验、停止位、流控和编码。可获得唯一 USB 序列号时按设备记忆，否则按串口名称记忆。停止采集后可监听持续输出的文本来探测波特率，打开串口可能使部分设备复位。探测结果和恢复默认值都需要点击「确认修改」才会保存。

固件烧录会检查镜像内容。带引导程序、标准 0x8000 分区表（含 MD5）和启动应用的合并整包从 0x0 写入，不能跳过芯片校验。单独 ESP-IDF 应用或 OTA 包按设备分区表选址，禁止搭配整片擦除。请核对产品型号并备份，整包会覆盖写入范围内的配置。

### macOS 产物

`flutter build macos --release` 的产物在 `build/macos/Build/Products/Release/调试工具.app`。当前为**未签名**包：直接双击会被 Gatekeeper 拦截。对方首次打开二选一：

- 右键（或按住 Control 点击）.app → 「打开」→ 弹出提示后再次点「打开」；
- 或终端执行 `xattr -cr /path/to/调试工具.app` 后再双击。

如需正式分发（无拦截弹窗），后续应配置开发者签名与公证，见「端到端签名/公证」流程（本轮未做）。

### Windows 产物

在 Windows 上执行 `./tool/windows/build.ps1`，产物在 `build/windows/dist/`：

- `调试工具-windows-x64-setup.exe` 需要管理员授权，缺少 WebView2 时需联网。
- `调试工具-windows-x64-portable.zip` 解压后打开 `调试工具.exe`，缺少 WebView2 时运行 `INSTALL_RUNTIME.cmd`。
- 加 `-Offline` 或在 GitHub Actions 手动构建时勾选离线选项，文件名会在 `x64` 后增加 `-offline`，内含完整的 VC++ 和 WebView2 安装程序。

Python / pyserial / esptool 不属于运行库，对方仍按上表自备。设备日志在 Windows 发布包中正常启用（已不受工作区工具裁剪标志影响），构建脚本会校验串口脚本与页面资源确实打进产物。
