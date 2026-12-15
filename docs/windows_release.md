# Windows 日志与翻译协作版

macOS 保留全部模块。Windows 默认提供日志工作台和独立的翻译协作面板，不开放本地翻译维护和打包上传。发布脚本使用 WORKSPACE_TOOLS_DISABLED=true，仅保留协作共用的 maintenance.html，不打入 Python 写回工具或打包资源。协作端无需 Flutter/Python。显式 LOGS_ONLY=true 仍可构建纯日志版本。源代码共仓维护。

## 发布

在 Windows PowerShell 运行 `./tool/windows/build.ps1`。在线构建固定 windows-2022，Flutter 3.41.9；工具链小版本会随 runner 更新，编译器系列从 CMake 记录读取，安装器所需 VC 运行库版本按实际附带 CRT 的完整版本生成。脚本会：

1. 临时排除翻译、打包 HTML 和 Excel 脚本；构建成功或失败都恢复 pubspec.yaml。不要与其它构建并发运行。
2. 下载微软官方 VC++ x64、WebView2 x64 **离线**安装程序，验证 Authenticode 微软签名及大小。
3. 从实际 Visual Studio 实例的 Redist 目录复制 x64 CRT 到 EXE 同目录，核对版本不低于编译器要求。不能用 System32 DLL 替代；本地 CRT 需要随后续发布更新。
4. 检查非日志资源没有残留，生成 windows-build.json（Git 提交、运行库版本、安装程序 SHA256）。
5. 在 Windows 运行 20 秒启动存活/响应检查，并从本次日志确认日志页面 JavaScript 已初始化（仅启动冒烟，不替代设备联调），失败停止交付。
6. 生成完整安装器与含离线依赖的便携 ZIP，放在 build/windows/dist。

安装器申请管理员权限，先安装/升级 VC++ 和 WebView2，再安装应用；安装失败返回可重试错误。依赖要求重启时禁止立即启动并提示重启。标准用户身份启动业务应用。便携版首次运行 INSTALL_RUNTIME.cmd，可能需要 UAC 授权。

安装器维持原 AppId，沿用既有安装位置。它不会删除用户日志或偏好。WebView2 安装是 Microsoft Evergreen Runtime，不安装完整 Edge 浏览器。

## 必须完成的 Windows 实机验收

- 干净 Windows x64 虚拟机：未装 VS/Flutter/Python、WebView2 和新版 VC++；断网安装，确认启动日志页。
- 已有旧版 MSVCP140.dll 14.32.31326.0 的故障机器：覆盖安装，反复启动、拖动窗口、缩放、查看详情，不再出现同偏移崩溃；若仍崩溃采集 WER dump。
- 安装取消、权限拒绝、重启要求和依赖安装失败：不能错误提示成功或启动应用。
- 手机日志接收、筛选、清空、本地文件导入、埋点注释、共享和镜像；局域网访问可能需要允许防火墙提示。
- 页面无翻译/打包入口，外部 `/translations` 请求返回 503 `translation unavailable`，协作者启动参数不能开启协作模式。
- macOS 全功能：翻译读取/保存/协作、打包面板和日志回归。

当前 macOS 的单元测试与 HTML 测试不等于 Windows 原生安装验收。不能仅凭 CI 编译成功声明已解决全部原生崩溃。

## 缓存配置边界

WebView2 用户数据放在 LOCALAPPDATA；32MB 仅是浏览器磁盘缓存参数，不限制整个用户数据目录，也不是拖窗性能或闪退的修复保证。性能改善需实机测量。未挂载翻译协作处理器时，`/translations` 返回 HTTP 404 和 `translation unavailable`，表示该接口未提供。
