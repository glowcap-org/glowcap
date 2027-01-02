import CGlowcap
import Synchronization

/// Both the operation and its cleanup failed. The original error keeps its type.
public struct CleanupFailure: Error {
    public let primary: any Error
    public let cleanup: CallError
}

// Diagnostic decoding cannot grant another attempt at a consumed handle.
struct ReleaseOutcome {
    let consumed: Bool
    let error: CallError?

    init(_ raw: Int32, failure: GlowcapDriverFailure? = nil) {
        consumed = glowcap_release_result_consumed(raw) != 0
        let code = glowcap_release_result_code(raw)
        if let failure {
            error = driverError(code, failure)
        } else {
            error = code == GLOWCAP_OK ? nil : .native(code)
        }
    }
}

func finish<T>(_ outcome: Result<T, any Error>, releasing result: ReleaseOutcome) throws -> T {
    if let error = result.error {
        if case .failure(let primary) = outcome {
            throw CleanupFailure(primary: primary, cleanup: error)
        }
        throw error
    }
    return try outcome.get()
}

protocol TerminalRelease: Sendable {
    func attempt() -> ReleaseOutcome
    func retire()
}

final class Releases<Owner: TerminalRelease>: Sendable {
    private let pending = Mutex<[Owner]>([])

    func submit(_ release: Owner) -> ReleaseOutcome {
        let result = release.attempt()
        if result.consumed {
            release.retire()
        } else {
            pending.withLock { $0.append(release) }
        }
        return result
    }

    // Claim a finite batch and perform native teardown outside the lock.
    func retry() throws {
        let batch = pending.withLock { queue in
            defer { queue.removeAll() }
            return queue
        }
        var outcome: Result<Void, any Error> = .success(())
        for release in batch {
            let result = submit(release)
            outcome = Result { try finish(outcome, releasing: result) }
        }
        try outcome.get()
    }
}
