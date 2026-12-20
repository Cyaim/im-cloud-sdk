import Foundation
import Testing

@testable import CyaimIM

/// CONTRACT §5.2 — a conversation the application has been shown but has never committed.
///
/// Found on a rolling gateway restart (round 96 D3): a client that never calls `commit` received 150
/// of 151 messages. The reconnect reset `deliveredSeq` back to a committed position that did not
/// exist, and the conversation was then either adopted at the server's newest `maxSeq` (stepping over
/// everything that landed while the socket was down) or replayed from seq 1. The server cannot report
/// the gap either: `ConnController.Sync` emits `gapsFrom` only for a `convSeqs` position above zero.
/// So the SDK resumes such a conversation from what this process received **contiguously**, and
/// computes the repair range itself.
///
/// Ported from `typescript/test/never-committed.test.ts`. The live path adopts a conversation it sees
/// first at `seq - 1` (CONTRACT §5.5, rule B — what Swift did before the other four), so a
/// conversation first seen at seq 1 holds an entry of 0 — "never committed" here is that entry, not
/// an absent one.
///
/// 从不 commit 的会话：重连时以本进程已收到的连续高水位为基线，补洞范围由 SDK 自算。
@Suite("A conversation that is never committed")
struct NeverCommittedTests {

    // MARK: - Harness

    /// Connects, and returns the socket once its first `conn.sync` is out — so that anything the test
    /// lands on the server afterwards cannot be adopted by that first run.
    private static func open(_ client: ImClient, _ gateway: MockGateway) async throws -> MockChannel {
        try await client.connect()
        let channel = try #require(gateway.lastChannel)
        _ = await waitUntil("the first conn.sync") { !channel.requests(for: "conn.sync").isEmpty }
        await settle()
        return channel
    }

    /// Drops the socket the way a gateway rolling update does, and returns the next one once its
    /// `conn.sync` is out.
    private static func reconnect(_ gateway: MockGateway) async throws -> MockChannel {
        let opened = gateway.openedChannels.count
        let current = try #require(gateway.lastChannel)
        current.serverClose(code: 1006, reason: nil)

        _ = await waitUntil("a fresh socket") { gateway.openedChannels.count > opened }
        let next = try #require(gateway.lastChannel)
        _ = await waitUntil("its conn.sync") { !next.requests(for: "conn.sync").isEmpty }
        return next
    }

    private static func push(_ channel: MockChannel, _ conversationId: String, _ seqs: [Int64]) {
        for seq in seqs {
            channel.event(.message, data: messagePayload(conversationId: conversationId, seq: seq))
        }
    }

    // MARK: - Reconnects

    @Test("gets exactly what landed while disconnected, once each, over three reconnects")
    func getsExactlyWhatLandedWhileDisconnected() async throws {
        let server = OneConversationServer("c1")
        let store = RecordingCursorStore()
        let gateway = MockGateway(responder: server.responder)
        let client = ImClient(options: makeOptions(connector: gateway, cursorStore: store.store))
        let messages = Collector(client.messages())

        let first = try await Self.open(client, gateway)
        server.land(through: 5)
        Self.push(first, "c1", [1, 2, 3, 4, 5])
        _ = await waitUntil("five live messages") { messages.count == 5 }

        // First reconnect: 6…8 were stored server-side while the socket was down.
        server.land(through: 8)
        var socket = try await Self.reconnect(gateway)
        let resume = try #require(socket.requests(for: "conn.sync").first)
        #expect(resume["convSeqs"]?["c1"]?.intValue ?? 0 == 0, "never committed: no position above zero")

        _ = await waitUntil("what landed while disconnected") { messages.count == 8 }
        var repair = try #require(socket.requests(for: "msg.sync").first)
        #expect(repair["fromSeq"]?.intValue == 6)
        #expect(repair["toSeq"]?.intValue == 8)

        // Not adopted, and the received mark never reaches the store: the application still owns
        // every commit for this conversation.
        #expect(await client.committedSeq(in: "c1") == 0)
        #expect(store.savedSnapshots.allSatisfy { ($0.convSeqs["c1"] ?? 0) == 0 })

        // Second reconnect: 9…10 landed. No replay of 1…8, no loss.
        server.land(through: 10)
        socket = try await Self.reconnect(gateway)
        _ = await waitUntil("the second stretch") { messages.count == 10 }
        repair = try #require(socket.requests(for: "msg.sync").first)
        #expect(repair["fromSeq"]?.intValue == 9)
        #expect(repair["toSeq"]?.intValue == 10)

        // Third reconnect with nothing new: no repair at all.
        socket = try await Self.reconnect(gateway)
        await settle()
        #expect(socket.requests(for: "msg.sync").isEmpty)

        #expect(messages.items.map(\.seq) == Array(Int64(1) ... 10))

        await client.disconnect()
    }

    @Test("resumes from below a hole, not from the highest seq received")
    func resumesFromBelowAHole() async throws {
        let server = OneConversationServer("c1")
        let gateway = MockGateway(responder: server.responder)
        // The failed repair of 3 arms a same-connection retry (CONTRACT §5.10); its clock never moves
        // here, so the reconnect is what repairs 3 — the case this test is about.
        let client = ImClient(options: makeOptions(connector: gateway, repairTimers: ManualRepairTimers()))
        let messages = Collector(client.messages())

        let first = try await Self.open(client, gateway)
        server.land(through: 2)
        Self.push(first, "c1", [1, 2])
        _ = await waitUntil("two live messages") { messages.count == 2 }

        // 4 arrives with 3 missing, and the live repair of 3 fails: 4 is still handed over.
        server.land(through: 4)
        server.setFailingSync(true)
        Self.push(first, "c1", [4])
        _ = await waitUntil("4 anyway") { messages.count == 3 }

        #expect(await client.highestSeq(in: "c1") == 4)
        #expect(await client.receivedSeq(in: "c1") == 2, "a seq past a hole does not move the mark")

        server.setFailingSync(false)
        server.land(through: 5)
        let second = try await Self.reconnect(gateway)
        _ = await waitUntil("the repaired range") { messages.count == 6 }

        // The contiguous mark is 2 — taking the maximum would resume from 5 and lose 3 for good.
        let repair = try #require(second.requests(for: "msg.sync").first)
        #expect(repair["fromSeq"]?.intValue == 3)
        #expect(repair["toSeq"]?.intValue == 5)

        // 4 again is at-least-once; 3 arriving at all is the point.
        #expect(messages.items.map(\.seq) == [1, 2, 4, 3, 4, 5])

        await client.disconnect()
    }

    @Test("a hidden seq answered in full is stepped over, and later reconnects repair nothing")
    func hiddenSeqIsNotRepairedForever() async throws {
        let server = OneConversationServer("c1")
        let gateway = MockGateway(responder: server.responder)
        let client = ImClient(options: makeOptions(connector: gateway))
        let messages = Collector(client.messages())

        let first = try await Self.open(client, gateway)
        server.land(through: 2)
        Self.push(first, "c1", [1, 2])
        _ = await waitUntil("two live messages") { messages.count == 2 }

        // 3 is hidden from this user: the repair of 3 comes back empty with no next page.
        server.hide(3)
        server.land(through: 4)
        Self.push(first, "c1", [4])
        _ = await waitUntil("4 after the empty repair") { messages.count == 3 }
        #expect(first.requests(for: "msg.sync").count == 1)
        #expect(await client.receivedSeq(in: "c1") == 4)

        for _ in 0 ..< 2 {
            let socket = try await Self.reconnect(gateway)
            await settle()
            #expect(socket.requests(for: "msg.sync").isEmpty, "nothing is owed")
        }

        #expect(messages.items.map(\.seq) == [1, 2, 4])

        await client.disconnect()
    }

    @Test("repairs a conversation adopted at zero, which the server also never reports a gap for")
    func repairsAConversationAdoptedAtZero() async throws {
        let server = OneConversationServer("empty")
        server.create()
        let store = RecordingCursorStore()
        let gateway = MockGateway(responder: server.responder)
        let client = ImClient(options: makeOptions(connector: gateway, cursorStore: store.store))
        let messages = Collector(client.messages())

        let first = try await Self.open(client, gateway)
        _ = await waitUntilStored(store, "the adoption at zero") { $0.convSeqs["empty"] == 0 }
        #expect(await client.receivedSeq(in: "empty") == 0)

        server.land(through: 2)
        Self.push(first, "empty", [1, 2])
        _ = await waitUntil("two live messages") { messages.count == 2 }

        server.land(through: 4)
        let second = try await Self.reconnect(gateway)
        let resume = try #require(second.requests(for: "conn.sync").first)
        #expect(resume["convSeqs"]?["empty"]?.intValue == 0)

        _ = await waitUntil("the missed messages") { messages.count == 4 }
        let repair = try #require(second.requests(for: "msg.sync").first)
        #expect(repair["fromSeq"]?.intValue == 3)
        #expect(repair["toSeq"]?.intValue == 4)
        #expect(messages.items.map(\.seq) == [1, 2, 3, 4])

        await client.disconnect()
    }

    @Test("an adoption at zero owes everything from 1, and 2 arriving first repairs it at once")
    func adoptionAtZeroOwesFromOne() async throws {
        let server = OneConversationServer("empty")
        server.create()
        let store = RecordingCursorStore()
        let gateway = MockGateway(responder: server.responder)
        let client = ImClient(options: makeOptions(connector: gateway, cursorStore: store.store))
        let messages = Collector(client.messages())

        let first = try await Self.open(client, gateway)
        _ = await waitUntilStored(store, "the adoption at zero") { $0.convSeqs["empty"] == 0 }

        // "A record of 0" is not "no record": with no record 2 would start the mark and 1 would be
        // lost for good. The conversation is known, so 2 reveals a gap of 1 and the live path repairs
        // it before handing 2 over (CONTRACT §5.7 — "known", not "deliveredSeq > 0"). Until
        // 2026-12-20 the live path did no gap check at deliveredSeq 0: 2 came alone, 1 waited for the
        // next reconnect, and that reconnect handed 2 over a second time ([2, 1, 2]).
        server.land(through: 2)
        Self.push(first, "empty", [2])
        _ = await waitUntil("1, then 2") { messages.count == 2 }
        let live = try #require(first.requests(for: "msg.sync").first)
        #expect(live["fromSeq"]?.intValue == 1)
        #expect(live["toSeq"]?.intValue == 1)
        #expect(messages.items.map(\.seq) == [1, 2])
        #expect(await client.receivedSeq(in: "empty") == 2)

        // Nothing is owed after a reconnect.
        let second = try await Self.reconnect(gateway)
        await settle()
        #expect(second.requests(for: "msg.sync").isEmpty)
        #expect(messages.items.map(\.seq) == [1, 2])

        await client.disconnect()
    }

    @Test("moves the mark over a page that returned nothing but said hasMore by exactly what the page read")
    func emptyPageWithMoreMovesTheMarkByWhatItRead() async throws {
        // An all-hidden page with `hasMore` read `limit` raw rows from its cursor (CONTRACT §5.9): every
        // seq in [cursor, cursor + limit − 1] is hidden, so the mark crosses that span — and not one
        // seq further. Until 2026-12-20 the next cursor was `maxSeq + 1` (the conversation's maximum,
        // not how far the page read) and the mark stayed put; that skipped the rest of the range for
        // good whenever `maxAutoRepairSeq` was above 500. (The old version of this case answered a
        // span of 8 with an empty page and `hasMore`, which a real server cannot do.)
        let server = OneConversationServer("c1")
        let gateway = MockGateway(responder: server.responder)
        let client = ImClient(options: makeOptions(
            connector: gateway,
            requestTimeout: .seconds(30),
            maxAutoRepairSeq: 1000,
            repairTimers: ManualRepairTimers()
        ))
        let messages = Collector(client.messages())

        let first = try await Self.open(client, gateway)
        server.land(through: 2)
        Self.push(first, "c1", [1, 2])
        _ = await waitUntil("two live messages") { messages.count == 2 }

        // Page 1 of [3, 600] (limit 500) comes back empty with `hasMore`; page 2 is left unanswered.
        server.land(through: 600)
        server.setEmptyPagesWithMore(true)
        server.holdSync(number: 2)
        let second = try await Self.reconnect(gateway)
        _ = await waitUntil("page 2") { second.requests(for: "msg.sync").count == 2 }
        let pages = second.requests(for: "msg.sync")
        #expect(pages[0]["fromSeq"]?.intValue == 3)
        #expect(pages[0]["limit"]?.intValue == 500)
        #expect(pages[1]["fromSeq"]?.intValue == 503, "the next page starts after what was read")
        #expect(await client.receivedSeq(in: "c1") == 502, "the mark crossed exactly the hidden span")

        // The socket dies with page 2 unanswered: the next run resumes from the mark, 502 — not 2,
        // not 600.
        server.setEmptyPagesWithMore(false)
        let third = try await Self.reconnect(gateway)
        _ = await waitUntil("the rest of the stretch") { messages.count == 100 }

        let repair = try #require(third.requests(for: "msg.sync").first)
        #expect(repair["fromSeq"]?.intValue == 503)
        #expect(repair["toSeq"]?.intValue == 600)
        #expect(messages.items.map(\.seq) == [1, 2] + Array(Int64(503) ... 600))

        await client.disconnect()
    }

    @Test("resumes from a skipped-to position, not from before the declined range")
    func resumesFromASkippedToPosition() async throws {
        let server = OneConversationServer("c1")
        let gateway = MockGateway(responder: server.responder)
        let client = ImClient(options: makeOptions(connector: gateway, maxAutoRepairSeq: 10))
        let messages = Collector(client.messages())
        let events = Collector(client.sessionEvents())

        let first = try await Self.open(client, gateway)
        server.land(through: 1)
        Self.push(first, "c1", [1])
        _ = await waitUntil("1") { messages.count == 1 }

        server.land(through: 500)
        Self.push(first, "c1", [500])
        _ = await waitUntil("500") { messages.count == 2 }
        _ = await waitUntil("the reload event") {
            events.items.contains(.conversationNeedsReload(conversationId: "c1", fromSeq: 2, toSeq: 499))
        }
        #expect(await client.receivedSeq(in: "c1") == 500)

        server.land(through: 502)
        let second = try await Self.reconnect(gateway)
        _ = await waitUntil("the repair") { !second.requests(for: "msg.sync").isEmpty }

        // The skip committed 499; 500 was handed over and is the mark. The baseline is max(499, 500),
        // so the self-computed range starts at 501 and beats the server's gapsFrom of 500 (CONTRACT
        // §5.6 step 4). Until 2026-12-20 this asserted fromSeq 500 — 500 handed over a second time.
        let repair = try #require(second.requests(for: "msg.sync").first)
        #expect(repair["fromSeq"]?.intValue == 501)
        #expect(repair["toSeq"]?.intValue == 502)
        #expect(await client.committedSeq(in: "c1") == 499)

        await client.disconnect()
    }

    @Test("a conversation adopted above zero resets to the mark, not back to its committed seq")
    func adoptedConversationResetsToTheMark() async throws {
        let server = OneConversationServer("c1")
        server.land(through: 50)
        let gateway = MockGateway(responder: server.responder)
        let client = ImClient(options: makeOptions(connector: gateway))
        let messages = Collector(client.messages())

        let first = try await Self.open(client, gateway)
        _ = await waitUntil("the adoption") { await client.committedSeq(in: "c1") == 50 }
        #expect(await client.receivedSeq(in: "c1") == 50, "adoption moves the received mark")

        server.land(through: 52)
        Self.push(first, "c1", [51, 52])
        _ = await waitUntil("two live messages") { messages.count == 2 }
        #expect(await client.receivedSeq(in: "c1") == 52)

        // One baseline for every conversation (CONTRACT §5.2(2), rule A): max(committedSeq 50, mark
        // 52). Within one process what was handed over is not handed over again because the socket
        // reconnected, and the self-computed range beats the server's gapsFrom of 51. Until
        // 2026-12-20 a committed conversation reset to committedSeq and this asserted
        // [51, 52, 51, 52, 53]. A cold start still replays from 51 (K3).
        server.land(through: 53)
        let second = try await Self.reconnect(gateway)
        _ = await waitUntil("the new message") { messages.count == 3 }
        await settle()

        let repair = try #require(second.requests(for: "msg.sync").first)
        #expect(repair["fromSeq"]?.intValue == 53)
        #expect(repair["toSeq"]?.intValue == 53)
        #expect(messages.items.map(\.seq) == [51, 52, 53])
        #expect(await client.committedSeq(in: "c1") == 50, "the reset commits nothing")

        await client.disconnect()
    }

    @Test("a live message during a held conn.sync does not cost the stretch below it")
    func liveMessageDuringResumeDoesNotLoseTheStretch() async throws {
        // Received 1…3, then a reconnect. While its `conn.sync` is unanswered, 12 arrives live, and a
        // repair of 4…11 would fail. The resume's repair must hand 4…11 over rather than drop them
        // as duplicates of 12, and the received mark may not be pushed past anything not handed over.
        //
        // In TypeScript the live 12 can overtake the resume and this case lost 4…11 for good. Here
        // the resume owns the serial work lane from the moment its `conn.sync` is out, so 12 waits
        // behind it and arrives as a duplicate — the assertion is the same either way: 1…12, each
        // handed over, and nothing owed afterwards.
        let server = OneConversationServer("c1")
        let gateway = MockGateway(responder: server.responder)
        let client = ImClient(options: makeOptions(
            connector: gateway,
            requestTimeout: .seconds(30),
            repairTimers: ManualRepairTimers()
        ))
        let messages = Collector(client.messages())

        let first = try await Self.open(client, gateway)
        server.land(through: 3)
        Self.push(first, "c1", [1, 2, 3])
        _ = await waitUntil("three live messages") { messages.count == 3 }

        server.holdResume(number: 2)
        server.failSync(endingAt: 11)
        server.land(through: 12)

        let second = try await Self.reconnect(gateway)
        Self.push(second, "c1", [12])
        await settle()
        server.releaseHeldResume(on: second)

        _ = await waitUntil("4 through 12") {
            Set(messages.items.map(\.seq)).isSuperset(of: Set(Int64(1) ... 12))
        }
        await settle()
        #expect(messages.items.map(\.seq) == Array(Int64(1) ... 12))
        #expect(await client.receivedSeq(in: "c1") == 12)

        // And the next reconnect owes nothing: no repair at all.
        let third = try await Self.reconnect(gateway)
        await settle()
        #expect(third.requests(for: "msg.sync").isEmpty)
        #expect(await client.highestSeq(in: "c1") == 12)

        await client.disconnect()
    }

    @Test("a snapshot entry of 0 with no received mark hands over every repaired seq")
    func zeroEntryWithoutAMarkHandsEverythingOver() async throws {
        // The Dart review's lost-message path: the snapshot holds 0 (adopted while empty by an
        // earlier process), the first live seq here is 5, so there is no received mark at all. After
        // a reconnect a live 13 arrives while `conn.sync` is unanswered, and the self-computed repair
        // of 1…12 must hand over every seq — judging against `delivered` alone would keep only 5 and
        // 13 and then step the mark over the rest. The entry of 0 also means no `seq - 1` floor is
        // written for 5, so 1…4 are not skipped either.
        //
        // Since 2026-12-20 the conversation is known at 0, so 5 reveals a live gap of 1…4 (CONTRACT
        // §5.7); that live repair fails here and 5 is handed over with the mark still at its base of 0
        // — the state the case is about. (Until then the live path did no gap check at deliveredSeq 0
        // and the live repair did not happen; the resume repair and its judgement are unchanged.) The
        // repair clock never moves, so the same-connection retry does not run.
        let server = OneConversationServer("c1")
        let store = RecordingCursorStore(convSeqs: ["c1": 0])
        let gateway = MockGateway(responder: server.responder)
        let client = ImClient(options: makeOptions(
            connector: gateway,
            requestTimeout: .seconds(30),
            cursorStore: store.store,
            repairTimers: ManualRepairTimers()
        ))
        let messages = Collector(client.messages())

        let first = try await Self.open(client, gateway)
        server.land(through: 5)
        server.setFailingSync(true)
        Self.push(first, "c1", [5])
        _ = await waitUntil("5") { messages.count == 1 }
        let live = try #require(first.requests(for: "msg.sync").first)
        #expect(live["fromSeq"]?.intValue == 1, "known at 0: 5 owes 1…4")
        #expect(live["toSeq"]?.intValue == 4)
        server.setFailingSync(false)
        #expect(await client.committedSeq(in: "c1") == 0, "an entry of 0 gets no first-sight floor")
        #expect(await client.receivedSeq(in: "c1") == 0, "no mark: 5 is not the start of an adopted-at-0 run")

        server.holdResume(number: 2)
        server.land(through: 13)
        let second = try await Self.reconnect(gateway)
        Self.push(second, "c1", [13])
        await settle()
        server.releaseHeldResume(on: second)

        _ = await waitUntil("1 through 13") {
            Set(messages.items.map(\.seq)).isSuperset(of: Set(Int64(1) ... 13))
        }
        await settle()

        let repair = try #require(second.requests(for: "msg.sync").first)
        #expect(repair["fromSeq"]?.intValue == 1)
        #expect(repair["toSeq"]?.intValue == 13)
        #expect(messages.items.map(\.seq) == [5] + Array(Int64(1) ... 13))
        #expect(await client.receivedSeq(in: "c1") == 13)

        // Nothing is owed afterwards.
        let third = try await Self.reconnect(gateway)
        await settle()
        #expect(third.requests(for: "msg.sync").isEmpty)

        await client.disconnect()
    }

    // MARK: - The mark itself

    @Test("the received mark starts at the first seq, moves contiguously, and is never written")
    func receivedMarkIsContiguousAndMemoryOnly() async throws {
        let server = OneConversationServer("c1")
        server.setFailingSync(true)
        let store = RecordingCursorStore()
        let gateway = MockGateway(responder: server.responder)
        let client = ImClient(options: makeOptions(
            connector: gateway,
            cursorStore: store.store,
            repairTimers: ManualRepairTimers()
        ))
        let messages = Collector(client.messages())

        let first = try await Self.open(client, gateway)
        server.land(through: 10)
        Self.push(first, "c1", [7, 8])
        _ = await waitUntil("7 and 8") { messages.count == 2 }
        #expect(await client.receivedSeq(in: "c1") == 8)

        // 10 with 9 missing, and the repair of 9 fails.
        Self.push(first, "c1", [10])
        _ = await waitUntil("10") { messages.count == 3 }
        #expect(await client.receivedSeq(in: "c1") == 8, "a seq past a hole does not move it")
        #expect(await client.highestSeq(in: "c1") == 10)

        // Only the live first-sight adoption (seq - 1) is ever written; the mark itself is memory only.
        #expect(store.current.convSeqs["c1"] == 6)
        #expect(store.savedSnapshots.allSatisfy { ($0.convSeqs["c1"] ?? 6) == 6 })

        await client.disconnect()
    }

    @Test("logging out clears the received mark")
    func logoutClearsTheMark() async throws {
        let server = OneConversationServer("c1")
        let gateway = MockGateway(responder: server.responder)
        let client = ImClient(options: makeOptions(connector: gateway))
        let messages = Collector(client.messages())

        let first = try await Self.open(client, gateway)
        server.land(through: 2)
        Self.push(first, "c1", [1, 2])
        _ = await waitUntil("two live messages") { messages.count == 2 }
        #expect(await client.receivedSeq(in: "c1") == 2)

        await client.logout()
        #expect(await client.receivedSeq(in: "c1") == 0)
    }
}

/// A server holding one conversation, answering `conn.sync` and `msg.sync` honestly from what has
/// "landed" — including `ConnController.Sync`'s rule that a gap is reported only for a `convSeqs`
/// position above zero. A conversation is listed once it exists.
final class OneConversationServer: @unchecked Sendable {
    let conversationId: String

    private let lock = NSLock()
    private var exists = false
    private var maxSeq: Int64 = 0
    private var hidden: Set<Int64> = []
    private var failingSync = false
    private var failingSyncEndingAt: Int64?
    private var emptyPagesWithMore = false
    private var resumes = 0
    private var holdResumeNumber: Int?
    private var held: SentRequest?
    private var syncs = 0
    private var holdSyncNumber: Int?

    init(_ conversationId: String) {
        self.conversationId = conversationId
    }

    var responder: MockChannel.Responder {
        { [self] request, channel in self.answer(request, channel) }
    }

    /// The conversation exists, empty.
    func create() {
        lock.lock()
        exists = true
        lock.unlock()
    }

    /// Everything up to `seq` is stored server-side.
    func land(through seq: Int64) {
        lock.lock()
        exists = true
        maxSeq = max(maxSeq, seq)
        lock.unlock()
    }

    /// `seq` is stored but hidden from this user: `msg.sync` never returns it.
    func hide(_ seq: Int64) {
        lock.lock()
        hidden.insert(seq)
        lock.unlock()
    }

    func setFailingSync(_ value: Bool) {
        lock.lock()
        failingSync = value
        lock.unlock()
    }

    /// Fails any `msg.sync` whose window ends at `seq`.
    func failSync(endingAt seq: Int64) {
        lock.lock()
        failingSyncEndingAt = seq
        lock.unlock()
    }

    /// Every `msg.sync` answers an empty page that says there is more.
    func setEmptyPagesWithMore(_ value: Bool) {
        lock.lock()
        emptyPagesWithMore = value
        lock.unlock()
    }

    /// Leaves the `number`-th `conn.sync` (1-based) unanswered until ``releaseHeldResume(on:)``.
    func holdResume(number: Int) {
        lock.lock()
        holdResumeNumber = number
        lock.unlock()
    }

    /// Leaves the `number`-th `msg.sync` (1-based, counted across sockets) unanswered for good.
    func holdSync(number: Int) {
        lock.lock()
        holdSyncNumber = number
        lock.unlock()
    }

    /// Answers the held `conn.sync` from what has landed by now.
    func releaseHeldResume(on channel: MockChannel) {
        lock.lock()
        let request = held
        held = nil
        let page = request.map { resumePageLocked(for: $0) }
        lock.unlock()

        if let request, let page {
            channel.reply(to: request, data: page)
        }
    }

    private func answer(_ request: SentRequest, _ channel: MockChannel) {
        switch request.target {
        case "conn.sync":
            if let page = resumePage(for: request) {
                channel.reply(to: request, data: page)
            }
        case "msg.sync":
            answerSync(request, channel)
        default:
            _ = MockGateway.answerHousekeeping(request, channel)
        }
    }

    private func resumePage(for request: SentRequest) -> JSONValue? {
        lock.lock()
        defer { lock.unlock() }

        resumes += 1
        if resumes == holdResumeNumber {
            held = request
            return nil
        }
        return resumePageLocked(for: request)
    }

    /// Callers hold `lock`.
    private func resumePageLocked(for request: SentRequest) -> JSONValue {
        guard exists else { return MockGateway.resumePage() }

        let known = request["convSeqs"]?[conversationId]?.intValue ?? 0
        return MockGateway.resumePage(
            conversations: [conversationPayload(conversationId, maxSeq: maxSeq, updatedAt: 100)],
            gapsFrom: known > 0 && maxSeq > known ? [conversationId: known + 1] : [:]
        )
    }

    private func answerSync(_ request: SentRequest, _ channel: MockChannel) {
        guard let from = request["fromSeq"]?.intValue,
              let to = request["toSeq"]?.intValue,
              from <= to
        else { return }

        lock.lock()
        syncs += 1
        if syncs == holdSyncNumber {
            lock.unlock()
            return
        }
        let fails = failingSync || failingSyncEndingAt == to
        let emptyWithMore = emptyPagesWithMore
        let newest = maxSeq
        let invisible = hidden
        lock.unlock()

        if fails {
            channel.reply(to: request, code: .internalError, message: "storage unavailable", traceId: "t-nc")
            return
        }

        if emptyWithMore {
            channel.reply(to: request, data: pagedSyncPayload(
                conversationId: conversationId,
                range: nil,
                maxSeq: newest,
                hasMore: true
            ))
            return
        }

        let upper = min(to, newest)
        let seqs: [Int64] = from <= upper ? (from ... upper).filter { !invisible.contains($0) } : []

        channel.reply(to: request, data: .object([
            "conversationId": .string(conversationId),
            "messages": .array(seqs.map { messagePayload(conversationId: conversationId, seq: $0) }),
            "maxSeq": .int(newest),
            "minSeq": .int(1),
            "hasMore": .bool(false),
        ]))
    }
}
