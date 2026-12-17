import Foundation

struct WallClockTimeout: Error {
    let limit: Duration
}

/// Runs `operation` against a wall-clock limit; `nil` waits without one.
///
/// When the timer wins, `onTimeout` runs before the operation is cancelled, so it can close a connection the
/// operation is stuck on, and ``WallClockTimeout`` is thrown. An error of the operation, cancellation included, is
/// rethrown as it is and doesn't run `onTimeout`.
func withWallClock<T: Sendable>(
    _ limit: Duration?,
    onTimeout: @escaping @Sendable () async -> Void,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    guard let limit else { return try await operation() }
    return try await withThrowingTaskGroup(of: T?.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: limit)
            return nil
        }
        defer { group.cancelAll() }
        if let value = try await group.next() ?? nil { return value }
        await onTimeout()
        group.cancelAll()
        while (try? await group.next()) != nil {}
        throw WallClockTimeout(limit: limit)
    }
}
