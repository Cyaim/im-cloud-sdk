using System;
using System.Collections.Generic;
using System.Linq;
using Cyaim.Im.Json;
using NUnit.Framework;

namespace Cyaim.Im.Tests
{
    /// <summary>
    /// sdk/CONTRACT.md §10 K5, K6, K8, K10 and P1–P10 — a repair has an outcome (rule C), a failed one
    /// is retried on the same connection (rule D), and the store is written neither too early (P9) nor
    /// by a closed client (P10). Same names as TypeScript's <c>repair-outcomes.test.ts</c>.
    /// </summary>
    /// <remarks>
    /// <para>
    /// The clock is the harness's <see cref="Threading.ManualDispatcher"/>: the retry is scheduled on
    /// the dispatcher like every other timer in the SDK, so a test turns time by hand and nothing here
    /// sleeps. There is no injectable random — the jitter is real — so a timing assertion states the
    /// ±20 % window rather than an exact delay. While a test waits for "nothing happens" it answers the
    /// heartbeat, so the socket is not torn down for being silent.
    /// </para>
    /// <para>
    /// One deliberate difference in shape, not in rule: a <c>conn.sync</c> run here starts the repairs
    /// of a page side by side (each on its own conversation's queue) and waits for all of them before it
    /// decides whether the conversation cursor may move; TypeScript runs them one after another. So
    /// where TypeScript answers "the first msg.sync, then the second", these answer by conversation.
    /// 契约 §10 的 K5、K6、K8、K10 与 P1–P10：补洞有成败、失败的补洞同连接退避重试、加载前不写、关闭的实例不重写。
    /// </para>
    /// </remarks>
    public sealed class RepairOutcomesTests
    {
        private const long T = Rig.T;

        [Test]
        public void K5_failedRepairHoldsConversationCursor()
        {
            var store = new RecordingCursorStore().Seed("c1", 10).Seed("c2", 5).SeedConversationCursor(T);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect(answerResume: false);
                var listing = Rig.Listing(
                    Rig.Gaps("c1", 11L, "c2", 6L),
                    Rig.Conv("c1", 12, T + 10),
                    Rig.Conv("c2", 7, T + 20));
                harness.AnswerResume(listing);

                // c1's repair fails (retryable); c2's settles.
                Rig.FailFor(harness, "c1", ImErrorCode.InternalError);
                Rig.ReplyFor(harness, "c2", Rig.Window("c2", 6, 7));
                Assert.That(delivered, Has.Count.EqualTo(2));
                harness.Client.FlushCursors();
                harness.Pump();

                Assert.That(harness.Client.CurrentCursors.ConversationCursor, Is.EqualTo(T), "one repair did not settle: the run does not move it");
                Assert.That(store.History.All(s => s.ConversationCursor == T), Is.True, "no write carried a newer conversationCursor");

                // The next run carries the old value, so the server lists c1 again even if it has gone quiet.
                harness.Reconnect();
                Assert.That(harness.LastResume["conversationCursor"].WireLong(), Is.EqualTo(T));
                harness.AnswerResume(Rig.Listing(
                    Rig.Gaps("c1", 11L, "c2", 6L),
                    Rig.Conv("c1", 12, T + 10),
                    Rig.Conv("c2", 7, T + 20)));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.EqualTo(1), "c2 is at its baseline: nothing owed");
                Rig.AssertRepair(harness, 11, 12);
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 11, 12));
                harness.Pump();

                // Every repair of this run settled: now it moves, to the newest updatedAt across the run.
                Assert.That(harness.Client.CurrentCursors.ConversationCursor, Is.EqualTo(T + 20));
                Assert.That(store.Stored.ConversationCursor, Is.EqualTo(T + 20));
                Assert.That(Rig.Tagged(delivered), Is.EqualTo(new[] { "c2:6", "c2:7", "c1:11", "c1:12" }));

                // The retry the first run armed died with its socket.
                Rig.Quiet(harness, TimeSpan.FromSeconds(40));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.EqualTo(1));
            }
        }

        [Test]
        public void K6_failedRepairRetriesOnSameConnection()
        {
            var store = new RecordingCursorStore().Seed("c1", 3);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect();
                var sockets = harness.Transports.Count;

                harness.PushMessage("c1", 4);

                // 8 reveals 5..7; that repair fails, and 8 is handed over above the hole.
                harness.PushMessage("c1", 8);
                Rig.AssertRepair(harness, 5, 7);
                Rig.Fail(harness, ImErrorCode.InternalError);
                Assert.That(Rig.Seqs(delivered), Is.EqualTo(new long[] { 4, 8 }));

                // Nothing before its time (1 s − 20 %)…
                harness.Advance(TimeSpan.FromMilliseconds(790));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.EqualTo(1));

                // …and by 1 s + 20 % it has retried, on the same socket.
                harness.Advance(TimeSpan.FromMilliseconds(410));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.EqualTo(2));
                Rig.AssertRepair(harness, 5, 8, "from mark + 1 to max(deliveredSeq, toSeq of the failed repair)");
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 5, 8));
                harness.Pump();

                // 5, 6, 7 for the first time; 8 a second time — above the hole, at-least-once (§5.2(2)).
                Assert.That(Rig.Seqs(delivered), Is.EqualTo(new long[] { 4, 8, 5, 6, 7, 8 }));
                foreach (var seq in new long[] { 5, 6, 7 })
                {
                    Assert.That(Rig.Count(Rig.Seqs(delivered), seq), Is.EqualTo(1), "hole seq " + seq + " handed over exactly once");
                }

                Assert.That(harness.Transports.Count, Is.EqualTo(sockets), "no reconnect");

                // The hole is closed: a commit of 8 lands at once, and nothing is retried any more.
                harness.Commit("c1", 8);
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(8));
                Rig.Quiet(harness, TimeSpan.FromSeconds(120));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.EqualTo(2));
            }
        }

        [Test]
        public void K8_terminalRefusalSettlesLikeOversized()
        {
            // One scenario, five refusals: a terminal code settles exactly like an oversized range; the
            // held codes (§7.3: 1101 without a token refresh, 1201, 2101, 2102) neither settle nor are
            // retried here.
            var cases = new[]
            {
                new { Code = ImErrorCode.NotGroupMember, Settles = true },
                new { Code = ImErrorCode.TokenExpired, Settles = false },
                new { Code = ImErrorCode.AppDisabled, Settles = false },
                new { Code = 2101 /* AppSuspended */, Settles = false },
                new { Code = 2102 /* AppDeleted */, Settles = false },
            };

            foreach (var c in cases)
            {
                var store = new RecordingCursorStore().Seed("c1", 10).SeedConversationCursor(T);

                // No token refresh configured, so a 1101 is the held refusal and not a reauth.
                using (var harness = new ImTestHarness(delegate(ImClientOptions o) { o.TokenProvider = null; }, store))
                {
                    var delivered = Rig.Record(harness);
                    var reloads = new List<string>();
                    harness.Client.ConversationNeedsReload += reloads.Add;
                    harness.Connect(answerResume: false);
                    harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", 11L), Rig.Conv("c1", 15, T + 5)));
                    Rig.AssertRepair(harness, 11, 15);
                    Rig.Fail(harness, c.Code);
                    harness.Client.FlushCursors();
                    harness.Pump();

                    var label = c.Code.ToString();
                    if (c.Settles)
                    {
                        Assert.That(reloads, Is.EqualTo(new[] { "c1" }), label + ": conversationNeedsReload once");
                        Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(15), label + ": deliveredSeq at toSeq");
                        Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(15), label + ": committedSeq at toSeq");
                        Assert.That(store.StoredSeq("c1"), Is.EqualTo(15));
                        Assert.That(harness.Client.CurrentCursors.ConversationCursor, Is.EqualTo(T + 5), label + ": conversationCursor advances as normal");
                        Assert.That(store.Stored.ConversationCursor, Is.EqualTo(T + 5));
                    }
                    else
                    {
                        Assert.That(reloads, Is.Empty, label + ": no conversationNeedsReload");
                        Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(10), label + ": deliveredSeq does not move");
                        Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(10), label + ": committedSeq does not move");
                        Assert.That(harness.Client.CurrentCursors.ConversationCursor, Is.EqualTo(T), label + ": conversationCursor does not move");
                        Assert.That(store.History.All(s => s.ConvSeqs["c1"] == 10 && s.ConversationCursor == T), Is.True, label + ": nothing written");
                    }

                    // Neither outcome is retried on this connection.
                    Rig.Quiet(harness, TimeSpan.FromSeconds(120));
                    Assert.That(harness.Socket.CountOf("msg.sync"), Is.EqualTo(1), label + ": no same-connection retry");
                    Assert.That(delivered, Is.Empty);
                }
            }
        }

        [Test]
        public void K10_failedResumeRepairRetriesOnSameConnection()
        {
            var store = new RecordingCursorStore().Seed("c1", 10).SeedConversationCursor(T);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect(answerResume: false);
                var sockets = harness.Transports.Count;
                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", 11L), Rig.Conv("c1", 15, T + 5)));
                Rig.Fail(harness, ImErrorCode.ServiceUnavailable);

                // The run just reset deliveredSeq to the baseline: the hole lies entirely above it.
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(10));

                var waited = Rig.AdvanceUntilRepair(harness, 2, 1.3);
                Assert.That(waited, Is.InRange(0.8, 1.25));
                Rig.AssertRepair(harness, 11, 15, "mark + 1, to the failed repair's toSeq though deliveredSeq is only 10");
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 11, 15));
                harness.Pump();

                Assert.That(Rig.Seqs(delivered), Is.EqualTo(new long[] { 11, 12, 13, 14, 15 }));
                Assert.That(harness.Transports.Count, Is.EqualTo(sockets), "no reconnect");
                harness.Client.FlushCursors();
                harness.Pump();

                // The retry succeeded, but the run that failed is over: conversationCursor stays for the next run.
                Assert.That(harness.Client.CurrentCursors.ConversationCursor, Is.EqualTo(T));
                Assert.That(store.History.All(s => s.ConversationCursor == T), Is.True);

                harness.Reconnect();
                Assert.That(harness.LastResume["conversationCursor"].WireLong(), Is.EqualTo(T));
                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", 11L), Rig.Conv("c1", 15, T + 5)));
                Assert.That(harness.Client.CurrentCursors.ConversationCursor, Is.EqualTo(T + 5));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.Zero, "nothing owed: the baseline is the mark");
                Assert.That(delivered, Has.Count.EqualTo(5), "nothing handed over again");
            }
        }

        // ------------------------------------------------------------- retry schedule (§5.10)

        /// <summary>
        /// TypeScript pins the table on its pure function; Unity's is internal to the runtime assembly,
        /// so this measures the delays the retry actually waits on the virtual clock: 1, 2, 4, 8, 16 s,
        /// then 30 s for good, each within ±20 % of its base.
        /// </summary>
        [Test]
        public void Retry_schedule_starts_at_1s_doubles_pins_the_base_at_30s_plus_minus_20_percent()
        {
            var store = new RecordingCursorStore().Seed("c1", 3);
            using (var harness = new ImTestHarness(null, store))
            {
                harness.Connect();
                harness.PushMessage("c1", 6);
                Rig.Fail(harness, ImErrorCode.InternalError);

                var bases = new[] { 1.0, 2, 4, 8, 16, 30, 30, 30 };
                for (var i = 0; i < bases.Length; i++)
                {
                    var waited = Rig.AdvanceUntilRepair(harness, i + 2, bases[i] * 1.2 + 0.2);
                    Assert.That(waited, Is.InRange(bases[i] * 0.8, bases[i] * 1.2 + 0.05), "retry " + (i + 1));
                    Rig.Fail(harness, ImErrorCode.RateLimited);
                }
            }
        }

        [Test]
        public void Retry_ceiling_reports_once_when_the_backoff_reaches_30s_and_keeps_retrying()
        {
            var store = new RecordingCursorStore().Seed("c1", 3);
            using (var harness = new ImTestHarness(null, store))
            {
                var reports = new List<ImGapRepairFailure>();
                harness.Client.GapRepairStillFailing += reports.Add;
                harness.Connect();
                harness.PushMessage("c1", 6);
                Rig.Fail(harness, ImErrorCode.InternalError);

                // Retries 1..5 fail (bases 1, 2, 4, 8, 16 s); arming the 6th reaches the 30 s base.
                for (var attempt = 1; attempt <= 5; attempt++)
                {
                    Assert.That(reports, Is.Empty, "nothing reported before the ceiling (attempt " + attempt + ")");
                    Rig.AdvanceUntilRepair(harness, attempt + 1, 20);
                    Rig.Fail(harness, ImErrorCode.RateLimited);
                }

                Assert.That(reports, Has.Count.EqualTo(1));
                Assert.That(reports[0].Code, Is.EqualTo(ImErrorCode.RateLimited), "carries the last failure's code");
                Assert.That(reports[0].ConversationId, Is.EqualTo("c1"));
                Assert.That(reports[0].ToSeq, Is.EqualTo(5));
                Assert.That(reports[0].Attempts, Is.EqualTo(6), "failed attempts so far, the first repair included");

                // Two more failures at the ceiling: no further report, and it keeps retrying.
                for (var attempt = 6; attempt <= 7; attempt++)
                {
                    var waited = Rig.AdvanceUntilRepair(harness, attempt + 1, 37);
                    Assert.That(waited, Is.InRange(24, 36.05));
                    Rig.Fail(harness, ImErrorCode.InternalError);
                }

                Assert.That(reports, Has.Count.EqualTo(1), "once per retry, not every 30 s");
            }
        }

        // ------------------------------------------------------------------- adversarial probes
        //
        // C and D, alone and with A, B and E: for each, a timing that would lose a message for good, or
        // hand the same message over twice in one process where the contract does not allow it (a seq
        // above a hole may come twice — §5.2(2); the hole itself, never).

        [Test]
        public void Probe_C_across_pages_a_failure_on_page_1_holds_the_cursor_even_when_page_2_settles()
        {
            var store = new RecordingCursorStore().Seed("c1", 10).Seed("c2", 5).SeedConversationCursor(T);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect(answerResume: false);
                harness.AnswerResume(Rig.ListingPage(Rig.Gaps("c1", 11L), true, "p2", Rig.Conv("c1", 12, T + 30)));
                Rig.FailFor(harness, "c1", ImErrorCode.Timeout);

                harness.AnswerResume(Rig.Listing(Rig.Gaps("c2", 6L), Rig.Conv("c2", 7, T + 20)));
                Rig.ReplyFor(harness, "c2", Rig.Window("c2", 6, 7));
                Assert.That(delivered, Has.Count.EqualTo(2));
                Assert.That(harness.Client.CurrentCursors.ConversationCursor, Is.EqualTo(T), "page 1 did not settle");

                // c1 goes quiet. The next run still carries T, so the server lists c1 and it is repaired.
                harness.Reconnect();
                Assert.That(harness.LastResume["conversationCursor"].WireLong(), Is.EqualTo(T));
                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", 11L), Rig.Conv("c1", 12, T + 30), Rig.Conv("c2", 7, T + 20)));
                Rig.AssertRepair(harness, 11, 12);
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 11, 12));
                harness.Pump();

                Assert.That(harness.Client.CurrentCursors.ConversationCursor, Is.EqualTo(T + 30));
                Assert.That(Rig.Tagged(delivered), Is.EqualTo(new[] { "c2:6", "c2:7", "c1:11", "c1:12" }));
            }
        }

        [Test]
        public void Probe_C_and_1201_a_held_repair_is_taken_over_by_the_first_run_after_re_enabling()
        {
            var store = new RecordingCursorStore().Seed("c1", 10).SeedConversationCursor(T);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                var reloads = new List<string>();
                harness.Client.ConversationNeedsReload += reloads.Add;
                harness.Connect(answerResume: false);
                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", 11L), Rig.Conv("c1", 15, T + 5)));
                Rig.Fail(harness, ImErrorCode.AppDisabled);

                // A live message lands while the app is disabled for repairs: its own repair of 11..15
                // is refused the same way, it is handed over, the mark stays at 10 — the commit of 16 is
                // held, and the next run starts from 11.
                harness.PushMessage("c1", 16);
                Rig.AssertRepair(harness, 11, 15);
                Rig.Fail(harness, ImErrorCode.AppDisabled);
                Assert.That(delivered, Has.Count.EqualTo(1));
                harness.Commit("c1", 16);
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(10));

                harness.Reconnect();
                Assert.That(harness.LastResume["convSeqs"]["c1"].WireLong(), Is.EqualTo(10));
                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", 11L), Rig.Conv("c1", 16, T + 6)));
                Rig.AssertRepair(harness, 11, 16);
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 11, 16));
                harness.Pump();

                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(16));
                Assert.That(reloads, Is.Empty);
                for (long seq = 11; seq <= 15; seq++)
                {
                    Assert.That(Rig.Count(Rig.Seqs(delivered), seq), Is.EqualTo(1), "seq " + seq + " exactly once");
                }
            }
        }

        [Test]
        public void Probe_D_a_retry_armed_on_a_socket_that_dies_never_fires_on_the_next_one()
        {
            var store = new RecordingCursorStore().Seed("c1", 3);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect();
                harness.PushMessage("c1", 8);
                Rig.Fail(harness, ImErrorCode.InternalError);

                harness.Reconnect();
                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", 4L), Rig.Conv("c1", 8, T)));
                Rig.AssertRepair(harness, 4, 8);
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 4, 8));
                harness.Pump();
                Assert.That(delivered, Has.Count.EqualTo(6));

                Rig.Quiet(harness, TimeSpan.FromSeconds(120));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.EqualTo(1), "no stale retry on the new socket");
                foreach (var seq in new long[] { 4, 5, 6, 7 })
                {
                    Assert.That(Rig.Count(Rig.Seqs(delivered), seq), Is.EqualTo(1), "hole seq " + seq + " exactly once");
                }
            }
        }

        [Test]
        public void Probe_D_a_retry_whose_own_request_dies_with_the_socket_is_not_re_armed_on_the_next_one()
        {
            var store = new RecordingCursorStore().Seed("c1", 3);
            using (var harness = new ImTestHarness(null, store))
            {
                harness.Connect();
                harness.PushMessage("c1", 8);
                Rig.Fail(harness, ImErrorCode.InternalError);
                Rig.AdvanceUntilRepair(harness, 2, 1.3);

                // The retry's request is in flight; the socket dies (pending requests fail with 1004 — retryable).
                harness.Reconnect();
                harness.AnswerResume();

                // No timer was armed for the socket that is gone: nothing comes due within a retry's
                // longest first wait (a stale retry would fire there and leave the wheel).
                var timers = harness.Dispatcher.PendingTimers;
                harness.Advance(TimeSpan.FromSeconds(1.5));
                Assert.That(harness.Dispatcher.PendingTimers, Is.EqualTo(timers), "no retry timer armed after the socket died");

                Rig.Quiet(harness, TimeSpan.FromSeconds(120));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.Zero, "not re-armed for a socket that is gone");
            }
        }

        /// <summary>
        /// A repair (not a retry) whose request dies with its socket fails retryably (1004) — after the
        /// socket has gone. It is not armed at all: the failure belongs to the dead connection (§5.10).
        /// </summary>
        [Test]
        public void Probe_D_a_repair_whose_request_dies_with_the_socket_arms_no_retry()
        {
            var store = new RecordingCursorStore().Seed("c1", 3);
            using (var harness = new ImTestHarness(null, store))
            {
                harness.Connect();
                harness.PushMessage("c1", 8);
                Rig.AssertRepair(harness, 4, 7);

                harness.Reconnect();
                harness.AnswerResume();
                var timers = harness.Dispatcher.PendingTimers;
                harness.Advance(TimeSpan.FromSeconds(1.5));
                Assert.That(harness.Dispatcher.PendingTimers, Is.EqualTo(timers), "no retry timer armed for the socket that died");
                Rig.Quiet(harness, TimeSpan.FromSeconds(60));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.Zero);
            }
        }

        /// <summary>
        /// The second repair queued behind the first on a dying socket is only sent once the
        /// connection is already Reconnecting, and fails there locally. Unlike the repair in flight
        /// (which fails while the state still reads Open and is undone by the drop that follows),
        /// only the "same connection, still Open" check stops this one arming a timer for a socket
        /// that is gone (§5.10). The next run repairs both holes, each seq once.
        /// 死 socket 上排在后面的第二个补洞在 Reconnecting 下才发出、本地失败：只有「同一连接、仍然 Open」
        /// 那道检查挡得住它给已死的连接挂定时器。（S5 监工探针 Z4 收编。）
        /// </summary>
        [Test]
        public void A_repair_queued_behind_one_on_a_dying_socket_arms_no_retry()
        {
            var store = new RecordingCursorStore().Seed("c1", 3);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect();
                harness.PushMessage("c1", 8);
                Rig.AssertRepair(harness, 4, 7);
                harness.PushMessage("c1", 12);

                harness.Reconnect();
                harness.AnswerResume();
                var timers = harness.Dispatcher.PendingTimers;
                harness.Advance(TimeSpan.FromSeconds(1.5));
                Assert.That(harness.Dispatcher.PendingTimers, Is.EqualTo(timers), "no stale retry timer");
                Rig.Quiet(harness, TimeSpan.FromSeconds(60));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.Zero);
                Assert.That(Rig.Seqs(delivered), Is.EqualTo(new long[] { 8, 12 }));

                harness.Reconnect();
                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", 4L), Rig.Conv("c1", 12, Rig.T + 1)));
                Rig.AssertRepair(harness, 4, 12);
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 4, 12));
                harness.Pump();
                foreach (var seq in new long[] { 4, 5, 6, 7, 9, 10, 11 })
                {
                    Assert.That(Rig.Count(Rig.Seqs(delivered), seq), Is.EqualTo(1), "hole " + seq);
                }
            }
        }

        [Test]
        public void Probe_D_two_failed_live_repairs_in_one_conversation_fold_into_one_retry_each_hole_seq_once()
        {
            var store = new RecordingCursorStore().Seed("c1", 4);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect();

                harness.PushMessage("c1", 8);
                Rig.Fail(harness, ImErrorCode.InternalError);
                harness.PushMessage("c1", 12);
                Rig.AssertRepair(harness, 9, 11);
                Rig.Fail(harness, ImErrorCode.RateLimited);
                Assert.That(delivered, Has.Count.EqualTo(2));

                // E: the game commits 12 while both holes are open — held.
                harness.Commit("c1", 12);
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(4));

                Rig.AdvanceUntilRepair(harness, 3, 1.3);
                Rig.AssertRepair(harness, 5, 12);
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 5, 12));
                harness.Pump();
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(12));

                Rig.Quiet(harness, TimeSpan.FromSeconds(60));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.EqualTo(3), "one retry per conversation");
                var seqs = Rig.Seqs(delivered);
                foreach (var seq in new long[] { 5, 6, 7, 9, 10, 11 })
                {
                    Assert.That(Rig.Count(seqs, seq), Is.EqualTo(1), "hole seq " + seq + " exactly once");
                }

                Assert.That(Rig.Count(seqs, 8), Is.LessThanOrEqualTo(2));
                Assert.That(Rig.Count(seqs, 12), Is.LessThanOrEqualTo(2));
            }
        }

        [Test]
        public void Probe_D_backs_off_and_a_later_success_lands_the_held_commit()
        {
            var store = new RecordingCursorStore().Seed("c1", 3);
            using (var harness = new ImTestHarness(null, store))
            {
                harness.Connect();
                harness.PushMessage("c1", 6);
                Rig.Fail(harness, ImErrorCode.InternalError);
                harness.Commit("c1", 6);

                Rig.AdvanceUntilRepair(harness, 2, 1.3);
                Rig.Fail(harness, ImErrorCode.Timeout);

                // Second retry: 2 s ± 20 %.
                harness.Advance(TimeSpan.FromMilliseconds(1590));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.EqualTo(2));
                harness.Advance(TimeSpan.FromMilliseconds(810));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.EqualTo(3));
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 4, 6));
                harness.Pump();

                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(6));
                Assert.That(store.StoredSeq("c1"), Is.EqualTo(6));
            }
        }

        [Test]
        public void Probe_D_a_terminal_refusal_of_the_retry_settles_it_like_oversized_and_stops_retrying()
        {
            var store = new RecordingCursorStore().Seed("c1", 3);
            using (var harness = new ImTestHarness(null, store))
            {
                var reloads = new List<string>();
                harness.Client.ConversationNeedsReload += reloads.Add;
                harness.Connect();
                harness.PushMessage("c1", 8);
                Rig.Fail(harness, ImErrorCode.InternalError);
                Rig.AdvanceUntilRepair(harness, 2, 1.3);
                Rig.Fail(harness, ImErrorCode.NotGroupMember);

                Assert.That(reloads, Has.Count.EqualTo(1));
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(8), "both cursors at the retry's toSeq");
                Rig.Quiet(harness, TimeSpan.FromSeconds(120));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.EqualTo(2));
            }
        }

        [Test]
        public void Probe_D_and_paging_a_retry_after_a_failure_on_page_2_continues_from_the_mark()
        {
            var store = new RecordingCursorStore().Seed("c1", 10);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect(answerResume: false);
                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", 11L), Rig.Conv("c1", 30, T)));
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 11, 15, 30, hasMore: true));
                harness.Pump();
                Rig.AssertRepair(harness, 16, 30);
                Rig.Fail(harness, ImErrorCode.InternalError);

                Rig.AdvanceUntilRepair(harness, 3, 1.3);
                Rig.AssertRepair(harness, 16, 30);
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 16, 30));
                harness.Pump();

                Assert.That(Rig.Seqs(delivered), Is.EqualTo(Rig.Range(11, 30)), "page 1 not handed over again");
            }
        }

        [Test]
        public void Probe_D_and_B_a_first_sight_conversation_whose_later_gap_repair_fails_is_retried_from_its_adoption_point()
        {
            using (var harness = new ImTestHarness())
            {
                var delivered = Rig.Record(harness);
                harness.Connect();
                harness.PushMessage("c9", 301);
                Assert.That(harness.Client.CommittedSeqOf("c9"), Is.EqualTo(300));

                harness.PushMessage("c9", 304);
                Rig.AssertRepair(harness, 302, 303);
                Rig.Fail(harness, ImErrorCode.InternalError);
                Assert.That(delivered, Has.Count.EqualTo(2));

                Rig.AdvanceUntilRepair(harness, 2, 1.3);
                Rig.AssertRepair(harness, 302, 304);
                harness.Socket.Reply("msg.sync", Rig.Window("c9", 302, 304));
                harness.Pump();

                Assert.That(Rig.Seqs(delivered), Is.EqualTo(new long[] { 301, 304, 302, 303, 304 }));
            }
        }

        [Test]
        public void Probe_D_disconnect_and_logout_leave_no_retry_timer_behind()
        {
            foreach (var leave in new[] { "disconnect", "logout" })
            {
                // The same session twice: once with the repair failing (a retry armed), once with it
                // answered. Whatever timers the closed client keeps otherwise, the retry is not one.
                var withRetry = TimersLeftAfter(leave, failRepair: true);
                var control = TimersLeftAfter(leave, failRepair: false);
                Assert.That(withRetry, Is.EqualTo(control), leave + ": the retry timer was cancelled");
            }
        }

        private static int TimersLeftAfter(string leave, bool failRepair)
        {
            var store = new RecordingCursorStore().Seed("c1", 3);
            using (var harness = new ImTestHarness(null, store))
            {
                harness.Connect();
                harness.PushMessage("c1", 8);
                var before = harness.Dispatcher.PendingTimers;
                if (failRepair)
                {
                    Rig.Fail(harness, ImErrorCode.InternalError);
                    Assert.That(harness.Dispatcher.PendingTimers, Is.EqualTo(before), leave + ": the retry replaced the request's timeout");
                }
                else
                {
                    harness.Socket.Reply("msg.sync", Rig.Window("c1", 4, 7, 8));
                    harness.Pump();
                }

                if (leave == "disconnect")
                {
                    harness.Client.Disconnect();
                }
                else
                {
                    ImTestHarness.Forget(harness.Client.LogoutAsync());
                }

                harness.Pump();
                harness.Pump();
                return harness.Dispatcher.PendingTimers;
            }
        }

        // ----------------------------------------------------------------------- P1–P8

        [Test]
        public void P1_commitBeforeConnectForUnrecordedConversationIsKept()
        {
            var store = new RecordingCursorStore();
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);

                // The game re-derives its cursor from its own database before connecting; the SDK has no record.
                harness.Commit("c1", 50);
                harness.Connect(answerResume: false);
                Assert.That(harness.LastResume["convSeqs"]["c1"].WireLong(), Is.EqualTo(50), "the commit is the position");
                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", 51L), Rig.Conv("c1", 80, T)));

                Rig.AssertRepair(harness, 51, 80, "repaired from above the commit, not adopted at maxSeq");
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 51, 80));
                harness.Pump();

                Assert.That(Rig.Seqs(delivered), Is.EqualTo(Rig.Range(51, 80)));
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(50), "nothing adopted over it");
            }
        }

        [Test]
        public void P2_ownSendHoleRetriedOnSameConnection()
        {
            const long k = 20;
            var store = new RecordingCursorStore().Seed("c1", k);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect();

                Rig.SendAcked(harness, "c1", k + 3);
                harness.Commit("c1", k + 3);
                Rig.AssertRepair(harness, k + 1, k + 2);
                Rig.Fail(harness, ImErrorCode.ServiceUnavailable);
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(k + 3));
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(k), "the commit is held over the hole");
                harness.PushMessage("c1", k + 4);
                Assert.That(delivered, Has.Count.EqualTo(1));

                Rig.AdvanceUntilRepair(harness, 2, 1.3);
                Rig.AssertRepair(harness, k + 1, k + 4, "max(deliveredSeq, toSeq of the failed repair)");
                harness.Socket.Reply("msg.sync", Rig.Window("c1", k + 1, k + 4));
                harness.Pump();

                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(k + 3));
                var seqs = Rig.Seqs(delivered);
                Assert.That(Rig.Count(seqs, k + 1), Is.EqualTo(1));
                Assert.That(Rig.Count(seqs, k + 2), Is.EqualTo(1));
                Assert.That(harness.Transports.Count, Is.EqualTo(1), "no reconnect");
                Rig.Quiet(harness, TimeSpan.FromSeconds(60));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.EqualTo(2));
            }
        }

        [Test]
        public void P3_terminalRetryLandsHeldCommitAboveFailedToSeq()
        {
            var store = new RecordingCursorStore().Seed("c1", 4);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                var reloads = new List<string>();
                harness.Client.ConversationNeedsReload += reloads.Add;
                harness.Connect();

                harness.PushMessage("c1", 8);
                Rig.Fail(harness, ImErrorCode.Timeout);
                harness.PushMessage("c1", 9);
                harness.PushMessage("c1", 10);
                Assert.That(delivered, Has.Count.EqualTo(3));
                harness.Commit("c1", 10);
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(4));

                Rig.AdvanceUntilRepair(harness, 2, 1.3);
                Rig.AssertRepair(harness, 5, 10, "the retry reaches deliveredSeq, above the failed toSeq of 7");
                Rig.Fail(harness, ImErrorCode.NotGroupMember);

                Assert.That(reloads, Is.EqualTo(new[] { "c1" }));
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(10), "the held commit lands");
                Rig.Quiet(harness, TimeSpan.FromSeconds(60));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.EqualTo(2));
            }
        }

        [Test]
        public void P4_reconnectDuringResumeRepair()
        {
            var store = new RecordingCursorStore().Seed("c1", 10).Seed("c2", 20).SeedConversationCursor(T);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                Func<JsonValue> listing = () => Rig.Listing(
                    Rig.Gaps("c1", 11L, "c2", 21L),
                    Rig.Conv("c1", 15, T + 1),
                    Rig.Conv("c2", 25, T + 2));
                harness.Connect(answerResume: false);
                harness.AnswerResume(listing());
                Assert.That(harness.Socket.HasUnanswered("msg.sync"), Is.True);

                // The repairs are in flight; the socket drops.
                harness.Reconnect();
                harness.AnswerResume(listing());
                Rig.AnswerEveryRepair(harness, c => c == "c1" ? 15 : 25);

                Assert.That(harness.Client.CurrentCursors.ConversationCursor, Is.EqualTo(T + 2), "only the new run moves it");
                var c1 = delivered.Where(m => m.ConversationId == "c1").Select(m => m.Seq).ToList();
                var c2 = delivered.Where(m => m.ConversationId == "c2").Select(m => m.Seq).ToList();
                for (long seq = 11; seq <= 15; seq++)
                {
                    Assert.That(Rig.Count(c1, seq), Is.EqualTo(1), "c1 " + seq + " exactly once");
                }

                for (long seq = 21; seq <= 25; seq++)
                {
                    Assert.That(Rig.Count(c2, seq), Is.EqualTo(1), "c2 " + seq + " exactly once");
                }

                var repairs = harness.Socket.CountOf("msg.sync");
                Rig.Quiet(harness, TimeSpan.FromSeconds(60));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.EqualTo(repairs), "no timer left");
            }
        }

        [Test]
        public void P5_oversizedLiveJumpWhileRetryArmed()
        {
            var store = new RecordingCursorStore().Seed("c1", 4);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                var reloads = new List<string>();
                harness.Client.ConversationNeedsReload += reloads.Add;
                harness.Connect();

                harness.PushMessage("c1", 8);
                Rig.Fail(harness, ImErrorCode.InternalError);
                Assert.That(delivered, Has.Count.EqualTo(1));
                harness.Commit("c1", 8);

                harness.PushMessage("c1", 700); // the gap [9, 699] is over 500
                Assert.That(delivered, Has.Count.EqualTo(2));
                Assert.That(reloads, Is.EqualTo(new[] { "c1" }));
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(699), "skipped to the far end; the held commit is covered");

                Rig.Quiet(harness, TimeSpan.FromSeconds(120));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.EqualTo(1), "the retry found nothing owed");
            }
        }

        [Test]
        public void P6_repairRefusedWithAppSuspendedIsHeld()
        {
            foreach (var code in new[] { 2101, 2102 })
            {
                var store = new RecordingCursorStore().Seed("c1", 10).SeedConversationCursor(T);
                using (var harness = new ImTestHarness(null, store))
                {
                    var delivered = Rig.Record(harness);
                    var reloads = new List<string>();
                    harness.Client.ConversationNeedsReload += reloads.Add;
                    Func<JsonValue> listing = () => Rig.Listing(Rig.Gaps("c1", 11L), Rig.Conv("c1", 15, T + 1));
                    harness.Connect(answerResume: false);
                    harness.AnswerResume(listing());
                    Rig.Fail(harness, code);
                    harness.Client.FlushCursors();
                    harness.Pump();

                    Assert.That(reloads, Is.Empty, code + ": no reload");
                    Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(10), code + ": not stepped over");
                    Assert.That(harness.Client.CurrentCursors.ConversationCursor, Is.EqualTo(T), code + ": conversationCursor held");
                    Rig.Quiet(harness, TimeSpan.FromSeconds(60));
                    Assert.That(harness.Socket.CountOf("msg.sync"), Is.EqualTo(1), code + ": not retried on this connection");

                    // The application comes back: the next run repairs.
                    harness.Reconnect();
                    harness.AnswerResume(listing());
                    Rig.AssertRepair(harness, 11, 15);
                    harness.Socket.Reply("msg.sync", Rig.Window("c1", 11, 15));
                    harness.Pump();
                    Assert.That(delivered, Has.Count.EqualTo(5));
                }
            }
        }

        [Test]
        public void P7_allHiddenPageWithHasMoreContinues()
        {
            var store = new RecordingCursorStore().Seed("c1", 10).SeedConversationCursor(T);
            using (var harness = new ImTestHarness(delegate(ImClientOptions o) { o.MaxAutoRepairSeq = 1000; }, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect(answerResume: false);
                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", 11L), Rig.Conv("c1", 700, T + 1)));
                Assert.That(harness.Socket.LastBody("msg.sync")["limit"].WireInt(), Is.EqualTo(500));

                // 500 raw rows, 11..510, all hidden from this user; the server says hasMore.
                harness.Socket.Reply("msg.sync", ImFrames.SyncPage("c1", true, 700));
                harness.Pump();

                Rig.AssertRepair(harness, 511, 700, "continues right after the hidden page");
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 511, 700));
                harness.Pump();
                Assert.That(delivered, Has.Count.EqualTo(190));
                Assert.That(harness.Client.CurrentCursors.ConversationCursor, Is.EqualTo(T + 1));

                // The mark crossed the hidden stretch: a commit of 700 lands at once.
                harness.Commit("c1", 700);
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(700));
            }
        }

        [Test]
        public void P8_failedAdoptionWriteIsRetried()
        {
            var store = new SharedCursorStore { FailFirstSaveCarrying = "c1" };
            using (var harness = new ImTestHarness(
                delegate(ImClientOptions o) { o.CursorFlushInterval = TimeSpan.FromMilliseconds(20); },
                store))
            {
                var delivered = Rig.Record(harness);
                var errors = new List<ImCursorStoreException>();
                harness.Client.CursorStoreSaveFailed += errors.Add;
                harness.Connect();

                harness.PushMessage("c1", 301);
                Assert.That(delivered, Has.Count.EqualTo(1));
                Assert.That(errors, Has.Count.EqualTo(1), "the failure is surfaced");
                Assert.That(store.Saves.Any(s => s.ConvSeqs.ContainsKey("c1")), Is.False);

                // Nothing else writes (no commit, no reconnect) — the adoption entry still reaches the store.
                harness.Advance(TimeSpan.FromMilliseconds(100));
                Assert.That(store.Saves.Any(s => s.ConvSeqs.ContainsKey("c1") && s.ConvSeqs["c1"] == 300), Is.True);
            }
        }

        // ---------------------------------------------------------------------- P9–P10

        [Test]
        public void P9_commitBeforeLoadDoesNotClobberStore()
        {
            // Unity reads the store in the ImClient constructor, synchronously, so no commit can be
            // made before the load has finished; what this pins is the outcome the rule exists for.
            var store = new SharedCursorStore().Seed("c2", 10);
            using (var harness = new ImTestHarness(null, store))
            {
                // Before connect, the game re-derives c1 from its database.
                harness.Commit("c1", 50);
                Assert.That(store.Calls.FirstOrDefault(), Is.EqualTo("load"), "nothing is written before the snapshot has been read");

                harness.Connect(answerResume: false);
                Assert.That(harness.LastResume["convSeqs"]["c1"].WireLong(), Is.EqualTo(50), "merged, then reported");
                Assert.That(harness.LastResume["convSeqs"]["c2"].WireLong(), Is.EqualTo(10));
                Assert.That(store.Saves, Is.Not.Empty, "the merged state was written");
                Assert.That(store.Saves.All(s => s.ConvSeqs.ContainsKey("c2") && s.ConvSeqs["c2"] == 10), Is.True, "c2 never left the store");
                Assert.That(store.Current.ConvSeqs["c1"], Is.EqualTo(50));
            }
        }

        [Test]
        public void P10_disposedClientStopsWriteRetries()
        {
            var store = new SharedCursorStore();
            using (var a = new ImTestHarness(delegate(ImClientOptions o) { o.CursorFlushInterval = TimeSpan.FromMilliseconds(50); }, store))
            {
                var aDelivered = Rig.Record(a);
                var aErrors = new List<ImCursorStoreException>();
                a.Client.CursorStoreSaveFailed += aErrors.Add;
                a.Connect();
                a.PushMessage("c1", 301);
                a.PushMessage("c1", 302);
                Assert.That(aDelivered, Has.Count.EqualTo(2));
                Assert.That(store.Current.ConvSeqs["c1"], Is.EqualTo(300), "first sight adopted and written");

                // 302 is committed but still inside the debounce; the write Disconnect makes fails.
                a.Commit("c1", 302);
                store.FailNext = true;
                a.Client.Disconnect();
                a.Pump();
                Assert.That(aErrors, Has.Count.EqualTo(1));

                // A new client on the same store (a re-login) sees c9 for the first time and adopts it.
                using (var b = new ImTestHarness(null, store))
                {
                    var bDelivered = Rig.Record(b);
                    b.Connect();
                    b.PushMessage("c9", 100);
                    Assert.That(bDelivered, Has.Count.EqualTo(1));
                    Assert.That(store.Current.ConvSeqs, Is.EquivalentTo(new Dictionary<string, long> { { "c1", 300 }, { "c9", 99 } }));
                }

                // Long past the closed client's retry delay: it must not have written its own old snapshot.
                a.Advance(TimeSpan.FromSeconds(60));
                Assert.That(store.Saves.Any(s => s.ConvSeqs.ContainsKey("c1") && s.ConvSeqs["c1"] == 302), Is.False,
                    "the disconnected client wrote nothing after its failed flush");
                Assert.That(store.Current.ConvSeqs, Is.EquivalentTo(new Dictionary<string, long> { { "c1", 300 }, { "c9", 99 } }),
                    "c9's adoption entry survives");
                Assert.That(aErrors, Has.Count.EqualTo(1), "the one flush was attempted and reported");

                // Unity also flushes on Dispose; for an instance Disconnect already closed, that would be
                // the same retry by another name.
                a.Client.Dispose();
                a.Pump();
                Assert.That(store.Current.ConvSeqs, Is.EquivalentTo(new Dictionary<string, long> { { "c1", 300 }, { "c9", 99 } }),
                    "disposing the disconnected client writes nothing either");
            }
        }
    }
}
