import AppKit
import Combine
import Foundation
import Network
import Security

struct CodexBridgeGrant {
    let token: String
    let origin: String
    let identity: String
    let expires: Date
    func accepts(token: String, origin: String, identity: String, now: Date = Date()) -> Bool {
        self.token == token && self.origin == origin && self.identity == identity && expires > now
    }
}

@MainActor final class CodexConnection: ObservableObject {
    @Published private(set) var installed = false
    @Published private(set) var loggedIn = false
    @Published private(set) var enabled = false
    @Published private(set) var busy = false
    @Published private(set) var checking = false
    @Published private(set) var version = ""
    @Published private(set) var status = "未检查"
    private(set) var port: UInt16
    private weak var studio: StudioStore?
    private let cli: CodexCLI
    private let allowed: Bool
    private let approve: @MainActor (String) -> Bool
    private var listener: NWListener?
    private var sockets: [UUID: NWConnection] = [:]
    private var requests: [UUID: Task<Void, Never>] = [:]
    private var running: Task<CodexImage, Error>?
    private var requestID: String?
    private var grant: CodexBridgeGrant?
    private var completed: (id: String, prompt: String, identity: String, origin: String, image: CodexImage)?
    private var pairing = false
    private var checkID = UUID()

    init(studio: StudioStore, cli: CodexCLI = CodexCLI(), allowed: Bool = true, port: UInt16 = 19826, approve: @escaping @MainActor (String) -> Bool = { CodexConnection.confirm($0) }) {
        self.studio = studio; self.cli = cli; self.allowed = allowed; self.port = port; self.approve = approve
    }
    private var identity: String? {
        guard let studio, let user = studio.user, studio.classicCliContext() != nil else { return nil }
        return [studio.environment.rawValue, user.id, studio.workspaceID, String(studio.sessionRevision)].joined(separator: "|")
    }
    func refresh() async {
        guard allowed, !checking, !busy else { return }
        checking = true
        let ticket = UUID(); checkID = ticket
        defer { if checkID == ticket { checking = false } }
        do {
            let result = try await cli.status()
            guard checkID == ticket else { return }
            installed = true; loggedIn = result.loggedIn; version = result.version
            status = result.loggedIn ? (enabled ? "画布连接已启用" : "Codex 已登录") : CodexError.login.localizedDescription
            if !result.loggedIn { stop() }
        } catch {
            guard checkID == ticket else { return }
            installed = false; loggedIn = false; version = ""; stop()
            status = CodexError.unavailable.localizedDescription
        }
    }
    func start() {
        guard allowed, listener == nil, installed, loggedIn, identity != nil else { status = CodexError.context.localizedDescription; return }
        do {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
            let server = try NWListener(using: parameters)
            listener = server
            server.stateUpdateHandler = { [weak self, weak server] state in
                Task { @MainActor in
                    guard let self, let server, self.listener === server else { return }
                    switch state {
                    case .ready: self.port = server.port?.rawValue ?? self.port; self.enabled = true; self.status = "画布连接已启用"
                    case .failed: self.stop(); self.status = "本机连接端口不可用，请关闭其他 Tools 实例后重试。"
                    default: break
                    }
                }
            }
            server.newConnectionHandler = { [weak self] socket in
                Task { @MainActor in self?.accept(socket) }
            }
            server.start(queue: .main)
        } catch { status = "无法启动本机画布连接。" }
    }
    func stop() {
        enabled = false; grant = nil; completed = nil; running?.cancel(); listener?.cancel(); listener = nil
        let tasks = requests.values; requests.removeAll(); tasks.forEach { $0.cancel() }
        let connections = sockets.values; sockets.removeAll(); connections.forEach { $0.cancel() }
    }
    func identityChanged() {
        checkID = UUID(); checking = false; stop(); status = "账号或工作区已变化，请重新启用画布连接。"
    }
    func shutdown() { checkID = UUID(); stop() }

    private func accept(_ socket: NWConnection) {
        guard listener != nil, sockets.count < 8 else { socket.cancel(); return }
        let id = UUID(); sockets[id] = socket
        socket.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                if case .failed = state { self?.close(id) }
                if case .cancelled = state { self?.close(id) }
            }
        }
        socket.start(queue: .main)
        receive(socket, id: id, buffer: Data())
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard let self, self.requests[id] == nil else { return }
            self.close(id)
        }
    }
    private func close(_ id: UUID) {
        requests.removeValue(forKey: id)?.cancel()
        sockets.removeValue(forKey: id)?.cancel()
    }
    private func receive(_ socket: NWConnection, id: UUID, buffer: Data) {
        socket.receive(minimumIncompleteLength: 1, maximumLength: CodexHTTPRequest.maximumBytes) { [weak self] bytes, _, complete, error in
            Task { @MainActor in
                guard let self, self.sockets[id] != nil else { return }
                let data = buffer + (bytes ?? Data())
                do {
                    if let request = try CodexHTTPRequest.parse(data, port: self.port) {
                        self.requests[id] = Task { @MainActor [weak self] in
                            guard let self else { return }
                            await self.handle(request, socket: socket, id: id)
                        }
                        // Detect a browser cancellation while the CLI is running.
                        socket.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, ended, failure in
                            if ended || failure != nil { Task { @MainActor in self?.close(id) } }
                        }
                    } else if complete || error != nil { self.close(id) }
                    else { self.receive(socket, id: id, buffer: data) }
                } catch { self.send(socket, id: id, status: 400, origin: nil, fields: ["error": "请求无效"] ) }
            }
        }
    }
    private func send(_ socket: NWConnection, id: UUID, status: Int = 200, origin: String?, fields: [String: Any]) {
        guard sockets[id] != nil, let body = try? JSONSerialization.data(withJSONObject: fields) else { close(id); return }
        socket.send(content: CodexHTTPRequest.response(status: status, origin: origin, body: body), completion: .contentProcessed { [weak self] _ in
            Task { @MainActor in self?.close(id) }
        })
    }
    private func handle(_ request: CodexHTTPRequest, socket: NWConnection, id: UUID) async {
        guard let studio, let origin = request.headers["origin"], CodexHTTPRequest.allowedOrigin(origin, environment: studio.environment) else {
            send(socket, id: id, status: 403, origin: nil, fields: ["error": "来源未授权"]); return
        }
        if request.method == "OPTIONS" { send(socket, id: id, origin: origin, fields: [:]); return }
        if request.method == "GET", request.path == "/codex/status" {
            send(socket, id: id, origin: origin, fields: ["available": installed, "loggedIn": loggedIn, "protocol": 1]); return
        }
        guard request.method == "POST", let fields = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any], let identity else {
            send(socket, id: id, status: 403, origin: origin, fields: ["error": CodexError.context.localizedDescription]); return
        }
        if request.path == "/codex/pair" {
            guard !pairing, !busy, fields["userId"] as? String == studio.user?.id,
                  fields["workspaceId"] as? String == studio.workspaceID else {
                send(socket, id: id, status: 403, origin: origin, fields: ["error": CodexError.context.localizedDescription]); return
            }
            pairing = true
            let approved = approve(origin)
            pairing = false
            guard approved, self.identity == identity, !Task.isCancelled else {
                send(socket, id: id, status: 403, origin: origin, fields: ["error": CodexError.denied.localizedDescription]); return
            }
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { close(id); return }
            let token = bytes.map { String(format: "%02x", $0) }.joined()
            grant = CodexBridgeGrant(token: token, origin: origin, identity: identity, expires: Date().addingTimeInterval(15 * 60))
            send(socket, id: id, origin: origin, fields: ["token": token, "protocol": 1]); return
        }
        let token = request.headers["authorization"] ?? ""
        guard let grant, token.hasPrefix("Bearer "), grant.accepts(token: String(token.dropFirst(7)), origin: origin, identity: identity) else {
            send(socket, id: id, status: 403, origin: origin, fields: ["error": CodexError.denied.localizedDescription]); return
        }
        if request.path == "/codex/cancel" {
            if fields["requestId"] as? String == requestID { running?.cancel() }
            send(socket, id: id, origin: origin, fields: ["ok": true]); return
        }
        guard request.path == "/codex/generate", let prompt = fields["prompt"] as? String,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, prompt.utf8.count <= 12_000,
              let runID = fields["requestId"] as? String, UUID(uuidString: runID) != nil else {
            send(socket, id: id, status: 400, origin: origin, fields: ["error": "图片描述无效"]); return
        }
        guard !busy else { send(socket, id: id, status: 409, origin: origin, fields: ["error": CodexError.busy.localizedDescription]); return }
        if let completed, completed.id == runID {
            guard completed.identity == identity, completed.origin == origin, completed.prompt == prompt else {
                send(socket, id: id, status: 409, origin: origin, fields: ["error": "任务参数已变化，请新建任务"]); return
            }
            sendImage(completed.image, requestID: runID, socket: socket, id: id, origin: origin); return
        }
        busy = true; requestID = runID; status = "正在生成图片…"
        let task = Task { try await cli.generate(prompt: prompt) }; running = task
        defer { running = nil; requestID = nil; busy = false }
        do {
            let image = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
            try Task.checkCancellation()
            guard self.identity == identity else { throw CodexError.context }
            completed = (runID, prompt, identity, origin, image)
            status = "图片已生成，正在回传画布"
            sendImage(image, requestID: runID, socket: socket, id: id, origin: origin)
        } catch {
            status = error is CancellationError ? "生成已取消" : error.localizedDescription
            send(socket, id: id, status: 500, origin: origin, fields: ["error": error is CancellationError ? "生成已取消" : CodexError.failed.localizedDescription])
        }
    }
    private func sendImage(_ image: CodexImage, requestID: String, socket: NWConnection, id: UUID, origin: String) {
        send(socket, id: id, origin: origin, fields: ["requestId": requestID, "mime": image.mime,
            "base64": image.bytes.base64EncodedString(), "width": image.width, "height": image.height])
    }
    private static func confirm(_ origin: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "允许画布使用本机 Codex？"
        alert.informativeText = origin + "\n本次连接有效 15 分钟，仅用于生成图片。"
        alert.addButton(withTitle: "允许"); alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
