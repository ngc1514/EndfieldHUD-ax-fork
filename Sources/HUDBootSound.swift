import AVFoundation
import Foundation

enum HUDBootSoundError: LocalizedError {
    case tooLarge, unreadable, persistence(String)

    var errorDescription: String? {
        switch self {
        case .tooLarge:
            return L10n.text("File too big (must be less than 10 MB)", "文件过大（必须小于 10 MB）")
        case .unreadable:
            return L10n.text("Choose a readable MP3 or WAV file", "请选择可读取的 MP3 或 WAV 文件")
        case .persistence(let detail):
            return L10n.text("The boot sound could not be saved: ", "无法保存启动音效：") + detail
        }
    }
}

/// Keeps the app's single copy of the boot sound in its own folder. Names from
/// user defaults reach the file system only through `url(for:)`.
final class HUDBootSoundStore {
    /// Imported files must be strictly smaller than this.
    static let maximumBytes = 10_000_000
    static let allowedExtensions: Set<String> = ["mp3", "wav"]
    static let shared = HUDBootSoundStore(directory: applicationDirectory())
    private static let diagnosticDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("EndfieldHUD-BootSound-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)

    private let directory: URL

    init(directory: URL) { self.directory = directory }

    static func applicationDirectory() -> URL {
        if CommandLine.arguments.contains(where: {
            $0 == "--ui-test" || $0.hasSuffix("smoke-test") || $0.hasPrefix("--render-")
        }) { return diagnosticDirectory }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return support.appendingPathComponent("EndfieldCharge/BootSound", isDirectory: true)
    }

    /// Copies a chosen MP3 or WAV file into the store and returns its name. The
    /// source is only read. A failure leaves the store's previous file in place.
    func importFile(from source: URL) throws -> String {
        guard source.isFileURL else { throw HUDBootSoundError.unreadable }
        let scoped = source.startAccessingSecurityScopedResource()
        defer {
            if scoped { source.stopAccessingSecurityScopedResource() }
        }

        // Reads the size from file metadata, so a large file is never opened.
        guard let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize else {
            throw HUDBootSoundError.unreadable
        }
        if size >= Self.maximumBytes { throw HUDBootSoundError.tooLarge }

        if !Self.allowedExtensions.contains(source.pathExtension.lowercased()) {
            throw HUDBootSoundError.unreadable
        }

        // A source inside the store would be deleted by the cleanup below.
        if isInsideStore(source) { throw HUDBootSoundError.unreadable }

        do {
            _ = try AVAudioPlayer(contentsOf: source)
        } catch {
            throw HUDBootSoundError.unreadable
        }

        let fileManager = FileManager.default
        let fileName = source.lastPathComponent
        let temporary = directory.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: false)
        let destination = directory.appendingPathComponent(fileName, isDirectory: false)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try fileManager.copyItem(at: source, to: temporary)
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try fileManager.moveItem(at: temporary, to: destination)
            }
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw HUDBootSoundError.persistence(error.localizedDescription)
        }

        // Removes the previous file and any leftovers from an interrupted import.
        if let items = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for item in items where item.lastPathComponent != fileName {
                try? fileManager.removeItem(at: item)
            }
        }
        return fileName
    }

    private func isInsideStore(_ source: URL) -> Bool {
        let sourceComponents = source.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let storeComponents = directory.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        if sourceComponents.count <= storeComponents.count { return false }
        return Array(sourceComponents.prefix(storeComponents.count)) == storeComponents
    }

    /// Resolves a stored name to a file inside the store. Returns nil for names
    /// that could point outside it, and for dot names, which the import reserves.
    func url(for fileName: String?) -> URL? {
        guard let fileName, !fileName.isEmpty else { return nil }
        if fileName.contains("/") || fileName.hasPrefix(".") { return nil }
        return directory.appendingPathComponent(fileName, isDirectory: false)
    }

    func fileExists(_ fileName: String?) -> Bool {
        guard let url = url(for: fileName) else { return false }
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
        return values?.isRegularFile == true
    }

    /// Deletes the store's contents, including hidden leftovers, but never the
    /// folder itself or anything outside it.
    func removeAll() {
        let fileManager = FileManager.default
        guard let items = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for item in items {
            try? fileManager.removeItem(at: item)
        }
    }
}

/// Plays the stored boot sound once. It shows no UI and writes no settings;
/// the caller decides what each outcome means.
final class HUDBootSoundPlayer {
    enum Outcome { case played, noFile, missing, unreadable }

    private let store: HUDBootSoundStore
    private var player: AVAudioPlayer?

    init(store: HUDBootSoundStore = .shared) { self.store = store }

    /// Stops any current sound first, so a second call restarts from the beginning.
    @discardableResult
    func play(fileName: String?) -> Outcome {
        stop()
        guard let fileName else { return .noFile }
        guard let url = store.url(for: fileName), store.fileExists(fileName) else { return .missing }
        guard let next = try? AVAudioPlayer(contentsOf: url) else { return .unreadable }
        next.numberOfLoops = 0
        next.volume = 1
        if !next.play() { return .unreadable }
        // The strong reference keeps the sound playing after this call returns.
        player = next
        return .played
    }

    func stop() {
        player?.stop()
        player = nil
    }
}

extension HUDSettingsController {
    /// The copied file is gone: go back to no file and let the row say so.
    /// The boot trigger, the play button and the System row all call this.
    func markBootSoundMissing() {
        update { configuration in
            configuration.bootSoundFile = nil
            configuration.bootSoundFileMissing = true
        }
    }
}
