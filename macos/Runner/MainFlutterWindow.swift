import Cocoa
import FlutterMacOS
import WebKit

class MainFlutterWindow: NSWindow {
  /// 内嵌网页里的编辑快捷键：Flutter 会先截走 ⌘C/⌘V，这里在焦点位于网页时直接交给 WKWebView。
  private static let webEditActions: [String: Selector] = [
    "c": #selector(NSText.copy(_:)),
    "v": #selector(NSText.paste(_:)),
    "x": #selector(NSText.cut(_:)),
    "a": #selector(NSText.selectAll(_:)),
  ]

  private var windowChannel: FlutterMethodChannel?
  private var clickedWebView = false

  // Flutter 的编辑器是窗口内容视图下的 NSTextView。原生输入连接意外断开时，
  // Dart 端可能仍保留光标。等本次焦点切换完成，再让仍在编辑的输入框恢复连接。
  override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
    let old = firstResponder as? NSTextView
    let wasEditing = old != nil && old?.superview === contentView &&
      contentViewController is FlutterViewController
    let changed = super.makeFirstResponder(responder)
    if changed && firstResponder is NSTextView && !wasEditing {
      clickedWebView = false
    }
    if changed && wasEditing && firstResponder !== old && !(firstResponder is NSTextView) {
      DispatchQueue.main.async { [weak self] in
        guard let self = self, self.attachedSheet == nil,
              !(self.firstResponder is NSTextView), !self.clickedWebView else { return }
        self.windowChannel?.invokeMethod("restoreTextInput", arguments: nil)
      }
    }
    return changed
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    if flags == .command,
       let key = event.charactersIgnoringModifiers?.lowercased(),
       let action = MainFlutterWindow.webEditActions[key],
       let web = enclosingWebView(of: firstResponder),
       web.responds(to: action) {
      return NSApp.sendAction(action, to: web, from: self)
    }
    return super.performKeyEquivalent(with: event)
  }

  /// 跟踪触控板滚动手势配对状态，过滤菜单弹出/焦点切换期间漏掉 began 的孤立事件。
  private var inScrollGesture = false
  private var inMomentumScroll = false

  override func sendEvent(_ event: NSEvent) {
    if event.type == .scrollWheel, shouldDropScrollEvent(event) {
      return
    }
    guard event.type == .leftMouseDown, let content = contentView,
          let superview = content.superview else {
      super.sendEvent(event)
      return
    }
    // 自绘标签位于透明标题栏内。先激活窗口，让首次左键也能交给 Flutter。
    // 系统红绿灯、按住 Command 的后台点击和模态面板保留原生行为。
    let location = event.locationInWindow
    if !isKeyWindow, event.window === self, attachedSheet == nil,
       NSApp.modalWindow == nil, !event.modifierFlags.contains(.command),
       location.x >= 76, location.y >= content.frame.maxY - 38 {
      makeKeyAndOrderFront(nil)
    }
    let point = superview.convert(location, from: nil)
    let web = enclosingWebView(of: content.hitTest(point))
    clickedWebView = web != nil
    super.sendEvent(event)
    // 网页仍由 WKWebView 处理编辑快捷键。
    if let web = web, web.window === self, enclosingWebView(of: firstResponder) !== web {
      _ = makeFirstResponder(web)
    }
  }

  /// 拦截会导致 FlutterMacOS 抛出 `Received gesture event with unexpected phase` 的异常滚轮事件。
  private func shouldDropScrollEvent(_ event: NSEvent) -> Bool {
    // 原生菜单（如 WKWebView <select> 下拉框）追踪期间，不向窗口转发滚轮手势。
    if RunLoop.current.currentMode == .eventTracking {
      inScrollGesture = false
      inMomentumScroll = false
      return true
    }

    let phase = event.phase
    let momentum = event.momentumPhase

    // 传统鼠标滚轮没有手势 phase，直接放行。
    if phase.isEmpty && momentum.isEmpty {
      return false
    }

    if !phase.isEmpty {
      if phase.contains(.began) || phase.contains(.mayBegin) {
        inScrollGesture = true
        return false
      }
      if phase.contains(.changed) || phase.contains(.stationary) {
        return !inScrollGesture
      }
      if phase.contains(.ended) || phase.contains(.cancelled) {
        let drop = !inScrollGesture
        inScrollGesture = false
        return drop
      }
    }

    if !momentum.isEmpty {
      if momentum.contains(.began) {
        inMomentumScroll = true
        return false
      }
      if momentum.contains(.changed) || momentum.contains(.stationary) {
        return !inMomentumScroll
      }
      if momentum.contains(.ended) || momentum.contains(.cancelled) {
        let drop = !inMomentumScroll
        inMomentumScroll = false
        return drop
      }
    }

    return false
  }

  private func enclosingWebView(of responder: NSResponder?) -> WKWebView? {
    var view = responder as? NSView
    while let current = view {
      if let web = current as? WKWebView { return web }
      view = current.superview
    }
    return nil
  }

  private var translationDirectoryScopes: [String: URL] = [:]
  private let translationBookmarksKey = "biqu.translation.projectBookmarks"

  private func activateTranslationDirectory(_ bookmark: Data, key: String) throws -> String {
    var stale = false
    let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope],
                      relativeTo: nil, bookmarkDataIsStale: &stale)
    if translationDirectoryScopes[url.path] == nil {
      guard url.startAccessingSecurityScopedResource() else {
        throw NSError(domain: "TranslationDirectory", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "目录授权失效，请重新选择项目"])
      }
      translationDirectoryScopes[url.path] = url
    }
    if stale || key != url.path {
      var bookmarks = UserDefaults.standard.dictionary(forKey: translationBookmarksKey) ?? [:]
      let refreshed = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
      bookmarks[key] = refreshed
      bookmarks[url.path] = refreshed
      UserDefaults.standard.set(bookmarks, forKey: translationBookmarksKey)
    }
    return url.path
  }

  private let pythonBookmarkKey = "console.translation.pythonDirectoryBookmark"

  private func activatePythonDirectory(_ bookmark: Data) throws -> String {
    var stale = false
    let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope],
                      relativeTo: nil, bookmarkDataIsStale: &stale)
    if translationDirectoryScopes[url.path] == nil {
      guard url.startAccessingSecurityScopedResource() else {
        throw NSError(domain: "PythonDirectory", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Python 目录授权失效，请重新授权"])
      }
      translationDirectoryScopes[url.path] = url
    }
    if stale {
      let refreshed = try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                           includingResourceValuesForKeys: nil, relativeTo: nil)
      UserDefaults.standard.set(refreshed, forKey: pythonBookmarkKey)
    }
    return url.path
  }

  private func installTranslationDirectoryChannel(_ controller: FlutterViewController) {
    let clipboard = FlutterMethodChannel(name: "flutter_app_console/note_image",
                                         binaryMessenger: controller.engine.binaryMessenger)
    clipboard.setMethodCallHandler { call, result in
      guard call.method == "png" else { result(FlutterMethodNotImplemented); return }
      let board = NSPasteboard.general
      if let data = board.data(forType: .png) {
        result(FlutterStandardTypedData(bytes: data))
      } else if let tiff = board.data(forType: .tiff),
                let bitmap = NSBitmapImageRep(data: tiff),
                let data = bitmap.representation(using: .png, properties: [:]) {
        result(FlutterStandardTypedData(bytes: data))
      } else { result(nil) }
    }
    let channel = FlutterMethodChannel(name: "flutter_app_console/translation_directory",
                                      binaryMessenger: controller.engine.binaryMessenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return }
      if call.method == "restorePython" {
        guard let bookmark = UserDefaults.standard.data(forKey: self.pythonBookmarkKey) else {
          result(nil)
          return
        }
        do { result(try self.activatePythonDirectory(bookmark)) }
        catch { result(FlutterError(code: "python_access", message: error.localizedDescription, details: nil)) }
      } else if call.method == "authorizePython" {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        #if arch(arm64)
        panel.directoryURL = URL(fileURLWithPath: "/opt/homebrew", isDirectory: true)
        #else
        panel.directoryURL = URL(fileURLWithPath: "/usr/local", isDirectory: true)
        #endif
        panel.message = "选择 Python 安装目录，授予读取和运行权限。Homebrew 请选安装根目录，以包含解释器、标准库及依赖库。不会修改当前翻译项目。"
        panel.prompt = "授权 Python 目录"
        panel.beginSheetModal(for: self) { response in
          guard response == .OK, let url = panel.url else { result(nil); return }
          let path = url.path
          if let bookmark = try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                  includingResourceValuesForKeys: nil, relativeTo: nil) {
            _ = try? self.activatePythonDirectory(bookmark)
            UserDefaults.standard.set(bookmark, forKey: self.pythonBookmarkKey)
          }
          result(path)
        }
      } else if call.method == "restore" {
        guard let args = call.arguments as? [String: Any], let path = args["path"] as? String else {
          result(FlutterError(code: "authorization_required", message: "缺少项目路径", details: nil))
          return
        }
        // 非沙箱可直接用记住的路径；若仍有旧 bookmark 则尽量激活，失败不阻断。
        if let bookmarks = UserDefaults.standard.dictionary(forKey: self.translationBookmarksKey),
           let bookmark = bookmarks[path] as? Data,
           let restored = try? self.activateTranslationDirectory(bookmark, key: path) {
          result(restored)
        } else {
          result(path)
        }
      } else if call.method == "pick" {
        let panel = NSOpenPanel()
        if let args = call.arguments as? [String: Any], let path = args["initialPath"] as? String {
          panel.directoryURL = URL(fileURLWithPath: path, isDirectory: true)
        }
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "选择包含 localization 的项目根目录"
        panel.prompt = "选择项目"
        panel.beginSheetModal(for: self) { response in
          guard response == .OK, let url = panel.url else { result(nil); return }
          let path = url.path
          // Best-effort bookmark（兼容旧沙箱构建）；失败仍返回路径。
          if let bookmark = try? url.bookmarkData(options: [.withSecurityScope],
                                                  includingResourceValuesForKeys: nil, relativeTo: nil) {
            _ = try? self.activateTranslationDirectory(bookmark, key: path)
            var bookmarks = UserDefaults.standard.dictionary(forKey: self.translationBookmarksKey) ?? [:]
            bookmarks[path] = bookmark
            UserDefaults.standard.set(bookmarks, forKey: self.translationBookmarksKey)
          }
          result(path)
        }
      } else { result(FlutterMethodNotImplemented) }
    }
  }

  deinit {
    for url in translationDirectoryScopes.values { url.stopAccessingSecurityScopedResource() }
  }

  override func awakeFromNib() {
    let project = FlutterDartProject()
    project.dartEntrypointArguments = Array(CommandLine.arguments.dropFirst())
    let flutterViewController = FlutterViewController(project: project)
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    installTranslationDirectoryChannel(flutterViewController)

    let channel = FlutterMethodChannel(
      name: "flutter_app_console/window",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    windowChannel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(nil)
        return
      }
      switch call.method {
      case "setBrightness":
        let light = (call.arguments as? String) == "light"
        self.applyBrightness(light: light)
        result(nil)
      case "activatePanel":
        guard let pid = call.arguments as? NSNumber,
              let target = NSRunningApplication(processIdentifier: pid.int32Value),
              target.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let executable = target.executableURL,
              executable.standardizedFileURL == Bundle.main.executableURL?.standardizedFileURL
        else {
          result(false)
          return
        }
        if #available(macOS 14.0, *) {
          NSApp.yieldActivation(to: target)
          result(target.activate(from: .current, options: []))
        } else {
          result(target.activate(options: [.activateAllWindows]))
        }
      case "styleReplayWindow":
        let light = (call.arguments as? String) == "light"
        self.styleAuxiliaryWindows(light: light)
        result(nil)
      case "focusReplayWindow":
        let light = (call.arguments as? String) == "light"
        result(self.focusAuxiliaryWindows(light: light))
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    NotificationCenter.default.addObserver(
      self,
      selector: #selector(closeAuxiliaryWindowsOnMainClose(_:)),
      name: NSWindow.willCloseNotification,
      object: self
    )

    // 标题栏跟应用主题走，并沿用上次选择的深浅色。
    titlebarAppearsTransparent = true
    titlebarSeparatorStyle = .none
    applyBrightness(light: savedLight())

    super.awakeFromNib()
  }

  @objc private func closeAuxiliaryWindowsOnMainClose(_ notification: Notification) {
    for window in auxiliaryBrowserWindows() {
      window.close()
    }
  }

  /// 找出由 InAppBrowser 打开的独立窗口（排除主窗口自身与系统面板）。
  private func auxiliaryBrowserWindows() -> [NSWindow] {
    return NSApp.windows.filter { window in
      guard window !== self, !(window is NSPanel) else { return false }
      return String(describing: type(of: window)).contains("InAppBrowser")
        || window.title == "接口调试"
    }
  }

  private func applyWindowChrome(_ window: NSWindow, light: Bool) {
    window.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
    window.backgroundColor = light
      ? NSColor(srgbRed: 245.0 / 255.0, green: 246.0 / 255.0, blue: 248.0 / 255.0, alpha: 1)
      : NSColor(srgbRed: 20.0 / 255.0, green: 22.0 / 255.0, blue: 26.0 / 255.0, alpha: 1)
  }

  private func styleAuxiliaryWindows(light: Bool) {
    for window in auxiliaryBrowserWindows() {
      if let parent = window.parent {
        parent.removeChildWindow(window)
      }
      window.titlebarAppearsTransparent = true
      window.titlebarSeparatorStyle = .none
      applyWindowChrome(window, light: light)
    }
  }

  /// 安全置顶接口调试窗口（避开 flutter_inappwebview_macos `show()` 强绑 childWindow 的问题）。
  private func focusAuxiliaryWindows(light: Bool) -> Bool {
    let windows = auxiliaryBrowserWindows()
    guard !windows.isEmpty else { return false }
    styleAuxiliaryWindows(light: light)
    for window in windows {
      if window.isMiniaturized {
        window.deminiaturize(nil)
      }
      window.makeKeyAndOrderFront(nil)
    }
    NSApp.activate(ignoringOtherApps: true)
    return true
  }

  /// 与 Dart 侧 `_ThemeStore` 使用同一路径，沙盒里会落到容器目录。
  private func savedLight() -> Bool {
    guard let base = FileManager.default.urls(
      for: .applicationSupportDirectory,
      in: .userDomainMask
    ).first else {
      return false
    }
    let url = base.appendingPathComponent("FlutterAppConsole/theme")
    guard let text = try? String(contentsOf: url, encoding: .utf8) else {
      return false
    }
    return text.trimmingCharacters(in: .whitespacesAndNewlines) == "light"
  }

  /// 标题栏透出窗口底色，文字和图标颜色跟随浅色 / 深色外观。
  private func applyBrightness(light: Bool) {
    applyWindowChrome(self, light: light)
    styleAuxiliaryWindows(light: light)
  }
}
