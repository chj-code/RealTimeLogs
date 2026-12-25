# 项目目录与模块边界

入口在 [lib/main.dart](../lib/main.dart)，[lib/app.dart](../lib/app.dart) 创建桌面应用。[home](../lib/home/) 负责顶部菜单、分屏、独立窗口、跨页跳转和关闭时保存。

## 从功能定位代码

| 工作模块 | 入口 | 相关目录 |
| --- | --- | --- |
| App 端日志 | [relay_home_page.dart](../lib/home/relay_home_page.dart) | `relay/` 接收日志和共享，`relay/ui/` 管理手机设备面板，`replay/` 处理请求重放，`analytics/` 管理埋点文档 |
| 硬件设备 | [device_log_page.dart](../lib/device_log/device_log_page.dart) | `device_log/serial/` 管理串口参数和桥接进程，`logs/` 管理日志格式、过滤和历史，`firmware/` 管理诊断和烧录确认 |
| 协议调试 | [protocol_tools_page.dart](../lib/protocol_tools/protocol_tools_page.dart) | `protocol_tools/mqtt/`、`socket/`、`websocket/` 分别管理三种协议，`protocol_layout.dart` 保存通用布局 |
| 网络工具 | [net_tools_page.dart](../lib/net_tools/net_tools_page.dart) | `net_tools/` 按检测类型划分，详见下表 |
| 开发工具 | [tools_page.dart](../lib/tools/tools_page.dart) | `tools/tools_service.dart` 管理草稿，`hash_service.dart` 计算摘要，`text_file.dart` 处理文件编码，网页在 `assets/tools/` |
| 记事本 | [note_page.dart](../lib/notes/note_page.dart) | `notes/` 独立管理编辑、存储、图片和导出，由主窗口将记事本注入工具页 |
| 翻译维护和协作 | [translation_maintenance/](../lib/translation_maintenance/) | `translation/` 包含目录解析、引用查找、邀请、Excel 等翻译专用支持 |
| 打包上传 | [packaging_page.dart](../lib/packaging/packaging_page.dart) | `packaging/` 包含构建配置、应用信息和 MCP 客户端 |

## 网络工具内部划分

| 目录 | 内容 |
| --- | --- |
| `core/` | 系统命令、输出解析、探测任务、批量调度与延迟统计 |
| `connectivity/` | Ping、稳定性监测、路由探测、证书监测、IP 归属地 |
| `http/` | HTTP 请求编辑和检测、网址对比、日志请求检测入口 |
| `trace/` | 请求链路追踪、TLS、CDN 和分阶段分析 |
| `query/` | 域名与 DNS、注册信息、网络授时、带宽和子网计算 |
| `local/` | 本机网络、局域网设备、内网诊断 |
| `diagnostics/` | 网络体检、测速与专项诊断 |
| `logs/` | 采样日志、表格和详情 |
| `history/` | 检测历史、折线图、诊断报告页面 |

## 共享能力和调用方向

- `core/` 提供应用标识、功能开关、构建时间、支持目录、进程管理、目录授权、Python 环境与应用自检日志。构建时间位于 [build_metadata.dart](../lib/core/build_metadata.dart)。
- `ui/` 提供主题、帮助和提示。`webview/` 管理公共网页容器、WebView2 和 Windows 输入处理。网页资源由各模块传入，沿用现有宿主消息协议。
- `shared/` 放多个业务模块使用的 JSON 展示、HEX 转换、共享目标地址、网卡地址及 MQTT 客户端。MQTT 订阅面板、历史归档、连接配置留在协议模块。
- `shared/diagnostics/` 管理报告、检测历史、观察数据、趋势和通用展示。主窗口创建共享报告对象，协议调试写入结果，网络工具展示并导出。两边不需要互相导入页面。
- App 日志打开 HTTP 检测由主窗口调用网络入口。独立日志窗口使用同一入口打开检测对话框。协议调试关闭时由模块入口负责刷新日志。
- [模块依赖测试](../test/architecture/module_boundaries_test.dart) 会检查独立模块的导入、导出和分文件引用，防止公共代码依赖业务页面。

## 构建与验证

`assets/` 按页面保存网页和品牌资源，`pubspec.yaml` 声明打包资源。`tool/` 根目录保留随应用分发的 Python 脚本与开发命令入口。`tool/windows/` 维护 Windows 构建，`tool/translation_edit/` 维护翻译写回。原生工程仍使用 `macos/` 和 `windows/`。

从项目根目录运行以下命令。Flutter 测试按模块放在 `test/`，WebView 页面测试需要 Chrome。

```sh
flutter analyze --no-pub
flutter test --no-pub test/architecture
flutter test --no-pub test/net_tools test/protocol_tools
flutter test --no-pub test/device_log test/tools test/notes
python3 -m unittest discover -s tool/tests/device_log
python3 -m unittest discover -s tool/tests/translation
python3 tool/tests/web/test_tools_html.py
```

在 Windows 原生环境中可用 `./tool/windows/test.ps1` 执行与 [Windows 工作流](../.github/workflows/build-windows.yml) 相同的测试分组。
