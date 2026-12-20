import Foundation

/// The same-connection gap-repair retry schedule (CONTRACT §5.10).
///
/// A different schedule from ``FullJitterBackoff``, on purpose: the reconnect spreads a whole fleet
/// across a node coming back up, while this retries one conversation's `msg.sync` on a socket that is
/// still open. 1 s, doubling, base pinned at 30 s, ±20 % jitter **around the capped base** — so a
/// single wait at the ceiling is 24–36 s. No cap on attempts.
///
/// 同连接补洞重试：1 秒起、每次翻倍、基数封顶 30 秒、围绕基数 ±20% 抖动——与重连的全抖动不是一套。
enum ImRepairRetry {
    /// The first retry's base, in milliseconds.
    static let firstBaseMilliseconds: Int64 = 1_000

    /// The base never doubles past this; jitter is applied around it, so a draw can reach 36 s.
    static let maximumMilliseconds: Int64 = 30_000

    /// ±20 %: a draw is uniform in `base × [0.8, 1.2]`.
    static let jitter: Double = 0.2

    /// The un-jittered base for the 1-based `attempt`-th retry, in milliseconds: 1, 2, 4, 8, 16, then
    /// 30 s for good. The exponent is clamped before it is used, so an hour of failures cannot
    /// overflow it.
    static func baseMilliseconds(forAttempt attempt: Int) -> Int64 {
        let doublings = min(max(attempt - 1, 0), 5)
        return min(maximumMilliseconds, firstBaseMilliseconds << Int64(doublings))
    }

    /// The wait before the 1-based `attempt`-th retry: the base × [0.8, 1.2]. `unit` is a uniform
    /// draw from `0 ..< 1` (or exactly 1, which a test may pass to pin the top of the range).
    static func delay(forAttempt attempt: Int, unit: Double) -> Duration {
        let base = Double(baseMilliseconds(forAttempt: attempt))
        let factor = 1 - jitter + 2 * jitter * unit
        return .seconds(base * factor / 1_000)
    }
}

/// A pending timer the repair retry can cancel.
protocol ImRepairTimerHandle: Sendable {
    func cancel()
}

/// The clock the same-connection repair retry runs on (CONTRACT §5.10).
///
/// **Internal on purpose**: not public on ``ImClientOptions`` — the other four SDKs drive the same
/// retry with their platform's virtual time, and an integrator able to swap it could switch the retry
/// off. Tests set ``ImClientOptions/repairTimers`` through `@testable import`.
///
/// 同连接补洞重试用的定时器。内部接口：不公开；测试经 @testable 注入假时钟。
protocol ImRepairTimers: Sendable {
    /// Runs `action` once after `delay`, unless the returned handle is cancelled first.
    func schedule(after delay: Duration, _ action: @escaping @Sendable () -> Void) -> any ImRepairTimerHandle

    /// A uniform draw from `0 ..< 1`, for the ±20 % jitter.
    func unitRandom() -> Double
}

/// The production clock: a task that sleeps, cancelled by cancelling the task.
struct ImTaskRepairTimers: ImRepairTimers {
    func schedule(after delay: Duration, _ action: @escaping @Sendable () -> Void) -> any ImRepairTimerHandle {
        let task = Task {
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            action()
        }
        return ImTaskTimerHandle(task: task)
    }

    func unitRandom() -> Double {
        Double.random(in: 0 ..< 1)
    }
}

struct ImTaskTimerHandle: ImRepairTimerHandle {
    let task: Task<Void, Never>

    func cancel() {
        task.cancel()
    }
}
