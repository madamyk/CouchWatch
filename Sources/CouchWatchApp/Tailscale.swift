import Foundation
import AppKit

enum SetupError: LocalizedError {
    case offline, identity, status, conflict(UInt16), pairedPort(UInt16), failed, timeout, changed
    var errorDescription: String? {
        switch self {
        case .offline: return "Open Tailscale, sign in and connect this Mac. Then check again."
        case .identity: return "Couldn’t find this Mac’s Tailscale name or account. Check MagicDNS or use manual setup."
        case .status: return "Couldn’t verify Tailscale Serve settings. Check the Tailscale app is up to date."
        case .conflict(let port): return "Another Serve or Funnel route uses port \(port). CouchWatch left it unchanged. Check again or choose a different HTTPS port."
        case .pairedPort(let port): return "Your iPhone is paired on port \(port). To change ports, forget the pairing in Options and pair again."
        case .failed: return "Tailscale Serve stopped. Check your connection and HTTPS settings, then try again."
        case .timeout: return "Serve didn’t become ready. Check HTTPS approval in Tailscale and try again."
        case .changed: return "Your Tailscale account or Mac name changed. Check again before starting."
        }
    }
}

struct TailscaleCLI {
    let executable: URL
    static var installed: Self? {
        let paths = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale",
                     "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
        return paths.first(where: FileManager.default.isExecutableFile(atPath:))
            .map { Self(executable: URL(fileURLWithPath: $0)) }
    }

    private func process(_ args: [String]) -> Process {
        let p = Process()
        p.executableURL = executable
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["TAILSCALE_BE_CLI"] = "1"
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        return p
    }

    private func query(_ args: [String], failure: SetupError) async throws -> Data {
        try await Task.detached {
            let p = process(args)
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { throw failure }
            let timeout = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 6, execute: timeout)
            defer { timeout.cancel() }
            // Drain while running. Large tailnets may exceed the pipe capacity.
            let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { throw failure }
            return bytes
        }.value
    }

    func identity() async throws -> Access {
        try Self.identity(from: await query(["status", "--json"], failure: .offline))
    }

    static func identity(from bytes: Data) throws -> Access {
        struct Status: Decodable {
            struct Node: Decodable {
                let DNSName: String
                let UserID: UInt64
            }
            struct Profile: Decodable { let LoginName: String }
            let BackendState: String
            let SelfNode: Node?
            let User: [String: Profile]?
            enum CodingKeys: String, CodingKey {
                case BackendState, User, SelfNode = "Self"
            }
        }
        guard let status = try? JSONDecoder().decode(Status.self, from: bytes),
              status.BackendState == "Running" else { throw SetupError.offline }
        guard let node = status.SelfNode,
              let login = status.User?[String(node.UserID)]?.LoginName else { throw SetupError.identity }
        let host = node.DNSName.hasSuffix(".") ? String(node.DNSName.dropLast()) : node.DNSName
        guard let access = Access(host: host, login: login) else { throw SetupError.identity }
        return access
    }

    func routes() async throws -> ServeRoutes {
        try ServeRoutes(await query(["serve", "status", "--json"], failure: .status))
    }

    func foreground(httpsPort: UInt16, localPort: UInt16) -> Process {
        process(["serve", "--https=\(httpsPort)", Self.target(localPort)])
    }

    static func target(_ port: UInt16) -> String { "http://127.0.0.1:\(port)" }

    static func approvalURL(in output: String) -> URL? {
        for word in output.split(whereSeparator: { $0.isWhitespace }) {
            guard let url = URL(string: String(word)), url.scheme == "https",
                  url.host == "login.tailscale.com", url.user == nil, url.password == nil,
                  url.port == nil, !url.path.isEmpty else { continue }
            return url
        }
        return nil
    }
}

// Read the raw Serve configuration, including other foreground sessions.
// Never reset, replace or turn off a route managed by another process.
struct ServeRoutes {
    private struct Config: Decodable {
        struct TCPHandler: Decodable { let HTTPS: Bool? }
        struct WebHandler: Decodable {
            struct Handler: Decodable { let Proxy: String? }
            let Handlers: [String: Handler]?
        }
        let TCP: [String: TCPHandler]?
        let Web: [String: WebHandler]?
        let AllowFunnel: [String: Bool]?
        let Foreground: [String: Config]?

        func allowsFunnel(_ port: UInt16) -> Bool {
            AllowFunnel?.contains { $0.key.hasSuffix(":\(port)") && $0.value } == true
        }

        func occupies(_ port: UInt16) -> Bool {
            TCP?[String(port)] != nil || Web?.keys.contains { $0.hasSuffix(":\(port)") } == true ||
                allowsFunnel(port)
        }
    }
    private let configs: [Config]

    init(_ bytes: Data) throws {
        do {
            let root = try JSONDecoder().decode(Config?.self, from: bytes)
            configs = root.map { [$0] + Array(($0.Foreground ?? [:]).values) } ?? []
        } catch { throw SetupError.status }
    }

    var hasRoutes: Bool {
        configs.contains { config in
            config.TCP?.isEmpty == false || config.Web?.isEmpty == false ||
                config.AllowFunnel?.values.contains(true) == true
        }
    }

    func occupied(_ port: UInt16) -> Bool {
        configs.contains { $0.occupies(port) }
    }

    func suggestedPort(preferred: UInt16) -> UInt16 {
        if !occupied(preferred) { return preferred }
        return [443, 8443, 9443, 10443].first { !occupied($0) } ?? preferred
    }

    func requireAvailable(_ port: UInt16) throws {
        if occupied(port) { throw SetupError.conflict(port) }
    }

    func ready(host: String, httpsPort: UInt16, localPort: UInt16) throws -> Bool {
        let active = configs.filter { $0.occupies(httpsPort) }
        guard let config = active.first else { return false }
        let endpoints = config.Web?.filter { $0.key.hasSuffix(":\(httpsPort)") }
        let target = TailscaleCLI.target(localPort)
        guard active.count == 1, config.TCP?[String(httpsPort)]?.HTTPS == true,
              !config.allowsFunnel(httpsPort),
              endpoints?.count == 1, let handlers = endpoints?["\(host):\(httpsPort)"]?.Handlers,
              handlers.count == 1, let proxy = handlers["/"]?.Proxy,
              proxy == target || proxy == target + "/"
        else { throw SetupError.conflict(httpsPort) }
        return true
    }
}

@MainActor final class ServeSession {
    private let process: Process
    private let output = Pipe()
    private var observer: NSObjectProtocol?
    private var pending = Data()
    private var stopped = false

    init(cli: TailscaleCLI, httpsPort: UInt16, localPort: UInt16) {
        process = cli.foreground(httpsPort: httpsPort, localPort: localPort)
    }

    func start(onApproval: @escaping (URL) -> Void, onExit: @escaping () -> Void) throws {
        process.standardOutput = output
        process.standardError = output
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async {
                guard let self, !self.stopped else { return }
                self.pending.append(data)
                while let newline = self.pending.firstIndex(of: 10) {
                    let line = String(decoding: self.pending[..<newline], as: UTF8.self)
                    self.pending.removeSubrange(...newline)
                    if let url = TailscaleCLI.approvalURL(in: line) { onApproval(url) }
                }
                if self.pending.count > 8192 { self.pending.removeAll() }
            }
        }
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, !self.stopped else { return }
                onExit()
            }
        }
        do { try process.run() } catch { stop(); throw SetupError.failed }
        // The dashboard window may be closed when the menu bar app quits.
        observer = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
            object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stop() }
            }
    }

    var running: Bool { !stopped && process.isRunning }

    func stop() {
        stopped = true
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        output.fileHandleForReading.readabilityHandler = nil
        if process.isRunning {
            process.interrupt()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [process] in
                if process.isRunning { process.terminate() }
            }
        }
    }
}
