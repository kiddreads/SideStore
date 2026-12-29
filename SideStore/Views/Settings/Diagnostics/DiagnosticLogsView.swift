//
//  DiagnosticLogsView.swift
//  SideStore
//
//  Personal-build addition (2026-12). Licensed under the same AGPL-3.0 terms as SideStore.
//
//  Lists Documents/Logs (also visible in the Files app), shows a file, exports/shares
//  files, clears logs and toggles verbose diagnostics. iOS 15 compatible (no ShareLink).
//

import SwiftUI
import UIKit
import SideSign

struct DiagnosticLogsView: View {
    @State private var files: [URL] = []
    @State private var verbose: Bool = DiagnosticsLog.isVerbose
    @State private var shareItems: [URL] = []
    @State private var isSharing = false
    @State private var confirmClear = false

    var body: some View {
        List {
            Section(footer: Text("Logs are stored in Files → On My iPad → SideStore → Logs. Passwords, tokens and anisette values are redacted before they are written.")) {
                Toggle("Verbose diagnostics", isOn: Binding(
                    get: { verbose },
                    set: { newValue in
                        verbose = newValue
                        DiagnosticsLog.isVerbose = newValue
                        // Also turn on the existing SideStore/SideSign verbose streams so the
                        // diagnostics log actually receives the detailed lines.
                        UserDefaults.standard.isSideStoreVerboseLoggingEnabled = newValue
                        SideStoreLogging.setLogging(newValue)
                        UserDefaults.standard.isAltSignVerboseLoggingEnabled = newValue
                        AltSign.setLogging(newValue)
                        DiagnosticsLog.shared.log(.general, "Verbose diagnostics \(newValue ? "enabled" : "disabled")")
                    }
                ))
                SwiftUI.Button("Share All Logs") {
                    DiagnosticsLog.shared.flush()
                    shareItems = DiagnosticsLog.shared.allLogFiles()
                    isSharing = !shareItems.isEmpty
                }
                SwiftUI.Button("Clear Logs", role: .destructive) { confirmClear = true }
            }

            Section(header: Text("Files")) {
                if files.isEmpty {
                    Text("No logs yet").foregroundColor(.secondary)
                }
                ForEach(files, id: \.self) { url in
                    NavigationLink(destination: DiagnosticLogFileView(url: url)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(url.lastPathComponent)
                                .foregroundColor(url.lastPathComponent.hasPrefix("crash-") ? .red : .primary)
                            Text(Self.sizeString(for: url)).font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("Diagnostic Logs")
        .onAppear(perform: reload)
        .sheet(isPresented: $isSharing) { ActivityView(items: shareItems) }
        .alert(isPresented: $confirmClear) {
            Alert(title: Text("Clear all diagnostic logs?"),
                  primaryButton: .destructive(Text("Clear")) { DiagnosticsLog.shared.clearLogs(); reload() },
                  secondaryButton: .cancel())
        }
    }

    private func reload() {
        DiagnosticsLog.shared.flush()
        files = DiagnosticsLog.shared.allLogFiles()
    }

    static func sizeString(for url: URL) -> String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }
}

struct DiagnosticLogFileView: View {
    let url: URL
    @State private var text = ""
    @State private var isSharing = false

    var body: some View {
        ScrollView {
            Text(text)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
        }
        .navigationTitle(url.lastPathComponent)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                SwiftUI.Button { isSharing = true } label: { Image(systemName: "square.and.arrow.up") }
            }
        }
        .sheet(isPresented: $isSharing) { ActivityView(items: [url]) }
        .onAppear(perform: load)
    }

    private func load() {
        // Show at most the last 512 KB to keep the view responsive.
        guard let handle = try? FileHandle(forReadingFrom: url) else { text = "Unable to open file."; return }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let window: UInt64 = 512 * 1024
        try? handle.seek(toOffset: size > window ? size - window : 0)
        let data = (try? handle.readToEnd()) ?? Data()
        text = (size > window ? "… (showing last 512 KB)\n" : "") + (String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self))
    }
}

private struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
