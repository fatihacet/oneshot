import AppKit
import OneShotCore
import UniformTypeIdentifiers

/// Uploads captures and files to the configured bucket and hands out the link.
@MainActor
final class Uploader {
    static let shared = Uploader()

    func upload(_ capture: Capture) {
        let format = Preferences.imageFormat
        guard let data = ImageExporter.encode(capture, as: format) else {
            Toast.show("Could not encode the image", symbol: "exclamationmark.triangle.fill")
            return
        }
        let context = FileNamePattern.Context(
            date: capture.date, appName: capture.appName, pixelSize: capture.image.pixelSize
        )
        Task {
            let record = await upload(data: data, fileExtension: format.fileExtension, contentType: format.utType, context: context)
            if let record { HistoryRecorder.noteUploaded(capture, link: record.link) }
        }
    }

    /// How folders are uploaded.
    enum FolderMode {
        /// Each file, keeping the folder structure, so the link opens in a browser.
        case files
        /// One .zip archive.
        case zip
    }

    func upload(fileAt url: URL) {
        upload(filesAt: [url])
    }

    /// Uploads files one after another. With several files, all links are copied together.
    func upload(filesAt urls: [URL], folders: FolderMode = .files) {
        guard !urls.isEmpty else { return }
        Task {
            var links: [String] = []
            for url in urls {
                if let record = await upload(fileAt: url, folders: folders) { links.append(record.link) }
            }
            if links.count > 1 {
                if Preferences.copyLinkAfterUpload {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(links.joined(separator: "\n"), forType: .string)
                    Toast.show("Uploaded \(links.count) files – links copied", symbol: "link")
                } else {
                    Toast.show("Uploaded \(links.count) files", symbol: "icloud.and.arrow.up")
                }
            }
        }
    }

    /// Uploads a file, or a folder as its files or as a .zip archive.
    private func upload(fileAt url: URL, folders: FolderMode) async -> UploadRecord? {
        let isFolder = Self.isFolder(url)
        if isFolder, folders == .files { return await uploadFolderFiles(at: url) }
        if isFolder { Toast.show("Compressing \(url.lastPathComponent)…", symbol: "doc.zipper", duration: 120) }
        let data: Data
        do {
            data = try await Task.detached { isFolder ? try Self.zipData(ofFolderAt: url) : try Data(contentsOf: url) }.value
        } catch {
            Toast.show("Could not read \(url.lastPathComponent)", symbol: "exclamationmark.triangle.fill")
            return nil
        }
        let fileExtension = isFolder ? "zip" : url.pathExtension
        let type: UTType = isFolder ? .zip : UTType(filenameExtension: url.pathExtension) ?? .data
        return await upload(data: data, fileExtension: fileExtension, contentType: type, context: .init())
    }

    /// Uploads every file in the folder under one key prefix, keeping the folder structure so
    /// relative links resolve. The link opens the folder's index.html, or a generated file list.
    private func uploadFolderFiles(at folder: URL) async -> UploadRecord? {
        let configuration = UploadSettings.configuration
        let client: S3Client
        do {
            client = try UploadSettings.client(for: configuration)
        } catch {
            Self.showSetup()
            return nil
        }

        let files = await Task.detached { Self.files(in: folder) }.value
        guard !files.isEmpty else {
            Toast.show("\(folder.lastPathComponent) is empty", symbol: "folder")
            return nil
        }
        let baseName = FileNamePattern.fileName(pattern: Preferences.uploadFileNamePattern, context: .init())
        let prefix = configuration.objectKey(for: "\(baseName)/")
        let indexKey = prefix + "index.html"
        let hasIndex = files.contains { $0.path == "index.html" }
        let presigned = configuration.linkStyle == .presigned
        var keys: [String] = []
        var byteCount = 0

        do {
            for (number, file) in files.enumerated() {
                Toast.show("Uploading \(number + 1) of \(files.count)…", symbol: "icloud.and.arrow.up", duration: 120)
                let data = try await Task.detached { try Data(contentsOf: file.url) }.value
                let type = Self.mimeType(forExtension: file.url.pathExtension)
                try await client.putObject(key: prefix + file.path, data: data, contentType: type)
                keys.append(prefix + file.path)
                byteCount += data.count
            }
            if !hasIndex {
                // Buckets have no folder listing, so the link needs a page to open.
                let entries = try files.map { file in
                    let href = presigned
                        ? try client.link(for: prefix + file.path).absoluteString
                        : FolderListingPage.relativeHref(for: file.path)
                    return (path: file.path, href: href)
                }
                let html = FolderListingPage.html(title: folder.lastPathComponent, files: entries)
                try await client.putObject(key: indexKey, data: Data(html.utf8), contentType: "text/html")
                keys.append(indexKey)
            }
        } catch {
            NSLog("OneShot: folder upload failed: \(error)")
            Toast.show("Upload failed: \(error.localizedDescription)", symbol: "exclamationmark.triangle.fill", duration: 4)
            if !keys.isEmpty { Task { for key in keys { try? await client.deleteObject(key: key) } } }
            return nil
        }

        let link: URL
        do {
            link = try client.link(for: indexKey)
        } catch {
            Toast.show("Upload failed: \(error.localizedDescription)", symbol: "exclamationmark.triangle.fill", duration: 4)
            return nil
        }
        let record = UploadRecord(
            key: indexKey, link: link.absoluteString, date: Date(), byteCount: byteCount,
            contentType: "text/html", configuration: configuration, folderKeys: keys
        )
        UploadHistory.shared.add(record)
        if Preferences.copyLinkAfterUpload {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(link.absoluteString, forType: .string)
        }
        let defaults = UserDefaults.standard
        if presigned, hasIndex, !defaults.bool(forKey: PrefKey.presignedFolderWarningShown) {
            defaults.set(true, forKey: PrefKey.presignedFolderWarningShown)
            Toast.show(
                "Uploaded. Presigned links don't cover the page's CSS, scripts and images – use public links to preview sites",
                symbol: "exclamationmark.triangle.fill", duration: 8
            )
        } else if Preferences.copyLinkAfterUpload {
            Toast.show("Uploaded \(files.count) files – link copied", symbol: "link")
        } else {
            Toast.show("Uploaded \(files.count) files", symbol: "icloud.and.arrow.up")
        }
        return record
    }

    /// Web types the system doesn't know, so browsers load them properly.
    private static func mimeType(forExtension fileExtension: String) -> String {
        switch fileExtension.lowercased() {
        case "wasm": "application/wasm"
        case "woff2": "font/woff2"
        case "woff": "font/woff"
        case "map", "webmanifest": "application/json"
        default: UTType(filenameExtension: fileExtension)?.preferredMIMEType ?? "application/octet-stream"
        }
    }

    /// Regular, non-hidden files in a folder and its subfolders, with paths relative to it.
    nonisolated private static func files(in folder: URL) -> [(url: URL, path: String)] {
        let root = folder.standardizedFileURL.resolvingSymlinksInPath()
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles
        ) else { return [] }
        return enumerator.compactMap { $0 as? URL }
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .map { url in
                let components = url.standardizedFileURL.pathComponents.dropFirst(root.pathComponents.count)
                return (url: url, path: components.joined(separator: "/"))
            }
    }

    nonisolated static func isFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    /// Zips a folder the way Finder's Compress does.
    nonisolated private static func zipData(ofFolderAt url: URL) throws -> Data {
        var coordinatorError: NSError?
        var result: Result<Data, Error> = .failure(CocoaError(.fileReadUnknown))
        NSFileCoordinator().coordinate(readingItemAt: url, options: .forUploading, error: &coordinatorError) { zipURL in
            result = Result { try Data(contentsOf: zipURL) }
        }
        if let coordinatorError { throw coordinatorError }
        return try result.get()
    }

    /// Whether a URL is something we can upload: a file or a folder.
    nonisolated static func isUploadable(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
        return values?.isRegularFile == true || values?.isDirectory == true
    }

    /// Uploads files copied in Finder, or else the image on the clipboard.
    func uploadClipboard() {
        let files = Self.clipboardFileURLs()
        if !files.isEmpty {
            upload(filesAt: files)
        } else if let capture = Capture.fromClipboard() {
            upload(capture)
        } else {
            Toast.show("No image or file on the clipboard", symbol: "doc.on.clipboard")
        }
    }

    /// Files and folders on the clipboard, e.g. copied in Finder.
    static func clipboardFileURLs() -> [URL] {
        let urls = NSPasteboard.general.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        return urls.filter(isUploadable)
    }

    /// Lets the user pick files or folders to upload; with `.zip`, only folders, each zipped.
    func chooseFiles(folders: FolderMode = .files) {
        let panel = NSOpenPanel()
        panel.title = folders == .zip ? "Upload Folders as Zip" : "Upload Files"
        panel.prompt = "Upload"
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = folders == .files
        panel.canChooseDirectories = true
        panel.directoryURL = Preferences.saveDirectory
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        upload(filesAt: panel.urls, folders: folders)
    }

    /// The newest recordings in the screenshots folder.
    static func recentRecordings(limit: Int = 5) -> [(url: URL, date: Date)] {
        let extensions = Set(RecordingFormat.allCases.map(\.fileExtension))
        let keys: [URLResourceKey] = [.creationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: Preferences.saveDirectory, includingPropertiesForKeys: keys, options: .skipsHiddenFiles
        )) ?? []
        return files
            .filter { extensions.contains($0.pathExtension.lowercased()) }
            .map { ($0, (try? $0.resourceValues(forKeys: Set(keys)).creationDate) ?? .distantPast) }
            .sorted { $0.1 > $1.1 }
            .prefix(limit)
            .map { (url: $0.0, date: $0.1) }
    }

    @discardableResult
    func upload(
        data: Data,
        fileExtension: String,
        contentType: UTType,
        context: FileNamePattern.Context
    ) async -> UploadRecord? {
        let configuration = UploadSettings.configuration
        let client: S3Client
        do {
            client = try UploadSettings.client(for: configuration)
        } catch {
            Self.showSetup()
            return nil
        }

        let baseName = FileNamePattern.fileName(pattern: Preferences.uploadFileNamePattern, context: context)
        let key = configuration.objectKey(for: "\(baseName).\(fileExtension)")
        Toast.show("Uploading…", symbol: "icloud.and.arrow.up", duration: 120)

        do {
            try await client.putObject(
                key: key, data: data, contentType: contentType.preferredMIMEType ?? "application/octet-stream"
            )
            let link = try client.link(for: key)
            let record = UploadRecord(
                key: key, link: link.absoluteString, date: Date(), byteCount: data.count,
                contentType: contentType.preferredMIMEType ?? "", configuration: configuration
            )
            UploadHistory.shared.add(record)
            if Preferences.copyLinkAfterUpload {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(link.absoluteString, forType: .string)
                Toast.show("Uploaded – link copied", symbol: "link")
            } else {
                Toast.show("Uploaded", symbol: "icloud.and.arrow.up")
            }
            return record
        } catch {
            NSLog("OneShot: upload failed: \(error)")
            Toast.show("Upload failed: \(error.localizedDescription)", symbol: "exclamationmark.triangle.fill", duration: 4)
            return nil
        }
    }

    /// Points the user to the upload settings when no bucket is set up.
    static func showSetup() {
        Toast.show("Set up uploads in Settings › Upload", symbol: "icloud.slash")
        SettingsWindowController.shared.show(tab: .upload)
    }

    /// Uploads and deletes a tiny object to verify credentials and permissions.
    static func testConnection(configuration: S3Configuration, credentials: AWSCredentials) async throws {
        let client = S3Client(configuration: configuration, credentials: credentials)
        let key = configuration.objectKey(for: ".oneshot-connection-test-\(UUID().uuidString.prefix(8)).txt")
        try await client.putObject(key: key, data: Data("OneShot connection test".utf8), contentType: "text/plain")
        try await client.deleteObject(key: key)
    }
}
