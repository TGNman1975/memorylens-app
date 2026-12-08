import Flutter
import UIKit
import UniformTypeIdentifiers
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate, UIDocumentPickerDelegate {
  private var pendingBackup: (file: URL, importing: Bool, limit: Int, reply: FlutterResult)?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    UNUserNotificationCenter.current().delegate = self as UNUserNotificationCenterDelegate
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let channel = FlutterMethodChannel(
      name: "memorylens/backup_files",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    channel.setMethodCallHandler { [weak self] call, reply in
      self?.pickBackup(call, reply: reply)
    }
  }

  private func pickBackup(_ call: FlutterMethodCall, reply: @escaping FlutterResult) {
    guard call.method == "import" || call.method == "export" else {
      reply(FlutterMethodNotImplemented)
      return
    }
    guard pendingBackup == nil,
          let args = call.arguments as? [String: Any],
          let path = args["path"] as? String,
          let limit = args["limit"] as? Int,
          let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }),
          var presenter = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController
    else {
      reply(FlutterError(code: "picker_unavailable", message: nil, details: nil))
      return
    }
    while let presented = presenter.presentedViewController {
      presenter = presented
    }

    let file = URL(fileURLWithPath: path)
    let importing = call.method == "import"
    let picker = importing
      ? UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: false)
      : UIDocumentPickerViewController(forExporting: [file], asCopy: true)
    pendingBackup = (file, importing, limit, reply)
    picker.delegate = self
    presenter.present(picker, animated: true)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let pending = pendingBackup
    pendingBackup = nil
    pending?.reply(false)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let pending = pendingBackup else { return }
    guard let chosen = urls.first else {
      documentPickerWasCancelled(controller)
      return
    }
    if !pending.importing {
      pendingBackup = nil
      pending.reply(true)
      return
    }
    DispatchQueue.global(qos: .userInitiated).async {
      let accessed = chosen.startAccessingSecurityScopedResource()
      defer { if accessed { chosen.stopAccessingSecurityScopedResource() } }
      var coordinationError: NSError?
      var copied = false
      var tooLarge = false
      NSFileCoordinator().coordinate(readingItemAt: chosen, options: [], error: &coordinationError) { url in
        do {
          let input = try FileHandle(forReadingFrom: url)
          defer { try? input.close() }
          try Data().write(to: pending.file)
          let output = try FileHandle(forWritingTo: pending.file)
          defer { try? output.close() }
          var count = 0
          while let bytes = try input.read(upToCount: 64 * 1024), !bytes.isEmpty {
            count += bytes.count
            if count > pending.limit {
              tooLarge = true
              return
            }
            try output.write(contentsOf: bytes)
          }
          try output.synchronize()
          copied = true
        } catch {
          // Provider errors may include private file paths.
        }
      }
      let success = copied && coordinationError == nil
      let errorCode = tooLarge ? "file_too_large" : "file_read_failed"
      DispatchQueue.main.async {
        self.pendingBackup = nil
        if success {
          pending.reply(true)
        } else {
          pending.reply(FlutterError(code: errorCode, message: nil, details: nil))
        }
      }
    }
  }
}
