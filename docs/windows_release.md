# Windows 日志、硬件串口与翻译协作版

Windows 默认提供 App 端日志、硬件设备和翻译协作。App 端日志和翻译协作无需 Python。串口功能使用顶部配置的 Python 3.12+，Windows 还需要在该解释器中安装 pyserial。读取 ESP 芯片信息和烧录需要 esptool，可在「环境设置」中安装或指定已有工具。两种包均附带应用本地 VC++ DLL，未附带 Python、Python 包或 USB 串口驱动。

发布脚本使用 `WORKSPACE_TOOLS_DISABLED=true`，保留串口页面、桥接脚本和协作编辑器，排除本地翻译维护脚本及打包资源。`LOGS_ONLY=true` 会同时关闭串口和翻译协作。macOS 保留全部模块。

## 发布

GitHub Actions 只会构建选定提交中的文件。提交时应包含串口页面、Dart 模块、桥接脚本、资源声明、测试及其引用的新文件。从源码 ZIP 本地构建时请先完整解压，构建记录会标注 source-archive。

在 Windows PowerShell 运行 `./tool/windows/build.ps1`。GitHub Actions 推送构建默认使用轻量版，手动构建可勾选离线选项。构建环境为 windows-2022、Flutter 3.41.9。不要并发运行同一工作目录中的构建。

| 类型 | 构建参数 | 安装行为 |
|---|---|---|
| 轻量版 | 默认 | 附带微软 WebView2 引导程序。已安装 WebView2 的电脑无需下载，缺少时联网安装。 |
| 离线版 | `-Offline` | 文件名在 x64 后加 `-offline`，附带完整的 WebView2 x64 和 VC++ x64 安装程序，适合未安装运行库的断网电脑。 |

安装器需要管理员权限，会检查 WebView2，离线版还会检查系统 VC++ 运行库。安装失败时提示重试，需要重启时禁止立即启动。便携版可直接运行应用，提示缺少 WebView2 时运行同目录 `INSTALL_RUNTIME.cmd`。离线版可先运行该脚本安装两项运行库。

构建脚本执行以下检查。

1. 临时排除本地翻译维护和打包资源，构建成功或失败都恢复 pubspec.yaml。
2. 只下载所选模式需要的安装程序，验证微软 Authenticode 签名及大小。发布清单只记录本次打包文件的 SHA-256。
3. 从 Visual Studio 的 Redist 目录复制 x64 CRT 到 EXE 同目录，核对版本不低于编译器要求。每次发布都要刷新这些文件，禁止用 System32 DLL 替代。
4. 校验串口页面和桥接脚本，检查资源裁剪，生成 windows-build.json。
5. 运行 20 秒启动检查，核对同一进程的日志页和串口页初始化记录。
6. 在 build/windows/dist 生成安装器和便携 ZIP，打印各自大小。轻量版任一产物超过 40 MiB 时停止发布，检查运行库和历史构建残留。

安装器维持原 AppId，沿用既有安装位置。它不会删除用户日志或偏好。WebView2 安装是 Microsoft Evergreen Runtime，不安装完整 Edge 浏览器。

## 必须完成的 Windows 实机验收

- 干净 Windows x64 虚拟机未安装 VS、Flutter、Python、WebView2 和新版 VC++ 时，分别验证轻量版联网安装与离线版断网安装。
- 已有 WebView2 时断网运行轻量版，确认不会下载运行库。缺少 WebView2 且断网时，确认提示联网或换离线版。
- 同一目录依次构建离线版、轻量版，检查轻量 ZIP 的 prerequisites 仅含 MicrosoftEdgeWebview2Setup.exe。
- 已有旧版 MSVCP140.dll 14.32.31326.0 的故障机器：覆盖安装，反复启动、拖动窗口、缩放、查看详情，不再出现同偏移崩溃；若仍崩溃采集 WER dump。
- 安装取消、权限拒绝、重启要求和依赖安装失败：不能错误提示成功或启动应用。
- 手机日志接收、筛选、清空、本地文件导入、埋点注释、共享和镜像；局域网访问可能需要允许防火墙提示。
- 未配置 Python 时，启动不应报串口错误。配置 Python 和 pyserial 后，验证 USB 串口优先、采集、停止、拔插重连、历史回读和中文日志。
- 选择兼容的 esptool，在测试设备上核对设备信息、独立烧录波特率、预演、取消和烧录校验结果。
- 页面保留翻译协作，不显示本地翻译维护、打包上传入口。
- macOS 全功能：翻译读取/保存/协作、打包面板和日志回归。

当前 macOS 的单元测试与 HTML 测试不等于 Windows 原生安装验收。不能仅凭 CI 编译成功声明已解决全部原生崩溃。

## 缓存配置边界

WebView2 用户数据放在 LOCALAPPDATA；32MB 仅是浏览器磁盘缓存参数，不限制整个用户数据目录，也不是拖窗性能或闪退的修复保证。性能改善需实机测量。未挂载翻译协作处理器时，`/translations` 返回 HTTP 404 和 `translation unavailable`，表示该接口未提供。
