import Foundation

/// 读取预设厂商公开的模型目录。目录无需登录，请求不携带 API Key。
struct ProviderPresetModelListService {
    private struct ModelsResponse: Decodable {
        struct Model: Decodable {
            let id: String
            let name: String?
            let supportedParameters: [String]?

            enum CodingKeys: String, CodingKey {
                case id
                case name
                case supportedParameters = "supported_parameters"
            }
        }

        let data: [Model]
    }

    private let urlSession: URLSession

    init(urlSession: URLSession? = nil) {
        self.urlSession = urlSession ?? URLSession(configuration: .ephemeral)
    }

    /// Codex 依赖工具调用，因此只保留声明支持 `tools` 的模型，并按名称排序。
    func fetchModels(from url: URL) async throws -> [CodexBarOpenRouterModel] {
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await self.urlSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }

        return try JSONDecoder().decode(ModelsResponse.self, from: data).data
            .filter { $0.supportedParameters?.contains("tools") == true }
            .map { CodexBarOpenRouterModel(id: $0.id, name: $0.name) }
            .filter { $0.id.isEmpty == false }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
