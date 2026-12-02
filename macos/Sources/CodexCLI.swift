import Foundation
import ImageIO
import Darwin

enum CodexError: Error, LocalizedError {
    case unavailable, login, failed, noImage, invalidImage, context, busy, denied
    var errorDescription: String? {
        switch self {
        case .unavailable: return "未找到兼容的 Codex CLI，请安装或更新后重新检查。"
        case .login: return "请先在终端运行 codex login，再重新检查。"
        case .failed: return "Codex 生成未完成，请检查账号额度与网络后重试。"
        case .noImage: return "Codex 未返回图片，本次没有上传素材。"
        case .invalidImage: return "生成图片无法安全读取或超过 32MB。"
        case .context: return "请在 Tools 登录与当前画布相同的 Studio 账号和工作区。"
        case .busy: return "已有 Codex 任务正在执行。"
        case .denied: return "画布连接未授权或已过期，请重新连接。"
        }
    }
}

struct CodexImage: Sendable {
    let bytes: Data
    let mime: String
    let width: Int
    let height: Int
}

// Uses the CLI's own saved login. No credentials, shell scripts or model output
// are copied into Studio, logs or the app's settings.
struct CodexCLI: Sendable {
    let runner: any DreaminaRunning
    let home: URL
    init(runner: any DreaminaRunning = DreaminaProcessRunner(locator: { CodexCLI.locate() }),
         home: URL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CODEX_HOME"] ?? NSHomeDirectory() + "/.codex")) {
        self.runner = runner; self.home = home
    }
    static func locate() -> URL? {
        let paths = [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
            "/opt/homebrew/bin/codex", "/usr/local/bin/codex", NSHomeDirectory() + "/.local/bin/codex",
        ] + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/codex" }
        return paths.first(where: { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) }).map { URL(fileURLWithPath: $0) }
    }
    func status() async throws -> (version: String, loggedIn: Bool) {
        let version = try await runner.run(["--version"], timeout: 10)
        let text = String(decoding: version.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard version.status == 0, text.hasPrefix("codex-cli "), text.count < 150 else { throw CodexError.unavailable }
        let help = try await runner.run(["exec", "--help"], timeout: 10)
        let options = String(decoding: help.data, as: UTF8.self)
        guard help.status == 0, options.contains("--ignore-user-config"), options.contains("--ephemeral"), options.contains("--json") else { throw CodexError.unavailable }
        let features = try await runner.run(["features", "list"], timeout: 10)
        guard features.status == 0, String(decoding: features.data, as: UTF8.self).components(separatedBy: .newlines).contains(where: { $0.split(whereSeparator: { $0.isWhitespace }).first == "image_generation" }) else { throw CodexError.unavailable }
        let login = try await runner.run(["login", "status"], timeout: 10)
        return (text, login.status == 0 && String(decoding: login.data, as: UTF8.self).localizedCaseInsensitiveContains("logged in"))
    }
    func generate(prompt: String) async throws -> CodexImage {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, prompt.utf8.count <= 12_000 else { throw CodexError.failed }
        let started = Date()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("kaki-codex-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let instruction = "调用图片生成工具生成一张图片。只生成图片，不执行其他任务，不读取或修改项目文件。以下是图片描述：\n\n" + prompt
        let output: DreaminaOutput
        do {
            output = try await runner.run(["exec", "--json", "--ephemeral", "--ignore-user-config", "--skip-git-repo-check",
                "--sandbox", "read-only", "--disable", "shell_tool", "--disable", "view_image",
                "-C", directory.path, "--enable", "image_generation", "--", instruction], timeout: 20 * 60)
        } catch is CancellationError { throw CancellationError() }
        catch { throw CodexError.failed }
        try Task.checkCancellation()
        let thread = try Self.threadID(output)
        return try await Task.detached(priority: .utility) { try Self.readImage(home: home, thread: thread, since: started) }.value
    }
    static func threadID(_ output: DreaminaOutput) throws -> String {
        guard output.status == 0, output.data.count <= 2 * 1024 * 1024 else { throw CodexError.failed }
        var thread: String?
        for line in String(decoding: output.data, as: UTF8.self).components(separatedBy: .newlines) {
            guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            let type = event["type"] as? String
            if type == "error" || type == "turn.failed" { throw CodexError.failed }
            if type == "thread.started" {
                guard thread == nil, let id = event["thread_id"] as? String, UUID(uuidString: id) != nil, id.count == 36 else { throw CodexError.failed }
                thread = id
            }
        }
        guard let thread else { throw CodexError.noImage }
        return thread
    }
    static func readImage(home: URL, thread: String, since: Date) throws -> CodexImage {
        guard UUID(uuidString: thread) != nil, thread.count == 36 else { throw CodexError.invalidImage }
        let root = home.resolvingSymlinksInPath().appendingPathComponent("generated_images")
        let rootFD = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else { throw CodexError.noImage }
        defer { close(rootFD) }
        let folder = openat(rootFD, thread, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw CodexError.noImage }
        defer { close(folder) }
        // Enumerate only this run's directory; never scan sessions or other images.
        let files = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(thread).path).sorted()
        for name in files.prefix(32) where ["png", "jpg", "jpeg", "webp"].contains((name as NSString).pathExtension.lowercased()) {
            let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            if fd < 0 { continue }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
                  info.st_size > 0, info.st_size <= 32 * 1024 * 1024,
                  Double(info.st_mtimespec.tv_sec) >= since.timeIntervalSince1970 - 2 else { continue }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            let bytes = try handle.read(upToCount: 32 * 1024 * 1024 + 1) ?? Data()
            guard bytes.count == info.st_size, let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                  let type = CGImageSourceGetType(source) as String?, ["public.png", "public.jpeg", "org.webmproject.webp"].contains(type),
                  let fields = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = fields[kCGImagePropertyPixelWidth] as? Int, let height = fields[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0, width <= 16_384, height <= 16_384, Int64(width) * Int64(height) <= 100_000_000 else { continue }
            return CodexImage(bytes: bytes, mime: type == "public.png" ? "image/png" : type == "public.jpeg" ? "image/jpeg" : "image/webp", width: width, height: height)
        }
        throw CodexError.noImage
    }
}
