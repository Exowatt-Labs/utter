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

/// Watches `config.json` and `dictionary.json` and reports which changed,
/// by content, so a write that changes nothing does nothing.
@MainActor
final class ConfigWatcher {
    private var watchers: [DirectoryWatcher] = []
    private var poll: Timer?
    private var stamps: [URL: Data] = [:]
    private let files: [URL]
    private let onChange: @MainActor (URL) -> Void

    init(files: [URL], onChange: @escaping @MainActor (URL) -> Void) {
        self.files = files
        self.onChange = onChange
        for file in files { stamps[file] = try? Data(contentsOf: file) }
    }

    func start() {
        let dirs = Set(files.map { $0.deletingLastPathComponent().standardizedFileURL })
        watchers = dirs.map { dir in
            DirectoryWatcher(url: dir) { [weak self] in self?.check() }
        }
        watchers.forEach { $0.start() }
        // In-place writes (some editors) change no directory entry; a slow
        // poll catches those. Both files are small.
        poll = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
    }

    /// After the app itself wrote a file, so its own write is not reported back.
    func noteWritten(_ file: URL) {
        stamps[file] = try? Data(contentsOf: file)
    }

    private func check() {
        for file in files {
            let now = try? Data(contentsOf: file)
            if now != stamps[file] {
                stamps[file] = now
                onChange(file)
            }
        }
    }
}
