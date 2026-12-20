import Foundation
import Testing

@testable import CyaimIM

/// CONTRACT §10 K1–K4, K7, K9, K11 — one baseline for every conversation (rule A), live first sight
/// adopted at `seq − 1` (rule B), commits that never cross a hole (rule E), and the §5.7 gap condition
/// "known", not "`deliveredSeq > 0`". Same names in all five SDKs; ported from
/// `typescript/test/delivery-rules.test.ts`.
///
/// 契约 §10 的 K1–K4、K7、K9、K11：所有会话统一基线、实时首见按 seq−1 采纳、提交不越过洞、§5.7 的缺口条件按「已知」。
@Suite("Delivery rules (CONTRACT §10 K1–K4, K7, K9, K11)")
struct DeliveryRulesTests {
    static let N: Int64 = 40
    static let K: Int64 = 20
    static let T: Int64 = 1_767_225_600_000

    /// K1's scenario, returned so K3 can cold-start on the same store afterwards.
    private static func k1Scenario(
        _ store: RecordingCursorStore
    ) async throws -> (client: ImClient, messages: Collector<ImMessage>) {
        let rig = DeliveryRig(firstResume: MockGateway.resumePage(
            conversations: [conversationPayload("c1", maxSeq: N, updatedAt: T)]
        ))
        let client = ImClient(options: rig.options(cursorStore: store.store))
        let messages = Collector(client.messages())
        let first = try await rig.open(client)
        _ = await waitUntil("adopted at N") { await client.committedSeq(in: "c1") == N }

        first.pushMessages("c1", [N + 1, N + 2, N + 3])
        _ = await waitUntil("three live messages") { messages.count == 3 }

        let socket = try await rig.reconnect()
        let resume = try await socket.request("conn.sync", 0)
        #expect(resume["convSeqs"]?["c1"]?.intValue == N, "convSeqs still reports committedSeq")
        socket.replyResume(
            resume,
            conversations: [conversationPayload("c1", maxSeq: N + 5, updatedAt: T + 1)],
            gapsFrom: ["c1": N + 1]
        )

        let repair = try await socket.request("msg.sync", 0)
        #expect(repair["fromSeq"]?.intValue == N + 4, "from the baseline max(committedSeq, mark) + 1, not from gapsFrom")
        #expect(repair["toSeq"]?.intValue == N + 5)
        socket.replyWindow(repair, "c1", N + 4, N + 5)
        _ = await waitUntil("five") { messages.count == 5 }

        return (client, messages)
    }

    @Test("K1 reconnectDoesNotReplayWhatWasHandedOver")
    func reconnectDoesNotReplayWhatWasHandedOver() async throws {
        let (client, messages) = try await Self.k1Scenario(RecordingCursorStore())

        await settle()
        #expect(messages.items.map(\.seq) == [Self.N + 1, Self.N + 2, Self.N + 3, Self.N + 4, Self.N + 5])
        #expect(await client.committedSeq(in: "c1") == Self.N, "never committed: the reconnect moved nothing durable")

        await client.disconnect()
    }

    @Test("K2 selfComputedFromSeqBeatsGapsFrom")
    func selfComputedFromSeqBeatsGapsFrom() async throws {
        let K = Self.K
        let store = RecordingCursorStore(convSeqs: ["c1": K])
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(cursorStore: store.store))
        let messages = Collector(client.messages())
        let first = try await rig.open(client)

        first.pushMessages("c1", [K + 1, K + 2, K + 3])
        _ = await waitUntil("three live messages") { messages.count == 3 }
        #expect(await client.committedSeq(in: "c1") == K)

        let socket = try await rig.reconnect()
        let resume = try await socket.request("conn.sync", 0)
        #expect(resume["convSeqs"]?["c1"]?.intValue == K)
        socket.replyResume(
            resume,
            conversations: [conversationPayload("c1", maxSeq: K + 5, updatedAt: Self.T)],
            gapsFrom: ["c1": K + 1]
        )

        let repair = try await socket.request("msg.sync", 0)
        #expect(repair["fromSeq"]?.intValue == K + 4)
        #expect(repair["toSeq"]?.intValue == K + 5)
        await settle()
        #expect(socket.requests(for: "msg.sync").count == 1, "exactly one repair, not one per source")

        await client.disconnect()
    }

    @Test("K3 coldStartStillReplaysFromCommitted")
    func coldStartStillReplaysFromCommitted() async throws {
        let N = Self.N
        let store = RecordingCursorStore()
        let (first, _) = try await Self.k1Scenario(store)
        await first.disconnect()
        #expect(store.current.convSeqs["c1"] == N)

        // A new instance on the same store: no mark, so the baseline is committedSeq.
        let rig = DeliveryRig(firstResume: nil)
        let client = ImClient(options: rig.options(cursorStore: store.store))
        let messages = Collector(client.messages())
        let socket = try await rig.open(client)

        let resume = try await socket.request("conn.sync", 0)
        #expect(resume["convSeqs"]?["c1"]?.intValue == N)
        #expect(await client.highestSeq(in: "c1") == N)
        socket.replyResume(
            resume,
            conversations: [conversationPayload("c1", maxSeq: N + 5, updatedAt: Self.T + 1)],
            gapsFrom: ["c1": N + 1]
        )

        let repair = try await socket.request("msg.sync", 0)
        #expect(repair["fromSeq"]?.intValue == N + 1)
        #expect(repair["toSeq"]?.intValue == N + 5)
        socket.replyWindow(repair, "c1", N + 1, N + 5)
        _ = await waitUntil("five") { messages.count == 5 }
        #expect(messages.items.map(\.seq) == Array((N + 1) ... (N + 5)))

        await client.disconnect()
    }

    @Test("K4 liveFirstSightAdoptsAtSeqMinusOneBeforeHandover")
    func liveFirstSightAdoptsAtSeqMinusOneBeforeHandover() async throws {
        // A store whose adoption save is held at a gate: the order "written, then handed over" is then
        // asserted directly — nothing may come out while the write is still out — rather than read off
        // a consumer that happens to look at the store soon enough (TypeScript asserts it inside the
        // synchronous listener; Swift has no synchronous listener).
        let store = GatedCursorStore()
        let rig = DeliveryRig()
        // A debounce long enough that only the synchronous adoption flush can have written the entry.
        let client = ImClient(options: rig.options(cursorStore: store.store, cursorFlushInterval: .seconds(60)))
        let messages = Collector(client.messages())

        // What the store holds when the application receives the message. The SDK yields the message
        // only after the adoption write has returned, so a consumer that reads the store on receipt
        // sees the entry — and with the debounce above, nothing but that flush could have put it there.
        let storedAtHandover = Recorder<Int64?>()
        let stream = client.messages()
        let watcher = Task {
            for await _ in stream {
                storedAtHandover.append(store.current.convSeqs["c1"])
            }
        }

        let socket = try await rig.open(client)
        store.holdOnce { $0.convSeqs["c1"] == 300 }
        socket.pushMessages("c1", [301])
        _ = await waitUntil("the adoption write, held at the gate") { store.isHolding }
        await settle()
        #expect(messages.count == 0, "nothing is handed over while the adoption write is still out")
        #expect(storedAtHandover.items.isEmpty)
        #expect(store.current.convSeqs["c1"] == nil, "the entry has not landed yet")

        store.release()
        _ = await waitUntil("301") { messages.count == 1 }
        _ = await waitUntil("the watcher") { storedAtHandover.items.count == 1 }
        #expect(storedAtHandover.items == [300], "the entry is on disk before the message is handed over")
        #expect(await client.committedSeq(in: "c1") == 300)
        #expect(socket.requests(for: "msg.sync").isEmpty, "first sight is not a gap")
        await client.disconnect()
        watcher.cancel()

        // Cold start: the conversation is known at 300, so the run repairs from 301 instead of adopting.
        let restartRig = DeliveryRig(firstResume: nil)
        let restarted = ImClient(options: restartRig.options(cursorStore: store.store))
        let replayed = Collector(restarted.messages())
        let next = try await restartRig.open(restarted)
        let resume = try await next.request("conn.sync", 0)
        #expect(resume["convSeqs"]?["c1"]?.intValue == 300)
        next.replyResume(
            resume,
            conversations: [conversationPayload("c1", maxSeq: 305, updatedAt: Self.T)],
            gapsFrom: ["c1": 301]
        )

        let repair = try await next.request("msg.sync", 0)
        #expect(repair["fromSeq"]?.intValue == 301)
        #expect(repair["toSeq"]?.intValue == 305)
        next.replyWindow(repair, "c1", 301, 305)
        _ = await waitUntil("five") { replayed.count == 5 }
        #expect(await restarted.committedSeq(in: "c1") == 300, "not adopted at maxSeq")

        await restarted.disconnect()
    }

    @Test("K7 commitNeverCrossesAHole")
    func commitNeverCrossesAHole() async throws {
        let store = RecordingCursorStore(convSeqs: ["c1": 3])
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(cursorStore: store.store, timers: ManualRepairTimers()))
        let messages = Collector(client.messages())
        let first = try await rig.open(client)

        first.pushMessages("c1", [4])
        _ = await waitUntil("4") { messages.count == 1 }
        await client.commit("c1", seq: 4)
        await client.enterBackground()
        #expect(store.current.convSeqs["c1"] == 4)

        // 8 reveals 5…7; that repair fails, 8 is handed over anyway — a hole below a delivered seq.
        first.pushMessages("c1", [8])
        let failedRepair = try await first.request("msg.sync", 0)
        first.replyFailure(failedRepair, code: 1000)
        _ = await waitUntil("8") { messages.count == 2 }
        #expect(await client.highestSeq(in: "c1") == 8)

        // The application stores 8 and commits it. The stored value keeps what it held before that
        // commit — not clamped up to the mark, not past the hole.
        let writes = store.savedSnapshots.count
        await client.commit("c1", seq: 8)
        await client.enterBackground()
        #expect(await client.committedSeq(in: "c1") == 4)
        #expect(store.current.convSeqs["c1"] == 4)
        #expect(store.savedSnapshots.dropFirst(writes).allSatisfy { $0.convSeqs["c1"] == 4 }, "no write carries the commit over 5…7")

        // A crash here would cold-start from 4: the next conn.sync — the same thing a new process
        // sends — reports 4, not 8.
        let socket = try await rig.reconnect()
        let resume = try await socket.request("conn.sync", 0)
        #expect(resume["convSeqs"]?["c1"]?.intValue == 4)
        socket.replyResume(resume, conversations: [conversationPayload("c1", maxSeq: 8, updatedAt: Self.T)], gapsFrom: ["c1": 5])

        let repair = try await socket.request("msg.sync", 0)
        #expect(repair["fromSeq"]?.intValue == 5)
        socket.replyWindow(repair, "c1", 5, 8)

        // The hole is repaired: the held commit lands, whole.
        _ = await waitUntil("the held commit") { await client.committedSeq(in: "c1") == 8 }
        await client.enterBackground()
        #expect(store.current.convSeqs["c1"] == 8)
        _ = await waitUntil("six handed over") { messages.count == 6 }
        #expect(messages.items.map(\.seq) == [4, 8, 5, 6, 7, 8])

        await client.disconnect()
    }

    @Test("K9 adoptedAtZeroFirstLiveSeqThreeRepairsFirst")
    func adoptedAtZeroFirstLiveSeqThreeRepairsFirst() async throws {
        let rig = DeliveryRig(firstResume: MockGateway.resumePage(
            conversations: [conversationPayload("empty", maxSeq: 0, updatedAt: Self.T)]
        ))
        let client = ImClient(options: rig.options())
        let messages = Collector(client.messages())
        let socket = try await rig.open(client)
        _ = await waitUntil("adopted at 0") { await client.cursorSnapshot().convSeqs["empty"] == 0 }
        #expect(await client.highestSeq(in: "empty") == 0)

        socket.pushMessages("empty", [3])
        let repair = try await socket.request("msg.sync", 0)
        #expect(repair["fromSeq"]?.intValue == 1)
        #expect(repair["toSeq"]?.intValue == 2)
        socket.replyWindow(repair, "empty", 1, 2, maxSeq: 3)
        _ = await waitUntil("three") { messages.count == 3 }
        #expect(messages.items.map(\.seq) == [1, 2, 3])

        await client.disconnect()
    }

    /// Sends a message and answers its `msg.send` with `seq`, returning once `send` has returned.
    static func sendAcknowledged(
        _ client: ImClient,
        on socket: MockChannel,
        conversationId: String,
        seq: Int64
    ) async throws {
        let index = socket.requests(for: "msg.send").count
        let send = Task { try await client.sendText("hi", to: .conversation(conversationId)) }
        let request = try await socket.request("msg.send", index)
        socket.reply(to: request, data: .object([
            "messageId": .int(9),
            "seq": .int(seq),
            "conversationId": .string(conversationId),
            "clientMsgId": request["clientMsgId"] ?? .string("cm-own"),
            "createTime": .int(1),
        ]))
        _ = try await send.value
    }

    @Test("K11 ownSendAboveAHoleRepairsBeforeAdvancing")
    func ownSendAboveAHoleRepairsBeforeAdvancing() async throws {
        let K = Self.K
        let store = RecordingCursorStore(convSeqs: ["c1": K])
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(cursorStore: store.store))
        let messages = Collector(client.messages())
        let socket = try await rig.open(client)
        #expect(await client.highestSeq(in: "c1") == K)

        try await Self.sendAcknowledged(client, on: socket, conversationId: "c1", seq: K + 3)

        // Without reconnecting, one msg.sync for the two seqs below our own.
        let repair = try await socket.request("msg.sync", 0)
        #expect(repair["fromSeq"]?.intValue == K + 1)
        #expect(repair["toSeq"]?.intValue == K + 2)
        #expect(await client.highestSeq(in: "c1") == K, "not advanced before the hole is repaired")
        socket.replyWindow(repair, "c1", K + 1, K + 2, maxSeq: K + 3)
        _ = await waitUntil("advanced to the own send") { await client.highestSeq(in: "c1") == K + 3 }
        _ = await waitUntil("two handed over") { messages.count == 2 }
        await settle()
        #expect(messages.items.map(\.seq) == [K + 1, K + 2])

        // The echo of our own send is a duplicate; the next live seq is contiguous — no further repair.
        socket.pushMessages("c1", [K + 3, K + 4])
        _ = await waitUntil("K+4") { messages.count == 3 }
        await settle()
        #expect(messages.items.map(\.seq) == [K + 1, K + 2, K + 4])
        #expect(socket.requests(for: "msg.sync").count == 1)
        #expect(await client.committedSeq(in: "c1") == K, "sending commits nothing")

        await client.disconnect()
    }

    @Test("K11 (first sight) an own send in an unknown conversation is adopted at seq − 1 and flushed")
    func ownSendFirstSightAdoptsAtSeqMinusOne() async throws {
        let store = RecordingCursorStore()
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(cursorStore: store.store, cursorFlushInterval: .seconds(60)))
        let socket = try await rig.open(client)

        try await Self.sendAcknowledged(client, on: socket, conversationId: "fresh", seq: 7)

        _ = await waitUntil("delivered 7") { await client.highestSeq(in: "fresh") == 7 }
        #expect(store.current.convSeqs["fresh"] == 6, "adoption at seq − 1, written at once despite the debounce")
        #expect(await client.committedSeq(in: "fresh") == 6)
        #expect(socket.requests(for: "msg.sync").isEmpty, "first sight is not a gap")

        await client.disconnect()
    }
}

/// Adversarial probes: for each rule, a timing that would lose a message for good if the rule were
/// implemented carelessly. Each ends by asserting every seq reached the application and the stored
/// cursor never passed a seq that did not. Ported from TypeScript's 'adversarial probes'.
///
/// 对抗性探针：每条规则找一个「消息永久收不到」的时序。
@Suite("Delivery rules — adversarial probes")
struct DeliveryRuleProbeTests {
    static let K: Int64 = 20
    static let T: Int64 = 1_767_225_600_000

    @Test("A: a failed hole under a repaired one, on a committed conversation, is repaired from below both after a reconnect")
    func failedHoleUnderARepairedOne() async throws {
        // 1…2 handed; 5 reveals 3…4, repair fails; 9 reveals 6…8, repair succeeds — a window answered
        // in full that starts above the mark. Stepping the mark over it would put the baseline at 9 and
        // 3…4 would never be asked for again.
        let store = RecordingCursorStore(convSeqs: ["c1": 0])
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(cursorStore: store.store, timers: ManualRepairTimers()))
        let messages = Collector(client.messages())
        let first = try await rig.open(client)

        first.pushMessages("c1", [1, 2])
        _ = await waitUntil("1 and 2") { messages.count == 2 }
        await client.commit("c1", seq: 2)

        first.pushMessages("c1", [5])
        let failedRepair = try await first.request("msg.sync", 0)
        first.replyFailure(failedRepair, code: 1000)
        _ = await waitUntil("5") { messages.count == 3 }

        first.pushMessages("c1", [9])
        let second = try await first.request("msg.sync", 1)
        #expect(second["fromSeq"]?.intValue == 6)
        first.replyWindow(second, "c1", 6, 8, maxSeq: 9)
        _ = await waitUntil("6…9") { messages.count == 7 }

        await client.commit("c1", seq: 9)
        #expect(await client.committedSeq(in: "c1") == 2, "held below the hole at 3")

        let socket = try await rig.reconnect()
        #expect(await client.highestSeq(in: "c1") == 2, "the baseline is the mark, below the failed hole")
        let resume = try await socket.request("conn.sync", 0)
        #expect(resume["convSeqs"]?["c1"]?.intValue == 2)
        socket.replyResume(resume, conversations: [conversationPayload("c1", maxSeq: 9, updatedAt: Self.T)], gapsFrom: ["c1": 3])

        let repair = try await socket.request("msg.sync", 0)
        #expect(repair["fromSeq"]?.intValue == 3)
        socket.replyWindow(repair, "c1", 3, 9)
        _ = await waitUntil("the held commit") { await client.committedSeq(in: "c1") == 9 }
        _ = await waitUntilHandedOver(messages, Int64(1) ... 9)

        let seen = Set(messages.items.map(\.seq))
        for seq in Int64(1) ... 9 {
            #expect(seen.contains(seq), "seq \(seq) never reached the application")
        }

        await client.disconnect()
    }

    @Test("A: a resume repair cut off between pages continues from the mark on the next reconnect")
    func resumeRepairCutOffBetweenPages() async throws {
        let store = RecordingCursorStore(convSeqs: ["c1": 10])
        let rig = DeliveryRig(firstResume: nil)
        let client = ImClient(options: rig.options(cursorStore: store.store, timers: ManualRepairTimers()))
        let messages = Collector(client.messages())
        let first = try await rig.open(client)

        let resumeRequest = try await first.request("conn.sync", 0)
        first.replyResume(
            resumeRequest,
            conversations: [conversationPayload("c1", maxSeq: 30, updatedAt: Self.T)],
            gapsFrom: ["c1": 11]
        )
        // First page: 11…15 and hasMore. Then the socket dies before the second page is answered.
        let firstPage = try await first.request("msg.sync", 0)
        first.replyWindow(firstPage, "c1", 11, 15, maxSeq: 30, hasMore: true)
        _ = try await first.request("msg.sync", 1)
        #expect(await client.highestSeq(in: "c1") == 15)

        let socket = try await rig.reconnect()
        #expect(await client.highestSeq(in: "c1") == 15)
        let nextResume = try await socket.request("conn.sync", 0)
        socket.replyResume(
            nextResume,
            conversations: [conversationPayload("c1", maxSeq: 30, updatedAt: Self.T)],
            gapsFrom: ["c1": 11]
        )

        let repair = try await socket.request("msg.sync", 0)
        #expect(repair["fromSeq"]?.intValue == 16)
        socket.replyWindow(repair, "c1", 16, 30)
        _ = await waitUntil("11…30") { messages.count == 20 }
        #expect(messages.items.map(\.seq) == Array(Int64(11) ... 30))

        await client.disconnect()
    }

    /// TypeScript's version pushes 301 while the run's `conn.sync` is unanswered, and the live message
    /// overtakes the run: adopted at 300, then repaired 302…305 when the answer lists it. Here the run
    /// owns the serial work lane from the moment its `conn.sync` is out (see `NeverCommittedTests`'
    /// "a live message during a held conn.sync…"), so 301 waits behind it: the run sees the
    /// conversation first, adopts it at 305, and 301 is then a duplicate. Nothing is handed over below
    /// the adoption and nothing is stored below it either — first sight, by the run instead of the
    /// live path, which §5.5 allows. The probe's question is the same: nothing between is lost *and
    /// recorded as received*. The second half pins that the live path does not re-adopt or regress it.
    ///
    /// 与 TypeScript 的差别：这里恢复流程独占串行队列，301 排在它后面，首见由恢复流程按 305 采纳；不会出现「已交出又被跨过」。
    @Test("B: live first sight while a conn.sync run that lists the conversation is in flight loses nothing between")
    func liveFirstSightDuringAListingRun() async throws {
        let store = RecordingCursorStore()
        let rig = DeliveryRig(firstResume: nil)
        let client = ImClient(options: rig.options(cursorStore: store.store))
        let messages = Collector(client.messages())
        let socket = try await rig.open(client)
        let resume = try await socket.request("conn.sync", 0)

        // 301 arrives live before the run's answer, which lists the conversation at 305.
        socket.pushMessages("c1", [301])
        await settle()
        socket.replyResume(resume, conversations: [conversationPayload("c1", maxSeq: 305, updatedAt: Self.T)])

        _ = await waitUntilStored(store, "the adoption") { $0.convSeqs["c1"] == 305 }
        await settle()
        #expect(messages.count == 0, "nothing below the adoption point is handed over")
        #expect(socket.requests(for: "msg.sync").isEmpty)
        #expect(await client.committedSeq(in: "c1") == 305)

        // The next live seq is contiguous with the adoption.
        socket.pushMessages("c1", [306])
        _ = await waitUntil("306") { messages.count == 1 }
        #expect(socket.requests(for: "msg.sync").isEmpty)
        #expect(store.savedSnapshots.allSatisfy { ($0.convSeqs["c1"] ?? 305) == 305 }, "never stored below the adoption")

        await client.disconnect()
    }

    @Test("B: a live first-sight adoption whose write fails is surfaced, not silent")
    func failedAdoptionWriteIsSurfaced() async throws {
        let store = FlakyCursorStore()
        store.failOnce { $0.convSeqs["c1"] != nil }
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(cursorStore: store.store))
        let messages = Collector(client.messages())
        let events = Collector(client.sessionEvents())
        let socket = try await rig.open(client)

        socket.pushMessages("c1", [301])
        _ = await waitUntil("301") { messages.count == 1 }
        _ = await waitUntil("the save failure, surfaced") {
            events.items.contains { if case .cursorStoreSaveFailed = $0 { return true }; return false }
        }

        await client.disconnect()
    }

    @Test("E + own send: a failed repair under an own-send ack holds every commit above it until a reconnect repairs it")
    func failedRepairUnderAnOwnSendHoldsCommits() async throws {
        let K = Self.K
        let store = RecordingCursorStore(convSeqs: ["c1": K])
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(cursorStore: store.store, timers: ManualRepairTimers()))
        let messages = Collector(client.messages())
        let first = try await rig.open(client)

        // The application commits its own message the moment send returns — before the SDK may even
        // have looked at the acknowledgement. That commit must not land above the hole either.
        try await DeliveryRulesTests.sendAcknowledged(client, on: first, conversationId: "c1", seq: K + 3)
        await client.commit("c1", seq: K + 3)
        #expect(await client.committedSeq(in: "c1") == K)

        let failedRepair = try await first.request("msg.sync", 0)
        first.replyFailure(failedRepair, code: 1000)
        _ = await waitUntil("advanced past the hole") { await client.highestSeq(in: "c1") == K + 3 }

        first.pushMessages("c1", [K + 4])
        _ = await waitUntil("K+4") { messages.count == 1 }
        await client.commit("c1", seq: K + 4)
        await client.enterBackground()
        #expect(await client.committedSeq(in: "c1") == K)
        #expect(store.savedSnapshots.allSatisfy { $0.convSeqs["c1"] == K }, "nothing written past the hole at K+1")

        let socket = try await rig.reconnect()
        let resume = try await socket.request("conn.sync", 0)
        #expect(resume["convSeqs"]?["c1"]?.intValue == K)
        socket.replyResume(resume, conversations: [conversationPayload("c1", maxSeq: K + 4, updatedAt: Self.T)], gapsFrom: ["c1": K + 1])

        let repair = try await socket.request("msg.sync", 0)
        #expect(repair["fromSeq"]?.intValue == K + 1)
        socket.replyWindow(repair, "c1", K + 1, K + 4)
        _ = await waitUntil("the held commit") { await client.committedSeq(in: "c1") == K + 4 }
        _ = await waitUntilHandedOver(messages, [K + 1, K + 2, K + 4])

        let seen = Set(messages.items.map(\.seq))
        for seq in [K + 1, K + 2, K + 4] {
            #expect(seen.contains(seq), "seq \(seq) never reached the application")
        }

        await client.disconnect()
    }
}
