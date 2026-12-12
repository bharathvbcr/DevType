import Foundation

/// Canonical interpretation of a configured loopback correction endpoint.
///
/// The TCP port says nothing about the HTTP contract: Ollama exposes both its native API and an
/// OpenAI-compatible API on the same default port. Routing therefore follows the terminal API path
/// while retaining any deployment prefix and query supplied by the user.
struct LocalCorrectionEndpointRoute: Equatable, Sendable {
    typealias API = LocalLLMEndpointRoute.API
    typealias RouteError = LocalLLMEndpointRoute.RouteError

    let api: API
    let correctionURL: URL
    let readinessURL: URL

    static func resolve(_ endpoint: URL) throws -> LocalCorrectionEndpointRoute {
        let route = try LocalLLMEndpointRoute.resolve(endpoint)
        return LocalCorrectionEndpointRoute(
            api: route.api,
            correctionURL: route.endpointURL,
            readinessURL: route.readinessURL
        )
    }

    var isOllamaNative: Bool {
        switch api {
        case .ollamaChat, .ollamaGenerate: return true
        case .openAIChatCompletions: return false
        }
    }
}
