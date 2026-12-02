import AppKit
import UniformTypeIdentifiers

struct NativeOpenWithApplication: Sendable {
  let url: URL
  let name: String
  let isDefault: Bool
}

enum NativeOpenWith {
  #if DEBUG || EXPLORER_DELETION_TESTS
  @MainActor static var customDefaultApplicationProvider: ((URL) -> NativeOpenWithApplication?)? = nil
  @MainActor static var customSetDefaultHandler: ((URL, [URL]) async throws -> Void)? = nil
  #endif

  static func displayName(for appURL: URL) -> String {
    let name = FileManager.default.displayName(atPath: appURL.path)
    return (name as NSString).pathExtension.lowercased() == "app" ? (name as NSString).deletingPathExtension : name
  }

  @MainActor
  static func defaultApplication(for url: URL) -> NativeOpenWithApplication? {
    #if DEBUG || EXPLORER_DELETION_TESTS
    if let custom = customDefaultApplicationProvider { return custom(url) }
    #endif
    guard let appURL = NSWorkspace.shared.urlForApplication(toOpen: url) else { return nil }
    return NativeOpenWithApplication(url: appURL, name: displayName(for: appURL), isDefault: true)
  }

  static func isUserCancelled(_ error: Error) -> Bool {
    if error is CancellationError { return true }
    let ns = error as NSError
    if ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError { return true }
    if ns.domain == NSOSStatusErrorDomain && ns.code == -128 { return true }
    return false
  }

  static func supportsDefaultApplication(_ url: URL) -> Bool {
    if url.pathExtension.lowercased() == "app" { return false }
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
      return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true
    }
    if !isDir.boolValue { return true }
    return (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isPackageKey]).isPackage) == true
  }

  @MainActor
  static func setDefaultApplication(_ appURL: URL, for urls: [URL]) async throws {
    #if DEBUG || EXPLORER_DELETION_TESTS
    if let custom = customSetDefaultHandler {
      try await custom(appURL, urls)
      return
    }
    #endif
    let workspace = NSWorkspace.shared
    var seenExtensions = Set<String>()
    for url in urls {
      guard supportsDefaultApplication(url) else { continue }
      let ext = url.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if !ext.isEmpty {
        if seenExtensions.insert(ext).inserted {
          do {
            try await workspace.setDefaultApplication(at: appURL, toOpenContentTypeOfFileAt: url)
          } catch {
            if isUserCancelled(error) { throw error }
            if let utType = UTType(filenameExtension: ext) {
              try await workspace.setDefaultApplication(at: appURL, toOpen: utType)
            } else {
              throw error
            }
          }
        }
      } else {
        try await workspace.setDefaultApplication(at: appURL, toOpenFileAt: url)
      }
    }
  }

  @MainActor
  static func setDefaultApplication(_ appURL: URL, for urls: [URL], completion: (@MainActor @Sendable (Error?) -> Void)? = nil) {
    Task { @MainActor in
      do {
        try await setDefaultApplication(appURL, for: urls)
        completion?(nil)
      } catch {
        completion?(error)
      }
    }
  }

  static func applications(_ urls: [URL]) -> [NativeOpenWithApplication] {
    guard let first = urls.first, urls.count <= 10_000 else { return [] }
    let workspace = NSWorkspace.shared
    var apps = workspace.urlsForApplications(toOpen: first)
    let originalDefault = workspace.urlForApplication(toOpen: first)
    var commonDefault = originalDefault
    for url in urls.dropFirst() {
      if Task.isCancelled { return [] }
      let available = Set(workspace.urlsForApplications(toOpen: url)); apps.removeAll { !available.contains($0) }
      if workspace.urlForApplication(toOpen: url) != originalDefault { commonDefault = nil }
    }
    return uniqueApplications(apps, defaultApplication: commonDefault)
  }

  static func uniqueApplications(_ urls: [URL], defaultApplication: URL?) -> [NativeOpenWithApplication] {
    let defaultURL = defaultApplication?.resolvingSymlinksInPath()
    let ownIDs = Set(["local.macexplorer.desktop", "local.macexplorer.native-prototype"])
    func priority(_ url: URL) -> Int {
      if url == defaultURL { return 0 }
      if url.path.hasPrefix("/Applications/") || url.path.hasPrefix("/System/Applications/") { return 1 }
      if url.path.hasPrefix(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path + "/") { return 2 }
      return 3
    }
    var seen = Set<String>()
    let apps = urls.map { $0.resolvingSymlinksInPath() }.sorted { priority($0) < priority($1) }.filter { url in
      guard FileManager.default.fileExists(atPath: url.path) else { return false }
      let id = Bundle(url: url)?.bundleIdentifier
      guard id != "local.macexplorer.native-validation" else { return false }
      let key = id.map { ownIDs.contains($0) ? "local.macexplorer" : $0 } ?? url.path
      return seen.insert(key).inserted
    }
    return apps.map { app in
      let name = displayName(for: app)
      return NativeOpenWithApplication(url: app, name: name, isDefault: app == defaultURL)
    }
  }
}
