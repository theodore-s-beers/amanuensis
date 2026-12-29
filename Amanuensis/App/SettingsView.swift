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
            "Use a model that supports Chat Completions with tool calling. Sending a message can share the current document, selection, recent conversation, requested revision history, and other active (non-trashed) documents with this provider."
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
      .solarizedNavigationBar(title: "Assistant settings")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
            .tint(Theme.navBarTint)
        }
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
          .tint(Theme.navBarTint)
        }
      }
    }
    .onChange(of: provider, initial: true) { _, provider in
      key = ""
      error = ""
      model = UserDefaults.standard.string(forKey: "model." + provider.rawValue) ?? ""
      do { key = try Credentials.read(provider) } catch {
        self.error = error.localizedDescription
      }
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
