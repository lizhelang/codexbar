import XCTest

final class ProviderPresetModelListServiceTests: CodexBarTestCase {
    private func respond(status: Int = 200, _ body: String, onRequest: @escaping (URLRequest) -> Void = { _ in }) {
        MockURLProtocol.handler = { request in
            onRequest(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (response, Data(body.utf8))
        }
    }

    private func modelListURL() throws -> URL {
        try XCTUnwrap(CodexBarProviderPresetCatalog.preset(id: "trustedrouter")?.modelListURL)
    }

    func testListsEveryToolCapableModelByNameWithoutSendingAKey() async throws {
        var requested: URLRequest?
        self.respond("""
        {"data": [
          {"id": "vendor/two", "name": "Two", "supported_parameters": ["tools"]},
          {"id": "vendor/plain", "name": "No tools", "supported_parameters": ["temperature"]},
          {"id": "vendor/unknown"},
          {"id": "vendor/one", "supported_parameters": ["temperature", "tools"]},
          {"id": "vendor/three", "name": "a three", "supported_parameters": ["tools"]}
        ]}
        """) { requested = $0 }

        let models = try await ProviderPresetModelListService(urlSession: self.makeMockSession())
            .fetchModels(from: self.modelListURL())

        XCTAssertEqual(models.map(\.id), ["vendor/three", "vendor/two", "vendor/one"])
        XCTAssertEqual(models.map(\.name), ["a three", "Two", "vendor/one"])
        XCTAssertEqual(
            requested?.url?.absoluteString,
            "https://api.trustedrouter.com/v1/models?output_modalities=text&view=compact"
        )
        XCTAssertNil(requested?.value(forHTTPHeaderField: "Authorization"))
    }

    func testReportsAServerErrorAndAnUnknownFormat() async throws {
        let service = ProviderPresetModelListService(urlSession: self.makeMockSession())
        for (status, body) in [(503, #"{"data": []}"#), (200, #"{"models": []}"#)] {
            self.respond(status: status, body)
            do {
                _ = try await service.fetchModels(from: self.modelListURL())
                XCTFail("Expected an error for status \(status) and \(body)")
            } catch {}
        }
    }
}
