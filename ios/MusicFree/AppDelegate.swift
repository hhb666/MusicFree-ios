internal import Expo
import Foundation
import React
import ReactAppDependencyProvider

@main
class AppDelegate: ExpoAppDelegate, ExpoReactNativeFactoryProvider {
  var window: UIWindow?

  var reactNativeDelegate: ExpoReactNativeFactoryDelegate?
  var reactNativeFactory: RCTReactNativeFactory?

  var reactNativeFactoryModuleName: String { "MusicFree" }

  // 只建 factory；窗口与 React Native 启动由 SceneDelegate 在场景连接时完成（iOS 27 SDK 强制场景生命周期）
  public override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    let delegate = ReactNativeDelegate()
    let factory = ExpoReactNativeFactory(delegate: delegate)
    delegate.dependencyProvider = RCTAppDependencyProvider()

    reactNativeDelegate = delegate
    reactNativeFactory = factory

    createStorageDirectories()
    purgeStaleInbox()

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func applicationWillTerminate(_ application: UIApplication) {
    SecurityScopedURLStore.shared.releaseAll()
    super.applicationWillTerminate(application)
  }

  /// 在 React Native 初始化存储前建立内外两处目录
  private func createStorageDirectories() {
    let fm = FileManager.default
    let directories: [(FileManager.SearchPathDirectory, String)] = [
      (.applicationSupportDirectory, "MusicFree"),
      (.documentDirectory, "download"),
    ]
    for (parent, name) in directories {
      guard let root = fm.urls(for: parent, in: .userDomainMask).first else { continue }
      let directory = root.appendingPathComponent(name, isDirectory: true)
      do {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
      } catch {
        NSLog("MusicFree: 无法创建 %@ 目录：%@", name, error.localizedDescription)
      }
    }
  }

  /// 「用 MusicFree 打开」的文件由系统拷进 Documents/Inbox，只供当次播放：启动时清掉一天前加入的副本，
  /// 取不到加入时间的不动；刚交付、尚待 JS 打开的文件不受影响
  private func purgeStaleInbox() {
    let fm = FileManager.default
    guard let inbox = Inbox.url,
      let entries = try? fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.addedToDirectoryDateKey])
    else { return }
    Inbox.excludeFromBackup()
    let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
    for entry in entries {
      guard let added = try? entry.resourceValues(forKeys: [.addedToDirectoryDateKey]).addedToDirectoryDate,
        added < cutoff else { continue }
      try? fm.removeItem(at: entry)
    }
  }

}

/// 系统交付的旧式「打开方式」副本目录
enum Inbox {
  static var url: URL? {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
      .appendingPathComponent("Inbox", isDirectory: true)
  }

  static func excludeFromBackup() {
    guard var inbox = url, FileManager.default.fileExists(atPath: inbox.path) else { return }
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? inbox.setResourceValues(values)
  }

  static func contains(_ file: URL) -> Bool {
    guard let directory = url else { return false }
    return file.standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path + "/")
  }
}

/// 保留外部文件访问权，供 JS 交给标签读取与播放器后继续使用
private final class SecurityScopedURLStore {
  static let shared = SecurityScopedURLStore()

  private let queue = DispatchQueue(label: "fun.upup.musicfree.securityScopedURLs")
  private let capacity = 64
  private var retainedURLs: [URL] = []

  private init() {}

  func retainAccess(to url: URL) {
    queue.sync {
      guard url.startAccessingSecurityScopedResource() else { return }
      if let index = retainedURLs.firstIndex(of: url) {
        retainedURLs.remove(at: index).stopAccessingSecurityScopedResource()
      } else if retainedURLs.count == capacity {
        retainedURLs.removeFirst().stopAccessingSecurityScopedResource()
      }
      retainedURLs.append(url)
    }
  }

  func releaseAll() {
    queue.sync {
      for url in retainedURLs { url.stopAccessingSecurityScopedResource() }
      retainedURLs.removeAll()
    }
  }
}

class SceneDelegate: ExpoAppSceneDelegate {
  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    retainFileAccess(for: connectionOptions.urlContexts)
    super.scene(scene, willConnectTo: session, options: connectionOptions)
  }

  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    retainFileAccess(for: URLContexts)
    super.scene(scene, openURLContexts: URLContexts)
  }

  /// BLIND-WRITE: 真机核对冷启动和热启动时 provider 授权在 Expo 转发后仍可读
  private func retainFileAccess(for contexts: Set<UIOpenURLContext>) {
    for context in contexts where context.url.isFileURL {
      let url = context.url
      SecurityScopedURLStore.shared.retainAccess(to: url)
      if Inbox.contains(url) { Inbox.excludeFromBackup() }
    }
  }
}

class ReactNativeDelegate: ExpoReactNativeFactoryDelegate {
  override func sourceURL(for bridge: RCTBridge) -> URL? {
    bridge.bundleURL ?? bundleURL()
  }

  override func bundleURL() -> URL? {
#if DEBUG
    RCTBundleURLProvider.sharedSettings().jsBundleURL(forBundleRoot: "index")
#else
    Bundle.main.url(forResource: "main", withExtension: "jsbundle")
#endif
  }
}
