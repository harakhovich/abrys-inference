import Foundation

public enum StoreLeaseMode: Sendable, Equatable {
    case shared
    case exclusive
}

/// A non-blocking advisory lease on one model's files.
///
/// A load holds a shared lease. Installation and removal take an exclusive lease. Both
/// lease requests are non-blocking, so a caller reports `busy` instead of
/// waiting. The lock is a file in the store, so it also works across worker
/// processes that share the store.
public final class StoreLease: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    /// Return nil when the lease is held in a conflicting mode or cannot open.
    public static func acquire(path: URL, mode: StoreLeaseMode) -> StoreLease? {
        let descriptor = open(path.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return nil }
        let operation = (mode == .exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB
        guard flock(descriptor, operation) == 0 else {
            close(descriptor)
            return nil
        }
        return StoreLease(descriptor: descriptor)
    }

    /// Idempotent. Closing the descriptor also releases the lock.
    public func release() {
        lock.lock()
        defer { lock.unlock() }
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    deinit {
        release()
    }
}
