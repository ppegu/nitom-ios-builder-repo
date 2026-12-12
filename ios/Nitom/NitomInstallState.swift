import Foundation
import Security

/// Sessions and MMKV belong to one app-container installation, including after iCloud/device transfer.
enum NitomInstallState {
  static func prepare() throws -> Bool {
    let files = FileManager.default
    let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                appropriateFor: nil, create: true)
    var installDirectory = support.appendingPathComponent("NitomInstall", isDirectory: true)
    try files.createDirectory(at: installDirectory, withIntermediateDirectories: true)
    var excluded = URLResourceValues()
    excluded.isExcludedFromBackup = true
    try installDirectory.setResourceValues(excluded)
    let marker = installDirectory.appendingPathComponent("installation")
    let anchorService = "app.nitom.mobile.installation"
    let anchorQuery: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: anchorService,
      kSecAttrSynchronizable as String: false,
    ]
    var readQuery = anchorQuery
    readQuery[kSecReturnData as String] = true
    readQuery[kSecMatchLimit as String] = kSecMatchLimitOne
    var anchorResult: CFTypeRef?
    let readStatus = SecItemCopyMatching(readQuery as CFDictionary, &anchorResult)
    guard readStatus == errSecSuccess || readStatus == errSecItemNotFound else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(readStatus))
    }
    let markerData = try? Data(contentsOf: marker)
    let anchorData = anchorResult as? Data
    // Quick Start/file transfer must also lose the identity, even if a nonbackup marker was copied.
    let isNewInstall = markerData == nil || anchorData == nil || markerData != anchorData
    let documents = try files.url(for: .documentDirectory, in: .userDomainMask,
                                  appropriateFor: nil, create: true)
    var mmkv = documents.appendingPathComponent("mmkv", isDirectory: true)

    if isNewInstall {
      // Keychain can survive uninstall. Delete only Nitom's session services, never unrelated credentials.
      for service in ["app.nitom.mobile.session", "app.nitom.mobile.pendingSignOut", "app.nitom.mobile.feedWarm"] {
        let query: [String: Any] = [
          kSecClass as String: kSecClassGenericPassword,
          kSecAttrService as String: service,
          kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
          throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
      }
      if files.fileExists(atPath: mmkv.path) { try files.removeItem(at: mmkv) }
      // Listening recovery is also installation-bound if a transfer copied cache files unexpectedly.
      let caches = try files.url(for: .cachesDirectory, in: .userDomainMask,
                                 appropriateFor: nil, create: true)
      let playbackRecovery = caches.appendingPathComponent("NitomPlayback", isDirectory: true)
      if files.fileExists(atPath: playbackRecovery.path) { try files.removeItem(at: playbackRecovery) }
      let transientMedia = caches.appendingPathComponent("NitomMediaCache", isDirectory: true)
      if files.fileExists(atPath: transientMedia.path) { try files.removeItem(at: transientMedia) }
      // Native upload originals and identity photos must not survive an installation transfer.
      let stagedUploads = support.appendingPathComponent("NitomUploadFiles", isDirectory: true)
      if files.fileExists(atPath: stagedUploads.path) { try files.removeItem(at: stagedUploads) }
    }
    // MMKV's iOS implementation opens Documents/mmkv. Exclude the directory before JS can create files.
    try files.createDirectory(at: mmkv, withIntermediateDirectories: true)
    try mmkv.setResourceValues(excluded)
    if isNewInstall {
      let identity = Data(UUID().uuidString.utf8)
      let deleteStatus = SecItemDelete(anchorQuery as CFDictionary)
      guard deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound else {
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(deleteStatus))
      }
      var writeQuery = anchorQuery
      writeQuery[kSecValueData as String] = identity
      writeQuery[kSecAttrAccount as String] = "installation"
      writeQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      let writeStatus = SecItemAdd(writeQuery as CFDictionary, nil)
      guard writeStatus == errSecSuccess else {
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(writeStatus))
      }
      try identity.write(to: marker, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
    return isNewInstall
  }
}
