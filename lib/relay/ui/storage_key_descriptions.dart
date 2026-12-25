// 从 iot-app/lib/shared/keys/storage_keys.dart 导出，2026-12-14。
// 无注释项按当前调用用途补充；仅含说明，不含手机数据，不经 WebSocket 传输。
const storageKeyDescriptions = <String, String>{
  "upgradeAnalytics": "App 与固件升级埋点状态",
  "debug_log_height": "调试日志面板高度",
  "live_log_host": "日志桌面端 IP",
  "live_log_port": "日志桌面端端口",
  "live_log_enabled": "实时日志推送开关",
  "live_log_device_id": "实时日志设备标识",
  "json_rgb_light_control": "RGB 灯光调试配置",
  "deviceProductCatalog": "设备产品目录与图片缓存",
  "userToken": "登录 accessToken。",
  "rememberEmail": "登录页「记住邮箱」缓存的邮箱。",
  "userInfo": "用户资料缓存（邮箱、货币、第三方绑定等）。",
  "userLoginInfo": "登录会话信息（userId、bizCode、token 等）。",
  "userAvatarIndex": "「我的」页头像下标。",
  "appLocale": "App 语言（如 `zh` / `en`）。",
  "appEdition": "App 版本形态（国内版 / 国际版）。",
  "appThemeMode": "App 主题模式（`light` / `dark`）。",
  "appUpgradeSkippedVersion": "App 升级：用户点击「稍后更新」时记录的版本号。",
  "deviceOtaSkippedPrompts":
      "设备 OTA：按 SN 记录「稍后更新」时的 current/target，抑制同版本对再次自动弹窗。",
  "appCurrency": "用户货币偏好（如 `CNY` / `USD`）。",
  "appDeviceId": "设备本地稳定 ID（埋点 / 设备标识）。",
  "materialViewMode": "耗材列表视图模式（卡片 / 列表等）。",
  "materialLog": "耗材「最近查看」完整条目列表。",
  "materialRecentKeys": "卡片模式「最近查看」耗材 key 列表（最多 4 条）。",
  "materialSearchHistory": "耗材搜索历史。",
  "materialStatsMode": "耗材统计筛选模式（近 7 天 / 近 30 天 / 按月等）。",
  "materialStatsMonth": "耗材统计当前选中的月份。",
  "colorValueFormat": "取色器颜色值格式（如 hex / rgb）。",
  "colorPickHintShown": "图片取色引导是否已展示过（`'1'` 表示已展示）。",
  "materialGuideDone": "耗材管理新手引导是否待展示（`false` 表示待引导）。",
  "homeGuideDone": "首页空设备新手引导是否待展示（`false` 表示待引导）。",
  "valutSlotIntroShown": "仓位图缩放提示与往返滚动引导是否已展示（按安装共用）。",
  "lastWifiSsid": "最近一次配网成功使用的 Wi‑Fi SSID。",
  "lastProvisionSuccess": "最近一次设备配网成功快照。",
  "powerBindPrinterHist": "电源设备绑定打印机历史（当前版本）。",
  "powerBindPrinterHistV1": "电源设备绑定打印机历史（旧版，清理兼容用）。",
  "permRestorePending": "是否待恢复权限相关页面（进程被杀后启动恢复）。",
  "permRestoreRoute": "从系统设置返回后需恢复的路由。",
  "debugConfigMap": "Debug 配置整表（环境、代理、日志开关等）。",
};

const _storageKeyPrefixes = <String, String>{
  "printerNotice_": "打印机状态提醒记录（按用户、设备和打印机）",
  "deviceBluetoothMac_": "设备与手机系统配对的蓝牙地址映射",
  "rgb_accordions_": "RGB 设备控制区展开状态",
  "rgb_sound_tab_": "RGB 设备声音选项卡",
  "boundDeviceNetwork_": "指定设备最近绑定成功的网络信息",
};

String storageKeyDescription(String key) {
  final exact = storageKeyDescriptions[key];
  if (exact != null) return exact;
  for (final entry in _storageKeyPrefixes.entries) {
    if (key.startsWith(entry.key)) return entry.value;
  }
  return '暂无中文说明';
}
