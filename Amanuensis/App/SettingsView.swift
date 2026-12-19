import Security
import SwiftUI

enum Credentials {
  static func query(_ provider: Provider) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "Amanuensis.Assistant",
      kSecAttrAccount as String: provider.rawValue,
    ]
  }

  static func read(_ provider: Provider) throws -> String {
    var query = Self.query(provider)
    query[kSecReturnData as String] = true
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return "" }
    guard status == errSecSuccess, let data = result as? Data,
      let key = String(data: data, encoding: .utf8)
    else {
      throw AssistantClient.Failure(message: "Could not read the API key (\(status)).")
    }
    return key
  }

  static func write(_ key: String, for provider: Provider) throws {
    let query = Self.query(provider)
    var status: OSStatus
    if key.isEmpty {
      status = SecItemDelete(query as CFDictionary)
      if status == errSecItemNotFound { return }
    } else {
      let values = [kSecValueData as String: Data(key.utf8)]
      status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
      if status == errSecItemNotFound {
        var item = query.merging(values) { _, new in new }
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        status = SecItemAdd(item as CFDictionary, nil)
      }
    }
    guard status == errSecSuccess else {
      throw AssistantClient.Failure(message: "Could not save the API key (\(status)).")
    }
  }
}

struct SettingsView: View {
  @Environment(\.dismiss) private var dismiss
  @State private var provider: Provider
  @State private var model = ""
  @State private var key = ""
  @State private var error = ""

  init(provider: Provider) { _provider = State(initialValue: provider) }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          Picker("Provider", selection: $provider) {
            ForEach(Provider.allCases, id: \.self) { Text($0.rawValue).tag($0) }
          }
        }
        .listRowBackground(Theme.surface)
        Section {
          TextField("Model ID", text: $model)
            .foregroundStyle(Theme.primaryText)
          SecureField("API key", text: $key)
            .foregroundStyle(Theme.primaryText)
        } footer: {
          Text(
            "Use a model that supports Chat Completions with tool calling. Sending a message can share the document, selection, recent conversation, and requested revision history with this provider."
          )
          .foregroundStyle(Theme.secondaryText)
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .listRowBackground(Theme.surface)
        if !error.isEmpty {
          Text(error)
            .foregroundStyle(Theme.red)
            .listRowBackground(Theme.surface)
        }
      }
      .scrollContentBackground(.hidden)
      .background(Theme.background.ignoresSafeArea())
      .navigationTitle("Assistant settings")
      .navigationBarTitleDisplayMode(.inline)
      .solarizedNavigationBar()
      .onChange(of: provider, initial: true) { _, provider in
        key = ""
        error = ""
        model = UserDefaults.standard.string(forKey: "model." + provider.rawValue) ?? ""
        do { key = try Credentials.read(provider) } catch {
          self.error = error.localizedDescription
        }
      }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            do {
              try Credentials.write(
                key.trimmingCharacters(in: .whitespacesAndNewlines), for: provider)
              let defaults = UserDefaults.standard
              defaults.set(
                model.trimmingCharacters(in: .whitespacesAndNewlines),
                forKey: "model." + provider.rawValue)
              defaults.set(provider.rawValue, forKey: "provider")
              dismiss()
            } catch { self.error = error.localizedDescription }
          }
        }
      }
    }
    .solarizedSheet()
  }
}
