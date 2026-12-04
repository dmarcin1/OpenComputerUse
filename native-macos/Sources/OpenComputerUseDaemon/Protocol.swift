import Foundation

// MARK: - Protocol Constants

enum OpenCUAProtocol {
    static let apiVersion = "OpenComputerUseIPC-1"
    static let maxFrameBytes = 16 * 1024 * 1024 // 16 MB
    static let syntheticEventMagic: Int64 = 0x4F435545 // "OCUE"
}

enum OpenCUAErrorCode: Int {
    case parseError = -32700
    case invalidRequest = -32600
    case methodNotFound = -32601
    case invalidParams = -32602
    case internalError = -32603

    case accessibilityDenied = -32001
    case screenRecordingDenied = -32002
    case appNotFound = -32003
    case policyDenied = -32004
    case userStoppedSession = -32005
    case userIntervened = -32006
    case staleElement = -32007
    case actionFailed = -32008
}

struct ServiceError: Error, LocalizedError {
    let code: OpenCUAErrorCode
    let message: String

    var errorDescription: String? { message }

    init(_ code: OpenCUAErrorCode, _ message: String) {
        self.code = code
        self.message = message
    }
}

// MARK: - AnyCodable

enum JSONValue: Codable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([JSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: JSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let b):
            try container.encode(b)
        case .int(let i):
            try container.encode(i)
        case .double(let d):
            try container.encode(d)
        case .string(let s):
            try container.encode(s)
        case .array(let arr):
            try container.encode(arr)
        case .object(let obj):
            try container.encode(obj)
        }
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int(d)
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    subscript(key: String) -> JSONValue? {
        objectValue?[key]
    }
}

// MARK: - JSON-RPC 2.0 Envelope

struct RPCRequest: Codable {
    let jsonrpc: String
    let id: JSONValue?
    let method: String
    let params: JSONValue?
}

struct RPCErrorObject: Codable {
    let code: Int
    let message: String
}

struct RPCResponse: Codable {
    let jsonrpc: String
    let id: JSONValue?
    let result: JSONValue?
    let error: RPCErrorObject?

    static func success(id: JSONValue?, result: JSONValue) -> RPCResponse {
        RPCResponse(jsonrpc: "2.0", id: id, result: result, error: nil)
    }

    static func failure(id: JSONValue?, code: Int, message: String) -> RPCResponse {
        RPCResponse(jsonrpc: "2.0", id: id, result: nil, error: RPCErrorObject(code: code, message: message))
    }
}

// MARK: - 4-Byte Little-Endian Frame Codec

enum FrameCodec {
    static func encode(_ payload: Data) throws -> Data {
        guard payload.count <= OpenCUAProtocol.maxFrameBytes else {
            throw ServiceError(.internalError, "Frame too large: \(payload.count)")
        }
        var length = UInt32(payload.count).littleEndian
        var frame = Data(capacity: 4 + payload.count)
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(payload)
        return frame
    }

    static func extractFrames(from buffer: inout Data) throws -> [Data] {
        var frames: [Data] = []
        var offset = 0
        while buffer.count - offset >= 4 {
            let length: UInt32 = buffer.withUnsafeBytes { raw in
                let ptr = raw.baseAddress!.advanced(by: offset)
                var v: UInt32 = 0
                memcpy(&v, ptr, 4)
                return UInt32(littleEndian: v)
            }
            guard Int(length) <= OpenCUAProtocol.maxFrameBytes else {
                throw ServiceError(.parseError, "Incoming frame exceeds max size: \(length)")
            }
            let total = 4 + Int(length)
            if buffer.count - offset < total {
                break
            }
            let start = buffer.startIndex + offset + 4
            let end = start + Int(length)
            frames.append(Data(buffer[start..<end]))
            offset += total
        }
        if offset > 0 {
            buffer.removeFirst(offset)
        }
        return frames
    }
}

// MARK: - Shared Directory Helpers

enum OpenCUAPaths {
    static var rootDir: URL {
        if let custom = ProcessInfo.processInfo.environment["OPEN_COMPUTER_USE_HOME"], !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".open-computer-use", isDirectory: true)
    }

    static var ipcDir: URL {
        rootDir.appendingPathComponent("ipc", isDirectory: true)
    }

    static var socketPath: String {
        if let custom = ProcessInfo.processInfo.environment["OPEN_COMPUTER_USE_SOCKET_PATH"], !custom.isEmpty {
            return (custom as NSString).expandingTildeInPath
        }
        return ipcDir.appendingPathComponent("service.sock").path
    }

    static var policyPath: URL {
        rootDir.appendingPathComponent("policy.json")
    }

    static var sessionsDir: URL {
        rootDir.appendingPathComponent("sessions", isDirectory: true)
    }

    static func ensureDirectories() {
        let fm = FileManager.default
        for dir in [rootDir, ipcDir, sessionsDir] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }
}
