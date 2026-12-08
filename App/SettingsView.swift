import AppKit
import MountainCore
import SwiftUI

struct SettingsView: View {
  private enum ConnectionType: String {
    case r2
    case smb
    case nfs

    var shareProtocol: NetworkShareAddress.ShareProtocol? {
      switch self {
      case .r2: nil
      case .smb: .smb
      case .nfs: .nfs
      }
    }
  }

  @ObservedObject var model: UploadViewModel
  @ObservedObject private var finder = FileProviderDomains.shared
  @AppStorage("connectionSettings.protocol") private var savedType: ConnectionType = .r2
  @AppStorage("networkShare.lastAddress") private var legacyNetworkAddress = ""
  @AppStorage("networkShare.smbAddress") private var savedSMBAddress = ""
  @AppStorage("networkShare.nfsAddress") private var savedNFSAddress = ""
  @AppStorage("networkShare.smbGuest") private var savedSMBGuest = false
  @State private var connectionType: ConnectionType = .r2
  @State private var draft = SavedR2Settings.load()
  @State private var secret = ""
  @State private var smbAddress = ""
  @State private var nfsAddress = ""
  @State private var useGuest = false
  @State private var message: Feedback?
  @State private var saving = false
  @State private var confirmDelete = false

  private struct Feedback: Equatable {
    let text: String
    let succeeded: Bool
  }

  var body: some View {
    Form {
      destinationSettings
      if connectionType == .r2 {
        r2Credentials
        notificationSettings
        r2FinderSettings
        if model.hasSavedSecret {
          Section {
            Button("保存済みのシークレットを削除…", role: .destructive) { confirmDelete = true }
              .disabled(model.hasPendingJobs)
          }
        }
      }
    }
    .formStyle(.grouped)
    .safeAreaInset(edge: .bottom, spacing: 0) { footer }
    .frame(width: 520, height: 760)
    .onAppear(perform: loadSettings)
    .task(id: connectionType) {
      if connectionType == .r2 { await finder.refresh() }
    }
    .onDisappear { secret = "" }
    .onChange(of: connectionType) { message = nil }
    .onChange(of: smbAddress) { message = nil }
    .onChange(of: nfsAddress) { message = nil }
    .onChange(of: useGuest) { message = nil }
    // A test result only describes the values it was run with.
    .onChange(of: draft) { model.clearConnectionResult() }
    .onChange(of: secret) { model.clearConnectionResult() }
    .confirmationDialog("保存済みのシークレットを削除しますか？", isPresented: $confirmDelete) {
      Button("削除", role: .destructive) {
        Task {
          do {
            try await model.deleteSavedSecret()
            secret = ""
          } catch {
            message = Feedback(text: UploadViewModel.userMessage(for: error), succeeded: false)
          }
        }
      }
    } message: {
      Text("次のアップロードには、シークレットの再入力が必要になります。")
    }
  }

  private var destinationSettings: some View {
    Section {
      Picker("接続方式", selection: $connectionType) {
        Text("R2").tag(ConnectionType.r2)
        Text("SMB").tag(ConnectionType.smb)
        Text("NFS 4.1").tag(ConnectionType.nfs)
      }
      .pickerStyle(.segmented)
      .disabled(saving || model.isTestingConnection)

      if connectionType == .r2 {
        TextField("アカウント ID", text: $draft.accountID, prompt: Text("32文字の英数字"))
          .disabled(model.hasPendingJobs)
        TextField("バケット", text: $draft.bucket, prompt: Text("例：drive"))
          .disabled(model.hasPendingJobs)
        Picker("管轄", selection: $draft.jurisdiction) {
          Text("標準").tag(R2Configuration.Jurisdiction.standard)
          Text("EU").tag(R2Configuration.Jurisdiction.eu)
        }
        .disabled(model.hasPendingJobs)
      } else {
        TextField(
          "サーバーアドレス", text: networkAddress,
          prompt: Text(connectionType == .smb ? "nas.local/share" : "nas.local/export")
        )
        .disabled(saving)
        if connectionType == .smb {
          Toggle("ゲストで接続", isOn: $useGuest)
            .disabled(saving)
        }
      }
    } header: {
      Text("接続先")
    } footer: {
      switch connectionType {
      case .r2:
        if model.hasPendingJobs {
          Text("未完了の転送があるため、接続先は変更できません。")
            .foregroundStyle(.secondary)
        }
      case .smb:
        Text("認証が必要な場合は macOS の画面で入力します。")
      case .nfs:
        Text("サーバーに続けて共有の公開パスを入力してください。")
      }
    }
  }

  private var r2Credentials: some View {
    Section {
      TextField("アクセスキー ID", text: $draft.accessKeyID, prompt: Text("32文字の英数字"))
        .disabled(model.hasRunningTransfers)
      SecureField(
        "シークレット", text: $secret,
        prompt: Text(usesSavedSecret ? "保存済み（変更するときだけ入力）" : "シークレットアクセスキー")
      )
      .disabled(model.hasRunningTransfers)
      LabeledContent("接続テスト") {
        HStack(spacing: 10) {
          if let status = connectionStatus {
            Label(
              status.text,
              systemImage: status.succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill"
            )
            .foregroundStyle(status.succeeded ? .green : .red)
            .lineLimit(2)
          }
          Button {
            message = nil
            Task { await model.testConnection(settings: normalizedDraft, secret: secret) }
          } label: {
            if model.isTestingConnection {
              ProgressView().controlSize(.small)
            } else {
              Text("テスト")
            }
          }
          .disabled(model.isTestingConnection || saving)
        }
      }
    } header: {
      Text("認証情報")
    } footer: {
      Text(
        "Cloudflare の R2 API トークン作成時に表示される「アクセスキー ID」と「シークレットアクセスキー」です。シークレットは Keychain に保存します。"
      )
      .foregroundStyle(.secondary)
    }
  }

  private var notificationSettings: some View {
    Section("通知") {
      LabeledContent("完了と失敗を通知") {
        Button("許可する…") {
          Task {
            let allowed = await model.enableNotifications()
            message =
              allowed
              ? Feedback(text: "通知を有効にしました。", succeeded: true)
              : Feedback(text: "通知はシステム設定の「通知」から変更できます。", succeeded: false)
          }
        }
      }
    }
  }

  private var r2FinderSettings: some View {
    Section {
      Toggle("Finder に表示", isOn: finderEnabled)
        .disabled(finder.status == .enabling)
      LabeledContent("状態") { finderStatus }
      if finder.status.isAvailableInFinder {
        Button("Finder で開く", systemImage: "finder") {
          Task {
            do { try await finder.openInFinder() } catch {
              message = Feedback(text: UploadViewModel.userMessage(for: error), succeeded: false)
            }
          }
        }
      }
    } header: {
      Text("Finder")
    } footer: {
      Text("バケットを Finder のサイドバーの「場所」に表示し、Finder から開く、保存する、名前を変える、削除するといった操作ができます。")
        .foregroundStyle(.secondary)
    }
  }

  private var footer: some View {
    HStack(spacing: 12) {
      if let message {
        Label(
          message.text,
          systemImage: message.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
        )
        .foregroundStyle(message.succeeded ? .green : .orange)
        .lineLimit(2)
      } else if connectionType == .r2 && model.hasRunningTransfers {
        Text("転送を一時停止すると設定を変更できます。")
          .foregroundStyle(.secondary)
      }
      Spacer()
      Button {
        save()
      } label: {
        if saving {
          ProgressView().controlSize(.small)
        } else {
          Text(connectionType == .r2 ? "保存" : "保存して接続")
        }
      }
      .buttonStyle(.glassProminent)
      .controlSize(.large)
      .keyboardShortcut(.defaultAction)
      .disabled(!canSave)
    }
    .font(.callout)
    .padding(.horizontal, 20)
    .padding(.bottom, 18)
    .padding(.top, 4)
  }

  private var canSave: Bool {
    guard !saving else { return false }
    if connectionType == .r2 { return !model.hasRunningTransfers && !model.isTestingConnection }
    return !networkAddress.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private var networkAddress: Binding<String> {
    connectionType == .smb ? $smbAddress : $nfsAddress
  }

  private var finderEnabled: Binding<Bool> {
    Binding(
      get: { finder.isEnabled },
      set: { enabled in Task { await finder.setEnabled(enabled) } }
    )
  }

  @ViewBuilder private var finderStatus: some View {
    switch finder.status {
    case .off:
      Text(finder.isEnabled ? "接続設定を保存すると表示します" : "表示していません")
        .foregroundStyle(.secondary)
    case .enabling:
      HStack(spacing: 6) {
        ProgressView().controlSize(.small)
        Text("準備中…").foregroundStyle(.secondary)
      }
    case .on(userEnabled: true):
      Label("Finder の「場所」に表示されています", systemImage: "checkmark.circle.fill")
        .foregroundStyle(.green)
    case .on(userEnabled: false):
      Label("システム設定で R2 Mountain の拡張機能をオンにしてください", systemImage: "exclamationmark.triangle.fill")
        .foregroundStyle(.orange)
        .lineLimit(2)
    case .failed(let text):
      Label(text, systemImage: "xmark.octagon.fill")
        .foregroundStyle(.red)
        .lineLimit(3)
    }
  }

  private var usesSavedSecret: Bool {
    model.hasSavedSecret && draft.accountID == model.settings.accountID
      && draft.accessKeyID == model.settings.accessKeyID
  }

  private var connectionStatus: Feedback? {
    guard let text = model.connectionMessage, !model.isTestingConnection else { return nil }
    return Feedback(text: text, succeeded: model.connectionSucceeded)
  }

  private var normalizedDraft: SavedR2Settings {
    var result = draft
    result.accountID = result.accountID.trimmingCharacters(in: .whitespacesAndNewlines)
    result.accessKeyID = result.accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
    result.bucket = result.bucket.trimmingCharacters(in: .whitespacesAndNewlines)
    return result
  }

  private func loadSettings() {
    guard !saving else { return }
    connectionType = savedType
    draft = model.settings
    secret = ""
    let legacy = try? NetworkShareAddress(legacyNetworkAddress)
    smbAddress =
      savedSMBAddress.isEmpty && legacy?.shareProtocol == .smb
      ? legacyNetworkAddress : savedSMBAddress
    nfsAddress =
      savedNFSAddress.isEmpty && legacy?.shareProtocol == .nfs
      ? legacyNetworkAddress : savedNFSAddress
    useGuest = savedSMBGuest
  }

  private func save() {
    guard canSave else { return }
    saving = true
    message = nil
    Task {
      defer { saving = false }
      do {
        if let shareProtocol = connectionType.shareProtocol {
          try await saveNetworkShare(using: shareProtocol)
        } else {
          try await model.saveSettings(normalizedDraft, secret: secret)
          secret = ""
          draft = model.settings
          savedType = .r2
          message = Feedback(text: "保存しました。", succeeded: true)
        }
      } catch is CancellationError {
        // macOS authentication or share selection was dismissed.
      } catch {
        message = Feedback(text: UploadViewModel.userMessage(for: error), succeeded: false)
      }
    }
  }

  private func saveNetworkShare(using shareProtocol: NetworkShareAddress.ShareProtocol) async throws
  {
    let share = try NetworkShareAddress(networkAddress.wrappedValue, using: shareProtocol)
    let asGuest = shareProtocol == .smb && useGuest
    let mountPoint = try await NetworkShareMount.mount(share, asGuest: asGuest)
    let address = share.address.absoluteString
    if shareProtocol == .smb {
      savedSMBAddress = address
      savedSMBGuest = asGuest
      savedType = .smb
    } else {
      savedNFSAddress = address
      savedType = .nfs
    }
    let opened = NSWorkspace.shared.open(mountPoint)
    message = Feedback(
      text: opened ? "共有を Finder で開きました。" : "共有に接続しました。Finder の「場所」から開いてください。",
      succeeded: true)
  }
}
