import Foundation
import os

/// A log function for one app: every line goes to the unified log, so the
/// installed apps can be watched with
///   log stream --predicate 'subsystem == "io.github.yhirose.retarget"'
/// and to standard error, for runs from a terminal.
public func makeLog(category: String) -> @Sendable (String) -> Void {
    let logger = Logger(subsystem: "io.github.yhirose.retarget", category: category)
    return { message in
        logger.log("\(message, privacy: .public)")
        FileHandle.standardError.write(Data("[\(category)] \(message)\n".utf8))
    }
}
