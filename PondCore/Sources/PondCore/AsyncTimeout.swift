import Foundation

/// Race an async operation against a deadline. Returns the
/// operation's value, or nil when the deadline wins. The
/// continuation is resumed exactly once (lock-guarded), so a
/// late completion after timeout is ignored instead of
/// crashing. Used by the iCloud probe: some PhotoKit data
/// requests call neither handler, which hung the whole scan.
public enum PondTimeout {
    public static func race<T: Sendable>(
        seconds: Double,
        onTimeout: @escaping @Sendable () -> Void = {},
        operation: @escaping @Sendable () async -> T
    ) async -> T? {
        let once = OnceResume<T?>()
        return await withCheckedContinuation { continuation in
            once.install(continuation)
            let work = Task.detached {
                let value = await operation()
                once.resume(value)
            }
            Task.detached {
                try? await Task.sleep(
                    nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                if once.resume(nil) {
                    onTimeout()
                    work.cancel()
                }
            }
        }
    }

    /// Lock-guarded single resume; returns true only for the
    /// caller that actually resumed.
    final class OnceResume<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Never>?
        private var resumed = false

        func install(_ continuation: CheckedContinuation<T, Never>) {
            lock.lock()
            self.continuation = continuation
            lock.unlock()
        }

        @discardableResult
        func resume(_ value: T) -> Bool {
            lock.lock()
            guard !resumed, let continuation else {
                lock.unlock()
                return false
            }
            resumed = true
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: value)
            return true
        }
    }
}
