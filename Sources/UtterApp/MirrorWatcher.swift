import Foundation

/// Calls `onChange` (on the main queue, debounced) when files in a directory
/// are created, replaced or removed. Watches the directory, not the file,
/// because config and dictionary writes are atomic renames that swap the
/// file's inode.
final class DirectoryWatcher {
    private let url: URL
    private let onChange: @MainActor () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?

    init(url: URL, onChange: @escaping @MainActor () -> Void) {
        self.url = url
        self.onChange = onChange
    }

    func start() {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else {
            Log.warning("cannot watch \(url.path)")
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete, .extend, .attrib], queue: .main
        )
        source.setEventHandler { [weak self] in self?.fire() }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
    }

    func stop() {
        source?.cancel()
        source = nil
    }

    private func fire() {
        pending?.cancel()
        let work = DispatchWorkItem { [onChange] in MainActor.assumeIsolated { onChange() } }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }
}

/// Watches one file (the dictionary mirror) and reports a change of content,
/// so a write that changes nothing does nothing. config.json has its own
/// watcher in UtterCore (`ConfigWatcher`).
@MainActor
final class FileContentWatcher {
    private let file: URL
    private var watcher: DirectoryWatcher?
    private var poll: Timer?
    private var stamp: Data?
    private let onChange: @MainActor () -> Void

    init(file: URL, onChange: @escaping @MainActor () -> Void) {
        self.file = file
        self.onChange = onChange
        stamp = try? Data(contentsOf: file)
    }

    func start() {
        let watcher = DirectoryWatcher(url: file.deletingLastPathComponent()) { [weak self] in self?.check() }
        watcher.start()
        self.watcher = watcher
        // In-place writes change no directory entry; a slow poll catches them.
        poll = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
    }

    func stop() {
        watcher?.stop()
        poll?.invalidate()
    }

    private func check() {
        let now = try? Data(contentsOf: file)
        guard now != stamp else { return }
        stamp = now
        onChange()
    }
}
