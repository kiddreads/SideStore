//
//  DiagnosticsLog.swift
//  SideStore
//
//  Personal-build addition (2026-12). Licensed under the same AGPL-3.0 terms as SideStore.
//
//  Categorised, redacted, rotating diagnostics log + crash breadcrumbs.
//
//  * Every line written to stdout/stderr (SideStore, SideSign, AnisetteKit, minimuxer, ...)
//    is already captured by ConsoleLog. ConsoleLogger forwards each captured chunk to
//    `DiagnosticsLog.shared.ingest(_:)`, which splits lines, infers a category from the
//    "[Tag]" prefix, redacts secrets, and writes them to os.Logger and to
//    Documents/Logs/sidestore.log (rotated at 2 MB, 5 files kept; visible in Files).
//  * `DiagnosticsLog.breadcrumb("step")` records the last step before a crash. It is kept in a
//    fixed C buffer so the signal handler can write it without allocating, and it is also
//    appended synchronously to the log file (pipe-captured output can be lost on a crash).
//  * `DiagnosticsLog.installCrashHandlers()` installs signal + NSException handlers that write
//    Documents/Logs/crash-pending.log using async-signal-safe calls only, then re-raise.
//    On the next launch the file is renamed to crash-<date>.log and summarised in the log.
//
//  Needs proper testing on device.

import Foundation
import os
import Darwin

public enum LogCategory: String, CaseIterable, Sendable {
    case auth, anisette, signing, install, jit, guestLaunch = "guest-launch", network, general
}

public final class DiagnosticsLog: @unchecked Sendable {
    public static let shared = DiagnosticsLog()

    public static let verboseDefaultsKey = "DiagnosticsVerboseLogging"
    public static var isVerbose: Bool {
        get { UserDefaults.standard.bool(forKey: verboseDefaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: verboseDefaultsKey) }
    }

    static let maxFileSize: UInt64 = 2 * 1024 * 1024
    static let maxFiles = 5
    static let baseName = "sidestore"

    private let queue = DispatchQueue(label: "SideStore.DiagnosticsLog", qos: .utility)
    private var handle: FileHandle?
    private var pending = ""                 // partial line carried between captured chunks
    private let loggers: [LogCategory: Logger]
    private let timestampFormatter: DateFormatter

    public let logsDirectory: URL

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        self.logsDirectory = docs.appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logsDirectory, withIntermediateDirectories: true)

        let subsystem = Bundle.main.bundleIdentifier ?? "SideStore"
        var loggers: [LogCategory: Logger] = [:]
        for category in LogCategory.allCases {
            loggers[category] = Logger(subsystem: subsystem, category: category.rawValue)
        }
        self.loggers = loggers

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        self.timestampFormatter = formatter
    }

    public var currentLogURL: URL { logsDirectory.appendingPathComponent("\(Self.baseName).log") }
    var crashPendingURL: URL { logsDirectory.appendingPathComponent("crash-pending.log") }
    var breadcrumbURL: URL { logsDirectory.appendingPathComponent("breadcrumb.txt") }

    // MARK: Public API

    /// Log a message directly (in addition to the captured console stream).
    public func log(_ category: LogCategory, _ message: @autoclosure () -> String, verbose: Bool = false) {
        if verbose && !Self.isVerbose { return }
        let text = Redactor.redact(message())
        queue.async { self.write(category: category, level: verbose ? "V" : "I", text: text) }
    }

    /// Called by ConsoleLogger for every captured stdout/stderr chunk.
    public func ingest(_ data: Data, isError: Bool) {
        guard let chunk = String(data: data, encoding: .utf8), !chunk.isEmpty else { return }
        queue.async {
            var buffer = self.pending + chunk
            var lines = buffer.components(separatedBy: "\n")
            buffer = lines.removeLast()            // keep trailing partial line
            self.pending = buffer.count > 64 * 1024 ? "" : buffer
            for line in lines where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                // "[V]" lines come from verbose loggers; drop them unless verbose diagnostics is on.
                let isVerboseLine = line.contains(" [V]: ")
                if isVerboseLine && !Self.isVerbose { continue }
                let category = Self.inferCategory(from: line)
                self.write(category: category, level: isError ? "E" : (isVerboseLine ? "V" : "I"),
                           text: Redactor.redact(line))
            }
        }
    }

    public func flush() {
        queue.sync { try? self.handle?.synchronize() }
    }

    // MARK: Breadcrumbs

    public static func breadcrumb(_ step: String, category: LogCategory = .general) {
        CrashReporter.setBreadcrumb("\(category.rawValue): \(step)")
        let line = "BREADCRUMB \(category.rawValue): \(Redactor.redact(step))"
        // Synchronous so the last step survives a crash that follows immediately.
        shared.queue.sync {
            shared.write(category: category, level: "B", text: line)
            try? shared.handle?.synchronize()
            try? line.write(to: shared.breadcrumbURL, atomically: false, encoding: .utf8)
        }
    }

    // MARK: Lifecycle

    /// Call as early as possible at launch (before anything touches certificates/anisette).
    /// Returns the breadcrumb of the previous crashed session, if any.
    @discardableResult
    public func startSession() -> String? {
        let fm = FileManager.default
        var previousCrashStep: String?
        let pendingSize = (try? fm.attributesOfItem(atPath: crashPendingURL.path)[.size] as? UInt64) ?? 0
        if pendingSize == 0 {
            try? fm.removeItem(at: crashPendingURL)
        } else {
            let contents = (try? String(contentsOf: crashPendingURL, encoding: .utf8)) ?? ""
            let stamp = Self.fileStamp()
            let archived = logsDirectory.appendingPathComponent("crash-\(stamp).log")
            try? fm.moveItem(at: crashPendingURL, to: archived)
            previousCrashStep = contents.components(separatedBy: "\n")
                .first(where: { $0.hasPrefix("Last step: ") })?
                .replacingOccurrences(of: "Last step: ", with: "")
            pruneCrashFiles()
        }
        queue.sync {
            self.write(category: .general, level: "I", text: "========== Session start \(Bundle.main.bundleIdentifier ?? "") \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "") (\(Bundle.main.infoDictionary?["CFBundleVersion"] ?? "")) ==========")
            if let step = previousCrashStep {
                self.write(category: .general, level: "E", text: "Previous session CRASHED. Last step: \(step). Details archived in Logs/crash-*.log")
            }
        }
        CrashReporter.install(crashFilePath: crashPendingURL.path)
        return previousCrashStep
    }

    public func allLogFiles() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: logsDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { ["log", "txt"].contains($0.pathExtension) }
            .sorted { (a, b) in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da > db
            }
    }

    public func clearLogs() {
        queue.sync {
            try? self.handle?.close()
            self.handle = nil
            for url in (try? FileManager.default.contentsOfDirectory(at: logsDirectory, includingPropertiesForKeys: nil)) ?? [] {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    // MARK: Internals (queue only)

    private func write(category: LogCategory, level: String, text: String) {
        switch level {
        case "E": loggers[category]?.error("\(text, privacy: .public)")
        case "V": loggers[category]?.debug("\(text, privacy: .public)")
        default:  loggers[category]?.info("\(text, privacy: .public)")
        }
        let line = "\(timestampFormatter.string(from: Date())) [\(level)] [\(category.rawValue)] \(text)\n"
        guard let data = line.data(using: .utf8) else { return }
        rotateIfNeeded(adding: UInt64(data.count))
        if handle == nil { openHandle() }
        try? handle?.write(contentsOf: data)
    }

    private func openHandle() {
        let url = currentLogURL
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
    }

    private func rotateIfNeeded(adding bytes: UInt64) {
        let fm = FileManager.default
        let size = (try? fm.attributesOfItem(atPath: currentLogURL.path)[.size] as? UInt64) ?? 0
        guard size + bytes > Self.maxFileSize else { return }
        try? handle?.close()
        handle = nil
        let oldest = logsDirectory.appendingPathComponent("\(Self.baseName).\(Self.maxFiles - 1).log")
        try? fm.removeItem(at: oldest)
        for index in stride(from: Self.maxFiles - 2, through: 1, by: -1) {
            let src = logsDirectory.appendingPathComponent("\(Self.baseName).\(index).log")
            let dst = logsDirectory.appendingPathComponent("\(Self.baseName).\(index + 1).log")
            if fm.fileExists(atPath: src.path) { try? fm.moveItem(at: src, to: dst) }
        }
        try? fm.moveItem(at: currentLogURL, to: logsDirectory.appendingPathComponent("\(Self.baseName).1.log"))
    }

    private func pruneCrashFiles() {
        let crashes = allLogFiles().filter { $0.lastPathComponent.hasPrefix("crash-") && $0.lastPathComponent != "crash-pending.log" }
        for url in crashes.dropFirst(10) { try? FileManager.default.removeItem(at: url) }
    }

    static func fileStamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date())
    }

    static func inferCategory(from line: String) -> LogCategory {
        let l = line.lowercased()
        if l.contains("anisette") || l.contains("[adi") || l.contains("[emulator]") || l.contains("oda") && l.contains("[") { return .anisette }
        if l.contains("signin") || l.contains("[auth") || l.contains("sidesign] auth") || l.contains("grandslam") || l.contains("2fa") || l.contains("authenticat") { return .auth }
        if l.contains("jit") || l.contains("debugserver") || l.contains("ddi") { return .jit }
        if l.contains("sign") || l.contains("certificate") || l.contains("profile") || l.contains("resign") { return .signing }
        if l.contains("install") || l.contains("refresh") || l.contains("minimuxer") || l.contains("afc") { return .install }
        if l.contains("http") || l.contains("urlsession") || l.contains("nsurlerror") || l.contains("vpn") || l.contains("network") { return .network }
        return .general
    }
}

// MARK: - Redaction

public enum Redactor {
    // key = value / "key": "value" / key: value, for sensitive keys
    private static let keyValue = try! NSRegularExpression(
        pattern: #"(?i)("?(?:[A-Za-z0-9_\-]*(?:password|passwd|token|secret|cookie|p12|privatekey|private_key|adsid|dsid|session[_-]?key|X-Apple-I-MD(?:-M|-LU|-RINFO)?|X-Mme-Device-Id|X-Apple-I-SRL-NO|machineID|oneTimePassword|localUserID|routingInfo|adi\.pb|spim|cpim|ptm|tk|M1|M2|GsIdmsToken|idmsToken|X-Apple-GS-Token|X-Apple-Identity-Token|authToken))"?\s*[:=]\s*)("[^"]*"|'[^']*'|[^\s,;}\])]+)"#)
    private static let email = try! NSRegularExpression(pattern: #"([A-Za-z0-9._%+\-])[A-Za-z0-9._%+\-]*(@[A-Za-z0-9.\-]+\.[A-Za-z]{2,})"#)
    private static let longBase64 = try! NSRegularExpression(pattern: #"[A-Za-z0-9+/]{40,}={0,2}"#)
    private static let longHex = try! NSRegularExpression(pattern: #"\b[0-9a-fA-F]{48,}\b"#)

    public static func redact(_ input: String) -> String {
        var s = input
        s = replace(keyValue, in: s, template: "$1<redacted>")
        s = replace(email, in: s, template: "$1***$2")
        s = redactBlobs(in: s)
        s = replace(longHex, in: s, template: "<redacted-hex>")
        return s
    }

    /// Long base64-looking runs are redacted, but file paths (many '/') are kept readable.
    private static func redactBlobs(in s: String) -> String {
        let ns = s as NSString
        var result = s
        for match in longBase64.matches(in: s, range: NSRange(location: 0, length: ns.length)).reversed() {
            let run = ns.substring(with: match.range)
            let slashes = run.filter { $0 == "/" }.count
            guard slashes * 16 < run.count else { continue }
            if let r = Range(match.range, in: result) { result.replaceSubrange(r, with: "<redacted-blob>") }
        }
        return result
    }

    public static func redact(data: Data) -> Data {
        guard let s = String(data: data, encoding: .utf8) else { return data }
        return redact(s).data(using: .utf8) ?? data
    }

    private static func replace(_ regex: NSRegularExpression, in s: String, template: String) -> String {
        regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }
}

// MARK: - Crash reporter (async-signal-safe paths only inside handlers)

private let breadcrumbCapacity = 512
private nonisolated(unsafe) var crashFD: Int32 = -1
private nonisolated(unsafe) let breadcrumbBuffer: UnsafeMutablePointer<CChar> = {
    let p = UnsafeMutablePointer<CChar>.allocate(capacity: breadcrumbCapacity)
    p.initialize(repeating: 0, count: breadcrumbCapacity)
    return p
}()
// Preallocated so the signal handler never allocates.
private nonisolated(unsafe) let signalNumberBuffer: UnsafeMutablePointer<CChar> = {
    let p = UnsafeMutablePointer<CChar>.allocate(capacity: 16)
    p.initialize(repeating: 0, count: 16)
    return p
}()
private nonisolated(unsafe) let backtraceFrames: UnsafeMutablePointer<UnsafeMutableRawPointer?> = {
    let p = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 128)
    p.initialize(repeating: nil, count: 128)
    return p
}()
private nonisolated(unsafe) var previousExceptionHandler: (@convention(c) (NSException) -> Void)?

private func writeRaw(_ fd: Int32, _ cString: UnsafePointer<CChar>) {
    _ = Darwin.write(fd, cString, strlen(cString))
}

private func diagnosticsSignalHandler(_ sig: Int32) {
    let fd = crashFD
    if fd >= 0 {
        writeRaw(fd, "\n===== FATAL SIGNAL =====\nSignal: ")
        // itoa into the preallocated buffer
        var value = sig < 0 ? 0 : sig
        var index = 14
        signalNumberBuffer[15] = 0
        repeat {
            signalNumberBuffer[index] = CChar(48 + value % 10)
            value /= 10
            index -= 1
        } while value > 0 && index >= 0
        writeRaw(fd, signalNumberBuffer.advanced(by: index + 1))
        writeRaw(fd, "\nLast step: ")
        writeRaw(fd, breadcrumbBuffer)
        writeRaw(fd, "\nBacktrace:\n")
        let count = backtrace(backtraceFrames, 128)
        backtrace_symbols_fd(backtraceFrames, count, fd)
        fsync(fd)
    }
    signal(sig, SIG_DFL)
    raise(sig)
}

enum CrashReporter {
    static func setBreadcrumb(_ text: String) {
        // Copy into the fixed buffer; a torn read from the signal handler is acceptable.
        text.utf8CString.withUnsafeBufferPointer { src in
            let n = min(max(src.count - 1, 0), breadcrumbCapacity - 1)
            for i in 0..<n { breadcrumbBuffer[i] = src[i] }
            breadcrumbBuffer[n] = 0
        }
    }

    /// startSession() archives a non-empty crash-pending.log before calling this, so an empty
    /// file here simply means "no crash yet in this session".
    static func install(crashFilePath: String) {
        if crashFD < 0 {
            crashFD = open(crashFilePath, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0o644)
        }

        for sig in [SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT, SIGFPE] {
            var action = sigaction()
            action.__sigaction_u.__sa_handler = diagnosticsSignalHandler
            sigemptyset(&action.sa_mask)
            action.sa_flags = 0
            sigaction(sig, &action, nil)
        }

        previousExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { exception in
            let text = """

            ===== UNCAUGHT NSEXCEPTION =====
            Name: \(exception.name.rawValue)
            Reason: \(Redactor.redact(exception.reason ?? "nil"))
            Last step: \(String(cString: breadcrumbBuffer))
            Stack:
            \(exception.callStackSymbols.joined(separator: "\n"))

            """
            if crashFD >= 0 {
                text.withCString { writeRaw(crashFD, $0) }
                fsync(crashFD)
            }
            previousExceptionHandler?(exception)
        }
    }
}
