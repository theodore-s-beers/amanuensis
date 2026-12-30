import Foundation
import Testing

@testable import AmanuensisCore

struct AssistantConsentTests {
  @Test func sharingRequiresExplicitGrantForActiveProvider() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    #expect(!AssistantConsent.allows(.openAI, in: defaults))
    defaults.set("OpenAI", forKey: "provider")
    defaults.set("existing-model", forKey: "model.OpenAI")
    #expect(!AssistantConsent.allows(.openAI, in: defaults))

    AssistantConsent.set(.openAI, in: defaults)
    let reopened = try #require(UserDefaults(suiteName: suite))
    #expect(AssistantConsent.allows(.openAI, in: reopened))
    #expect(!AssistantConsent.allows(.gemini, in: reopened))

    var revocations = 0
    AssistantConsent.set(.openAI, in: defaults) { revocations += 1 }
    #expect(revocations == 0)

    AssistantConsent.set(.gemini, in: defaults) { revocations += 1 }
    #expect(revocations == 1)
    #expect(!AssistantConsent.allows(.openAI, in: defaults))
    #expect(AssistantConsent.allows(.gemini, in: defaults))

    AssistantConsent.set(nil, in: defaults) { revocations += 1 }
    #expect(revocations == 2)
    #expect(!AssistantConsent.allows(.gemini, in: defaults))
    #expect(defaults.string(forKey: "model.OpenAI") == "existing-model")

    // Clearing when already unset should not fire onRevoke.
    AssistantConsent.set(nil, in: defaults) { revocations += 1 }
    #expect(revocations == 2)
  }

  @Test func staleSettingsWindowCannotSilentlyRestoreRevokedConsent() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    // Window B loads while OpenAI sharing is enabled; Window A revokes it.
    AssistantConsent.set(.openAI, in: defaults)
    let loadedInWindowB = AssistantConsent.allows(.openAI, in: defaults)
    #expect(loadedInWindowB)
    AssistantConsent.set(nil, in: defaults)

    // Saving from stale Window B with toggle still on must ask to review instead of re-granting.
    #expect(
      AssistantConsent.saveDecision(
        for: .openAI,
        requestedAllowSharing: true,
        loadedAllowSharing: loadedInWindowB,
        in: defaults) == .revokedElsewhere)

    // Once refreshed to false, both keeping sharing off and deliberately re-enabling succeed.
    #expect(
      AssistantConsent.saveDecision(
        for: .openAI,
        requestedAllowSharing: false,
        loadedAllowSharing: false,
        in: defaults) == .apply)
    #expect(
      AssistantConsent.saveDecision(
        for: .openAI,
        requestedAllowSharing: true,
        loadedAllowSharing: false,
        in: defaults) == .apply)

    // Switching the active grant to Gemini in Window A also blocks stale OpenAI re-grant.
    AssistantConsent.set(.gemini, in: defaults)
    #expect(
      AssistantConsent.saveDecision(
        for: .openAI,
        requestedAllowSharing: true,
        loadedAllowSharing: true,
        in: defaults) == .revokedElsewhere)

    // Opting out is never blocked even if another window already revoked consent.
    #expect(
      AssistantConsent.saveDecision(
        for: .openAI,
        requestedAllowSharing: false,
        loadedAllowSharing: true,
        in: defaults) == .apply)
  }

  @Test func mismatchedProviderBlocksTransport() async {
    let client = AssistantClient(
      provider: .gemini,
      model: "test",
      key: "test",
      hasConsent: { $0 == .openAI },
      transport: { _ in
        Issue.record("Sent a document to an unapproved provider")
        throw URLError(.badURL)
      })
    await #expect(throws: AssistantClient.Failure.self) {
      var book = Notebook()
      book.messages.append(Message(fromWriter: true, text: "Private question"))
      _ = try await client.reply(in: book, selection: nil)
    }
  }

  // One round forces finalization. Two rounds allow a normal tool follow-up.
  @Test(arguments: [1, 2])
  func revokingDuringToolUseBlocksNextPost(rounds: Int) async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    AssistantConsent.set(.openAI, in: defaults)

    let client = AssistantClient(
      provider: .openAI,
      model: "test",
      key: "test",
      maxToolRounds: rounds,
      hasConsent: { AssistantConsent.allows($0, in: UserDefaults(suiteName: suite)!) },
      transport: { request in
        let store = UserDefaults(suiteName: suite)!
        #expect(AssistantConsent.allows(.openAI, in: store))
        #expect(request.url == Provider.openAI.endpoint)
        AssistantConsent.set(nil, in: store)
        let body = """
          {"choices":[{"message":{"role":"assistant","tool_calls":[
            {"id":"c1","type":"function","function":{"name":"get_document","arguments":"{}"}}
          ]}}]}
          """
        let response = HTTPURLResponse(
          url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
      })
    do {
      _ = try await client.reply(in: Notebook(), selection: nil)
      Issue.record("Expected consent failure after revocation")
    } catch let failure as AssistantClient.Failure {
      #expect(failure.message.contains("Assistant settings"))
    }
    #expect(!AssistantConsent.allows(.openAI, in: defaults))
  }
}
