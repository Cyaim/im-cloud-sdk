import Foundation
import Testing

@testable import CyaimIM

/// A manual clock for the same-connection repair retry (CONTRACT §5.10): nothing fires until the test
/// says how much time has passed, and `unit` pins the ±20 % jitter (0 → the bottom of the range, so
/// the first retry is due at 800 ms and a 1 s advance always reaches it).
///
/// 同连接补洞重试的假时钟：只在测试推进时间时触发。
final class ManualRepairTimers: ImRepairTimers, @unchecked Sendable {
    private struct Entry {
        let id: Int
        let due: Duration
        let delay: Duration
        let action: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var now: Duration = .zero
    private var entries: [Entry] = []
    private var nextId = 0
    private let unit: Double

    init(unit: Double = 0) {
        self.unit = unit
    }

    func schedule(after delay: Duration, _ action: @escaping @Sendable () -> Void) -> any ImRepairTimerHandle {
        lock.lock()
        nextId += 1
        let id = nextId
        entries.append(Entry(id: id, due: now + delay, delay: delay, action: action))
        lock.unlock()
        return ManualRepairTimerHandle(owner: self, id: id)
    }

    func unitRandom() -> Double {
        unit
    }

    fileprivate func cancel(_ id: Int) {
        lock.lock()
        entries.removeAll { $0.id == id }
        lock.unlock()
    }

    /// Timers armed and neither fired nor cancelled.
    var pending: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    /// The delays of the pending timers, in milliseconds, in the order they were armed.
    var delaysInMilliseconds: [Double] {
        lock.lock()
        defer { lock.unlock() }
        return entries.map { $0.delay.seconds * 1_000 }
    }

    /// Moves the clock and runs, outside the lock, every timer that has come due.
    func advance(by elapsed: Duration) {
        lock.lock()
        now += elapsed
        let current = now
        // A microsecond of slack: durations built from fractional milliseconds do not add up to the
        // last attosecond, and "advance by exactly the delay" must reach the timer.
        let reach = current + .microseconds(1)
        let due = entries.filter { $0.due <= reach }
        entries.removeAll { $0.due <= reach }
        lock.unlock()

        for entry in due {
            entry.action()
        }
    }

    func advance(milliseconds: Double) {
        advance(by: .seconds(milliseconds / 1_000))
    }
}

struct ManualRepairTimerHandle: ImRepairTimerHandle {
    let owner: ManualRepairTimers
    let id: Int

    func cancel() {
        owner.cancel(id)
    }
}

/// A gateway for the delivery-rule cases: it answers the housekeeping calls, answers the **first**
/// `conn.sync` with `firstResume` (or leaves it for the test when that is nil), and leaves every
/// later `conn.sync` and every `msg.sync` / `msg.send` for the test to answer by hand — the shape
/// TypeScript's `FakeSocket.reply` gives its cases.
///
/// 交付规则用例的网关：只代答例行请求与第一次 conn.sync，其余 conn.sync / msg.sync / msg.send 由用例手答。
final class DeliveryRig: @unchecked Sendable {
    let gateway: MockGateway

    init(firstResume: JSONValue? = MockGateway.resumePage()) {
        let counter = Counter()
        gateway = MockGateway(responder: { request, channel in
            switch request.target {
            case "conn.sync":
                if counter.next() == 1, let firstResume {
                    channel.reply(to: request, data: firstResume)
                }
            case "msg.sync", "msg.send":
                break
            case "push.unregister":
                // logout() sends it first and waits for the answer.
                channel.reply(to: request, data: .object([:]))
            default:
                _ = MockGateway.answerHousekeeping(request, channel)
            }
        })
    }

    /// Options for these cases: requests wait long enough for the test to answer by hand.
    func options(
        cursorStore: ImCursorStore = .inMemory(),
        timers: ManualRepairTimers? = nil,
        maxAutoRepairSeq: Int64 = 500,
        cursorFlushInterval: Duration = .zero,
        tokenProvider: (@Sendable () async -> String?)? = nil
    ) -> ImClientOptions {
        makeOptions(
            connector: gateway,
            requestTimeout: .seconds(30),
            maxAutoRepairSeq: maxAutoRepairSeq,
            cursorStore: cursorStore,
            cursorFlushInterval: cursorFlushInterval,
            tokenProvider: tokenProvider,
            repairTimers: timers
        )
    }

    /// Connects and returns the socket once its first `conn.sync` is out (and, when the rig answers
    /// it, once that answer has been worked through).
    func open(_ client: ImClient) async throws -> MockChannel {
        try await client.connect()
        let channel = try #require(gateway.lastChannel)
        _ = await waitUntil("the first conn.sync") { !channel.requests(for: "conn.sync").isEmpty }
        await settle()
        return channel
    }

    /// Drops the socket the way a gateway rolling update does, and returns the next one once its
    /// `conn.sync` is out.
    func reconnect() async throws -> MockChannel {
        let opened = gateway.openedChannels.count
        let current = try #require(gateway.lastChannel)
        current.serverClose(code: 1006, reason: nil)

        _ = await waitUntil("a fresh socket") { self.gateway.openedChannels.count > opened }
        let next = try #require(gateway.lastChannel)
        _ = await waitUntil("its conn.sync") { !next.requests(for: "conn.sync").isEmpty }
        return next
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func next() -> Int {
            lock.lock()
            defer { lock.unlock() }
            value += 1
            return value
        }
    }
}

extension MockChannel {
    /// Pushes `evt.message` for each seq, in order.
    func pushMessages(_ conversationId: String, _ seqs: [Int64]) {
        for seq in seqs {
            event(.message, data: messagePayload(conversationId: conversationId, seq: seq))
        }
    }

    /// The `index`-th (0-based) request to `target`, once it has been sent.
    func request(_ target: String, _ index: Int) async throws -> SentRequest {
        _ = await waitUntil("\(target) #\(index + 1)") { self.requests(for: target).count > index }
        return try #require(requests(for: target).dropFirst(index).first)
    }

    /// Answers a `conn.sync` with one page.
    func replyResume(
        _ request: SentRequest,
        conversations: [JSONValue],
        gapsFrom: [String: Int64] = [:],
        nextCursor: String? = nil,
        hasMore: Bool = false
    ) {
        reply(to: request, data: MockGateway.resumePage(
            conversations: conversations,
            gapsFrom: gapsFrom,
            nextCursor: nextCursor,
            hasMore: hasMore
        ))
    }

    /// Answers a `msg.sync` with the messages `from ... to` (none when the range is empty).
    func replyWindow(
        _ request: SentRequest,
        _ conversationId: String,
        _ from: Int64,
        _ to: Int64,
        maxSeq: Int64? = nil,
        hasMore: Bool = false
    ) {
        reply(to: request, data: pagedSyncPayload(
            conversationId: conversationId,
            range: from <= to ? from ... to : nil,
            maxSeq: maxSeq ?? to,
            hasMore: hasMore
        ))
    }

    /// Answers with a business code, by number — `2101` / `2102` have no name in the error table.
    func replyFailure(_ request: SentRequest, code: Int) {
        reply(to: request, code: ImErrorCode(code), message: "refused \(code)", traceId: "t-rule")
    }
}

/// The conversation-reload events, in order.
func reloadedConversations(_ events: Collector<ImSessionEvent>) -> [String] {
    events.items.compactMap {
        if case .conversationNeedsReload(let conversationId, _, _) = $0 { return conversationId }
        return nil
    }
}

/// The seqs handed over for one conversation, in order.
func handedOver(_ messages: Collector<ImMessage>, in conversationId: String? = nil) -> [Int64] {
    messages.items.filter { conversationId == nil || $0.conversationId == conversationId }.map(\.seq)
}

func occurrences(_ seqs: [Int64], _ seq: Int64) -> Int {
    seqs.filter { $0 == seq }.count
}

/// A cursor store whose saves can be made to fail, and that loads what was last saved — the shape
/// of a real store, which a store that always loads its initial value is not.
final class FlakyCursorStore: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: ImCursorSnapshot
    private var writes: [ImCursorSnapshot] = []
    private var failures = 0
    private var failWhen: (@Sendable (ImCursorSnapshot) -> Bool)?

    init(_ initial: ImCursorSnapshot = .empty) {
        self.snapshot = initial
    }

    var store: ImCursorStore {
        ImCursorStore(
            load: { [self] in read() },
            save: { [self] in try write($0) }
        )
    }

    /// The next save for which `predicate` holds fails, once.
    func failOnce(when predicate: @escaping @Sendable (ImCursorSnapshot) -> Bool) {
        lock.lock()
        failWhen = predicate
        lock.unlock()
    }

    var savedSnapshots: [ImCursorSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return writes
    }

    var current: ImCursorSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    var failedSaves: Int {
        lock.lock()
        defer { lock.unlock() }
        return failures
    }

    private func read() -> ImCursorSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    private func write(_ value: ImCursorSnapshot) throws {
        lock.lock()
        if let predicate = failWhen, predicate(value) {
            failWhen = nil
            failures += 1
            lock.unlock()
            throw CursorStoreFailure(reason: "transient")
        }
        snapshot = value
        writes.append(value)
        lock.unlock()
    }
}

/// A lock-guarded list a consuming task appends to and an assertion reads.
final class Recorder<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Element] = []

    func append(_ element: Element) {
        lock.lock()
        storage.append(element)
        lock.unlock()
    }

    var items: [Element] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

/// A cursor store whose `save` is really asynchronous: a save the test picked is held at a gate until
/// the test opens it, so two saves can be out at once and land in either order — which the two stores
/// above, whose saves return synchronously, can never show. It records what was asked for, what
/// landed (in landing order) and the most saves ever in flight together, and loads what landed last.
///
/// 真异步的游标存储：选中的那次 save 卡在闸门上，直到用例放闸；记下发起顺序、落地顺序与同时在途的最大次数。
final class GatedCursorStore: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: ImCursorSnapshot
    private var started: [ImCursorSnapshot] = []
    private var landed: [ImCursorSnapshot] = []
    private var inFlight = 0
    private var mostInFlight = 0
    private var holdWhen: (@Sendable (ImCursorSnapshot) -> Bool)?
    private var gateOpen = false
    private var parked: [CheckedContinuation<Void, Never>] = []

    init(_ initial: ImCursorSnapshot = .empty) {
        self.snapshot = initial
    }

    var store: ImCursorStore {
        ImCursorStore(
            load: { [self] in read() },
            save: { [self] value in
                if begin(value) {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        park(continuation)
                    }
                }
                finish(value)
            }
        )
    }

    /// The next save for which `predicate` holds waits at the gate until ``release()``.
    func holdOnce(when predicate: @escaping @Sendable (ImCursorSnapshot) -> Bool) {
        lock.lock()
        holdWhen = predicate
        gateOpen = false
        lock.unlock()
    }

    /// Opens the gate: the held save (and any that arrive at it later) carries on.
    func release() {
        lock.lock()
        gateOpen = true
        let waiting = parked
        parked.removeAll()
        lock.unlock()

        for continuation in waiting {
            continuation.resume()
        }
    }

    /// A save is waiting at the gate.
    var isHolding: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !parked.isEmpty
    }

    /// Every snapshot the SDK asked to save, in the order the saves were called.
    var startedSnapshots: [ImCursorSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return started
    }

    /// Every snapshot that reached the store, in the order they landed.
    var savedSnapshots: [ImCursorSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return landed
    }

    var current: ImCursorSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    /// The most saves that were ever in flight at the same time.
    var mostConcurrentSaves: Int {
        lock.lock()
        defer { lock.unlock() }
        return mostInFlight
    }

    private func read() -> ImCursorSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    /// Records the call; true when this save is the one to hold.
    private func begin(_ value: ImCursorSnapshot) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        started.append(value)
        inFlight += 1
        mostInFlight = max(mostInFlight, inFlight)
        if let predicate = holdWhen, predicate(value) {
            holdWhen = nil
            return true
        }
        return false
    }

    private func park(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if gateOpen {
            lock.unlock()
            continuation.resume()
            return
        }
        parked.append(continuation)
        lock.unlock()
    }

    private func finish(_ value: ImCursorSnapshot) {
        lock.lock()
        snapshot = value
        landed.append(value)
        inFlight -= 1
        lock.unlock()
    }
}

/// Waits until every seq in `seqs` has reached `messages`.
///
/// The client yields a message into the stream in the same actor turn that moves the state a test
/// usually waits on — the held commit landing, the cursor moving — but a `Collector` drains the stream
/// on a task of its own. A test that waits on that actor state and then reads `messages.items` is
/// racing the collector's task: it usually wins, and loses whenever the cooperative pool happens to
/// run something else first (P2 lost it on CI, 2026-12-20). Wait on the messages themselves.
///
/// 消息在同一个 actor 回合里先 yield、后改状态，但 Collector 在自己的任务里取流：等状态再读 items 是在跟它赛跑。
@discardableResult
func waitUntilHandedOver(
    _ messages: Collector<ImMessage>,
    _ seqs: some Sequence<Int64>,
    in conversationId: String? = nil
) async -> Bool {
    let wanted = Set(seqs)
    return await waitUntil("seqs \(wanted.sorted()) handed over") {
        wanted.isSubset(of: Set(handedOver(messages, in: conversationId)))
    }
}

extension FlakyCursorStore: ObservableCursorStore {}
extension GatedCursorStore: ObservableCursorStore {}
