import AppKit
import MountainCore
import SwiftUI

struct NetworkShareView: View {
  @AppStorage("networkShare.lastAddress") private var lastAddress = ""
  @State private var address = ""
  @State private var useGuest = false
  @State private var isConnecting = false
  @State private var message: String?
  @State private var didOpen = false

  var body: some View {
    Form {
      Section {
        TextField("サーバーアドレス", text: $address, prompt: Text("smb://nas.local/share"))
          .disabled(isConnecting)
        if address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("smb://")
        {
          Toggle("ゲストで接続", isOn: $useGuest)
            .disabled(isConnecting)
        }
      } footer: {
        Text("SMB（Samba）には smb://、NFS 4.1 には nfs://nas.local/export の形式を使います。")
      }

      if let message {
        Section {
          Label(message, systemImage: didOpen ? "checkmark.circle" : "exclamationmark.circle")
            .foregroundStyle(didOpen ? Color.secondary : Color.orange)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    .formStyle(.grouped)
    .safeAreaInset(edge: .bottom, spacing: 0) {
      HStack {
        Spacer()
        if isConnecting { ProgressView().controlSize(.small) }
        Button("接続して Finder で開く", action: connect)
          .buttonStyle(.glassProminent)
          .keyboardShortcut(.defaultAction)
          .disabled(isConnecting || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
      .padding(.horizontal, 20)
      .padding(.bottom, 16)
    }
    .frame(width: 520, height: 265)
    .onAppear { if address.isEmpty { address = lastAddress } }
    .onChange(of: address) { message = nil }
  }

  private func connect() {
    guard !isConnecting else { return }
    isConnecting = true
    message = nil
    didOpen = false
    Task {
      defer { isConnecting = false }
      do {
        let share = try NetworkShareAddress(address)
        let mountPoint = try await NetworkShareMount.mount(share, asGuest: useGuest)
        lastAddress = share.address.absoluteString
        didOpen = NSWorkspace.shared.open(mountPoint)
        message = didOpen ? "共有を Finder で開きました。" : "共有に接続しました。Finder の「場所」から開いてください。"
      } catch is CancellationError {
        // The user dismissed macOS authentication or share selection.
      } catch {
        message = error.localizedDescription
      }
    }
  }
}
