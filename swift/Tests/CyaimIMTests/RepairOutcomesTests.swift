import Foundation
import Testing

@testable import CyaimIM

/// CONTRACT §10 K5, K6, K8, K10 — a repair has an outcome (rule C) and a failed one is retried on the
/// same connection (rule D). Same names in all five SDKs; ported from
/// `typescript/test/repair-outcomes.test.ts`. The retry runs on ``ManualRepairTimers``, so "a fake
/// clock advanced by 1 s" is literal; its jitter is pinned to the bottom of the range (×0.8).
///
/// 契约 §10 的 K5、K6、K8、K10：补洞有成败（未 settle 不推 conversationCursor）、失败的补洞在同一连接上退避重试。
@Suite("Repair outcomes (CONTRACT §10 K5, K6, K8, K10)")
struct RepairOutcomesTests {
    static let T: Int64 = 1_767_225_600_000

    @Test("K5 failedRepairHoldsConversationCursor")
    func failedRepairHoldsConversationCursor() async throws {
        let T = Self.T
        let store = RecordingCursorStore(convSeqs: ["c1": 10, "c2": 5], conversationCursor: T)
        let timers = ManualRepairTimers()
        let rig = DeliveryRig(firstResume: nil)
        let client = ImClient(options: rig.options(cursorStore: store.store, timers: timers))
        let messages = Collector(client.messages())
        let first = try await rig.open(client)

        let listing = [
            conversationPayload("c1", maxSeq: 12, updatedAt: T + 10),
            conversationPayload("c2", maxSeq: 7, updatedAt: T + 20),
        ]
        let resume = try await first.request("conn.sync", 0)
        first.replyResume(resume, conversations: listing, gapsFrom: ["c1": 11, "c2": 6])

        // c1's repair fails (retryable); c2's settles.
        let c1Repair = try await first.request("msg.sync", 0)
        #expect(c1Repair["conversationId"]?.stringValue == "c1")
        first.replyFailure(c1Repair, code: 1000)
        let c2Repair = try await first.request("msg.sync", 1)
        #expect(c2Repair["conversationId"]?.stringValue == "c2")
        first.replyWindow(c2Repair, "c2", 6, 7)
        _ = await waitUntil("c2's two") { messages.count == 2 }
        await settle()
        await client.enterBackground()

        #expect(await client.cursorSnapshot().conversationCursor == T, "one repair did not settle: the run does not move it")
        #expect(store.savedSnapshots.allSatisfy { $0.conversationCursor == T }, "no write carried a newer conversationCursor")

        // The next run carries the old value, so the server lists c1 again even if it has gone quiet.
        let socket = try await rig.reconnect()
        #expect(timers.pending == 0, "the pending retry died with its socket")
        let next = try await socket.request("conn.sync", 0)
        #expect(next["conversationCursor"]?.intValue == T)
        socket.replyResume(next, conversations: listing, gapsFrom: ["c1": 11, "c2": 6])

        let repair = try await socket.request("msg.sync", 0)
        #expect(repair["conversationId"]?.stringValue == "c1", "c2 is at its baseline: nothing owed")
        #expect(repair["fromSeq"]?.intValue == 11)
        socket.replyWindow(repair, "c1", 11, 12)

        // Every repair of this run settled: now it moves, to the newest updatedAt across the run.
        _ = await waitUntil("conversationCursor moved") { await client.cursorSnapshot().conversationCursor == T + 20 }
        await client.enterBackground()
        #expect(store.current.conversationCursor == T + 20)
        _ = await waitUntil("four handed over") { messages.count == 4 }
        #expect(messages.items.map { "\($0.conversationId):\($0.seq)" } == ["c2:6", "c2:7", "c1:11", "c1:12"])

        await client.disconnect()
    }

    @Test("K6 failedRepairRetriesOnSameConnection")
    func failedRepairRetriesOnSameConnection() async throws {
        let store = RecordingCursorStore(convSeqs: ["c1": 3])
        let timers = ManualRepairTimers()
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(cursorStore: store.store, timers: timers))
        let messages = Collector(client.messages())
        let socket = try await rig.open(client)

        socket.pushMessages("c1", [4])
        _ = await waitUntil("4") { messages.count == 1 }

        // 8 reveals 5…7; that repair fails, and 8 is handed over above the hole.
        socket.pushMessages("c1", [8])
        let failed = try await socket.request("msg.sync", 0)
        socket.replyFailure(failed, code: 1000)
        _ = await waitUntil("8") { messages.count == 2 }
        #expect(messages.items.map(\.seq) == [4, 8])
        _ = await waitUntil("one retry armed") { timers.pending == 1 }
        let delay = try #require(timers.delaysInMilliseconds.first)
        #expect(delay >= 800 && delay <= 1200, "first retry after 1 s ± 20 %, got \(delay)")

        // Nothing before its time…
        timers.advance(milliseconds: delay - 1)
        await settle()
        #expect(socket.requests(for: "msg.sync").count == 1)

        // …and a fake clock advanced to 1 s retries, on the same socket.
        timers.advance(milliseconds: 1000 - (delay - 1))
        let retry = try await socket.request("msg.sync", 1)
        #expect(retry["fromSeq"]?.intValue == 5, "from mark + 1")
        #expect(retry["toSeq"]?.intValue == 8, "to max(deliveredSeq, toSeq of the failed repair)")
        socket.replyWindow(retry, "c1", 5, 8)
        // 5, 6, 7 for the first time; 8 a second time — above the hole, at-least-once (§5.2(2)).
        _ = await waitUntil("the hole") { messages.count == 6 }
        #expect(messages.items.map(\.seq) == [4, 8, 5, 6, 7, 8])

        let seen = messages.items.map(\.seq)
        for seq: Int64 in [5, 6, 7] {
            #expect(occurrences(seen, seq) == 1, "hole seq \(seq) handed over exactly once")
        }
        #expect(rig.gateway.openedChannels.count == 1, "no reconnect")
        await settle()
        #expect(timers.pending == 0, "settled: no further retry")

        // The hole is closed: a commit of 8 lands at once.
        await client.commit("c1", seq: 8)
        #expect(await client.committedSeq(in: "c1") == 8)
        timers.advance(by: .seconds(120))
        await settle()
        #expect(socket.requests(for: "msg.sync").count == 2)

        await client.disconnect()
    }

    @Test("K8 terminalRefusalSettlesLikeOversized")
    func terminalRefusalSettlesLikeOversized() async throws {
        // One scenario, five refusals: a terminal code settles exactly like an oversized range; the
        // held codes (§7.3: 1101 without a token refresh, 1201, 2101, 2102) neither settle nor are
        // retried here.
        let T = Self.T
        let cases: [(code: Int, settles: Bool)] = [
            (ImErrorCode.notGroupMember.rawValue, true),
            (ImErrorCode.tokenExpired.rawValue, false),
            (ImErrorCode.appDisabled.rawValue, false),
            (2101, false), // AppSuspended
            (2102, false), // AppDeleted
        ]

        for (code, settles) in cases {
            let store = RecordingCursorStore(convSeqs: ["c1": 10], conversationCursor: T)
            let timers = ManualRepairTimers()
            let rig = DeliveryRig(firstResume: nil)
            // No token provider: a 1101 is not cured by a reauth here, which is what makes it the
            // held case rather than the reauth-succeeded one.
            let client = ImClient(options: rig.options(cursorStore: store.store, timers: timers))
            let messages = Collector(client.messages())
            let events = Collector(client.sessionEvents())
            let socket = try await rig.open(client)

            let resume = try await socket.request("conn.sync", 0)
            socket.replyResume(
                resume,
                conversations: [conversationPayload("c1", maxSeq: 15, updatedAt: T + 5)],
                gapsFrom: ["c1": 11]
            )
            let repair = try await socket.request("msg.sync", 0)
            socket.replyFailure(repair, code: code)

            if settles {
                _ = await waitUntilStored(store, "\(code): the run completes") { $0.conversationCursor == T + 5 }
                await settle()
                #expect(reloadedConversations(events) == ["c1"], "\(code): conversationNeedsReload once")
                #expect(await client.highestSeq(in: "c1") == 15, "\(code): deliveredSeq at toSeq")
                #expect(await client.committedSeq(in: "c1") == 15, "\(code): committedSeq at toSeq")
                #expect(store.current.convSeqs["c1"] == 15)
                #expect(await client.cursorSnapshot().conversationCursor == T + 5, "\(code): conversationCursor advances as normal")
            } else {
                await settle()
                await client.enterBackground()
                #expect(reloadedConversations(events).isEmpty, "\(code): no conversationNeedsReload")
                #expect(await client.highestSeq(in: "c1") == 10, "\(code): deliveredSeq does not move")
                #expect(await client.committedSeq(in: "c1") == 10, "\(code): committedSeq does not move")
                #expect(await client.cursorSnapshot().conversationCursor == T, "\(code): conversationCursor does not move")
                #expect(
                    store.savedSnapshots.allSatisfy { $0.convSeqs["c1"] == 10 && $0.conversationCursor == T },
                    "\(code): nothing written"
                )
            }

            // Neither outcome is retried on this connection.
            #expect(timers.pending == 0, "\(code): no retry armed")
            timers.advance(by: .seconds(120))
            await settle()
            #expect(socket.requests(for: "msg.sync").count == 1, "\(code): no same-connection retry")
            #expect(messages.count == 0)

            await client.disconnect()
        }
    }

    @Test("K10 failedResumeRepairRetriesOnSameConnection")
    func failedResumeRepairRetriesOnSameConnection() async throws {
        let T = Self.T
        let store = RecordingCursorStore(convSeqs: ["c1": 10], conversationCursor: T)
        let timers = ManualRepairTimers()
        let rig = DeliveryRig(firstResume: nil)
        let client = ImClient(options: rig.options(cursorStore: store.store, timers: timers))
        let messages = Collector(client.messages())
        let first = try await rig.open(client)

        let listing = [conversationPayload("c1", maxSeq: 15, updatedAt: T + 5)]
        let resume = try await first.request("conn.sync", 0)
        first.replyResume(resume, conversations: listing, gapsFrom: ["c1": 11])
        let failed = try await first.request("msg.sync", 0)
        first.replyFailure(failed, code: 1005)
        _ = await waitUntil("one retry armed") { timers.pending == 1 }
        // The run just reset deliveredSeq to the baseline: the hole lies entirely above it.
        #expect(await client.highestSeq(in: "c1") == 10)

        timers.advance(by: .seconds(1))
        let retry = try await first.request("msg.sync", 1)
        #expect(retry["fromSeq"]?.intValue == 11, "mark + 1")
        #expect(retry["toSeq"]?.intValue == 15, "the failed repair's toSeq, though deliveredSeq is only 10")
        first.replyWindow(retry, "c1", 11, 15)
        _ = await waitUntil("11…15") { messages.count == 5 }
        #expect(messages.items.map(\.seq) == Array(Int64(11) ... 15))
        #expect(rig.gateway.openedChannels.count == 1, "no reconnect")
        await settle()
        await client.enterBackground()

        // The retry succeeded, but the run that failed is over: conversationCursor stays for the next run.
        #expect(await client.cursorSnapshot().conversationCursor == T)
        #expect(store.savedSnapshots.allSatisfy { $0.conversationCursor == T })

        let socket = try await rig.reconnect()
        let next = try await socket.request("conn.sync", 0)
        #expect(next["conversationCursor"]?.intValue == T)
        socket.replyResume(next, conversations: listing, gapsFrom: ["c1": 11])
        _ = await waitUntil("conversationCursor moved") { await client.cursorSnapshot().conversationCursor == T + 5 }
        #expect(socket.requests(for: "msg.sync").isEmpty, "nothing owed: the baseline is the mark")
        #expect(messages.count == 5, "nothing handed over again")

        await client.disconnect()
    }
}

@Suite("Repair retry schedule (CONTRACT §5.10)")
struct RepairRetryScheduleTests {
    private static func milliseconds(_ attempt: Int, _ unit: Double) -> Double {
        (ImRepairRetry.delay(forAttempt: attempt, unit: unit).seconds * 1_000).rounded()
    }

    @Test("starts at 1 s, doubles, pins the base at 30 s, ±20 % around it")
    func schedule() {
        #expect(Self.milliseconds(1, 0.5) == 1_000)
        #expect(Self.milliseconds(2, 0.5) == 2_000)
        #expect(Self.milliseconds(5, 0.5) == 16_000)
        #expect(Self.milliseconds(6, 0.5) == 30_000)
        #expect(Self.milliseconds(1_000_000, 0.5) == 30_000, "the exponent cannot run away")
        #expect(Self.milliseconds(1, 0) == 800)
        #expect(Self.milliseconds(1, 1) == 1_200)
        #expect(Self.milliseconds(9, 0) == 24_000)
        #expect(Self.milliseconds(9, 1) == 36_000)
    }
}

/// Adversarial probes for C and D, alone and with A, B and E: for each, a timing that would lose a
/// message for good, or hand the same message over twice in one process where the contract does not
/// allow it (a seq *above* a hole may come twice — §5.2(2); the hole itself, never).
///
/// C、D 及其与 A、B、E 组合的对抗探针。
@Suite("Repair outcomes — adversarial probes")
struct RepairOutcomeProbeTests {
    static let T: Int64 = 1_767_225_600_000

    @Test("C across pages: a failure on page 1 holds the cursor even when page 2 settles, and the next run lists it again")
    func failureOnPageOneHoldsTheCursor() async throws {
        let T = Self.T
        let store = RecordingCursorStore(convSeqs: ["c1": 10, "c2": 5], conversationCursor: T)
        let rig = DeliveryRig(firstResume: nil)
        let client = ImClient(options: rig.options(cursorStore: store.store, timers: ManualRepairTimers()))
        let messages = Collector(client.messages())
        let first = try await rig.open(client)

        let page1 = try await first.request("conn.sync", 0)
        first.replyResume(
            page1,
            conversations: [conversationPayload("c1", maxSeq: 12, updatedAt: T + 30)],
            gapsFrom: ["c1": 11],
            nextCursor: "p2",
            hasMore: true
        )
        let c1Repair = try await first.request("msg.sync", 0)
        first.replyFailure(c1Repair, code: 1004)
        let page2 = try await first.request("conn.sync", 1)
        first.replyResume(page2, conversations: [conversationPayload("c2", maxSeq: 7, updatedAt: T + 20)], gapsFrom: ["c2": 6])
        let c2Repair = try await first.request("msg.sync", 1)
        first.replyWindow(c2Repair, "c2", 6, 7)
        _ = await waitUntil("c2's two") { messages.count == 2 }
        await settle()
        #expect(await client.cursorSnapshot().conversationCursor == T, "page 1 did not settle")

        // c1 goes quiet. The next run still carries T, so the server lists c1 and it is repaired.
        let socket = try await rig.reconnect()
        let next = try await socket.request("conn.sync", 0)
        #expect(next["conversationCursor"]?.intValue == T)
        socket.replyResume(
            next,
            conversations: [
                conversationPayload("c1", maxSeq: 12, updatedAt: T + 30),
                conversationPayload("c2", maxSeq: 7, updatedAt: T + 20),
            ],
            gapsFrom: ["c1": 11]
        )
        let repair = try await socket.request("msg.sync", 0)
        socket.replyWindow(repair, "c1", 11, 12)
        _ = await waitUntil("conversationCursor moved") { await client.cursorSnapshot().conversationCursor == T + 30 }
        _ = await waitUntil("four handed over") { messages.count == 4 }
        #expect(messages.items.map { "\($0.conversationId):\($0.seq)" } == ["c2:6", "c2:7", "c1:11", "c1:12"])

        await client.disconnect()
    }

    @Test("C + 1201: a held repair is taken over by the first run after re-enabling, nothing skipped")
    func heldRepairIsTakenOverByTheNextRun() async throws {
        let T = Self.T
        let store = RecordingCursorStore(convSeqs: ["c1": 10], conversationCursor: T)
        let timers = ManualRepairTimers()
        let rig = DeliveryRig(firstResume: nil)
        let client = ImClient(options: rig.options(cursorStore: store.store, timers: timers))
        let messages = Collector(client.messages())
        let events = Collector(client.sessionEvents())
        let first = try await rig.open(client)

        let resume = try await first.request("conn.sync", 0)
        first.replyResume(resume, conversations: [conversationPayload("c1", maxSeq: 15, updatedAt: T + 5)], gapsFrom: ["c1": 11])
        let held = try await first.request("msg.sync", 0)
        first.replyFailure(held, code: 1201)

        // A live message lands while the app is disabled for repairs. Its own live repair of 11…15 is
        // refused the same way; 16 is handed over, but the mark stays at 10 — the commit of 16 is
        // held, and the next run starts from 11.
        first.pushMessages("c1", [16])
        let live = try await first.request("msg.sync", 1)
        #expect(live["fromSeq"]?.intValue == 11)
        first.replyFailure(live, code: 1201)
        _ = await waitUntil("16") { messages.count == 1 }
        await client.commit("c1", seq: 16)
        #expect(await client.committedSeq(in: "c1") == 10)
        #expect(timers.pending == 0, "held: not retried on this connection")

        let socket = try await rig.reconnect()
        let next = try await socket.request("conn.sync", 0)
        #expect(next["convSeqs"]?["c1"]?.intValue == 10)
        socket.replyResume(next, conversations: [conversationPayload("c1", maxSeq: 16, updatedAt: T + 6)], gapsFrom: ["c1": 11])
        let repair = try await socket.request("msg.sync", 0)
        #expect(repair["fromSeq"]?.intValue == 11)
        socket.replyWindow(repair, "c1", 11, 16)
        _ = await waitUntil("the held commit") { await client.committedSeq(in: "c1") == 16 }
        #expect(reloadedConversations(events).isEmpty)
        _ = await waitUntilHandedOver(messages, Int64(11) ... 15)
        await settle()
        let seen = messages.items.map(\.seq)
        for seq in Int64(11) ... 15 {
            #expect(occurrences(seen, seq) == 1, "seq \(seq) exactly once")
        }

        await client.disconnect()
    }

    @Test("D: a retry armed on a socket that dies never fires on the next one — the hole is handed over once")
    func retryDiesWithItsSocket() async throws {
        let store = RecordingCursorStore(convSeqs: ["c1": 3])
        let timers = ManualRepairTimers()
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(cursorStore: store.store, timers: timers))
        let messages = Collector(client.messages())
        let first = try await rig.open(client)

        first.pushMessages("c1", [8])
        let failed = try await first.request("msg.sync", 0)
        first.replyFailure(failed, code: 1000)
        _ = await waitUntil("one retry armed") { timers.pending == 1 }

        let socket = try await rig.reconnect()
        #expect(timers.pending == 0)
        let resume = try await socket.request("conn.sync", 0)
        socket.replyResume(resume, conversations: [conversationPayload("c1", maxSeq: 8, updatedAt: Self.T)], gapsFrom: ["c1": 4])
        let repair = try await socket.request("msg.sync", 0)
        socket.replyWindow(repair, "c1", 4, 8)
        _ = await waitUntil("the hole") { messages.count == 6 }

        timers.advance(by: .seconds(120))
        await settle()
        #expect(socket.requests(for: "msg.sync").count == 1, "no stale retry on the new socket")
        let seen = messages.items.map(\.seq)
        for seq: Int64 in [4, 5, 6, 7] {
            #expect(occurrences(seen, seq) == 1, "hole seq \(seq) exactly once")
        }

        await client.disconnect()
    }

    @Test("D: a retry whose own request dies with the socket is not re-armed on the next one")
    func retryInFlightIsNotRearmed() async throws {
        let store = RecordingCursorStore(convSeqs: ["c1": 3])
        let timers = ManualRepairTimers()
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(cursorStore: store.store, timers: timers))
        let first = try await rig.open(client)

        first.pushMessages("c1", [8])
        let failed = try await first.request("msg.sync", 0)
        first.replyFailure(failed, code: 1000)
        _ = await waitUntil("one retry armed") { timers.pending == 1 }
        timers.advance(by: .seconds(1))
        _ = try await first.request("msg.sync", 1)

        // The retry's request is in flight; the socket dies (pending requests fail with 1004 —
        // retryable).
        let next = try await rig.reconnect()
        await settle()
        #expect(timers.pending == 0, "not re-armed for a socket that is gone")
        let resume = try await next.request("conn.sync", 0)
        next.replyResume(resume, conversations: [])

        await client.disconnect()
    }

    @Test("D: two failed live repairs in one conversation fold into one retry; each hole seq once")
    func twoFailuresFoldIntoOneRetry() async throws {
        let store = RecordingCursorStore(convSeqs: ["c1": 4])
        let timers = ManualRepairTimers()
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(cursorStore: store.store, timers: timers))
        let messages = Collector(client.messages())
        let socket = try await rig.open(client)

        socket.pushMessages("c1", [8])
        let firstFailure = try await socket.request("msg.sync", 0)
        socket.replyFailure(firstFailure, code: 1000)
        _ = await waitUntil("8") { messages.count == 1 }
        socket.pushMessages("c1", [12])
        let secondFailure = try await socket.request("msg.sync", 1)
        #expect(secondFailure["fromSeq"]?.intValue == 9)
        socket.replyFailure(secondFailure, code: 1003)
        _ = await waitUntil("12") { messages.count == 2 }
        await settle()
        #expect(timers.pending == 1, "one retry per conversation")

        // E: the application commits 12 while both holes are open — held.
        await client.commit("c1", seq: 12)
        #expect(await client.committedSeq(in: "c1") == 4)

        timers.advance(by: .seconds(1))
        let retry = try await socket.request("msg.sync", 2)
        #expect(retry["fromSeq"]?.intValue == 5)
        #expect(retry["toSeq"]?.intValue == 12)
        socket.replyWindow(retry, "c1", 5, 12)
        _ = await waitUntil("the held commit") { await client.committedSeq(in: "c1") == 12 }
        _ = await waitUntilHandedOver(messages, [5, 6, 7, 9, 10, 11])
        await settle()
        #expect(timers.pending == 0)
        let seen = messages.items.map(\.seq)
        for seq: Int64 in [5, 6, 7, 9, 10, 11] {
            #expect(occurrences(seen, seq) == 1, "hole seq \(seq) exactly once")
        }
        #expect(occurrences(seen, 8) <= 2 && occurrences(seen, 12) <= 2)

        await client.disconnect()
    }

    @Test("D backs off: a retry that fails again waits twice as long, and a later success lands the held commit (D + E)")
    func retryBacksOff() async throws {
        let store = RecordingCursorStore(convSeqs: ["c1": 3])
        let timers = ManualRepairTimers()
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(cursorStore: store.store, timers: timers))
        let messages = Collector(client.messages())
        let socket = try await rig.open(client)

        socket.pushMessages("c1", [6])
        let failed = try await socket.request("msg.sync", 0)
        socket.replyFailure(failed, code: 1000)
        _ = await waitUntil("6") { messages.count == 1 }
        await client.commit("c1", seq: 6)

        _ = await waitUntil("one retry armed") { timers.pending == 1 }
        timers.advance(by: .seconds(1))
        let firstRetry = try await socket.request("msg.sync", 1)
        socket.replyFailure(firstRetry, code: 1004)
        _ = await waitUntil("re-armed") { timers.pending == 1 }
        let delay = try #require(timers.delaysInMilliseconds.first)
        #expect(delay.rounded() == 1_600, "second retry: 2 s − 20 % with the jitter at its bottom")

        timers.advance(milliseconds: 1_599)
        await settle()
        #expect(socket.requests(for: "msg.sync").count == 2)
        timers.advance(milliseconds: 1)
        let secondRetry = try await socket.request("msg.sync", 2)
        socket.replyWindow(secondRetry, "c1", 4, 6)
        _ = await waitUntil("the held commit") { await client.committedSeq(in: "c1") == 6 }
        await client.enterBackground()
        #expect(store.current.convSeqs["c1"] == 6)

        await client.disconnect()
    }

    @Test("D: a terminal refusal of the retry settles it like oversized and stops retrying")
    func terminalRefusalOfTheRetry() async throws {
        let store = RecordingCursorStore(convSeqs: ["c1": 3])
        let timers = ManualRepairTimers()
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(cursorStore: store.store, timers: timers))
        let events = Collector(client.sessionEvents())
        let socket = try await rig.open(client)

        socket.pushMessages("c1", [8])
        let failed = try await socket.request("msg.sync", 0)
        socket.replyFailure(failed, code: 1000)
        _ = await waitUntil("one retry armed") { timers.pending == 1 }
        timers.advance(by: .seconds(1))
        let retry = try await socket.request("msg.sync", 1)
        socket.replyFailure(retry, code: ImErrorCode.notGroupMember.rawValue)
        _ = await waitUntil("the reload") { reloadedConversations(events).count == 1 }
        #expect(await client.committedSeq(in: "c1") == 8, "both cursors at the retry's toSeq")
        await settle()
        #expect(timers.pending == 0)
        timers.advance(by: .seconds(120))
        await settle()
        #expect(socket.requests(for: "msg.sync").count == 2)

        await client.disconnect()
    }

    @Test("D + paging: a retry after a failure on page 2 of a repair continues from the mark, page 1 not handed over again")
    func retryAfterAFailureOnPageTwo() async throws {
        let store = RecordingCursorStore(convSeqs: ["c1": 10])
        let timers = ManualRepairTimers()
        let rig = DeliveryRig(firstResume: nil)
        let client = ImClient(options: rig.options(cursorStore: store.store, timers: timers))
        let messages = Collector(client.messages())
        let socket = try await rig.open(client)

        let resume = try await socket.request("conn.sync", 0)
        socket.replyResume(resume, conversations: [conversationPayload("c1", maxSeq: 30, updatedAt: Self.T)], gapsFrom: ["c1": 11])
        let page1 = try await socket.request("msg.sync", 0)
        socket.replyWindow(page1, "c1", 11, 15, maxSeq: 30, hasMore: true)
        let page2 = try await socket.request("msg.sync", 1)
        socket.replyFailure(page2, code: 1000)
        _ = await waitUntil("one retry armed") { timers.pending == 1 }

        timers.advance(by: .seconds(1))
        let retry = try await socket.request("msg.sync", 2)
        #expect(retry["fromSeq"]?.intValue == 16)
        #expect(retry["toSeq"]?.intValue == 30)
        socket.replyWindow(retry, "c1", 16, 30)
        _ = await waitUntil("11…30") { messages.count == 20 }
        #expect(messages.items.map(\.seq) == Array(Int64(11) ... 30))

        await client.disconnect()
    }

    @Test("D + B: a first-sight conversation whose later gap repair fails is retried from its adoption point")
    func firstSightThenFailedGapIsRetried() async throws {
        let timers = ManualRepairTimers()
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(timers: timers))
        let messages = Collector(client.messages())
        let socket = try await rig.open(client)

        socket.pushMessages("c9", [301])
        _ = await waitUntil("301") { messages.count == 1 }
        #expect(await client.committedSeq(in: "c9") == 300)
        socket.pushMessages("c9", [304])
        let failed = try await socket.request("msg.sync", 0)
        socket.replyFailure(failed, code: 1000)
        _ = await waitUntil("304") { messages.count == 2 }
        _ = await waitUntil("one retry armed") { timers.pending == 1 }

        timers.advance(by: .seconds(1))
        let retry = try await socket.request("msg.sync", 1)
        #expect(retry["fromSeq"]?.intValue == 302)
        #expect(retry["toSeq"]?.intValue == 304)
        socket.replyWindow(retry, "c9", 302, 304)
        _ = await waitUntil("the hole") { messages.count == 5 }
        #expect(messages.items.map(\.seq) == [301, 304, 302, 303, 304])

        await client.disconnect()
    }

    @Test("D: disconnect() and logout() leave no retry timer behind")
    func leavingCancelsTheRetry() async throws {
        for leave in ["disconnect", "logout"] {
            let timers = ManualRepairTimers()
            let rig = DeliveryRig()
            let client = ImClient(options: rig.options(
                cursorStore: RecordingCursorStore(convSeqs: ["c1": 3]).store,
                timers: timers
            ))
            let socket = try await rig.open(client)

            socket.pushMessages("c1", [8])
            let failed = try await socket.request("msg.sync", 0)
            socket.replyFailure(failed, code: 1000)
            _ = await waitUntil("\(leave): one retry armed") { timers.pending == 1 }

            if leave == "disconnect" {
                await client.disconnect()
            } else {
                await client.logout()
            }
            #expect(timers.pending == 0, "\(leave): timer cleared")
        }
    }

    @Test("D: disconnect() and logout() with a repair still in flight leave no retry timer behind")
    func leavingDuringARepairArmsNoRetry() async throws {
        // The lane task is cancelled first, so the unanswered msg.sync fails with CancellationError —
        // "retry" — possibly while the socket still reads open and after the retries were dropped.
        // 断开时还在途的补洞被取消，按「重试」分类；不许在撤销之后再登记一个定时器。
        for leave in ["disconnect", "logout"] {
            let timers = ManualRepairTimers()
            let rig = DeliveryRig()
            let client = ImClient(options: rig.options(
                cursorStore: RecordingCursorStore(convSeqs: ["c1": 3]).store,
                timers: timers
            ))
            let socket = try await rig.open(client)

            socket.pushMessages("c1", [8])
            let inFlight = try await socket.request("msg.sync", 0)
            #expect(inFlight["fromSeq"]?.intValue == 4)

            if leave == "disconnect" {
                await client.disconnect()
            } else {
                await client.logout()
            }
            await settle()
            #expect(timers.pending == 0, "\(leave): no retry armed by the repair it cut short")
        }
    }

    @Test("D on the real clock: the default timer retries after about a second")
    func defaultClockRetriesAfterASecond() async throws {
        let store = RecordingCursorStore(convSeqs: ["c1": 3])
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(cursorStore: store.store))
        let messages = Collector(client.messages())
        let socket = try await rig.open(client)

        socket.pushMessages("c1", [6])
        let failed = try await socket.request("msg.sync", 0)
        let failedAt = ContinuousClock.now
        socket.replyFailure(failed, code: 1000)
        _ = await waitUntil("the retry", timeout: .seconds(3)) { socket.requests(for: "msg.sync").count == 2 }
        let waited = ContinuousClock.now - failedAt
        #expect(waited >= .milliseconds(700), "waited \(waited)")

        let retry = try await socket.request("msg.sync", 1)
        socket.replyWindow(retry, "c1", 4, 6)
        _ = await waitUntil("the hole") { messages.count == 4 }

        await client.disconnect()
    }
}

/// P1–P10 (CONTRACT §10): the 2026-12-20 reviews' probes, kept as conformance cases every SDK carries
/// under the same names. P9 and P10 come from the second review of the reference implementation
/// (a commit before the store is loaded must not clobber it; a client that is gone must not keep
/// retrying its writes).
///
/// 契约 §10 的 P1–P10：监工探针固化成五份同名的正式用例。
@Suite("Delivery rules (CONTRACT §10 P1–P10)")
struct DeliveryProbeConformanceTests {
    static let T: Int64 = 1_767_225_600_000
    static let K: Int64 = 20

    @Test("P1 commitBeforeConnectForUnrecordedConversationIsKept")
    func commitBeforeConnectForUnrecordedConversationIsKept() async throws {
        let rig = DeliveryRig(firstResume: nil)
        let client = ImClient(options: rig.options(cursorStore: RecordingCursorStore().store))
        let messages = Collector(client.messages())

        // The app re-derives its cursor from its own database before connecting; the SDK has no record.
        await client.commit("c1", seq: 50)
        let socket = try await rig.open(client)
        let resume = try await socket.request("conn.sync", 0)
        #expect(resume["convSeqs"]?["c1"]?.intValue == 50, "the commit is the position")
        socket.replyResume(resume, conversations: [conversationPayload("c1", maxSeq: 80, updatedAt: Self.T)], gapsFrom: ["c1": 51])

        let repair = try await socket.request("msg.sync", 0)
        #expect(repair["fromSeq"]?.intValue == 51, "repaired from above the commit, not adopted at maxSeq")
        #expect(repair["toSeq"]?.intValue == 80)
        socket.replyWindow(repair, "c1", 51, 80)
        _ = await waitUntil("51…80") { messages.count == 30 }
        #expect(messages.items.map(\.seq) == Array(Int64(51) ... 80))
        #expect(await client.committedSeq(in: "c1") == 50, "nothing adopted over it")

        await client.disconnect()
    }

    @Test("P2 ownSendHoleRetriedOnSameConnection")
    func ownSendHoleRetriedOnSameConnection() async throws {
        let K = Self.K
        let timers = ManualRepairTimers()
        let store = RecordingCursorStore(convSeqs: ["c1": K])
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(cursorStore: store.store, timers: timers))
        let messages = Collector(client.messages())
        let socket = try await rig.open(client)

        try await DeliveryRulesTests.sendAcknowledged(client, on: socket, conversationId: "c1", seq: K + 3)
        await client.commit("c1", seq: K + 3)
        let failed = try await socket.request("msg.sync", 0)
        socket.replyFailure(failed, code: 1005)
        _ = await waitUntil("advanced past the hole") { await client.highestSeq(in: "c1") == K + 3 }
        #expect(await client.committedSeq(in: "c1") == K, "the commit is held over the hole")
        socket.pushMessages("c1", [K + 4])
        _ = await waitUntil("K+4") { messages.count == 1 }

        timers.advance(by: .seconds(1))
        let retry = try await socket.request("msg.sync", 1)
        #expect(retry["fromSeq"]?.intValue == K + 1)
        #expect(retry["toSeq"]?.intValue == K + 4, "max(deliveredSeq, toSeq of the failed repair)")
        socket.replyWindow(retry, "c1", K + 1, K + 4)
        _ = await waitUntil("the held commit") { await client.committedSeq(in: "c1") == K + 3 }
        // The commit lands in the same actor turn that yields K+1…K+4; the collector drains on its own
        // task. Wait for what is asserted, and give a duplicate the chance to show.
        _ = await waitUntilHandedOver(messages, [K + 1, K + 2])
        await settle()
        let seen = messages.items.map(\.seq)
        #expect(occurrences(seen, K + 1) == 1)
        #expect(occurrences(seen, K + 2) == 1)
        #expect(rig.gateway.openedChannels.count == 1, "no reconnect")
        await settle()
        #expect(timers.pending == 0)

        await client.disconnect()
    }

    @Test("P3 terminalRetryLandsHeldCommitAboveFailedToSeq")
    func terminalRetryLandsHeldCommitAboveFailedToSeq() async throws {
        let timers = ManualRepairTimers()
        let store = RecordingCursorStore(convSeqs: ["c1": 4])
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(cursorStore: store.store, timers: timers))
        let messages = Collector(client.messages())
        let events = Collector(client.sessionEvents())
        let socket = try await rig.open(client)

        socket.pushMessages("c1", [8])
        let failed = try await socket.request("msg.sync", 0)
        socket.replyFailure(failed, code: 1004)
        _ = await waitUntil("8") { messages.count == 1 }
        socket.pushMessages("c1", [9, 10])
        _ = await waitUntil("9 and 10") { messages.count == 3 }
        await client.commit("c1", seq: 10)
        #expect(await client.committedSeq(in: "c1") == 4)

        timers.advance(by: .seconds(1))
        let retry = try await socket.request("msg.sync", 1)
        #expect(retry["toSeq"]?.intValue == 10, "the retry reaches deliveredSeq, above the failed toSeq of 7")
        socket.replyFailure(retry, code: ImErrorCode.notGroupMember.rawValue)
        _ = await waitUntil("the reload") { reloadedConversations(events).count == 1 }
        await settle()
        #expect(reloadedConversations(events) == ["c1"])
        #expect(await client.committedSeq(in: "c1") == 10, "the held commit lands")
        #expect(timers.pending == 0)

        await client.disconnect()
    }

    @Test("P4 reconnectDuringResumeRepair")
    func reconnectDuringResumeRepair() async throws {
        let T = Self.T
        let timers = ManualRepairTimers()
        let store = RecordingCursorStore(convSeqs: ["c1": 10, "c2": 20], conversationCursor: T)
        let rig = DeliveryRig(firstResume: nil)
        let client = ImClient(options: rig.options(cursorStore: store.store, timers: timers))
        let messages = Collector(client.messages())
        let first = try await rig.open(client)

        let listing = [
            conversationPayload("c1", maxSeq: 15, updatedAt: T + 1),
            conversationPayload("c2", maxSeq: 25, updatedAt: T + 2),
        ]
        let gaps: [String: Int64] = ["c1": 11, "c2": 21]
        let resume = try await first.request("conn.sync", 0)
        first.replyResume(resume, conversations: listing, gapsFrom: gaps)
        _ = try await first.request("msg.sync", 0)

        // c1's repair is in flight; the socket drops. From here on, every conn.sync and msg.sync on
        // whatever socket is current is answered honestly — including one the old run may still send
        // on the new socket before it gives way to the new run.
        let answered = Recorder<String>()
        first.serverClose(code: 1006, reason: nil)
        _ = await waitUntil("the new run moves conversationCursor", timeout: .seconds(5)) {
            guard let socket = rig.gateway.lastChannel, socket !== first else { return false }
            for request in socket.requests where !answered.items.contains(request.id) {
                switch request.target {
                case "conn.sync":
                    answered.append(request.id)
                    socket.replyResume(request, conversations: listing, gapsFrom: gaps)
                case "msg.sync":
                    answered.append(request.id)
                    let conversationId = request["conversationId"]?.stringValue ?? ""
                    let from = request["fromSeq"]?.intValue ?? 1
                    let to = request["toSeq"]?.intValue ?? 0
                    socket.replyWindow(request, conversationId, from, to, maxSeq: conversationId == "c1" ? 15 : 25)
                default:
                    break
                }
            }
            return await client.cursorSnapshot().conversationCursor == T + 2
        }
        await settle()

        let c1 = handedOver(messages, in: "c1")
        let c2 = handedOver(messages, in: "c2")
        for seq in Int64(11) ... 15 {
            #expect(occurrences(c1, seq) == 1, "c1 \(seq) exactly once")
        }
        for seq in Int64(21) ... 25 {
            #expect(occurrences(c2, seq) == 1, "c2 \(seq) exactly once")
        }
        #expect(timers.pending == 0)

        await client.disconnect()
    }

    @Test("P5 oversizedLiveJumpWhileRetryArmed")
    func oversizedLiveJumpWhileRetryArmed() async throws {
        let timers = ManualRepairTimers()
        let store = RecordingCursorStore(convSeqs: ["c1": 4])
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(cursorStore: store.store, timers: timers))
        let messages = Collector(client.messages())
        let events = Collector(client.sessionEvents())
        let socket = try await rig.open(client)

        socket.pushMessages("c1", [8])
        let failed = try await socket.request("msg.sync", 0)
        socket.replyFailure(failed, code: 1000)
        _ = await waitUntil("8") { messages.count == 1 }
        await client.commit("c1", seq: 8)
        _ = await waitUntil("one retry armed") { timers.pending == 1 }

        socket.pushMessages("c1", [700]) // the gap [9, 699] is over 500
        _ = await waitUntil("700") { messages.count == 2 }
        #expect(reloadedConversations(events) == ["c1"])
        #expect(await client.committedSeq(in: "c1") == 699, "skipped to the far end; the held commit is covered")

        timers.advance(by: .seconds(120))
        await settle()
        #expect(socket.requests(for: "msg.sync").count == 1, "the retry found nothing owed")
        #expect(timers.pending == 0)

        await client.disconnect()
    }

    @Test("P6 repairRefusedWithAppSuspendedIsHeld")
    func repairRefusedWithAppSuspendedIsHeld() async throws {
        let T = Self.T
        for code in [2101, 2102] {
            let timers = ManualRepairTimers()
            let store = RecordingCursorStore(convSeqs: ["c1": 10], conversationCursor: T)
            let rig = DeliveryRig(firstResume: nil)
            let client = ImClient(options: rig.options(cursorStore: store.store, timers: timers))
            let messages = Collector(client.messages())
            let events = Collector(client.sessionEvents())
            let first = try await rig.open(client)

            let listing = [conversationPayload("c1", maxSeq: 15, updatedAt: T + 1)]
            let resume = try await first.request("conn.sync", 0)
            first.replyResume(resume, conversations: listing, gapsFrom: ["c1": 11])
            let refused = try await first.request("msg.sync", 0)
            first.replyFailure(refused, code: code)
            await settle()
            await client.enterBackground()
            #expect(reloadedConversations(events).isEmpty, "\(code): no reload")
            #expect(await client.committedSeq(in: "c1") == 10, "\(code): not stepped over")
            #expect(await client.cursorSnapshot().conversationCursor == T, "\(code): conversationCursor held")
            #expect(timers.pending == 0, "\(code): not retried on this connection")

            // The application comes back: the next run repairs.
            let socket = try await rig.reconnect()
            let next = try await socket.request("conn.sync", 0)
            socket.replyResume(next, conversations: listing, gapsFrom: ["c1": 11])
            let repair = try await socket.request("msg.sync", 0)
            #expect(repair["fromSeq"]?.intValue == 11)
            socket.replyWindow(repair, "c1", 11, 15)
            _ = await waitUntil("\(code): 11…15") { messages.count == 5 }

            await client.disconnect()
        }
    }

    @Test("P7 allHiddenPageWithHasMoreContinues")
    func allHiddenPageWithHasMoreContinues() async throws {
        let T = Self.T
        let store = RecordingCursorStore(convSeqs: ["c1": 10], conversationCursor: T)
        let rig = DeliveryRig(firstResume: nil)
        let client = ImClient(options: rig.options(
            cursorStore: store.store,
            timers: ManualRepairTimers(),
            maxAutoRepairSeq: 1000
        ))
        let messages = Collector(client.messages())
        let socket = try await rig.open(client)

        let resume = try await socket.request("conn.sync", 0)
        socket.replyResume(resume, conversations: [conversationPayload("c1", maxSeq: 700, updatedAt: T + 1)], gapsFrom: ["c1": 11])
        let first = try await socket.request("msg.sync", 0)
        #expect(first["limit"]?.intValue == 500)
        // 500 raw rows, 11…510, all hidden from this user; the server says hasMore.
        socket.replyWindow(first, "c1", 1, 0, maxSeq: 700, hasMore: true)

        let second = try await socket.request("msg.sync", 1)
        #expect(second["fromSeq"]?.intValue == 511, "continues right after the hidden page")
        #expect(second["toSeq"]?.intValue == 700)
        socket.replyWindow(second, "c1", 511, 700)
        _ = await waitUntil("511…700") { messages.count == 190 }
        _ = await waitUntil("the run completes") { await client.cursorSnapshot().conversationCursor == T + 1 }

        // The mark crossed the hidden stretch: a commit of 700 lands at once.
        await client.commit("c1", seq: 700)
        #expect(await client.committedSeq(in: "c1") == 700)

        await client.disconnect()
    }

    @Test("P8 failedAdoptionWriteIsRetried")
    func failedAdoptionWriteIsRetried() async throws {
        let store = FlakyCursorStore()
        store.failOnce { $0.convSeqs["c1"] != nil }
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(cursorStore: store.store, cursorFlushInterval: .milliseconds(20)))
        let messages = Collector(client.messages())
        let events = Collector(client.sessionEvents())
        let socket = try await rig.open(client)

        socket.pushMessages("c1", [301])
        _ = await waitUntil("301") { messages.count == 1 }
        _ = await waitUntil("the failure, surfaced") {
            events.items.contains { if case .cursorStoreSaveFailed = $0 { return true }; return false }
        }

        // Nothing else writes (no commit, no reconnect) — the adoption entry still reaches the store.
        _ = await waitUntil("the entry, written by the retry", timeout: .seconds(3)) {
            store.savedSnapshots.contains { $0.convSeqs["c1"] == 300 }
        }
        #expect(store.failedSaves == 1)

        await client.disconnect()
    }

    @Test("P9 commitBeforeLoadDoesNotClobberStore")
    func commitBeforeLoadDoesNotClobberStore() async throws {
        // A store holding another conversation's position, a debounce of zero, and a commit for a
        // conversation with no record before connect(). Written before the load, the snapshot would be
        // {c1: 50} alone — and the load would then read back a store with c2 gone: c2 first sight,
        // adopted at a newer maxSeq, everything between lost.
        let store = FlakyCursorStore(ImCursorSnapshot(convSeqs: ["c2": 10], conversationCursor: 0, scope: nil))
        let rig = DeliveryRig(firstResume: nil)
        let client = ImClient(options: rig.options(cursorStore: store.store, cursorFlushInterval: .zero))

        await client.commit("c1", seq: 50)
        await settle()
        #expect(store.savedSnapshots.isEmpty, "nothing is written before the store has been loaded")
        #expect(store.current.convSeqs == ["c2": 10])

        let socket = try await rig.open(client)
        let resume = try await socket.request("conn.sync", 0)
        #expect(resume["convSeqs"]?["c1"]?.intValue == 50)
        #expect(resume["convSeqs"]?["c2"]?.intValue == 10)
        #expect(!store.savedSnapshots.isEmpty, "written right after the load merged it")
        #expect(store.savedSnapshots.allSatisfy { $0.convSeqs["c2"] == 10 }, "c2 never disappeared")
        #expect(store.current.convSeqs == ["c1": 50, "c2": 10])

        await client.disconnect()
    }

    @Test("P10 disposedClientStopsWriteRetries")
    func disposedClientStopsWriteRetries() async throws {
        let store = FlakyCursorStore()

        // Client A: adopts c1 at 300, takes 301, commits it — and its last write fails. Its debounce
        // (and so the first write retry it would arm) is 300 ms: long enough that the commit is still
        // pending when it disconnects, and short enough that a retry, if one were armed, falls well
        // inside the 1 s watched below.
        let rigA = DeliveryRig()
        let a = ImClient(options: rigA.options(cursorStore: store.store, cursorFlushInterval: .milliseconds(300)))
        let messagesA = Collector(a.messages())
        let eventsA = Collector(a.sessionEvents())
        let socketA = try await rigA.open(a)
        socketA.pushMessages("c1", [301])
        _ = await waitUntil("301") { messagesA.count == 1 }
        _ = await waitUntilStored(store, "the adoption") { $0.convSeqs["c1"] == 300 }
        store.failOnce { $0.convSeqs["c1"] == 301 }
        await a.commit("c1", seq: 301)
        await a.disconnect()
        #expect(store.failedSaves == 1, "the flush on disconnect was tried once")
        _ = await waitUntil("and reported") {
            eventsA.items.contains { if case .cursorStoreSaveFailed = $0 { return true }; return false }
        }

        // Directly: A writes nothing after disconnect(), however long it is given — not "B's entry
        // survived", which a slow B would also pass while A was still retrying. The write retry sleeps
        // on the real clock (as in TypeScript; the manual clock drives repair retries only), so "past
        // A's retry interval" is real time: 1 s against a first retry due 300 ms after the failure. A is
        // kept alive across the wait — its retry timer holds it weakly, and a released A would pass for
        // one that stopped retrying.
        let writesAtDisconnect = store.savedSnapshots.count
        try? await Task.sleep(for: .seconds(1))
        #expect(store.savedSnapshots.count == writesAtDisconnect, "A wrote nothing after disconnect()")
        #expect(store.failedSaves == 1, "and no further failed attempt")
        #expect(store.current.convSeqs["c1"] == 300, "A's failed snapshot never landed")

        // Client B on the same store: first sight of c9, adopted at 99.
        let rigB = DeliveryRig()
        let b = ImClient(options: rigB.options(cursorStore: store.store))
        let messagesB = Collector(b.messages())
        let socketB = try await rigB.open(b)
        socketB.pushMessages("c9", [100])
        _ = await waitUntil("100") { messagesB.count == 1 }
        _ = await waitUntilStored(store, "B's adoption") { $0.convSeqs["c9"] == 99 }
        let writesAfterB = store.savedSnapshots.count

        // Long past A's retry interval: nothing from A lands over B's entry.
        try? await Task.sleep(for: .seconds(1))
        #expect(store.savedSnapshots.dropFirst(writesAfterB - 1).allSatisfy { $0.convSeqs["c9"] == 99 }, "no stale write from A")
        #expect(store.current.convSeqs["c9"] == 99)

        withExtendedLifetime(a) {}
        await b.disconnect()
    }

    @Test("cursor writes are serialised: an older snapshot never lands after a newer one (S4 review R1)")
    func overlappingCursorWritesLandInOrder() async throws {
        // A save that is really asynchronous, and the commit's write held at its gate. While that write
        // is out, c9 is seen live for the first time. Its adoption write must queue behind the held one
        // and take its snapshot when it runs — not go out beside it. Side by side, the adoption's
        // {c1, c9} landed first and the held {c1} landed over it: the store lost c9's entry with nothing
        // marking it for a rewrite, and a cold start would adopt past whatever arrived offline.
        let store = GatedCursorStore()
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(cursorStore: store.store, cursorFlushInterval: .zero))
        let messages = Collector(client.messages())
        let socket = try await rig.open(client)

        store.holdOnce { $0.convSeqs["c1"] == 5 && $0.convSeqs["c9"] == nil }
        await client.commit("c1", seq: 5)
        _ = await waitUntil("the commit's write, held at the gate") { store.isHolding }

        socket.pushMessages("c9", [100])
        await settle()
        #expect(store.mostConcurrentSaves == 1, "the adoption write did not start beside the held one")
        #expect(messages.count == 0, "100 is not handed over before its adoption entry has landed")

        store.release()
        _ = await waitUntil("100, once the adoption entry landed") { messages.count == 1 }
        #expect(store.mostConcurrentSaves == 1, "never two saves in flight")
        #expect(store.current.convSeqs["c9"] == 99, "the store ends with the adoption entry")
        #expect(store.current.convSeqs["c1"] == 5)

        let landed = store.savedSnapshots
        if let first = landed.firstIndex(where: { $0.convSeqs["c9"] != nil }) {
            #expect(landed[first...].allSatisfy { $0.convSeqs["c9"] == 99 }, "once on disk, c9 never left it")
        } else {
            Issue.record("the adoption entry never landed")
        }

        await client.disconnect()
    }
}

@Suite("Repair retry ceiling (CONTRACT §5.10)")
struct RepairRetryCeilingTests {
    @Test("reports once when the backoff reaches 30 s, and keeps retrying")
    func reportsOnceAtTheCeiling() async throws {
        let timers = ManualRepairTimers()
        let store = RecordingCursorStore(convSeqs: ["c1": 3])
        let rig = DeliveryRig()
        let client = ImClient(options: rig.options(cursorStore: store.store, timers: timers))
        let events = Collector(client.sessionEvents())
        let socket = try await rig.open(client)

        socket.pushMessages("c1", [6])
        let failed = try await socket.request("msg.sync", 0)
        socket.replyFailure(failed, code: 1000)

        @Sendable func ceilingReports() -> [(attempts: Int, code: Int)] {
            events.items.compactMap {
                if case .gapRepairStillFailing(_, _, let attempts, let lastError) = $0 {
                    return (attempts, lastError.code.rawValue)
                }
                return nil
            }
        }

        // Retries 1…5 fail (bases 1, 2, 4, 8, 16 s); arming the 6th reaches the 30 s base.
        for attempt in 1 ... 5 {
            _ = await waitUntil("retry \(attempt) armed") { timers.pending == 1 }
            #expect(ceilingReports().isEmpty, "nothing reported before the ceiling (attempt \(attempt))")
            let delay = try #require(timers.delaysInMilliseconds.first)
            timers.advance(milliseconds: delay)
            let retry = try await socket.request("msg.sync", attempt)
            socket.replyFailure(retry, code: 1003)
        }
        _ = await waitUntil("retry 6 armed") { timers.pending == 1 }
        let ceiling = try #require(timers.delaysInMilliseconds.first)
        #expect(ceiling.rounded() == 24_000, "30 s − 20 % with the jitter at its bottom")
        _ = await waitUntil("the report") { ceilingReports().count == 1 }
        #expect(ceilingReports().first?.code == 1003, "carries the last failure's code")
        #expect(ceilingReports().first?.attempts == 6)

        // Two more failures at the ceiling: no further report, and it keeps retrying.
        for attempt in 6 ... 7 {
            let delay = try #require(timers.delaysInMilliseconds.first)
            timers.advance(milliseconds: delay)
            let retry = try await socket.request("msg.sync", attempt)
            socket.replyFailure(retry, code: 1000)
            _ = await waitUntil("re-armed") { timers.pending == 1 }
        }
        await settle()
        #expect(ceilingReports().count == 1, "once per retry, not every 30 s")

        await client.disconnect()
    }
}
