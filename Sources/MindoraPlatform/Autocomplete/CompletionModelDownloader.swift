import CryptoKit
import Foundation
import MindoraCore
import Synchronization

/// Downloads a recommended autocomplete model (M3.3) into `models/llm/`: a `URLSession` download
/// with progress, then a sha256 check against the catalog, then a move into place. A file that
/// doesn't match is deleted.
public struct CompletionModelDownloader: Sendable {
    public let folder: URL

    /// `~/Library/Application Support/Mindora/models/llm/`.
    public static let defaultFolder = URL.applicationSupportDirectory.appending(path: "Mindora/models/llm", directoryHint: .isDirectory)

    public init(folder: URL = Self.defaultFolder) {
        self.folder = folder
    }

    public func destination(for spec: AutocompleteModelSpec) -> URL { folder.appending(path: spec.file) }

    public func isInstalled(_ spec: AutocompleteModelSpec) -> Bool {
        FileManager.default.fileExists(atPath: destination(for: spec).path)
    }

    /// A `URLSessionDownloadTask` with a delegate, so progress arrives as bytes come in (M3.3 review
    /// fix: the async `download(from:)` doesn't report `didWriteData`). The finished file goes to
    /// `<file>.part` beside its destination, is checked, then moved into place.
    public func download(_ spec: AutocompleteModelSpec) -> AsyncThrowingStream<ModelDownloadProgress, any Error> {
        let destination = destination(for: spec)
        let folder = folder
        let part = destination.appendingPathExtension("part")
        return AsyncThrowingStream { continuation in
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                continuation.finish(throwing: error)
                return
            }
            continuation.yield(ModelDownloadProgress(status: "Downloading \(spec.name)…", completed: 0, total: spec.bytes, fraction: 0))
            let delegate = DownloadDelegate(expectedBytes: spec.bytes, part: part) { progress in
                continuation.yield(progress)
            } finished: { result in
                switch result {
                case .failure(let error):
                    continuation.finish(throwing: error)
                case .success:
                    Task.detached(priority: .utility) {
                        do {
                            continuation.yield(ModelDownloadProgress(status: "Checking the file…", completed: spec.bytes, total: spec.bytes, fraction: 1))
                            try Self.verify(part, sha256: spec.sha256)
                            try? FileManager.default.removeItem(at: destination)
                            try FileManager.default.moveItem(at: part, to: destination)
                            continuation.yield(ModelDownloadProgress(status: "Installed", completed: spec.bytes, total: spec.bytes, fraction: 1))
                            continuation.finish()
                        } catch {
                            continuation.finish(throwing: error)
                        }
                    }
                }
            }
            let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
            let task = session.downloadTask(with: spec.url)
            task.resume()
            session.finishTasksAndInvalidate()
            continuation.onTermination = { termination in
                if case .cancelled = termination { task.cancel() }
            }
        }
    }

    /// Throws, deleting the file, when its sha256 isn't `sha256`.
    static func verify(_ file: URL, sha256: String) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == sha256.lowercased() else {
            try? FileManager.default.removeItem(at: file)
            throw ModelLibraryError("The downloaded file didn't match its checksum, so it was deleted.")
        }
    }
}

/// Progress and the finished file from a download task.
final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
    let expectedBytes: Int64
    let part: URL
    let report: @Sendable (ModelDownloadProgress) -> Void
    let finished: @Sendable (Result<Void, any Error>) -> Void
    private let done = Mutex(false)
    private let lastReport = Mutex(-1.0)

    init(
        expectedBytes: Int64, part: URL, report: @escaping @Sendable (ModelDownloadProgress) -> Void,
        finished: @escaping @Sendable (Result<Void, any Error>) -> Void
    ) {
        self.expectedBytes = expectedBytes
        self.part = part
        self.report = report
        self.finished = finished
    }

    private func finish(_ result: Result<Void, any Error>) {
        let first = done.withLock { done in
            defer { done = true }
            return !done
        }
        if first { finished(result) }
    }

    /// The file is gone once this returns, so it's moved to `part` here.
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            finish(.failure(ModelLibraryError("The download failed (HTTP \(http.statusCode)).")))
            return
        }
        do {
            try? FileManager.default.removeItem(at: part)
            try FileManager.default.moveItem(at: location, to: part)
            finish(.success(()))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error { finish(.failure(error)) }
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        // A few updates a second are plenty for a progress bar.
        let now = ProcessInfo.processInfo.systemUptime
        let due = lastReport.withLock { last in
            guard now - last >= 0.1 else { return false }
            last = now
            return true
        }
        guard due else { return }
        report(Self.progress(written: totalBytesWritten, expected: totalBytesExpectedToWrite, fallback: expectedBytes))
    }

    static func progress(written: Int64, expected: Int64, fallback: Int64) -> ModelDownloadProgress {
        let total = expected > 0 ? expected : fallback
        let fraction = total > 0 ? min(1, Double(written) / Double(total)) : nil
        return ModelDownloadProgress(status: "Downloading…", completed: written, total: total, fraction: fraction)
    }
}
