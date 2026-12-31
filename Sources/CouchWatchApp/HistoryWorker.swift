import Foundation
import CouchWatch

/// Submit operations in call order, including audio writes and the final
/// transaction. Completion callbacks return in that same order on MainActor.
/// A caller-owned connection can stay on its original serial executor.
struct HistoryWorker {
    private static let queue = DispatchQueue(label: "CouchWatch.history", qos: .userInitiated)
    let callerOwned: Bool
    init(callerOwned: Bool = false) { self.callerOwned = callerOwned }

    @MainActor func submit<T>(_ work: @escaping () throws -> T,
                              then complete: @escaping @MainActor (Result<T, Error>) -> Void) {
        if callerOwned { complete(Result(catching: work)); return }
        Self.queue.async {
            let result = Result(catching: work)
            DispatchQueue.main.async { complete(result) }
        }
    }

    @MainActor func read<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            submit(work) { continuation.resume(with: $0) }
        }
    }

    struct Catalog {
        let visits: [Visit]
        let sessions: [WatchSession]
        let expiry: Date?
        init(_ db: History) throws {
            visits = try db.visits(now: Date())
            sessions = try db.catalog(visits: visits)
            expiry = try db.nextExpiry()
        }
    }
}
