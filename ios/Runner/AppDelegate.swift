import BackgroundTasks
import Flutter
import IpaSignerCore
import UIKit
import UniformTypeIdentifiers
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, UIDocumentPickerDelegate {
  private static let channelName = "com.ndk.ipa_auto_sign/native"
  private static let refreshTaskId = "com.ndk.ipa_auto_sign.refresh"
  private static let processingTaskId = "com.ndk.ipa_auto_sign.processing"

  private var nativeChannel: FlutterMethodChannel?
  private var pendingEvents: [[String: Any]] = []
  private var flutterReady = false
  private var pendingDocumentResult: FlutterResult?
  private var pendingDocumentMode: String?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Retain Rust FFI symbols so Xcode Release dead-stripper preserves them for dart:ffi.
    _ = IpaSignerForceLink.exportedSymbols()

    GeneratedPluginRegistrant.register(with: self)
    UNUserNotificationCenter.current().delegate = self

    registerBackgroundTasks()
    setupNativeChannel()

    if let incomingUrl = launchOptions?[.url] as? URL {
      handleIncomingUrl(incomingUrl)
    }

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func application(
    _ app: UIApplication,
    open url: URL,
    options: [UIApplication.OpenURLOptionsKey: Any] = [:]
  ) -> Bool {
    if handleIncomingUrl(url) {
      return true
    }
    return super.application(app, open: url, options: options)
  }

  private func setupNativeChannel() {
    guard let controller = window?.rootViewController as? FlutterViewController else {
      return
    }
    let channel = FlutterMethodChannel(
      name: Self.channelName,
      binaryMessenger: controller.binaryMessenger
    )
    nativeChannel = channel

    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(nil)
        return
      }
      switch call.method {
      case "scheduleBackgroundRefresh":
        let args = call.arguments as? [String: Any]
        let enabled = (args?["enabled"] as? Bool) ?? true
        let earliestSeconds = (args?["earliestSeconds"] as? Int) ?? (6 * 3600)
        if enabled {
          self.scheduleBackgroundTasks(earliestSeconds: earliestSeconds)
        } else {
          BGTaskScheduler.shared.cancelAllTaskRequests()
        }
        result(true)

      case "consumePendingLaunchEvents":
        self.flutterReady = true
        let queued = self.pendingEvents
        self.pendingEvents.removeAll()
        result(queued)

      case "getSelfBundleInfo":
        result([
          "bundlePath": Bundle.main.bundlePath,
          "bundleId": Bundle.main.bundleIdentifier ?? "",
          "displayName": (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String) ?? "IPA Auto Sign",
        ])

      case "pickFileFromFiles":
        self.presentOpenDocumentPicker(result: result)

      case "exportFileToFiles":
        guard let args = call.arguments as? [String: Any],
              let sourcePath = args["sourcePath"] as? String
        else {
          result(false)
          return
        }
        self.presentExportDocumentPicker(sourcePath: sourcePath, result: result)

      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func topPresenter() -> UIViewController? {
    var top = window?.rootViewController
    while let presented = top?.presentedViewController {
      top = presented
    }
    return top
  }

  private func presentOpenDocumentPicker(result: @escaping FlutterResult) {
    guard pendingDocumentResult == nil else {
      result(FlutterError(code: "PICKER_BUSY", message: "Trình chọn tệp đang mở", details: nil))
      return
    }
    guard let presenter = topPresenter() else {
      result(nil)
      return
    }
    pendingDocumentResult = result
    pendingDocumentMode = "pick"
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.item], asCopy: true)
    picker.delegate = self
    picker.allowsMultipleSelection = false
    presenter.present(picker, animated: true)
  }

  private func presentExportDocumentPicker(sourcePath: String, result: @escaping FlutterResult) {
    guard pendingDocumentResult == nil else {
      result(FlutterError(code: "PICKER_BUSY", message: "Trình xuất tệp đang mở", details: nil))
      return
    }
    let url = URL(fileURLWithPath: sourcePath)
    guard FileManager.default.fileExists(atPath: sourcePath),
          let presenter = topPresenter()
    else {
      result(false)
      return
    }
    pendingDocumentResult = result
    pendingDocumentMode = "export"
    let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    picker.delegate = self
    presenter.present(picker, animated: true)
  }

  func documentPicker(
    _ controller: UIDocumentPickerViewController,
    didPickDocumentsAt urls: [URL]
  ) {
    let result = pendingDocumentResult
    let mode = pendingDocumentMode
    pendingDocumentResult = nil
    pendingDocumentMode = nil

    if mode == "export" {
      result?(!urls.isEmpty)
      return
    }

    guard let picked = urls.first else {
      result?(nil)
      return
    }
    result?(copyUrlToSandbox(picked, folderName: "Picked"))
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let result = pendingDocumentResult
    let mode = pendingDocumentMode
    pendingDocumentResult = nil
    pendingDocumentMode = nil
    result?(mode == "export" ? false : nil)
  }

  private func registerBackgroundTasks() {
    BGTaskScheduler.shared.register(
      forTaskWithIdentifier: Self.refreshTaskId,
      using: nil
    ) { [weak self] task in
      self?.handleBackgroundTask(task, kind: "refresh")
    }

    BGTaskScheduler.shared.register(
      forTaskWithIdentifier: Self.processingTaskId,
      using: nil
    ) { [weak self] task in
      self?.handleBackgroundTask(task, kind: "processing")
    }
  }

  private func scheduleBackgroundTasks(earliestSeconds: Int) {
    let delay = TimeInterval(max(900, earliestSeconds))
    let refreshReq = BGAppRefreshTaskRequest(identifier: Self.refreshTaskId)
    refreshReq.earliestBeginDate = Date(timeIntervalSinceNow: delay)

    let procReq = BGProcessingTaskRequest(identifier: Self.processingTaskId)
    procReq.earliestBeginDate = Date(timeIntervalSinceNow: delay)
    procReq.requiresNetworkConnectivity = true
    procReq.requiresExternalPower = false

    do {
      try BGTaskScheduler.shared.submit(refreshReq)
    } catch {
      NSLog("IPA Auto Sign: BGAppRefreshTask submit skipped/failed: %@", "\(error)")
    }

    do {
      try BGTaskScheduler.shared.submit(procReq)
    } catch {
      NSLog("IPA Auto Sign: BGProcessingTask submit skipped/failed: %@", "\(error)")
    }
  }

  private func handleBackgroundTask(_ task: BGTask, kind: String) {
    scheduleBackgroundTasks(earliestSeconds: 6 * 3600)

    var completed = false
    let finish: (Bool) -> Void = { success in
      DispatchQueue.main.async {
        if !completed {
          completed = true
          task.setTaskCompleted(success: success)
        }
      }
    }

    task.expirationHandler = {
      finish(false)
    }

    DispatchQueue.main.async { [weak self] in
      guard let channel = self?.nativeChannel else {
        finish(false)
        return
      }
      channel.invokeMethod("onBackgroundRefreshTriggered", arguments: ["kind": kind]) { response in
        let ok = (response as? Bool) ?? false
        finish(ok)
      }
    }
  }

  @discardableResult
  private func handleIncomingUrl(_ url: URL) -> Bool {
    if url.isFileURL {
      if let localPath = copyUrlToSandbox(url, folderName: "Incoming") {
        emitOrQueue(["type": "file", "path": localPath])
        return true
      }
      return false
    }

    guard let scheme = url.scheme?.lowercased(),
          scheme == "ipaautosign" || scheme == "autosign"
    else {
      return false
    }

    let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    let action = url.host?.lowercased() ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
    var payload: [String: Any] = ["type": "url", "action": action]
    if let bundleId = components?.queryItems?.first(where: { $0.name == "bundleId" })?.value {
      payload["bundleId"] = bundleId
    }
    emitOrQueue(payload)
    return true
  }

  private func copyUrlToSandbox(_ url: URL, folderName: String) -> String? {
    let accessing = url.startAccessingSecurityScopedResource()
    defer {
      if accessing {
        url.stopAccessingSecurityScopedResource()
      }
    }

    let fm = FileManager.default
    let targetDir = fm.temporaryDirectory.appendingPathComponent(folderName, isDirectory: true)
    try? fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

    let fileName = url.lastPathComponent.isEmpty ? "imported.ipa" : url.lastPathComponent
    let destUrl = targetDir.appendingPathComponent("\(Int(Date().timeIntervalSince1970))_\(fileName)")
    if fm.fileExists(atPath: destUrl.path) {
      try? fm.removeItem(at: destUrl)
    }

    do {
      try fm.copyItem(at: url, to: destUrl)
      return destUrl.path
    } catch {
      NSLog("IPA Auto Sign: Failed copying file: %@", "\(error)")
      return nil
    }
  }

  private func emitOrQueue(_ event: [String: Any]) {
    if flutterReady, let channel = nativeChannel {
      DispatchQueue.main.async {
        channel.invokeMethod("onNativeEvent", arguments: event)
      }
    } else {
      pendingEvents.append(event)
    }
  }
}
