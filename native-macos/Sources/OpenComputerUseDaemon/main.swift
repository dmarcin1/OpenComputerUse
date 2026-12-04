import AppKit
import Darwin
import Foundation

/// Returns true if an existing daemon is already listening on socketPath.
private func isExistingDaemonAlive(socketPath: String) -> Bool {
    guard FileManager.default.fileExists(atPath: socketPath) else { return false }

    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { Darwin.close(fd) }

    var tv = timeval(tv_sec: 1, tv_usec: 0)
    Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = socketPath.utf8CString
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    guard pathBytes.count <= maxLen else { return false }
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dest in
            for i in 0..<pathBytes.count { dest[i] = pathBytes[i] }
        }
    }

    let connected = withUnsafePointer(to: &addr) { ptr -> Int32 in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else { return false }

    let payload = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"params\":{}}".utf8)
    guard let frame = try? FrameCodec.encode(payload) else { return true }

    frame.withUnsafeBytes { raw in
        if let base = raw.baseAddress {
            _ = Darwin.write(fd, base, frame.count)
        }
    }
    var buf = [UInt8](repeating: 0, count: 512)
    let n = Darwin.read(fd, &buf, buf.count)
    return n > 0
}

final class OpenComputerUseDaemonDelegate: NSObject, NSApplicationDelegate {
    private let headless: Bool
    private let handler: ServiceHandler
    private let socketServer: SocketServer

    init(headless: Bool) {
        self.headless = headless
        self.handler = ServiceHandler(headless: headless)
        self.socketServer = SocketServer(socketPath: OpenCUAPaths.socketPath) { [handler] req in
            handler.handle(req)
        }
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        HUDOverlayController.shared.setup(headless: headless)
        SafetyMonitor.shared.startEventTapIfPermitted()

        do {
            try socketServer.start()
            fputs("[open-computer-use-daemon] listening on \(OpenCUAPaths.socketPath) (pid=\(ProcessInfo.processInfo.processIdentifier), headless=\(headless))\n", stderr)
            fflush(stderr)
        } catch {
            fputs("[open-computer-use-daemon] fatal startup error: \(error.localizedDescription)\n", stderr)
            fflush(stderr)
            NSApp.terminate(nil)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        PowerAssertionGuard.shared.setActive(false)
        LivePIPController.shared.hideAndStop()
        socketServer.stop()
    }
}

// MARK: - CLI Entrypoint

let rawArgs = Array(CommandLine.arguments.dropFirst())
let argSet = Set(rawArgs)

if argSet.contains("--help") || argSet.contains("-h") {
    print("""
    open-computer-use-daemon - Zero-Install macOS Computer Use Native Engine

    Usage:
      open-computer-use-daemon [OPTIONS]
      open-computer-use-daemon --auth [reason]
      open-computer-use-daemon --ocr <imagePath> [x y w h]

    Options:
      --headless    Run without MenuBar icon or floating HUD overlay
      --auth        Prompt macOS Touch ID / owner password and emit JSON result
      --ocr         Run local Apple Vision OCR on an image file and emit JSON result
      --version     Print protocol and daemon version
      -h, --help    Show this help message

    Environment:
      OPEN_COMPUTER_USE_HOME         Override data directory (default: ~/.open-computer-use)
      OPEN_COMPUTER_USE_SOCKET_PATH  Override Unix domain socket path (default: ~/.open-computer-use/ipc/service.sock)
      OPEN_COMPUTER_USE_POLICY_MODE  Override approval policy (prompt | allow_all | allowlist)
    """)
    exit(0)
}

if argSet.contains("--version") {
    print("open-computer-use-daemon 0.2.0 (\(OpenCUAProtocol.apiVersion))")
    exit(0)
}

// One-shot Touch ID helper mode (works without starting daemon)
if let idx = rawArgs.firstIndex(of: "--auth") {
    let reason = (idx + 1 < rawArgs.count) ? rawArgs[idx + 1] : "Modify Open Computer Use policy"
    let result = PolicyEngine.authenticateDeviceOwner(reason: reason)
    let json: JSONValue = .object([
        "ok": .bool(result.ok),
        "unavailable": .bool(result.unavailable),
        "error": result.error.map { .string($0) } ?? .null,
    ])
    if let data = try? JSONEncoder().encode(json), let s = String(data: data, encoding: .utf8) {
        print(s)
    }
    exit(result.ok ? 0 : (result.unavailable ? 2 : 1))
}

// One-shot Apple Vision OCR helper mode
if let idx = rawArgs.firstIndex(of: "--ocr") {
    guard idx + 1 < rawArgs.count else {
        fputs("{\"error\":\"Missing image path\"}\n", stderr)
        exit(1)
    }
    let imagePath = rawArgs[idx + 1]
    var region: CGRect? = nil
    if idx + 5 < rawArgs.count,
       let x = Double(rawArgs[idx + 2]),
       let y = Double(rawArgs[idx + 3]),
       let w = Double(rawArgs[idx + 4]),
       let h = Double(rawArgs[idx + 5]) {
        region = CGRect(x: x, y: y, width: w, height: h)
    }
    do {
        let json = try ScreenshotEngine.shared.ocrImageFile(imagePath: imagePath, region: region)
        if let data = try? JSONEncoder().encode(json), let s = String(data: data, encoding: .utf8) {
            print(s)
        }
        exit(0)
    } catch {
        fputs("{\"error\":\"\(error.localizedDescription)\"}\n", stderr)
        exit(1)
    }
}

// Enforce single daemon instance per socket
if isExistingDaemonAlive(socketPath: OpenCUAPaths.socketPath) {
    exit(0)
}

let headless = argSet.contains("--headless")
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let delegate = OpenComputerUseDaemonDelegate(headless: headless)
app.delegate = delegate

signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigIntSource.setEventHandler {
    app.terminate(nil)
}
sigIntSource.resume()

let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
sigTermSource.setEventHandler {
    app.terminate(nil)
}
sigTermSource.resume()

app.run()
