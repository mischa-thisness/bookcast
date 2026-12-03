import Foundation
import XCTest

/// Changes environment variables for the duration of one test and puts the previous values
/// back afterwards, so tests neither depend on nor disturb the developer's shell environment.
final class EnvironmentGuard {
    /// Every variable the server reads. Tests clear all of them before they start.
    static let serverVariables = [
        "BOOKCAST_CONFIG",
        "BOOKCAST_PORT",
        "BOOKCAST_TOKEN",
        "BOOKCAST_HOST_NAME",
        "BOOKCAST_BUNDLE_ID",
        "BOOKCAST_ADAPTIVE_BITRATE",
        "BOOKCAST_AGENT_TOKEN",
        "BOOKCAST_AGENT_MCP_ENABLED",
        "BOOKCAST_AGENT_ALLOW_INPUT",
        "BOOKCAST_AGENT_ALLOW_CLIPBOARD_READ",
        "DISPLAYPLACER_BIN",
    ]

    private var original: [(name: String, value: String?)] = []

    /// Sets `name` to `value`, or removes it from the environment when `value` is nil.
    func set(_ name: String, _ value: String?) {
        if !original.contains(where: { $0.name == name }) {
            let current = getenv(name).map { String(cString: $0) }
            original.append((name: name, value: current))
        }
        if let value {
            setenv(name, value, 1)
        } else {
            unsetenv(name)
        }
    }

    func clearServerVariables() {
        for name in Self.serverVariables {
            set(name, nil)
        }
    }

    func restore() {
        for entry in original {
            if let value = entry.value {
                setenv(entry.name, value, 1)
            } else {
                unsetenv(entry.name)
            }
        }
        original.removeAll()
    }
}

/// A scratch directory that exists for one test.
struct TemporaryDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bookcast-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

func writeJSON(_ object: [String: Any], to url: URL) throws {
    try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url)
}

func readJSON(at url: URL) throws -> [String: Any] {
    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
    return try XCTUnwrap(object as? [String: Any], "\(url.lastPathComponent) is not a JSON object")
}

func posixPermissions(of url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return try XCTUnwrap((attributes[.posixPermissions] as? NSNumber)?.intValue)
}
