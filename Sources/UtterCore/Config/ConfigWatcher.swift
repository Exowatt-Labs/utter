import Darwin
import Foundation

/// Calls back when `config.json` changes on disk, with the new config or the reason it is invalid.
///
/// Editors and `ConfigStore.save` replace the file by renaming a temp file over it, which leaves a
/// watch on the old file descriptor pointing at a deleted inode. So the directory is watched too
/// (a rename into it is a directory write), and the file watch is re-opened whenever the inode
/// changes. Events are debounced and only an actual content change triggers the callback.
public final class ConfigWatcher: @unchecked Sendable {
    public typealias Handler = @Sendable (Result<Config, Error>) -> Void

    private let url: URL
    private let callbackQueue: DispatchQueue
    private let handler: Handler
    private let queue = DispatchQueue(label: "utter.config-watcher")

    // All below are touched only on `queue`.
    private var dirSource: DispatchSourceFileSystemObject?
    private var fileSource: DispatchSourceFileSystemObject?
    private var fileInode: ino_t = 0
    private var lastData: Data?
    private var pending: DispatchWorkItem?

    public init(url: URL = Paths.configFile, callbackQueue: DispatchQueue = .main, handler: @escaping Handler) {
        self.url = url
        self.callbackQueue = callbackQueue
        self.handler = handler
    }

    deinit {
        dirSource?.cancel()
        fileSource?.cancel()
    }

    public func start() throws {
        let dir = url.deletingLastPathComponent()
        try Paths.ensureDirectory(dir)
        let fd = open(dir.path, O_EVTONLY)
        guard fd >= 0 else { throw UtterError.io("cannot watch \(dir.path): \(String(cString: strerror(errno)))") }
        queue.sync {
            lastData = try? ConfigStore.read(url)
            let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: queue)
            src.setEventHandler { [weak self] in self?.changed() }
            src.setCancelHandler { close(fd) }
            src.resume()
            dirSource = src
            watchFile()
        }
    }

    public func stop() {
        queue.sync {
            pending?.cancel()
            dirSource?.cancel()
            fileSource?.cancel()
            dirSource = nil
            fileSource = nil
            fileInode = 0
        }
    }

    /// (Re)opens the file watch if the file exists and is a different inode than the one watched.
    private func watchFile() {
        var st = stat()
        guard stat(url.path, &st) == 0 else {
            fileSource?.cancel()
            fileSource = nil
            fileInode = 0
            return
        }
        if fileSource != nil, st.st_ino == fileInode { return }
        fileSource?.cancel()
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        fileInode = st.st_ino
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .attrib], queue: queue)
        src.setEventHandler { [weak self] in self?.changed() }
        src.setCancelHandler { close(fd) }
        src.resume()
        fileSource = src
    }

    private func changed() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reload() }
        pending = work
        queue.asyncAfter(deadline: .now() + .milliseconds(100), execute: work)
    }

    private func reload() {
        watchFile()
        let data: Data?
        do {
            data = try ConfigStore.read(url)
        } catch {
            deliver(.failure(error))
            return
        }
        guard data != lastData else { return }
        lastData = data
        // A deleted file means "back to defaults", same as on launch.
        let result = Result { try data.map { try ConfigStore.decode($0, file: url) } ?? Config() }
        deliver(result)
    }

    private func deliver(_ result: Result<Config, Error>) {
        let handler = self.handler
        callbackQueue.async { handler(result) }
    }
}
