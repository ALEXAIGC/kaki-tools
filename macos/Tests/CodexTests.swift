import AppKit
import Foundation

private let codexFixturePNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a1S8AAAAASUVORK5CYII=")!
private actor CodexFixtureRunner: DreaminaRunning {
    let home: URL
    var invocations: [[String]] = []
    init(home: URL) { self.home = home }
    func recorded() -> [[String]] { invocations }
    func run(_ arguments: [String], timeout: TimeInterval) async throws -> DreaminaOutput {
        invocations.append(arguments)
        if arguments == ["--version"] { return DreaminaOutput(status: 0, data: Data("codex-cli 0.166.0".utf8)) }
        if arguments == ["exec", "--help"] { return DreaminaOutput(status: 0, data: Data("--ignore-user-config --ephemeral --json".utf8)) }
        if arguments == ["login", "status"] { return DreaminaOutput(status: 0, data: Data("Logged in using ChatGPT".utf8)) }
        if arguments == ["features", "list"] { return DreaminaOutput(status: 0, data: Data("image_generation stable true".utf8)) }
        guard arguments.first == "exec", arguments.contains("read-only"), arguments.contains("image_generation") else { throw CodexError.failed }
        let thread = UUID().uuidString.lowercased(), folder = home.appendingPathComponent("generated_images/" + thread)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try codexFixturePNG.write(to: folder.appendingPathComponent("result.png"))
        return DreaminaOutput(status: 0, data: Data("WARNING: synthetic diagnostic\n{\"type\":\"thread.started\",\"thread_id\":\"\(thread)\"}\n{\"type\":\"turn.completed\"}\n".utf8))
    }
}
private actor CodexFixtureStudio: StudioTransport {
    func perform(_ request: URLRequest, maximumBytes: Int64) async throws -> StudioHTTPFile {
        let body: String
        var headers = ["Content-Type": "application/json"]
        switch request.url?.path {
        case "/api/auth/login":
            body = #"{"user":{"id":"codex-user","email":"fixture@example.invalid"}}"#
            headers["Set-Cookie"] = "kaki_session=synthetic; Max-Age=3600; Secure; Path=/; HttpOnly"
        case "/api/workspaces": body = #"[{"id":"codex-ws","name":"Fixture","kind":"personal","role":"owner"}]"#
        case "/api/assets": body = #"{"items":[],"total":0}"#
        default: throw NativeTestFailure(description: "Unexpected synthetic Codex Studio route")
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(body.utf8).write(to: file)
        return StudioHTTPFile(file: file, response: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
    }
}

@MainActor func runCodexTests() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kaki-codex-tests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let runner = CodexFixtureRunner(home: dir), cli = CodexCLI(runner: runner, home: dir)
    let status = try await cli.status()
    try check(status.loggedIn && status.version == "codex-cli 0.166.0", "Codex checks CLI capabilities without reading auth files")
    let image = try await cli.generate(prompt: "A synthetic fixture")
    try check(image.width == 1 && image.height == 1 && image.mime == "image/png", "Codex reads only its own generated thread output")
    let commands = await runner.recorded()
    let args = commands.last!
    try check(args.contains("--ignore-user-config") && args.contains("--ephemeral") && args.contains("shell_tool"), "image task isolates config, disables shell and never uses a shell command string")
    let rootIndex = args.firstIndex(of: "-C")!
    try check(!FileManager.default.fileExists(atPath: args[rootIndex + 1]), "Codex temporary task directory is removed")
    for event in [#"{"type":"thread.started","thread_id":"../../outside"}"#, #"{"type":"error"}"#, "plain text"] {
        do { _ = try CodexCLI.threadID(DreaminaOutput(status: 0, data: Data(event.utf8))); throw NativeTestFailure(description: "bad event accepted") }
        catch is CodexError { }
    }
    let thread = UUID().uuidString, path = dir.appendingPathComponent("generated_images/" + thread)
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: path.appendingPathComponent("escaped.png"), withDestinationURL: dir.appendingPathComponent("private.png"))
    try codexFixturePNG.write(to: dir.appendingPathComponent("private.png"))
    do { _ = try CodexCLI.readImage(home: dir, thread: thread, since: Date()); throw NativeTestFailure(description: "symlink image accepted") } catch is CodexError { }
    try codexFixturePNG.write(to: path.appendingPathComponent("stale.png"))
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: path.appendingPathComponent("stale.png").path)
    do { _ = try CodexCLI.readImage(home: dir, thread: thread, since: Date()); throw NativeTestFailure(description: "stale image accepted") } catch is CodexError { }

    let request = "POST /codex/pair HTTP/1.1\r\nHost: 127.0.0.1:19826\r\nOrigin: http://localhost:5173\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}"
    let parsed = try CodexHTTPRequest.parse(Data(request.utf8))
    let partial = try CodexHTTPRequest.parse(Data(request.dropLast().utf8))
    try check(parsed?.body == Data("{}".utf8), "bridge parses a complete bounded HTTP request")
    try check(partial == nil, "partial bridge bodies wait for completion")
    for bad in [request.replacingOccurrences(of: "Content-Length: 2", with: "Content-Length: 2\r\nContent-Length: 2"), request.replacingOccurrences(of: "Content-Length: 2", with: "Content-Length: -1"), request.replacingOccurrences(of: "Content-Length: 2", with: "Transfer-Encoding: chunked"), request.replacingOccurrences(of: "127.0.0.1:19826", with: "attacker.invalid:19826")] {
        do { _ = try CodexHTTPRequest.parse(Data(bad.utf8)); throw NativeTestFailure(description: "unsafe bridge request accepted") } catch is CodexError { }
    }
    try check(!CodexHTTPRequest.allowedOrigin("https://kakitv.com.attacker.invalid", environment: .production), "bridge refuses lookalike origins")
    try check(!CodexHTTPRequest.allowedOrigin("http://localhost:5173", environment: .production), "production identity cannot pair with development origins")
    let grant = CodexBridgeGrant(token: "secret", origin: "origin", identity: "owner", expires: Date().addingTimeInterval(10))
    try check(grant.accepts(token: "secret", origin: "origin", identity: "owner"), "bridge accepts its scoped capability")
    try check(!grant.accepts(token: "secret", origin: "origin", identity: "other"), "bridge rejects switched identities")
    try check(!grant.accepts(token: "secret", origin: "origin", identity: "owner", now: Date().addingTimeInterval(20)), "bridge capabilities expire")

    let studio = StudioStore(initialEnvironment: .test, directory: dir, credentials: StudioMemoryCredentials(), transport: CodexFixtureStudio())
    await studio.login(email: "fixture@example.invalid", password: "synthetic", code: "")
    let connection = CodexConnection(studio: studio, cli: cli, port: 0, approve: { _ in true })
    defer { connection.shutdown(); studio.shutdown() }
    await connection.refresh(); connection.start()
    for _ in 0..<100 where !connection.enabled { try await Task.sleep(nanoseconds: 20_000_000) }
    try check(connection.enabled && connection.port != 0, "native bridge binds an isolated real loopback listener")
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    func post(_ route: String, _ body: [String: String], token: String? = nil, origin: String = "http://localhost:5173") async throws -> (Int, [String: Any]) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(connection.port)/codex/" + route)!)
        request.httpMethod = "POST"; request.timeoutInterval = 10
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(origin, forHTTPHeaderField: "Origin")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await session.data(for: request)
        return ((response as! HTTPURLResponse).statusCode, try JSONSerialization.jsonObject(with: data) as! [String: Any])
    }
    let denied = try await post("pair", ["userId": "other", "workspaceId": "codex-ws"])
    try check(denied.0 == 403, "pairing validates the actual native Studio identity")
    let pair = try await post("pair", ["userId": "codex-user", "workspaceId": "codex-ws"])
    let token = pair.1["token"] as? String
    try check(pair.0 == 200 && token?.count == 64, "native approval issues a capability without Studio credentials")
    let runID = UUID().uuidString, before = await runner.recorded().count
    let first = try await post("generate", ["requestId": runID, "prompt": "Synthetic fixture"], token: token)
    try check(first.0 == 200 && first.1["mime"] as? String == "image/png", "real HTTP bridge returns a generated image fixture")
    _ = try await post("generate", ["requestId": runID, "prompt": "Synthetic fixture"], token: token)
    let after = await runner.recorded().count
    try check(after == before + 1, "retry after a lost response reuses the same completed image without regeneration")
    let wrongOrigin = try await post("generate", ["requestId": UUID().uuidString, "prompt": "Synthetic"], token: token, origin: "https://attacker.invalid")
    try check(wrongOrigin.0 == 403, "untrusted websites cannot invoke the native CLI")
    print("Codex tests passed (synthetic CLI images, real isolated loopback, no paid generation or remote writes)")
}
