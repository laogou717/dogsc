import Darwin
import Foundation

/// File-system boundary shared by export request validation and final output
/// publication. Keeping this independent from AVFoundation makes stale-temp
/// and path-alias behavior deterministic and directly testable.
enum ExportFileTransaction {
    static func collides(outputURL: URL, inputURLs: [URL]) -> Bool {
        let outputPath = canonicalPath(outputURL)
        var output = stat()
        let exists = stat(outputPath, &output) == 0
        return inputURLs.contains { input in
            if canonicalPath(input) == outputPath { return true }
            var file = stat()
            return exists && stat(input.path, &file) == 0 && file.st_dev == output.st_dev && file.st_ino == output.st_ino
        }
    }

    static func makeTemporaryURL(for finalURL: URL) -> URL {
        let folder = finalURL.deletingLastPathComponent()
        let base = finalURL.deletingPathExtension().lastPathComponent
        let fileExtension = finalURL.pathExtension.isEmpty ? "mp4" : finalURL.pathExtension
        return folder.appendingPathComponent(
            ".\(base).dogsc-export-\(UUID().uuidString.lowercased()).tmp.\(fileExtension)"
        )
    }

    /// Never hard-link a user's output to the cache. On APFS a clone has
    /// independent metadata and shares only the unchanged data blocks.
    static func stageMovie(_ movie: PreparedVideoFile, at temporaryURL: URL,
                           progress: (@Sendable (Double) -> Void)?) throws {
        try Task.checkCancellation()
        guard movie.isIntact, let size = movie.version.fileSize, size > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if clonefile(movie.url.path, temporaryURL.path, UInt32(CLONE_NOFOLLOW)) == 0 {
            let now = Date()
            try? FileManager.default.setAttributes([.creationDate: now, .modificationDate: now],
                                                   ofItemAtPath: temporaryURL.path)
        } else {
            // Another volume or a filesystem without cloning. A bounded copy
            // can still be interrupted without publishing a partial movie.
            let source = try FileHandle(forReadingFrom: movie.url)
            defer { try? source.close() }
            let fd = open(temporaryURL.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let target = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var copied: UInt64 = 0
            while copied < size {
                try Task.checkCancellation()
                let count = try autoreleasepool {
                    guard let data = try source.read(upToCount: 4 * 1024 * 1024), !data.isEmpty else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    try target.write(contentsOf: data)
                    return data.count
                }
                copied += UInt64(count)
                progress?(Double(copied) / Double(size))
            }
            try target.close()
        }
        try Task.checkCancellation()
        guard movie.isIntact, EditorMediaFileVersion(url: temporaryURL).fileSize == size else {
            throw CocoaError(.fileReadCorruptFile)
        }
        progress?(1)
    }

    static func promote(temporaryURL: URL, to finalURL: URL, replacing: Bool = true) throws {
        if !replacing {
            // A name that was free at the start may have been taken during
            // encoding. Publish atomically without replacing files or links.
            guard renamex_np(temporaryURL.path, finalURL.path, UInt32(RENAME_EXCL)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return
        }
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: finalURL.path) {
            _ = try fileManager.replaceItemAt(finalURL, withItemAt: temporaryURL)
        } else {
            try fileManager.moveItem(at: temporaryURL, to: finalURL)
        }
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}
