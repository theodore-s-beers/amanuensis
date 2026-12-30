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

extension Provider {
  fileprivate var dataUseURL: URL {
    switch self {
    case .openAI: return URL(string: "https://platform.openai.com/docs/guides/your-data")!
    case .gemini: return URL(string: "https://ai.google.dev/gemini-api/terms")!
    case .openRouter: return URL(string: "https://openrouter.ai/docs/guides/privacy/data-collection")!
    case .openCode: return URL(string: "https://opencode.ai/docs/console/models/#privacy")!
    }
  }
}

struct SettingsView: View {
  private static let privacyPolicyURL = URL(
    string: "https://github.com/theodore-s-beers/amanuensis/blob/main/PRIVACY.md")!

  @Environment(\.dismiss) private var dismiss
  @State private var provider: Provider
  @State private var model = ""
  @State private var key = ""
  @State private var loadedKey = ""
  @State private var error = ""
  @State private var allowSharing = false
  @State private var loadedAllowSharing = false

  private let notice: String?
  private let cancelRequest: () -> Void

  init(provider: Provider, notice: String? = nil, cancelRequest: @escaping () -> Void) {
    _provider = State(initialValue: provider)
    self.notice = notice
    self.cancelRequest = cancelRequest
  }

  var body: some View {
    NavigationStack {
      Form {
        if let notice, !allowSharing {
          Section {
            Label(notice, systemImage: "info.circle")
              .font(.subheadline)
              .foregroundStyle(Theme.primaryText)
          }
          .listRowBackground(Theme.surface)
        }
        Section {
          Picker("Provider", selection: $provider) {
            ForEach(Provider.allCases, id: \.self) { Text($0.rawValue).tag($0) }
          }
        }
        .listRowBackground(Theme.surface)
        Section {
          TextField("Model ID", text: $model)
            .foregroundStyle(Theme.primaryText)
          NavigationLink {
            ModelPickerView(
              provider: provider,
              apiKey: key.trimmingCharacters(in: .whitespacesAndNewlines),
              selectedModel: $model)
          } label: {
            Label("Browse models", systemImage: "list.bullet")
              .foregroundStyle(Theme.accent)
          }
          SecureField("API key", text: $key)
            .foregroundStyle(Theme.primaryText)
        } footer: {
          Text(
            "Use a model that supports Chat Completions with tool calling. Browsing models sends your API key if entered, without sharing document or conversation content."
          )
          .foregroundStyle(Theme.secondaryText)
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .listRowBackground(Theme.surface)
        Section {
          Toggle("Allow document sharing with \(provider.rawValue)", isOn: $allowSharing)
            .foregroundStyle(Theme.primaryText)
            .tint(Theme.accent)
        } footer: {
          VStack(alignment: .leading, spacing: 6) {
            Text(
              "When you send a message, \(provider.rawValue) receives your message and recent conversation to generate replies and suggest edits. Requests can include the current document's title, full text, selection, and any personal information they contain. The assistant can also request earlier revisions and content from other active documents outside Trash."
            )
            if provider == .gemini {
              Text(
                "If you use an unpaid Gemini API tier, Google may use submitted content to improve its products. Avoid sending personal, confidential, or sensitive information on unpaid tiers."
              )
            }
            if provider == .openRouter || provider == .openCode {
              Text(
                "\(provider.rawValue) may forward this data to upstream providers that run the selected model."
              )
            }
            Text(
              "Turn this off and tap Save to stop future sharing. You can always use Amanuensis offline."
            )
            Link("How \(provider.rawValue) handles data", destination: provider.dataUseURL)
              .foregroundStyle(Theme.accent)
          }
          .foregroundStyle(Theme.secondaryText)
        }
        .listRowBackground(Theme.surface)
        Section {
          Link(destination: Self.privacyPolicyURL) {
            Label("Privacy policy", systemImage: "hand.raised")
              .foregroundStyle(Theme.accent)
          }
        }
        .listRowBackground(Theme.surface)
      }
      .scrollContentBackground(.hidden)
      .background(Theme.background.ignoresSafeArea())
      .solarizedNavigationBar(title: "Assistant settings")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
            .tint(Theme.navBarTint)
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            error = ""
            // A Keychain failure must not prevent withdrawal of an existing grant.
            if !allowSharing, AssistantConsent.allows(provider) {
              AssistantConsent.set(nil, onRevoke: cancelRequest)
              loadedAllowSharing = false
            }
            if AssistantConsent.saveDecision(
              for: provider,
              requestedAllowSharing: allowSharing,
              loadedAllowSharing: loadedAllowSharing) == .revokedElsewhere
            {
              allowSharing = false
              loadedAllowSharing = false
              error =
                "Document sharing with \(provider.rawValue) was turned off elsewhere. Review the sharing setting and tap Save again."
              return
            }
            do {
              let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
              let trimmedLoadedKey = loadedKey.trimmingCharacters(in: .whitespacesAndNewlines)
              if trimmedKey != trimmedLoadedKey {
                try Credentials.write(trimmedKey, for: provider)
                loadedKey = trimmedKey
              }
              let defaults = UserDefaults.standard
              defaults.set(
                model.trimmingCharacters(in: .whitespacesAndNewlines),
                forKey: "model." + provider.rawValue)
              AssistantConsent.set(allowSharing ? provider : nil, onRevoke: cancelRequest)
              defaults.set(provider.rawValue, forKey: "provider")
              dismiss()
            } catch { self.error = error.localizedDescription }
          }
          .tint(Theme.navBarTint)
        }
      }
    }
    .onChange(of: provider, initial: true) { _, provider in
      let currentSharing = AssistantConsent.allows(provider)
      allowSharing = currentSharing
      loadedAllowSharing = currentSharing
      key = ""
      loadedKey = ""
      error = ""
      model = UserDefaults.standard.string(forKey: "model." + provider.rawValue) ?? ""
      do {
        key = try Credentials.read(provider)
        loadedKey = key
      } catch {
        self.error = error.localizedDescription
      }
    }
    .alert(
      "Assistant settings",
      isPresented: Binding(
        get: { !error.isEmpty },
        set: { if !$0 { error = "" } })
    ) {
      Button("OK", role: .cancel) {}
    } message: {
      Text(error)
    }
    .solarizedSheet()
  }
}

private struct ModelPickerView: View {
  @Environment(\.dismiss) private var dismiss
  let provider: Provider
  let apiKey: String
  @Binding var selectedModel: String

  @State private var models: [AssistantClient.ModelInfo] = []
  @State private var loading = false
  @State private var loadError: String?
  @State private var query = ""
  @State private var reloadToken = UUID()

  private var filteredModels: [AssistantClient.ModelInfo] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return models }
    return models.filter { item in
      item.id.localizedCaseInsensitiveContains(trimmed)
        || (item.displayName?.localizedCaseInsensitiveContains(trimmed) ?? false)
    }
  }

  private var currentSelection: String {
    selectedModel.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  var body: some View {
    Group {
      if provider.requiresKeyForModelList && apiKey.isEmpty {
        ContentUnavailableView(
          "API key required",
          systemImage: "key",
          description: Text(
            "Enter your \(provider.rawValue) API key in Assistant settings to browse available models."
          ))
      } else if loading && models.isEmpty {
        ProgressView("Loading models…")
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if let loadError, models.isEmpty {
        ContentUnavailableView {
          Label("Could not load models", systemImage: "exclamationmark.triangle")
        } description: {
          Text(loadError)
        } actions: {
          Button("Try again") { reloadToken = UUID() }
            .buttonStyle(.borderedProminent)
        }
      } else if filteredModels.isEmpty {
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          ContentUnavailableView(
            "No models found",
            systemImage: "tray",
            description: Text("No compatible chat models were returned by \(provider.rawValue)."))
        } else {
          ContentUnavailableView.search(text: query)
        }
      } else {
        VStack(spacing: 0) {
          if let loadError {
            HStack(spacing: 8) {
              Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(Theme.orange)
              Text(loadError)
                .font(.caption)
                .foregroundStyle(Theme.orange)
                .lineLimit(2)
              Spacer(minLength: 4)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Theme.surface)
            .overlay(alignment: .bottom) {
              Rectangle().fill(Theme.border).frame(height: 1)
            }
          }
          List(filteredModels) { item in
            Button {
              selectedModel = item.id
              dismiss()
            } label: {
              HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                  Text(item.id)
                    .font(.body)
                    .foregroundStyle(Theme.primaryText)
                  if let displayName = item.displayName {
                    Text(displayName)
                      .font(.caption)
                      .foregroundStyle(Theme.secondaryText)
                  }
                }
                Spacer(minLength: 4)
                if item.id == currentSelection {
                  Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                }
              }
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(Theme.background)
            .listRowSeparatorTint(Theme.border)
          }
          .listStyle(.plain)
          .scrollContentBackground(.hidden)
          .background(Theme.background)
        }
      }
    }
    .background(Theme.background.ignoresSafeArea())
    .solarizedNavigationBar(title: "\(provider.rawValue) models")
    .searchable(
      text: $query,
      placement: .navigationBarDrawer(displayMode: .always),
      prompt: "Filter models"
    )
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button {
          reloadToken = UUID()
        } label: {
          if loading {
            ProgressView()
              .controlSize(.small)
              .tint(Theme.navBarTint)
          } else {
            Image(systemName: "arrow.clockwise")
              .accessibilityLabel("Refresh models")
          }
        }
        .tint(Theme.navBarTint)
        .disabled(loading || (provider.requiresKeyForModelList && apiKey.isEmpty))
      }
    }
    .task(id: reloadToken) {
      guard !(provider.requiresKeyForModelList && apiKey.isEmpty) else { return }
      loading = true
      loadError = nil
      defer { loading = false }
      do {
        let fetched = try await AssistantClient.listModels(for: provider, key: apiKey)
        guard !Task.isCancelled else { return }
        models = fetched
      } catch is CancellationError {
        return
      } catch {
        guard !Task.isCancelled else { return }
        loadError = error.localizedDescription
      }
    }
  }
}
