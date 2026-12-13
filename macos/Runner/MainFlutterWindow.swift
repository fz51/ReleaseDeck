import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    // 使用应用进程内的系统选择器，让沙箱只授权读取用户选中的文件。
    let files = FlutterMethodChannel(
      name: "dev.releasedeck.app/files", binaryMessenger: flutterViewController.engine.binaryMessenger)
    files.setMethodCallHandler { [weak self] call, result in
      let transfer = call.method == "pickTransferFiles"
      guard call.method == "pickFile" || transfer else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let window = self else {
        result(nil)
        return
      }

      let panel = NSOpenPanel()
      panel.canChooseDirectories = false
      panel.canChooseFiles = true
      panel.allowsMultipleSelection = transfer && (call.arguments as? Bool == true)
      panel.beginSheetModal(for: window) { response in
        // 用户主动取消时不产生错误，也不保留文件访问书签。
        if transfer {
          result(response == .OK ? panel.urls.map { $0.path } : nil)
        } else {
          result(response == .OK ? panel.url?.path : nil)
        }
      }
    }

    let updater = RDUpdater()
    let updates = FlutterMethodChannel(
      name: "dev.releasedeck.app/macos-update",
      binaryMessenger: flutterViewController.engine.binaryMessenger)
    updates.setMethodCallHandler { call, reply in
      switch call.method {
      case "readiness":
        let tag = call.arguments as? String ?? ""
        DispatchQueue.global(qos: .userInitiated).async {
          let status = updater.readiness(tag)
          DispatchQueue.main.async { reply(status) }
        }
      case "begin": reply(updater.begin(call.arguments as? [String: Any] ?? [:]))
      case "snapshot": reply(updater.snapshot())
      case "cancel": reply(updater.cancel())
      case "restart": reply(updater.restart())
      default: reply(FlutterMethodNotImplemented)
      }
    }

    super.awakeFromNib()
  }
}
