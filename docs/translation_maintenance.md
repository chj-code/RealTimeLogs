# 翻译维护（Dart 只读）

顶部「翻译维护」与原「翻译协作」独立。选择项目后优先读取 localization/dart_source.json 指定的 Dart 入口；兼容 lib/lang/texts/l10n.dart 和旧 lib/lang/generated/l10n.dart，解析 AST，沿分组和 part 提取翻译。首次需项目包含 tool/l10n/dart_source.py 与 extract_dart.dart，并已配置 FVM 或在页面选择 Flutter SDK。Python 使用现有工具设置，需 3.12+。

支持中英表格、模块和分组筛选、搜索、多行详情、源文件位置、参数模拟、异步引用搜索、JSON/Excel 只读导出。项目与 SDK 单独记忆；启动恢复项目并重新读取。刷新比较上一次成功结果，标记新增/修改；失效条目列在未选中详情区。读取失败保留上次结果并用提示通知，不覆盖协作草稿。

不提供新增、保存、协作或同步按钮，不回写 Dart/JSON。导出的 Excel 不可用于原 JSON 协作导入。元数据（描述、审核、页面中文名、单复数关联）无法仅靠 Dart 可靠恢复，因此本模块不猜测。

测试：flutter test test/translation_maintenance_test.dart；python3 tool/test_maintenance_html.py（Chrome）。Windows 共用读取/桥接代码，需 Flutter SDK 与 Python；macOS 用已有目录授权通道。当前实现不改变原 JSON → Dart 生成规则。

Dart 单一源项目的「翻译协作」会拒绝加载和保存历史 JSON，防止旧草稿覆盖。翻译维护按实际 AST 层级读取，支持 L10n.power.xxx 等缩短入口；首次刷新将旧 Key 视为移除、新 Key 视为新增。
