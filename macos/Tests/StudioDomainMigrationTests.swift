import Foundation

private actor DomainMigrationTransport: StudioTransport {
    private(set) var requests: [URLRequest] = []
    func recorded() -> [URLRequest] { requests }
    func perform(_ request: URLRequest, maximumBytes: Int64) async throws -> StudioHTTPFile {
        requests.append(request)
        let body: String
        switch request.url?.path {
        case "/api/me": body = #"{"id":"production-user","email":"production@example.invalid"}"#
        case "/api/workspaces": body = "[]"
        default: throw NativeTestFailure(description: "Unexpected domain migration request")
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("kaki-domain-response-" + UUID().uuidString)
        try Data(body.utf8).write(to: file)
        return StudioHTTPFile(file: file, response: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

@MainActor func runStudioDomainMigrationTests() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("kaki-domain-tests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let credentials = StudioMemoryCredentials(), transport = DomainMigrationTransport()
    let fresh = StudioStore(directory: root, credentials: credentials, transport: transport)
    defer { fresh.shutdown() }
    try check(fresh.environment == .production, "new installations select the production site")
    try check(StudioEnvironment.production.baseURL.absoluteString == "https://kakitv.com", "all production API paths use the new domain")
    await fresh.changeEnvironment(.test)
    try check(fresh.environment == .production && fresh.message.contains("停用"), "normal clients cannot select the retired test environment")
    let initialRequests = await transport.recorded()
    try check(initialRequests.isEmpty, "rejecting a retired environment never sends a request")

    let migratedDir = root.appendingPathComponent("migrated")
    try FileManager.default.createDirectory(at: migratedDir, withIntermediateDirectories: false)
    let preference = migratedDir.appendingPathComponent("studio-environment.json")
    try JSONEncoder().encode("test").write(to: preference)
    let workspaces = migratedDir.appendingPathComponent("studio-workspaces.json")
    let originalWorkspaces = Data(#"{"test":"retired-test-workspace","production":"production-workspace"}"#.utf8)
    try originalWorkspaces.write(to: workspaces)
    let testSession = StudioSession(value: "synthetic-retired-test-session", expiresAt: Date().addingTimeInterval(3600))
    credentials.sessions[.test] = testSession
    let migrated = StudioStore(directory: migratedDir, credentials: credentials, transport: transport)
    defer { migrated.shutdown() }
    try check(migrated.environment == .production && migrated.message.contains("kakitv.com"), "old test preferences migrate to production with an explicit notice")
    let savedPreference = try JSONDecoder().decode(String.self, from: Data(contentsOf: preference))
    try check(savedPreference == "production", "the migrated environment survives restart")
    let savedWorkspaces = try Data(contentsOf: workspaces)
    try check(savedWorkspaces == originalWorkspaces, "domain migration preserves separate historical workspace preferences")
    await migrated.restoreSession()
    let withoutProduction = await transport.recorded()
    try check(withoutProduction.isEmpty && migrated.user == nil, "old test credentials are never promoted into a production login")
    try check(credentials.sessions[.test]?.value == testSession.value && credentials.sessions[.production] == nil, "retired test credentials stay separate and are preserved")

    credentials.sessions[.production] = StudioSession(value: "synthetic-production-session", expiresAt: Date().addingTimeInterval(3600))
    let restored = StudioStore(directory: migratedDir, credentials: credentials, transport: transport)
    defer { restored.shutdown() }
    await restored.restoreSession()
    let productionRequests = await transport.recorded()
    try check(restored.user?.id == "production-user", "existing production credentials are revalidated on the new site")
    try check(productionRequests.count == 2 && productionRequests.allSatisfy { $0.url?.host == "kakitv.com" }, "restore and workspace requests use only kakitv.com")
    try check(productionRequests.allSatisfy { $0.value(forHTTPHeaderField: "Cookie") == "kaki_session=synthetic-production-session" }, "the test session never crosses into the new production origin")

    let api = StudioClient(environment: .production)
    let session = StudioSession(value: "synthetic", expiresAt: Date().addingTimeInterval(3600))
    for old in ["https://kakiai.xin/api/private-files/asset?download=1", "https://www.kakiai.xin/api/files/uploads/file.png"] {
        let request = try api.mediaRequest(old, session: session, workspace: "production-workspace")
        try check(request.url?.host == "kakitv.com" && request.value(forHTTPHeaderField: "Cookie") == "kaki_session=synthetic", "historical private media is authenticated only against the new production origin")
    }
    let cdn = try api.mediaRequest("https://cdn.kakiai.xin/media/file.png", session: session, workspace: "production-workspace")
    try check(cdn.url?.host == "cdn.kakiai.xin" && cdn.value(forHTTPHeaderField: "Cookie") == nil && cdn.value(forHTTPHeaderField: "X-Workspace-Id") == nil, "unrelated CDN addresses are not rewritten or given production credentials")
    for raw in ["https://kakiai.xin/api/me", "https://kakiai.xin/api/private-files/../me", "https://kakiai.xin/api/private-files/..%2Fme", "//kakiai.xin/api/private-files/asset", "https://test.kakiai.xin/api/private-files/asset"] {
        do { _ = try api.mediaRequest(raw, session: session, workspace: "production-workspace"); throw NativeTestFailure(description: "unsafe migrated media route accepted") }
        catch is StudioError { }
    }
    for method in ["GET", "HEAD"] {
        var request = URLRequest(url: StudioEnvironment.test.baseURL.appendingPathComponent("api/me")); request.httpMethod = method
        do { _ = try await StudioURLTransport().perform(request, maximumBytes: 1024); throw NativeTestFailure(description: "retired endpoint reached the network") }
        catch StudioError.retiredEnvironment { }
    }
    try check(CodexHTTPRequest.allowedOrigin("https://kakitv.com", environment: .production), "Codex bridge accepts the new production canvas origin")
    try check(CodexHTTPRequest.allowedOrigin("https://www.kakitv.com", environment: .production), "Codex bridge accepts the explicit production www alias")
    for origin in ["https://kakiai.xin", "https://www.kakiai.xin", "https://test.kakiai.xin", "https://kakitv.com.attacker.invalid", "http://kakitv.com"] {
        try check(!CodexHTTPRequest.allowedOrigin(origin, environment: .production), "Codex bridge rejects retired, insecure and lookalike origins")
    }
    try check(!CodexHTTPRequest.allowedOrigin("https://test.kakiai.xin", environment: .test), "retired test origins cannot obtain native Codex capabilities")
    print("Studio domain migration tests passed (new default, retired-network block, isolated credentials and canonical media routes)")
}
