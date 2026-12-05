import AVFoundation
import SwiftUI
import UIKit

enum DebugLog {
    private static let queue = DispatchQueue(label: "orbit.debuglog")

    static var url: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("orbit_debug.log")
    }

    static func log(_ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        queue.async { append(line) }
    }

    static func read() -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    static func clear() {
        queue.async { try? FileManager.default.removeItem(at: url) }
    }

    static func installCrashHandler() {
        NSSetUncaughtExceptionHandler { exception in
            let text = "CRASH \(exception.name.rawValue): \(exception.reason ?? "unknown")\n"
                + exception.callStackSymbols.joined(separator: "\n") + "\n"
            DebugLog.append(text)
        }
    }

    fileprivate static func append(_ text: String) {
        let data = Data(text.utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }
}

