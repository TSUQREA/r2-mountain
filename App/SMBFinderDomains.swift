import AppKit
import FileProvider
import MountainCore
import os

/// Manages the SMB share independently of the existing R2 domain.
@MainActor
final class SMBFinderDomains: ObservableObject {
  static let shared = SMBFinderDomains()

  @Published private(set) var configuration: SMBConfiguration?
  @Published private(set) var isEnabled: Bool
  @Published private(set) var status: FinderStatus = .off

  private static let configurationKey = "smb.finder.configuration"
  private static let enabledKey = "smb.finder.enabled"
  private let log = Logger(subsystem: "run.kan.s3mountain", category: "smb-finder")
  private var isSaving = false
  private var polling: Task<Void, Never>?

  private init() {
    let defaults = UserDefaults.standard
    let stored = defaults.data(forKey: Self.configurationKey).flatMap {
      try? JSONDecoder().decode(SMBConfiguration.self, from: $0)
    }
    configuration = stored
    isEnabled = stored != nil && defaults.bool(forKey: Self.enabledKey)
    Task { await refresh() }
  }

  func save(_ candidate: SMBConfiguration, password: String, showInFinder: Bool) async throws {
    guard !isSaving else { throw FinderError.busy }
    isSaving = true
    do {
      try await apply(candidate, password: password, showInFinder: showInFinder)
    } catch {
      isSaving = false
      await refresh()
      throw error
    }
    isSaving = false
    await refresh()
    signalChanges(credentialsChanged: true)
  }

  func refresh() async {
    guard !isSaving else { return }
    guard isEnabled, let configuration else {
      status = .off
      updatePolling()
      return
    }
    let refreshed: FinderStatus
    do {
      let domains = try await NSFileProviderManager.domains()
      refreshed = FinderStatus(
        enabled: true, bucket: configuration.domainID,
        registered: domains.map {
          FinderDomainState(id: $0.identifier.rawValue, userEnabled: $0.userEnabled)
        })
    } catch {
      refreshed = .failed("Finder に表示できません。\(error.localizedDescription)")
    }
    guard !isSaving, isEnabled, self.configuration == configuration else { return }
    status = refreshed
    updatePolling()
  }

  func openInFinder() async throws {
    if status == .on(userEnabled: false) { throw FinderError.providerDisabled }
    if case .failed(let message) = status { throw FinderError.registrationFailed(message) }
    guard status.isAvailableInFinder, let configuration,
      let manager = NSFileProviderManager(for: Self.domain(for: configuration))
    else { throw FinderError.unavailable }
    let url = try await manager.getUserVisibleURL(for: .rootContainer)
    guard NSWorkspace.shared.open(url) else { throw FinderError.unavailable }
  }

  private func apply(
    _ candidate: SMBConfiguration, password: String, showInFinder: Bool
  ) async throws {
    let id = candidate.domainID
    let previousID = configuration?.domainID
    let oldConfiguration = SharedSMBConfiguration.load(domainID: id)
    let oldPassword = candidate.guest ? nil : try Self.storedPassword(for: id)
    let resolved = candidate.guest ? "" : (password.isEmpty ? oldPassword ?? "" : password)
    let encoded = try JSONEncoder().encode(candidate)
    // An unchanged share can be removed even while the NAS is offline.
    if showInFinder || previousID != id || oldPassword != (candidate.guest ? nil : resolved) {
      try await SMBMountClient(configuration: candidate, password: resolved).testConnection()
    }

    let registered = try await NSFileProviderManager.domains()
    let domainsToRemove = registered.filter { domain in
      let registeredID = domain.identifier.rawValue
      return (registeredID == previousID && registeredID != id)
        || (registeredID == id && !showInFinder)
    }
    let shouldAdd = showInFinder && !registered.contains { $0.identifier.rawValue == id }
    let newDomain = Self.domain(for: candidate)
    var addedNewDomain = false
    do {
      if !candidate.guest { try Self.storePassword(resolved, for: id) }
      // The extension can start as soon as the domain is added.
      try SharedSMBConfiguration.save(candidate)
      if shouldAdd {
        status = .enabling
        try await NSFileProviderManager.add(newDomain)
        addedNewDomain = true
      }
      for domain in domainsToRemove {
        try await removePreservingEdits(domain)
      }
    } catch {
      // Keep the new settings if the new domain could not be rolled back.
      if addedNewDomain {
        do { try await removePreservingEdits(newDomain) } catch {
          log.error("Could not roll back an SMB File Provider domain.")
          throw error
        }
      }
      restore(oldConfiguration, password: oldPassword, domainID: id, guest: candidate.guest)
      throw error
    }

    UserDefaults.standard.set(encoded, forKey: Self.configurationKey)
    UserDefaults.standard.set(showInFinder, forKey: Self.enabledKey)
    configuration = candidate
    isEnabled = showInFinder
    if let previousID, previousID != id {
      do {
        try SharedSMBConfiguration.remove(domainID: previousID)
        try SharedCredentials.deleteSMBPassword(domainID: previousID)
      } catch {
        log.error("Could not clear the previous SMB configuration.")
      }
    }
  }

  private func restore(
    _ configuration: SMBConfiguration?, password: String?, domainID: String, guest: Bool
  ) {
    do {
      if let configuration {
        try SharedSMBConfiguration.save(configuration)
      } else {
        try SharedSMBConfiguration.remove(domainID: domainID)
      }
      if !guest {
        if let password {
          try SharedCredentials.saveSMBPassword(password, domainID: domainID)
        } else {
          try SharedCredentials.deleteSMBPassword(domainID: domainID)
        }
      }
    } catch {
      log.error("Could not restore the previous SMB configuration.")
    }
  }

  private static func storedPassword(for id: String) throws -> String? {
    do {
      return try SharedCredentials.smbPassword(domainID: id)
    } catch let failure as SharedCredentials.Failure {
      throw CredentialError(status: failure.status)
    }
  }

  private static func storePassword(_ password: String, for id: String) throws {
    do {
      try SharedCredentials.saveSMBPassword(password, domainID: id)
    } catch let failure as SharedCredentials.Failure {
      throw CredentialError(status: failure.status)
    }
  }

  private func removePreservingEdits(_ domain: NSFileProviderDomain) async throws {
    let preserved = try await NSFileProviderManager.remove(domain, mode: .preserveDirtyUserData)
    guard let preserved,
      let files = try? FileManager.default.contentsOfDirectory(atPath: preserved.path),
      !files.isEmpty
    else { return }
    NSWorkspace.shared.activateFileViewerSelecting([preserved])
  }

  private func updatePolling() {
    guard status.isAvailableInFinder else {
      polling?.cancel()
      polling = nil
      return
    }
    guard polling == nil else { return }
    polling = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(90)) } catch { return }
        await self?.probe()
      }
    }
  }

  private func probe() async {
    guard !isSaving, status.isAvailableInFinder, let configuration else { return }
    let password = configuration.guest ? "" : try? Self.storedPassword(for: configuration.domainID)
    guard let password else { return }
    do {
      // A NAS can return while the Mac stays on the same LAN. NWPathMonitor won't signal that.
      try await SMBMountClient(configuration: configuration, password: password).testConnection()
      guard !Task.isCancelled, !isSaving, self.configuration == configuration else { return }
      signalChanges(credentialsChanged: false)
    } catch {
      // File Provider retains dirty files and retries after a successful probe.
    }
  }

  private func signalChanges(credentialsChanged: Bool) {
    guard status.isAvailableInFinder, let configuration,
      let manager = NSFileProviderManager(for: Self.domain(for: configuration))
    else { return }
    if credentialsChanged {
      manager.signalErrorResolved(NSFileProviderError(.notAuthenticated)) { _ in }
    }
    manager.signalErrorResolved(NSFileProviderError(.serverUnreachable)) { _ in }
    manager.signalEnumerator(for: .workingSet) { _ in }
  }

  private static func domain(for configuration: SMBConfiguration) -> NSFileProviderDomain {
    let domain = NSFileProviderDomain(
      identifier: NSFileProviderDomainIdentifier(rawValue: configuration.domainID),
      displayName: configuration.displayName)
    domain.supportsSyncingTrash = false
    #if DEBUG
      domain.testingModes = [.alwaysEnabled]
    #endif
    return domain
  }

  private enum FinderError: LocalizedError {
    case busy
    case providerDisabled
    case registrationFailed(String)
    case unavailable

    var errorDescription: String? {
      switch self {
      case .busy: "SMB の設定を保存中です。"
      case .providerDisabled: "システム設定で R2 Mountain のファイルプロバイダをオンにしてください。"
      case .registrationFailed(let message): message
      case .unavailable: "SMB 共有を Finder で開けませんでした。"
      }
    }
  }
}
