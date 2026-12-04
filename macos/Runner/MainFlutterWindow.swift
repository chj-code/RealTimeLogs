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
    super.sendEvent(event)
    // 点击网页区域后，焦点交给 WKWebView；否则 Flutter 视图会抢走焦点，导致复制粘贴无效。
    guard event.type == .leftMouseDown, let content = contentView,
          let superview = content.superview else { return }
    let point = superview.convert(event.locationInWindow, from: nil)
    var hit = content.hitTest(point)
    while let view = hit {
      if view is WKWebView {
        if firstResponder !== view { makeFirstResponder(view) }
        return
      }
      hit = view.superview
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

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    let channel = FlutterMethodChannel(
      name: "biqu_logs/window",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "setBrightness" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let light = (call.arguments as? String) == "light"
      self?.applyBrightness(light: light)
      result(nil)
    }

    // 标题栏跟应用主题走，并沿用上次选择的深浅色。
    titlebarAppearsTransparent = true
    titlebarSeparatorStyle = .none
    applyBrightness(light: savedLight())

    super.awakeFromNib()
  }

  /// 与 Dart 侧 `_ThemeStore` 使用同一路径，沙盒里会落到容器目录。
  private func savedLight() -> Bool {
    guard let base = FileManager.default.urls(
      for: .applicationSupportDirectory,
      in: .userDomainMask
    ).first else {
      return false
    }
    let url = base.appendingPathComponent("biqu_logs/theme")
    guard let text = try? String(contentsOf: url, encoding: .utf8) else {
      return false
    }
    return text.trimmingCharacters(in: .whitespacesAndNewlines) == "light"
  }

  /// 标题栏透出窗口底色，文字和图标颜色跟随浅色 / 深色外观。
  private func applyBrightness(light: Bool) {
    appearance = NSAppearance(named: light ? .aqua : .darkAqua)
    backgroundColor = light
      ? NSColor(srgbRed: 245.0 / 255.0, green: 246.0 / 255.0, blue: 248.0 / 255.0, alpha: 1)
      : NSColor(srgbRed: 20.0 / 255.0, green: 22.0 / 255.0, blue: 26.0 / 255.0, alpha: 1)
  }
}
