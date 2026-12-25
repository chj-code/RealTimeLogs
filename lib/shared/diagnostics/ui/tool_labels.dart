/// 历史文件与跨页跳转保留原标识，菜单、标题和报告统一使用易读名称。
const _labels = <String, String>{
  'Ping': 'Ping 测试',
  '稳定性监测': '网络监测',
  '环境对比': '网址对比',
  '链路监测': '路由追踪',
  'DNS 查询': 'DNS 记录',
  'HTTP / TLS': 'HTTP 跟踪',
  '端口扫描': '端口检测',
  'Whois': '注册查询',
  '网络授时': '时钟偏差',
  '网络连接': '进程连接',
  '局域网扫描': '局域网设备',
  '网络唤醒': '设备唤醒',
  'TCP / UDP': 'TCP/UDP',
  'TCP / UDP 调试': 'TCP/UDP',
};

String netToolLabel(String tool) => _labels[tool] ?? tool;
