//
//  DirectoryWatcher.swift
//  BurrowAgent
//
//  kqueue-backed watcher for one directory. Fires the change handler
//  (debounced) when direct children are added/removed/renamed, or once when
//  the directory itself disappears. Self-cancels at its TTL so a dead Mac
//  session never leaves a watcher running.
//
//  fd lifetime (audited): the cancel handler captures the descriptor BY
//  VALUE — closing it can never race the watcher's own deallocation. This
//  matters here more than anywhere: the watcher is replaced on every renewal
//  (~280 s), and a leaked fd per renewal would exhaust the iOS per-process
//  fd limit over a long session.
//
//  Known limitation (SPEC): content growth of an existing file does not fire
//  directory-level kqueue events.
//

import Foundation

final class DirectoryWatcher {
    let relativePath: String

    private let queue: DispatchQueue
    private let lock = NSLock()
    private let debounceInterval: TimeInterval
    private let onChange: () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var pendingFire: DispatchWorkItem?
    private var cancelled = false

    /// Returns nil when the directory can't be opened (missing path etc.).
    init?(
        directoryURL: URL,
        relativePath: String,
        ttl: TimeInterval,
        debounceInterval: TimeInterval = 0.5,
        queue: DispatchQueue,
        onChange: @escaping () -> Void
    ) {
        let fd = open(directoryURL.path, O_EVTONLY)
        guard fd >= 0 else { return nil }

        self.relativePath = relativePath
        self.queue = queue
        self.debounceInterval = debounceInterval
        self.onChange = onChange

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let events = source.data
            if events.contains(.delete) || events.contains(.rename) {
                // Directory itself is gone: one final notification so the Mac
                // refreshes and discovers it, then shut down.
                self.fireNow()
                self.cancel()
            } else {
                self.fireDebounced()
            }
        }
        source.setCancelHandler { close(fd) }
        self.source = source
        source.activate()

        // TTL self-destruct; renewal always replaces the whole watcher.
        queue.asyncAfter(deadline: .now() + ttl) { [weak self] in
            self?.cancel()
        }
    }

    /// Trailing-edge debounce: bursts collapse into one post per interval.
    private func fireDebounced() {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, pendingFire == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stillActive = !self.cancelled
            self.pendingFire = nil
            self.lock.unlock()
            if stillActive { self.onChange() }
        }
        pendingFire = work
        queue.asyncAfter(deadline: .now() + debounceInterval, execute: work)
    }

    private func fireNow() {
        lock.lock()
        let stillActive = !cancelled
        pendingFire?.cancel()
        pendingFire = nil
        lock.unlock()
        if stillActive { onChange() }
    }

    /// Idempotent and callable from any thread.
    func cancel() {
        lock.lock()
        guard !cancelled else {
            lock.unlock()
            return
        }
        cancelled = true
        pendingFire?.cancel()
        pendingFire = nil
        let activeSource = source
        source = nil
        lock.unlock()
        activeSource?.cancel()
    }

    deinit {
        cancel()
    }
}
