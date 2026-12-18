import 'package:flutter/material.dart';
import '../app_features.dart';

class AppHelpButton extends StatelessWidget {
  const AppHelpButton({super.key, required this.section});
  final String section;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: '使用帮助',
    visualDensity: VisualDensity.compact,
    padding: EdgeInsets.zero,
    constraints: const BoxConstraints(minWidth: 34, minHeight: 30),
    icon: const Icon(Icons.help_outline_rounded, size: 18),
    onPressed: () => showDialog<void>(
      context: context,
      builder: (_) => _HelpDialog(section),
    ),
  );
}

final _topics = <String, Map<String, String>>{
  'App端日志': {
    '连接手机':
        '让手机和电脑接入同一个可信局域网。在左侧设置监听端口（默认 8787），点击「开启」。点击顶部地址可复制电脑 IP 和端口。在手机 App 的悬浮球中打开「日志(远端)」，填入相同地址并开始推送。设备出现在左侧，右侧出现新日志，表示连接成功。',
    '查看与定位问题':
        '选择设备或会话，按级别和关键词缩小范围。打开日志详情查看完整内容。窄窗口中可点击两侧的「筛选」和「详情」切换面板。无结果时用「清除全部筛选」恢复当前来源的日志。排查网络问题时，查看请求和响应，并结合时间定位前后的报错。仅开启监听不会产生手机日志。',
    '离线分析与导出':
        '无需开启监听，点击「导入日志文件」即可读取 .jsonl。别人复制给你的日志可点顶部「导入日志文本」粘贴，支持 JSONL、JSON 和每行以时间开头的文本，导入后作为单独来源查看。也可从在线设备打开「本地日志」，直接查看或下载。先筛选出相关记录，再用顶部「复制当前筛选」或「导出 / 共享」交接。列表中按住 Shift 点击可连选多条，Cmd / Ctrl 点击可追加，按 ⌘C / Ctrl+C 复制选中日志。时间范围支持快捷选择最后 5 / 15 / 60 分钟，跨天日志可选日期。分享前检查请求、响应和账号等敏感信息。',
    '设备控制':
        '在在线设备旁可查看本地日志、截屏或切换主题与语言。布局边界、重绘和动画调速等调试功能需要手机端调试版本支持。主动断开后，如需恢复请在手机端再次开启推送。',
    '无法连接':
        '核对电脑当前网卡地址和监听端口，检查防火墙及无线网络的设备隔离设置。更换端口前先关闭监听，并同步修改手机端地址。只在可信网络开放监听。',
  },
  '共享与镜像': {
    '发送与接收文件':
        '接收方开启连接服务并提供电脑 IP 和端口。发送方选择要共享的日志，粘贴对方的 IP:端口，核对自动填入的端口后发送。接收方可在「已接收日志」中重新打开文件，文件会保留在本机，需自行管理磁盘空间。',
    '实时镜像':
        '需要另一台电脑同步查看时，选择镜像并填写对方地址。初次连接只带最近一段缓存，长时间断线可能出现缺口。网络恢复后如未自动恢复，请手动重连。需要完整记录时应另行保存原始日志。',
  },
  if (AppFeatures.deviceLog)
    '硬件设备': {
      '连接与采集':
          '使用支持数据传输的 USB 线连接硬件。点击「扫描」，选择对应串口。macOS 通常显示 /dev/cu.*，Windows 通常显示 COM 加数字。切换到「实时日志」后，页签右侧的日志波特率须与设备输出一致。可从下拉菜单选择常用值，也可手动输入 1 到 4000000 之间的整数，按回车确认。在「实时日志」页点击「开始采集」，点击「停止」后仍可查看缓存。成功开启新会话会替换上一段缓存。',
      '查看与搜索':
          '可以同时选择日志级别、模块和包含词。排除词用 | 分隔，例如 heartbeat | ping 会隐藏包含其中任一词的行，搜索不区分大小写。点击概览中的级别或模块也能筛选，再点一次取消。点击「重置」清除所有条件。点击一行可复制原文。向上滚动查看旧日志会取消「跟随最新」，重新勾选即可回到最新一条。「暂停显示」会固定当前画面，后台仍在采集。点「继续显示」查看最新缓存。「显示选项」可调整字号、时间戳和噪声字节。全屏时按 Esc 退出。',
      '查看 JSON':
          '日志中的 JSON 对象和数组会高亮显示。点击「JSON」或「跨行 JSON」展开结构，点击字段旁的箭头可以折叠和展开。展开时会取消跟随最新，采集和保存照常进行。点击「复制 JSON」只复制该段数据，点击日志正文则复制整行原文。',
      '保存与导出':
          '日志概览顶部可以设置自动保存和查看历史日志。实时列表保留最近 4,000 条。「自动保存日志」默认勾选，记住上次选择。开启后新收到的全部日志会分批写入本机应用数据目录，筛选和暂停显示不影响保存。取消勾选后继续采集，已保存的文件保留。复制和导出可选择筛选结果或全部缓存，暂停时使用暂停画面。清空缓存不会删除已经写入的文件。',
      '历史日志':
          '点击「历史日志」按采集时间查看本机记录，选择文件可分页阅读，不会打断采集或替换当前列表。每次采集单独保存，单个文件约 4 MB 后自动分卷。点击「打开日志目录」可复制或清理已结束的日志文件。历史日志可能包含设备标识等敏感信息，请谨慎分享。',
      '通信参数与波特率探测':
          '这里设置的是电脑端如何收发数据。能识别唯一 USB 序列号时按设备记忆，否则按串口名称记忆。共用同一个转接器的设备可能共用设置。点击「恢复默认」后再确认，可恢复 115200、8N1、无流控和 UTF-8。顶部的日志波特率只影响串口收发。连续收到 80、00 等非文本字节时，请先核对固件的日志波特率，ESP32 常用 115200。可在「显示选项」查看原始字节。\n\n停止采集，确保设备持续输出文本，点击「自动探测波特率」。打开串口可能使部分设备复位。探测只监听常用速率及输入的速率，不发送指令。仅有一个速率能读到清晰文本时会给出建议，点击「确认修改」才会保存。静默设备、二进制数据或多个速率都可读时，请按设备说明手动设置。',
      '高级调试与离线查看':
          '点击「设备信息」可查看串口、USB 设备和驱动诊断。「环境设置」可查看或重新检测 Python、串口和烧录依赖。停止采集后，可在「通信参数」调整波特率、数据位、校验、停止位、流控与字符编码。点击「确认修改」后，下次连接时生效。取消或关闭弹窗会放弃未确认的修改。默认是 8 数据位、无校验、1 停止位、无流控、UTF-8。日志工具栏的「导入」可读取 .log、.txt 的最近 4,000 行。显示选项可查看每行原始字节（不含换行符）。',
      '发送数据':
          '连接后打开「发送」，选择文本或 HEX，再选择行尾。HEX 以两个十六进制字符代表一个字节，允许空格。只有点击发送才写入当前设备。历史仅保留在本次页面中，收藏内容会保存在本机。选择历史或收藏只回填输入框，请核对格式、行尾和设备后再发送。',
      '断线与乱码':
          '打开「断线重连」后，优先按唯一 USB 标识找回设备，端口号改变时也可恢复。没有唯一标识时只尝试原串口。等待期间可点「取消重连」。手动停止不会触发重连。看不到端口时，检查数据线、转接芯片驱动和「环境设置」。端口被占用时先关闭其他串口工具。乱码通常需要核对波特率；连接成功但没有内容时，确认设备正在输出日志。',
      '设备诊断与固件比对':
          '切到「设备诊断」不会连接设备。可读取设备或导入从地址 0 开始的完整 Flash 备份。读取前后均可选择对比固件，更换对比文件会复用当前快照，不会重新连接。读取需要 esptool，会停止采集并可能重启设备。顶部「读取波特率」按设备单独保存，默认 460800。传输中断时可降到 115200 后手动重试，失败弹窗中可复制错误详情。仍出现丢包时可勾选「兼容读取」，使用芯片 ROM 小块读取，速度更慢，部分芯片不支持。连续 15 分钟没有新进度会超时，读取期间可手动取消。只分析本地备份时仅需 Python。整包从地址 0 比对，应用文件从各应用分区起点按文件长度计算 SHA-256。内容一致不代表设备已正常启动。',
      '分区与备份':
          '支持 ESP-IDF 默认 0x8000 分区表和 OTA 启动候选分析。加密、自定义布局或损坏数据可能无法解析。可保存完整 Flash、分区表或单个应用分区。完整备份可能含 Wi-Fi 凭据，请保存在可信位置。清除快照只释放内存，不删除已保存文件。',
      '异常、档案和报告':
          '启动异常按当前采集或导入日志统计，过滤不会改变统计结果。设备档案按芯片 MAC 保存最近 60 台，烧录历史保留最近 200 次实际操作。导出的 JSON 包含快照摘要、设备标识和当前日志异常统计，请核对两者来源，分享前按需脱敏。',
      '统计与趋势':
          '概览按当前缓存统计级别和模块，累计接收记录本次采集的行数。固件有输出内存指标时，可展开「内存趋势」查看最近 120 个采样点。普通文本日志无需内存指标。',
    },
  if (AppFeatures.deviceLog)
    '固件烧录': {
      '选择烧录工具':
          '默认自动查找共享 Python、系统路径和 ESP-IDF 等常见安装目录，在「硬件设备」的「环境设置」中可以查看 esptool 版本、来源和路径。点击「选择工具路径」，可浏览或粘贴可信的 esptool、esptool.exe 或 esptool.py 完整路径。验证通过后本机会记住选择，不改变其他页面的 Python。工具移动后可重新选择，或点击「恢复自动查找」。',
      '确认设备与文件':
          '此页支持 ESP-IDF 应用镜像和带标准分区表的固件整包。先核对串口，在「环境设置」确认 esptool 可用。选择 .bin 仅解析本地文件，不会打断采集。主动点击「检测芯片」会占用串口，可能使设备复位。打开「设备信息」并点击「读取设备信息」可查看芯片、Flash 和 MAC 等信息。',
      '镜像地址与可选预演':
          '应用会按文件内容识别镜像类型。目前支持的标准整包从 0x0 写入，包内应用地址由分区表决定。更改起点会使引导程序和分区表一起偏移，设备可能无法启动。写入前请备份。单独的应用 / OTA 镜像可按实际分区表选择地址或选「自定义」手动输入，不可先整片擦除。芯片匹配不代表产品型号匹配。如需提前查看命令，点击「预演（可选）」检查文件、芯片及地址，不写入 Flash。',
      '烧录波特率':
          '切换到「固件烧录」后，在页签右侧选择烧录波特率，默认 460800。串口转接器和设备支持时可尝试 921600。若连接超时或写入不稳定，请降低至 460800、230400 或 115200 后重试。烧录速度不影响实时日志的波特率，日志、烧录和诊断读取三种速率均按设备独立保存。',
      '写入与复查':
          '无需手动预演，点击「开始烧录」，核对弹窗中的设备、镜像、地址和擦除选项后确认。写入前会重新校验文件和地址，默认检查芯片型号。保持供电与连接稳定，观察进度和输出，完成后可重新采集启动日志。中途取消可能使固件不完整，需重新确认设备状态。',
      '高级操作风险':
          '不要用跳过校验来解决型号不匹配。整片擦除会删除全部分区、配置和校准数据。ESP32-C3 反复显示 invalid header: 0xffffffff 时，请核对引导程序是否正确写入 0x0。操作前先备份并确认有完整恢复方案。',
    },
  if (!AppFeatures.logsOnly)
    'Python 环境': {
      '配置共享解释器':
          '点击窗口右上角的 Python 版本号或「配置 Python 环境」。可自动查找、浏览文件或粘贴解释器完整路径，选择 Python 3.12 或更高版本，点击「验证并保存」。各工具共用同一解释器。将鼠标停在版本号上可查看实际路径。',
      '安装依赖':
          '在「硬件设备」的「环境设置」中查看依赖。Windows 采集需要 pyserial，macOS 基本采集无需安装它。芯片检测及烧录需要 esptool，可直接使用其他环境已安装的工具。若系统 Python 不允许安装包，选择可写的虚拟环境，再执行安装并重新检测。',
      '配置失效':
          '重新选择虚拟环境中的 bin/python 或 Scripts 下的 python.exe。不同环境可以显示相同版本，依赖必须装在选中的环境中。切换时已运行的任务先使用原环境，结束后再刷新。',
    },
  if (AppFeatures.workspaceTools)
    '翻译维护': {
      '打开项目与检索':
          '选择包含翻译资源和项目翻译工具的 Flutter 项目。确认项目路径和 Git 分支，必要时指定 Flutter SDK。按模块、键名或中英文内容检索，使用引用搜索确认文案的使用位置。',
      '编辑与同步':
          '修改中英文时保持参数占位符和复数形式一致。本地草稿与源码分开保存。同步前核对差异，确认后写回 Dart。遇到外部修改时先刷新并重新核对，避免覆盖同事的改动。',
      'Excel 与审核':
          '选中模块后可导出 Excel，按需拆分工作表。导入时先预览差异，再选择需要的条目加入草稿。风险检查可以定位缺失翻译、参数差异及可能未使用的键，删除前应核实动态引用。',
    },
  if (AppFeatures.collaboration)
    '翻译协作': {
      '发起与接受邀请':
          '双方接入可互访的网络，接收方开启连接服务并提供地址。主端在翻译维护中选择「邀请协作」，填写接收方地址并选择权限。接收方确认项目和分支后接受邀请，进入协作页。协作端无需本地项目或 Python。',
      '提交与合并':
          '只读成员可查看翻译；有编辑权限的成员可保存草稿并提交给主端。主端在收件箱对照原文、当前内容和提交内容，解决冲突后合入草稿，再确认写回。断线后由主端重新邀请。',
    },
  if (AppFeatures.workspaceTools)
    '打包上传': {
      '连接项目':
          '选择含打包工具的 Flutter 项目，确认分支、应用版本与工具检查结果。若显示「未连接」，检查顶部 Python 环境和工程路径，再点击「重新连接」。默认使用项目的 Flutter SDK，可在工具配置中修改并重新连接。iOS 构建还需要 Xcode 和有效签名。',
      '构建并核对':
          '选择平台、渠道、环境与产物，先预览参数。确认无误后发起构建，查看进度和日志。窄窗口可从底部「进度与日志」直接跳转。完成后核对产物路径、平台及版本。点击「历史任务」后选择对应记录的「查看结果」。',
      '上传与失败处理':
          '核对各平台更新说明和目标产物，确认后上传。若仅部分成功，按平台查看回执。网络中断或结果不明确时先核对服务端记录，避免重复上传。',
    },
  '设置与排查': {
    '外观与运行记录':
        '使用右上角的主题按钮切换亮暗模式，齿轮中可调整主题色并查看本应用的控制台日志。排查桌面端问题时，记录发生时间、系统、应用版本和操作，配合对应的控制台输出。',
    'Windows 页面无法加载':
        '检查 WebView2 运行环境是否可用。安装或修复运行环境后点击重新检测。便携版首次使用时运行安装运行库脚本，安装完成后再打开应用。',
  },
};

class _HelpDialog extends StatefulWidget {
  const _HelpDialog(this.section);
  final String section;
  @override
  State<_HelpDialog> createState() => _HelpDialogState();
}

class _HelpDialogState extends State<_HelpDialog> {
  late String section = _topics.containsKey(widget.section)
      ? widget.section
      : _topics.keys.first;
  String query = '';
  final search = TextEditingController();

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final matches = <Widget>[];
    for (final topic in _topics.entries) {
      if (query.isEmpty && topic.key != section) continue;
      for (final item in topic.value.entries) {
        if (!'${topic.key} ${item.key} ${item.value}'.toLowerCase().contains(
          query,
        )) {
          continue;
        }
        matches.add(
          Padding(
            padding: const EdgeInsets.only(bottom: 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  query.isEmpty ? item.key : '${topic.key} · ${item.key}',
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                SelectableText(
                  item.value,
                  style: TextStyle(
                    height: 1.65,
                    fontSize: 14,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        );
      }
    }
    return Dialog(
      insetPadding: const EdgeInsets.all(20),
      child: SizedBox(
        width: 830,
        height: 590,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 10, 10),
              child: Row(
                children: [
                  Icon(Icons.help_outline_rounded, color: colors.primary),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      '使用帮助',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭帮助',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 14),
              child: TextField(
                controller: search,
                onChanged: (value) =>
                    setState(() => query = value.trim().toLowerCase()),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: '搜索功能、操作或常见问题',
                  prefixIcon: const Icon(Icons.search),
                  border: const OutlineInputBorder(),
                  suffixIcon: query.isEmpty
                      ? null
                      : IconButton(
                          onPressed: () {
                            search.clear();
                            setState(() => query = '');
                          },
                          icon: const Icon(Icons.clear),
                        ),
                ),
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    width: 160,
                    child: ListView(
                      padding: const EdgeInsets.all(8),
                      children: [
                        for (final name in _topics.keys)
                          ListTile(
                            dense: true,
                            selected: query.isEmpty && name == section,
                            selectedTileColor: colors.primaryContainer
                                .withValues(alpha: 0.5),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                            title: Text(name),
                            onTap: () {
                              search.clear();
                              setState(() {
                                section = name;
                                query = '';
                              });
                            },
                          ),
                      ],
                    ),
                  ),
                  const VerticalDivider(width: 1),
                  Expanded(
                    child: matches.isEmpty
                        ? const Center(child: Text('没有匹配的帮助内容'))
                        : ListView(
                            key: ValueKey((section, query)),
                            padding: const EdgeInsets.all(22),
                            children: matches,
                          ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
