//
//  SignInCrashRecovery.swift
//  SideStore
//
//  Personal-build addition (2026-12). Licensed under the same AGPL-3.0 terms as SideStore.
//
//  Turns the two known *process-killing* sign-in failures into recoverable states:
//
//  1. On-Device Anisette (ODA) runs Apple's Android ADI libraries inside an emulator
//     (AnisetteKit / unicorn). When it fails it can take the whole process down instead of
//     throwing ("Could not allocate dynamic translator buffer", UC_ERR_READ_PROT; upstream
//     issues #1582, #1452, #1441, #1718). A marker file is written before each ODA call and
//     removed afterwards. If it still exists at the next launch, the previous session died
//     inside ODA, so ODA is switched off and sign-in uses remote anisette servers.
//
//  2. A stored signing certificate (keychain, synchronizable) whose p12 decrypts to invalid DER
//     makes CodeSignKit trap while parsing ("Range requires lowerBound <= upperBound",
//     upstream issue #1630). That happens on every launch / sign-in. If the previous session
//     crashed at the "cert.load" breadcrumb, the stored certificate is cleared so the user can
//     sign in again and a fresh certificate is provisioned.
//
//  Needs proper testing on device.

import Foundation

enum SignInCrashRecovery {
    static let odaAutoDisabledKey = "PersonalBuild.odaAutoDisabledAfterCrash"
    static let certClearedKey = "PersonalBuild.certClearedAfterCrash"

    private static var odaMarkerURL: URL {
        DiagnosticsLog.shared.logsDirectory.appendingPathComponent(".oda-in-flight")
    }

    /// Call at launch, right after DiagnosticsLog.shared.startSession(), before anything
    /// touches CertificateManager.shared or anisette.
    static func handleLaunch(previousCrashStep: String?) {
        let fm = FileManager.default
        if fm.fileExists(atPath: odaMarkerURL.path) {
            try? fm.removeItem(at: odaMarkerURL)
            if UserDefaults.standard.useOnDeviceAnisette {
                UserDefaults.standard.useOnDeviceAnisette = false
                UserDefaults.standard.set(true, forKey: odaAutoDisabledKey)
                DiagnosticsLog.shared.log(.anisette, "Previous session terminated during On-Device Anisette. On-Device Anisette has been turned OFF; remote anisette servers will be used.")
            }
        }

        if let step = previousCrashStep, step.contains("cert.load (") {
            Keychain.shared.signingCertificate = nil
            Keychain.shared.signingCertificatePassword = nil
            UserDefaults.standard.set(true, forKey: certClearedKey)
            DiagnosticsLog.shared.log(.signing, "Previous session crashed while parsing the stored signing certificate. The stored certificate was cleared; sign in again to provision a new one.")
        }
    }

    /// Wraps an On-Device Anisette call with the crash marker.
    static func withODAMarker<T>(_ body: () async throws -> T) async rethrows -> T {
        FileManager.default.createFile(atPath: odaMarkerURL.path, contents: Data("1".utf8))
        DiagnosticsLog.breadcrumb("oda.fetch.begin", category: .anisette)
        defer {
            try? FileManager.default.removeItem(at: odaMarkerURL)
            DiagnosticsLog.breadcrumb("oda.fetch.end", category: .anisette)
        }
        return try await body()
    }

    /// One-shot user-facing explanation for an automatic recovery, if any happened.
    static func consumeRecoveryMessage() -> String? {
        var parts: [String] = []
        if UserDefaults.standard.bool(forKey: odaAutoDisabledKey) {
            UserDefaults.standard.removeObject(forKey: odaAutoDisabledKey)
            parts.append(NSLocalizedString("SideStore closed unexpectedly while generating On-Device Anisette data last time, so On-Device Anisette was turned off. Sign-in will now use remote anisette servers (Settings → User Customizations).", comment: ""))
        }
        if UserDefaults.standard.bool(forKey: certClearedKey) {
            UserDefaults.standard.removeObject(forKey: certClearedKey)
            parts.append(NSLocalizedString("SideStore closed unexpectedly while reading the saved signing certificate, so it was removed. Sign in again to create a new certificate.", comment: ""))
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }
}

/// Bounded wait for work that has no timeout of its own (anisette provisioning).
enum TimeoutError: LocalizedError {
    case timedOut(String, TimeInterval)
    var errorDescription: String? {
        switch self {
        case .timedOut(let what, let seconds):
            return String(format: NSLocalizedString("%@ did not respond within %d seconds. Check your internet connection and LocalDevVPN, or pick a different anisette server in Settings → Anisette Servers, then try again.", comment: ""), what, Int(seconds))
        }
    }
}

private final class ResumeOnce<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }
    @discardableResult
    func resume(_ result: Result<T, Error>) -> Bool {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        guard let c else { return false }
        c.resume(with: result)
        return true
    }
}

/// Unstructured on purpose: a task group would wait for a non-cooperative child (e.g. the
/// anisette emulator) to finish even after cancellation, which defeats the timeout.
func withTimeout<T: Sendable>(_ seconds: TimeInterval, _ what: String, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
        let once = ResumeOnce(continuation)
        let work = Task {
            do { once.resume(.success(try await body())) }
            catch { once.resume(.failure(error)) }
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if once.resume(.failure(TimeoutError.timedOut(what, seconds))) {
                DiagnosticsLog.shared.log(.network, "\(what) timed out after \(Int(seconds))s")
                work.cancel()
            }
        }
    }
}
