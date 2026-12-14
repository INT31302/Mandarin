import AppKit
import CryptoKit
import Foundation
import Observation
import SwiftUI

struct SemanticVersion: Comparable, Sendable, Equatable {
    let major: Int
    let minor: Int
    let patch: Int
    let prerelease: [String]

    init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
        let withoutBuild = stripped.split(separator: "+", maxSplits: 1).first.map(String.init) ?? stripped
        let parts = withoutBuild.split(separator: "-", maxSplits: 1).map(String.init)
        let core = parts[0].split(separator: ".").compactMap { Int($0) }
        guard !core.isEmpty, core.count <= 3 else { return nil }
        self.major = core[0]
        self.minor = core.count > 1 ? core[1] : 0
        self.patch = core.count > 2 ? core[2] : 0
        self.prerelease = parts.count > 1 ? parts[1].split(separator: ".").map(String.init) : []
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }
        for (l, r) in zip(lhs.prerelease, rhs.prerelease) {
            if l == r { continue }
            if let li = Int(l), let ri = Int(r) { return li < ri }
            return l < r
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

struct OTAReleaseInfo: Sendable, Equatable {
    let tagName: String
    let version: String
    let title: String
    let notes: String
    let htmlURL: URL
    let dmgName: String?
    let dmgDownloadURL: URL?
    let sha256DownloadURL: URL?
}

@MainActor
@Observable
final class AppUpdater {
    enum State: Equatable {
        case idle
        case checking
        case upToDate(Date)
        case available(OTAReleaseInfo)
        case downloading(OTAReleaseInfo, Double)
        case installing(OTAReleaseInfo, String)
        case openedDMG(OTAReleaseInfo, URL)
        case error(String)
    }

    static let shared = AppUpdater()

    let repository = "INT31302/Mandarin"
    let appName = "Mandarin"

    private let autoCheckKey = "ota.autoCheckEnabled"
    private let lastCheckedKey = "ota.lastCheckedAt"
    private let checkInterval: TimeInterval = 12 * 60 * 60

    var state: State = .idle
    var autoCheckEnabled: Bool {
        didSet { UserDefaults.standard.set(autoCheckEnabled, forKey: autoCheckKey) }
    }

    private var activeTask: Task<Void, Never>?

    var currentVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.1.0"
    }

    var currentBuild: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "1"
    }

    var displayVersion: String {
        "v\(currentVersion) (\(currentBuild))"
    }

    var shortVersionLabel: String {
        "v\(currentVersion)"
    }

    var availableRelease: OTAReleaseInfo? {
        switch state {
        case .available(let info), .downloading(let info, _), .installing(let info, _), .openedDMG(let info, _):
            return info
        default:
            return nil
        }
    }

    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .installing:
            return true
        default:
            return false
        }
    }

    var releasesPageURL: URL {
        URL(string: "https://github.com/\(repository)/releases")!
    }

    private init() {
        if UserDefaults.standard.object(forKey: autoCheckKey) == nil {
            UserDefaults.standard.set(true, forKey: autoCheckKey)
        }
        self.autoCheckEnabled = UserDefaults.standard.bool(forKey: autoCheckKey)
    }

    func checkForUpdatesIfNeeded() {
        guard autoCheckEnabled else { return }
        if let last = UserDefaults.standard.object(forKey: lastCheckedKey) as? Date,
           Date().timeIntervalSince(last) < checkInterval {
            return
        }
        checkForUpdates(userInitiated: false)
    }

    func checkForUpdates(userInitiated: Bool = true) {
        guard !isBusy else { return }
        activeTask?.cancel()
        if userInitiated {
            state = .checking
        }
        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let release = try await self.fetchLatestRelease()
                UserDefaults.standard.set(Date(), forKey: self.lastCheckedKey)
                let current = SemanticVersion(self.currentVersion)
                let latest = SemanticVersion(release.version)
                if let current, let latest, latest > current {
                    self.state = .available(release)
                } else if userInitiated {
                    self.state = .upToDate(Date())
                }
            } catch is CancellationError {
                if userInitiated { self.state = .idle }
            } catch {
                if userInitiated {
                    self.state = .error(error.localizedDescription)
                }
            }
        }
    }

    func downloadAndInstall(_ release: OTAReleaseInfo) {
        guard !isBusy else { return }
        guard let dmgURL = release.dmgDownloadURL, let dmgName = release.dmgName else {
            NSWorkspace.shared.open(release.htmlURL)
            return
        }

        activeTask?.cancel()
        state = .downloading(release, 0)
        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let downloadedDMG = try await self.downloadFile(from: dmgURL, fileName: dmgName) { [weak self] progress in
                    Task { @MainActor in
                        self?.state = .downloading(release, progress)
                    }
                }

                if let shaURL = release.sha256DownloadURL {
                    self.state = .installing(release, "Verifying SHA-256 checksum…")
                    try await self.verifyChecksum(dmgFile: downloadedDMG, sha256URL: shaURL)
                }

                self.state = .installing(release, "Preparing update package…")
                let expectedBundleID = Bundle.main.bundleIdentifier
                let currentBundleURL = Bundle.main.bundleURL
                let appName = self.appName

                let result = try await Task.detached(priority: .userInitiated) {
                    try Self.prepareInstallation(
                        dmgFile: downloadedDMG,
                        expectedAppName: appName,
                        expectedBundleID: expectedBundleID,
                        currentBundleURL: currentBundleURL
                    )
                }.value

                switch result {
                case .stagedForSwap(let swapScriptURL):
                    self.state = .installing(release, "Installing and relaunching…")
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/bin/sh")
                    proc.arguments = [swapScriptURL.path]
                    try proc.run()
                    try? await Task.sleep(for: .milliseconds(250))
                    NSApp.terminate(nil)

                case .openDMGManually(let dmgFile):
                    NSWorkspace.shared.open(dmgFile)
                    self.state = .openedDMG(release, dmgFile)
                }
            } catch is CancellationError {
                self.state = .available(release)
            } catch {
                self.state = .error(error.localizedDescription)
            }
        }
    }

    func openReleasesPage() {
        NSWorkspace.shared.open(availableRelease?.htmlURL ?? releasesPageURL)
    }

    // MARK: - Networking

    private struct GitHubReleaseDTO: Decodable {
        struct Asset: Decodable {
            let name: String
            let browserDownloadURL: URL
            let url: URL
            let size: Int

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadURL = "browser_download_url"
                case url
                case size
            }
        }

        let tagName: String
        let name: String?
        let body: String?
        let htmlURL: URL
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name
            case body
            case htmlURL = "html_url"
            case assets
        }
    }

    private func makeRequest(url: URL, accept: String) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("\(appName)/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func fetchLatestRelease() async throws -> OTAReleaseInfo {
        guard let url = URL(string: "https://api.github.com/repos/\(repository)/releases/latest") else {
            throw OTAError.invalidURL
        }
        let request = makeRequest(url: url, accept: "application/vnd.github+json")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw OTAError.network("Could not read server response.")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw OTAError.network("Update server error (HTTP \(http.statusCode))")
        }

        let dto = try JSONDecoder().decode(GitHubReleaseDTO.self, from: data)
        let dmgAsset = dto.assets.first { $0.name.lowercased().hasSuffix(".dmg") }
        let shaAsset = dto.assets.first { $0.name.lowercased().hasSuffix(".dmg.sha256") }
        let version = dto.tagName.hasPrefix("v") ? String(dto.tagName.dropFirst()) : dto.tagName

        return OTAReleaseInfo(
            tagName: dto.tagName,
            version: version,
            title: dto.name ?? dto.tagName,
            notes: dto.body ?? "",
            htmlURL: dto.htmlURL,
            dmgName: dmgAsset?.name,
            dmgDownloadURL: dmgAsset?.browserDownloadURL,
            sha256DownloadURL: shaAsset?.browserDownloadURL
        )
    }

    private func downloadFile(
        from url: URL,
        fileName: String,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let request = makeRequest(url: url, accept: "application/octet-stream")
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw OTAError.network("Failed to download update package.")
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ota-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let destination = tempDir.appendingPathComponent(fileName)
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        let expectedLength = http.expectedContentLength
        var received: Int64 = 0
        var buffer = Data()
        buffer.reserveCapacity(64 * 1024)
        var lastReported: Double = -1

        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 64 * 1024 {
                try handle.write(contentsOf: buffer)
                received += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                if expectedLength > 0 {
                    let progress = min(1.0, Double(received) / Double(expectedLength))
                    if progress - lastReported >= 0.02 {
                        lastReported = progress
                        onProgress(progress)
                    }
                }
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
        }
        onProgress(1.0)
        return destination
    }

    private func verifyChecksum(dmgFile: URL, sha256URL: URL) async throws {
        let request = makeRequest(url: sha256URL, accept: "application/octet-stream")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8),
              let expected = text.split(whereSeparator: { $0.isWhitespace }).first.map({ String($0).lowercased() }),
              expected.count == 64 else {
            throw OTAError.checksum("Could not fetch checksum file.")
        }

        let computed = try await Task.detached(priority: .userInitiated) {
            let fileData = try Data(contentsOf: dmgFile, options: .mappedIfSafe)
            let digest = SHA256.hash(data: fileData)
            return digest.map { String(format: "%02x", $0) }.joined()
        }.value

        guard computed == expected else {
            try? FileManager.default.removeItem(at: dmgFile)
            throw OTAError.checksum("Downloaded DMG SHA-256 checksum mismatch.")
        }
    }

    // MARK: - Installation Helpers

    private enum InstallPreparationResult: Sendable {
        case stagedForSwap(URL)
        case openDMGManually(URL)
    }

    private nonisolated static func prepareInstallation(
        dmgFile: URL,
        expectedAppName: String,
        expectedBundleID: String?,
        currentBundleURL: URL
    ) throws -> InstallPreparationResult {
        guard isReplaceableInstallLocation(currentBundleURL) else {
            return .openDMGManually(dmgFile)
        }

        let attachResult = try runProcess(
            "/usr/bin/hdiutil",
            arguments: ["attach", "-nobrowse", "-readonly", "-plist", dmgFile.path]
        )
        guard attachResult.status == 0 else {
            return .openDMGManually(dmgFile)
        }

        guard let plist = try? PropertyListSerialization.propertyList(from: attachResult.stdout, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let mountPointPath = entities.compactMap({ $0["mount-point"] as? String }).first else {
            return .openDMGManually(dmgFile)
        }

        defer {
            _ = try? runProcess("/usr/bin/hdiutil", arguments: ["detach", "-force", mountPointPath])
        }

        let mountURL = URL(fileURLWithPath: mountPointPath, isDirectory: true)
        let contents = (try? FileManager.default.contentsOfDirectory(at: mountURL, includingPropertiesForKeys: nil)) ?? []
        let mountedApp = contents.first { $0.lastPathComponent == "\(expectedAppName).app" }
            ?? contents.first { $0.pathExtension == "app" }

        guard let sourceApp = mountedApp else {
            throw OTAError.install("App bundle not found inside DMG.")
        }

        if let expectedBundleID,
           let newBundleID = Bundle(url: sourceApp)?.bundleIdentifier,
           newBundleID != expectedBundleID {
            throw OTAError.install("Updated app bundle identifier does not match.")
        }

        let verifyResult = try runProcess("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", sourceApp.path])
        guard verifyResult.status == 0 else {
            throw OTAError.install("Code signature verification failed for updated app.")
        }

        let stageDir = FileManager.default.temporaryDirectory.appendingPathComponent("ota-stage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        let stagedApp = stageDir.appendingPathComponent(currentBundleURL.lastPathComponent)

        let dittoResult = try runProcess("/usr/bin/ditto", arguments: [sourceApp.path, stagedApp.path])
        guard dittoResult.status == 0 else {
            throw OTAError.install("Failed to stage updated app bundle.")
        }

        let pid = ProcessInfo.processInfo.processIdentifier
        let scriptURL = stageDir.appendingPathComponent("apply-update.sh")
        let targetPath = shellQuoted(currentBundleURL.path)
        let stagedPath = shellQuoted(stagedApp.path)
        let stageDirPath = shellQuoted(stageDir.path)
        let dmgDirPath = shellQuoted(dmgFile.deletingLastPathComponent().path)
        let backupPath = shellQuoted(currentBundleURL.path + ".ota-backup")

        let script = """
        #!/bin/sh
        set -eu
        PID=\(pid)
        TARGET=\(targetPath)
        STAGED=\(stagedPath)
        BACKUP=\(backupPath)
        STAGE_DIR=\(stageDirPath)
        DMG_DIR=\(dmgDirPath)

        i=0
        while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 60 ]; do
          sleep 0.25
          i=$((i + 1))
        done

        rm -rf "$BACKUP"
        if [ -d "$TARGET" ]; then
          mv "$TARGET" "$BACKUP"
        fi

        if mv "$STAGED" "$TARGET"; then
          /usr/bin/xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true
          rm -rf "$BACKUP" "$STAGE_DIR" "$DMG_DIR"
          /usr/bin/open -n "$TARGET"
        else
          if [ -d "$BACKUP" ]; then
            mv "$BACKUP" "$TARGET" || true
          fi
          rm -rf "$STAGE_DIR" "$DMG_DIR"
          exit 1
        fi
        """

        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        return .stagedForSwap(scriptURL)
    }

    private nonisolated static func isReplaceableInstallLocation(_ bundleURL: URL) -> Bool {
        let path = bundleURL.path
        guard bundleURL.pathExtension == "app" else { return false }
        if path.hasPrefix("/Volumes/") || path.contains("/DerivedData/") || path.contains("/.build/") || path.contains("/AppTranslocation/") {
            return false
        }
        let parent = bundleURL.deletingLastPathComponent().path
        return FileManager.default.isWritableFile(atPath: parent)
    }

    private nonisolated static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private nonisolated static func runProcess(_ executable: String, arguments: [String]) throws -> (status: Int32, stdout: Data, stderr: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        let stdout = outPipe.fileHandleForReading.readDataToEndOfFile()
        let stderr = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, stdout, stderr)
    }
}

private enum OTAError: LocalizedError {
    case invalidURL
    case network(String)
    case checksum(String)
    case install(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL: "Invalid update URL."
        case .network(let msg), .checksum(let msg), .install(let msg): msg
        }
    }
}

struct UpdateSettingsSection: View {
    @Bindable var updater: AppUpdater

    var body: some View {
        Section("Software Update") {
            LabeledContent("Current version", value: updater.displayVersion)
            Toggle("Check for updates automatically", isOn: $updater.autoCheckEnabled)

            switch updater.state {
            case .idle:
                EmptyView()
            case .checking:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking for updates…")
                        .foregroundStyle(.secondary)
                }
            case .upToDate(let date):
                Text("You're up to date. (Checked \(date.formatted(date: .omitted, time: .shortened)))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .available(let release):
                VStack(alignment: .leading, spacing: 6) {
                    Label("Version \(release.tagName) is available", systemImage: "arrow.down.circle.fill")
                        .foregroundStyle(Color.accentColor)
                        .font(.callout.weight(.semibold))
                    if !release.notes.isEmpty {
                        Text(release.notes)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(5)
                    }
                }
            case .downloading(let release, let progress):
                ProgressView(value: progress) {
                    Text("Downloading \(release.tagName)… (\(Int(progress * 100))%)")
                        .font(.caption)
                }
            case .installing(_, let status):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            case .openedDMG(let release, _):
                Text("Opened \(release.tagName) DMG. Drag Mandarin.app into Applications to update.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .error(let message):
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                if case .available(let release) = updater.state {
                    Button("Install & Relaunch") {
                        updater.downloadAndInstall(release)
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("Check for Updates") {
                        updater.checkForUpdates(userInitiated: true)
                    }
                    .disabled(updater.isBusy)
                }

                Spacer()

                Button("Release Notes") {
                    updater.openReleasesPage()
                }
                .buttonStyle(.link)
            }
        }
    }
}
