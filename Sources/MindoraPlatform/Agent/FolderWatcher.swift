import CoreServices
import Foundation

/// Tells when files in a folder change (FSEvents), for the knowledge index (M4.3). Changes are
/// coalesced for a few seconds; Obsidian's own settings (`.obsidian`, rewritten as you switch
/// notes), `.trash`, `.DS_Store` and Mindora's temporary files don't count.
public final class FolderWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.mindora.folder-watcher")
    private var stream: FSEventStreamRef?
    private var folder: URL?
    private let onChange: @Sendable () -> Void

    public init(onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
    }

    deinit {
        if let stream { Self.end(stream) }
    }

    /// Watches `folder` (nil: nothing), replacing what was watched.
    public func watch(_ folder: URL?) {
        queue.sync {
            guard folder?.standardizedFileURL != self.folder?.standardizedFileURL || stream == nil else { return }
            if let stream { Self.end(stream) }
            stream = nil
            self.folder = folder
            guard let folder else { return }
            var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
            let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
                guard let info else { return }
                let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
                let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
                if list.prefix(count).contains(where: { !FolderWatcher.ignored($0) }) { watcher.onChange() }
            }
            guard let created = FSEventStreamCreate(
                kCFAllocatorDefault, callback, &context, [folder.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 5.0,
                FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents))
            else { return }
            FSEventStreamSetDispatchQueue(created, queue)
            FSEventStreamStart(created)
            stream = created
        }
    }

    public func stop() { watch(nil) }

    private static func end(_ stream: FSEventStreamRef) {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    /// Changes that don't concern the index.
    static func ignored(_ path: String) -> Bool {
        path.contains("/.obsidian/") || path.hasSuffix("/.obsidian") || path.contains("/.trash/") || path.hasSuffix(".DS_Store")
            || path.contains(".mindora-") || path.contains("/.git/")
    }
}
