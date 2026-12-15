# Dart Translation Collaboration Implementation Plan

**Goal:** macOS 主端从翻译维护邀请 macOS/Windows 协作者，独立协作面板共享维护界面；接受后跳转，草稿持久化，审核提交后由主端写回 Dart。
**Architecture:** 新版 `/dart-translations` WebSocket 交换格式 2 翻译快照和文本变更，不复用旧 JSON 写回。共用 maintenance.html；协作端没有文件/命令执行入口。复用 TranslationCheckpoint 做本地持久化。源码保存继续使用 AST 编辑器。
**Tech Stack:** Flutter/Dart、已有 WebView、HTML、dart:io WebSocket，无新增依赖。
**Spec:** 本轮用户确认的可行性方案（2026-12-12）。

## Constraints
- 延续用户授权在 main 实施，保留上一轮未提交修改，不修改 iot-app。
- Windows 开放日志和协作，不开放本地维护和打包；显式 LOGS_ONLY 保留纯日志构建。
- 仅已有翻译的文本编辑，不新增删除重命名；只读邀请不能提交文本。
- 拒绝或断线不丢草稿，持久化后才回执。主端合入草稿与写入代码分开。
- 局域网/VPN 在线邀请，不添加公网中继服务。

## Tasks / verification
- [x] 协议与持久化：先写真实 loopback WebSocket 测试，验证接受/拒绝、只读、提交去重、断线、恢复、项目隔离与冲突。
- [x] UI 与主端：同一 HTML 分模式，维护邀请/待合并，协作编辑/提交/同步；差异确认与服务端权限检查。
- [x] 壳层与 Windows：常驻邀请处理、独立面板、接受跳转、更新资源白名单；定向入口测试。
- [x] 回归：Python 写回测试、浏览器交互、Flutter 定向测试与 analyze；文档记录可验证范围。

## Review focus
- 迟到回执不得删除回执期间的新修改；重试必须沿用提交 ID。
- 切换项目不能把旧提交写进新项目。
- 主端与协作端同词修改只允许显式解决冲突，保存仍校验磁盘。
- 邀请尚未接受时不发送翻译内容；只读权限在服务端校验。
- 无 Windows 实机时，不把 macOS 协议测试当作 Windows 安装包验收。

## Verification notes
- 协作/维护 Flutter 定向测试 14 项通过；包含真实 loopback WebSocket 和提交去重、只读拒绝、迟到回执、分支隔离、跨项目恢复。
- WORKSPACE_TOOLS_DISABLED 布局与接受邀请自动跳转测试 5 项通过；浏览器维护/协作/合并对比回归通过。
- 静态检查 0 error / 0 warning，保留旧 translation_project 的 4 info。
- macOS Debug 构建通过。Windows 安装包与真实 Mac↔Win 联机仍需 Windows 实机验收，本机模拟开关测试不能替代。
- 回归中修复了窄标题栏溢出及启动尚未完成就 dispose 的服务清理边界。
