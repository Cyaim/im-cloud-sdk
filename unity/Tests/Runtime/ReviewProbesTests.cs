using System;
using System.Collections.Generic;
using System.Linq;
using NUnit.Framework;

namespace Cyaim.Im.Tests
{
    /// <summary>
    /// The timings the TypeScript supervisor used against the reference implementation (S1 review:
    /// R1b, R3, R9, N1, N2, F3 and their variants), replayed against Unity. Most coincide with a P case;
    /// these keep the reviewer's exact sequence — the variants (N1b, N3a/b, N4) are not in §10.
    /// 监工在 TypeScript 上用过的探针时序，在 Unity 上原样重放。
    /// </summary>
    public sealed class ReviewProbesTests
    {
        private const long T = Rig.T;

        /// <summary>R1b: commit before connect, no snapshot entry, listed at 80 → {c1:50} reported, [51, 80] repaired.</summary>
        [Test]
        public void R1b_commit_before_connect_establishes_the_position()
        {
            using (var harness = new ImTestHarness())
            {
                var delivered = Rig.Record(harness);
                harness.Commit("c1", 50);
                harness.Connect(answerResume: false);
                Assert.That(harness.LastResume["convSeqs"]["c1"].WireLong(), Is.EqualTo(50));
                harness.AnswerResume(Rig.Listing(null, Rig.Conv("c1", 80, T)));
                Rig.AssertRepair(harness, 51, 80);
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 51, 80));
                harness.Pump();
                Assert.That(Rig.Seqs(delivered), Is.EqualTo(Rig.Range(51, 80)));
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(50));
            }
        }

        /// <summary>
        /// N3a: the store holds 70, the game commits 50 before connect → 70 is reported (monotonic).
        /// </summary>
        [Test]
        public void N3a_a_lower_commit_before_connect_does_not_lower_the_stored_entry()
        {
            using (var harness = new ImTestHarness(null, new RecordingCursorStore().Seed("c1", 70)))
            {
                harness.Commit("c1", 50);
                harness.Connect(answerResume: false);
                Assert.That(harness.LastResume["convSeqs"]["c1"].WireLong(), Is.EqualTo(70));
                harness.AnswerResume(Rig.Listing(null, Rig.Conv("c1", 80, T)));
                Rig.AssertRepair(harness, 71, 80);
            }
        }

        /// <summary>
        /// N3b: the store holds 30, the game commits 50 before connect. In TypeScript the commit lands
        /// before the load (no record yet: it establishes 50, and the load merges by max). Unity reads the
        /// store in the constructor, so the commit finds a record of 30 and is above the mark: held, not
        /// lost (§5.2(4)). 30 is reported, 31..80 repaired, and the held 50 lands as the mark passes it —
        /// 31..50 come once more than in TypeScript, at-least-once, nothing skipped.
        /// </summary>
        [Test]
        public void N3b_a_higher_commit_before_connect_over_a_stored_entry_is_held_until_the_mark_reaches_it()
        {
            using (var harness = new ImTestHarness(null, new RecordingCursorStore().Seed("c1", 30)))
            {
                var delivered = Rig.Record(harness);
                harness.Commit("c1", 50);
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(30));
                harness.Connect(answerResume: false);
                Assert.That(harness.LastResume["convSeqs"]["c1"].WireLong(), Is.EqualTo(30));
                harness.AnswerResume(Rig.Listing(null, Rig.Conv("c1", 80, T)));
                Rig.AssertRepair(harness, 31, 80);
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 31, 80));
                harness.Pump();
                Assert.That(Rig.Seqs(delivered), Is.EqualTo(Rig.Range(31, 80)));
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(50), "the held commit lands");
            }
        }

        /// <summary>
        /// R3: the live first-sight adoption's write fails once, then the store is fine and nothing else
        /// writes (no commit, no reconnect); debounce 20 ms, wait 300 ms → the entry reaches the store.
        /// </summary>
        [Test]
        public void R3_a_failed_adoption_write_is_written_again_with_nothing_else_writing()
        {
            var store = new SharedCursorStore { FailFirstSaveCarrying = "c1" };
            using (var harness = new ImTestHarness(
                delegate(ImClientOptions o) { o.CursorFlushInterval = TimeSpan.FromMilliseconds(20); },
                store))
            {
                var errors = new List<ImCursorStoreException>();
                harness.Client.CursorStoreSaveFailed += errors.Add;
                harness.Connect();
                harness.PushMessage("c1", 301);
                harness.Advance(TimeSpan.FromMilliseconds(300));

                Assert.That(errors, Has.Count.EqualTo(1));
                Assert.That(store.Current.ConvSeqs["c1"], Is.EqualTo(300));
                Assert.That(store.Saves.Count(s => s.ConvSeqs.ContainsKey("c1")), Is.EqualTo(1), "written again once, then left alone");
            }
        }

        /// <summary>R9: a resume repair refused with 2101 AppSuspended → no reload, committed stays, conversationCursor stays.</summary>
        [Test]
        public void R9_a_resume_repair_refused_with_2101_is_held()
        {
            var store = new RecordingCursorStore().Seed("c1", 10).SeedConversationCursor(T);
            using (var harness = new ImTestHarness(null, store))
            {
                var reloads = new List<string>();
                harness.Client.ConversationNeedsReload += reloads.Add;
                harness.Connect(answerResume: false);
                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", 11L), Rig.Conv("c1", 15, T + 5)));
                Rig.Fail(harness, 2101);
                harness.Client.FlushCursors();
                harness.Pump();

                Assert.That(reloads, Is.Empty);
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(10));
                Assert.That(store.StoredSeq("c1"), Is.EqualTo(10));
                Assert.That(harness.Client.CurrentCursors.ConversationCursor, Is.EqualTo(T));
                Assert.That(store.History.All(s => s.ConversationCursor == T), Is.True);
            }
        }

        /// <summary>
        /// N1 (debounce 0) and N1b (debounce 30 ms, 120 ms before connecting): a store holding {c2:10},
        /// commit(c1, 50) before connect → c2 is never written away, convSeqs {c1:50, c2:10}.
        /// </summary>
        [TestCase(0)]
        [TestCase(30)]
        public void N1_a_commit_before_connect_never_writes_a_snapshot_without_the_stored_entries(int debounceMs)
        {
            var store = new SharedCursorStore().Seed("c2", 10);
            using (var harness = new ImTestHarness(
                delegate(ImClientOptions o) { o.CursorFlushInterval = TimeSpan.FromMilliseconds(debounceMs); },
                store))
            {
                harness.Commit("c1", 50);
                harness.Advance(TimeSpan.FromMilliseconds(120));
                Assert.That(store.Current.ConvSeqs["c2"], Is.EqualTo(10), "c2 is still in the store before connecting");

                harness.Connect(answerResume: false);
                Assert.That(harness.LastResume["convSeqs"]["c1"].WireLong(), Is.EqualTo(50));
                Assert.That(harness.LastResume["convSeqs"]["c2"].WireLong(), Is.EqualTo(10));
                Assert.That(store.Saves.All(s => s.ConvSeqs.ContainsKey("c2")), Is.True, "no write ever lacked c2");
                Assert.That(store.Current.ConvSeqs["c1"], Is.EqualTo(50));
            }
        }

        /// <summary>
        /// N2: A receives 301/302, commits 302, the next save fails, A disconnects; B on the same store
        /// adopts c9 at 99 → the save sequence is {c1:300} → {c1:300, c9:99} and nothing from A after it.
        /// </summary>
        [Test]
        public void N2_a_disconnected_client_does_not_write_over_a_newer_one()
        {
            var store = new SharedCursorStore();
            using (var a = new ImTestHarness(delegate(ImClientOptions o) { o.CursorFlushInterval = TimeSpan.FromMilliseconds(50); }, store))
            {
                a.Connect();
                a.PushMessage("c1", 301);
                a.PushMessage("c1", 302);
                a.Commit("c1", 302);
                store.FailNext = true;
                a.Client.Disconnect();
                a.Pump();

                using (var b = new ImTestHarness(null, store))
                {
                    b.Connect();
                    b.PushMessage("c9", 100);
                }

                a.Advance(TimeSpan.FromSeconds(120));
                a.Client.Dispose();
                a.Pump();

                var sequence = store.Saves.Select(s => string.Join(",", s.ConvSeqs.OrderBy(e => e.Key).Select(e => e.Key + ":" + e.Value))).ToList();
                Assert.That(sequence.Distinct().ToList(), Is.EqualTo(new[] { "c1:300", "c1:300,c9:99" }));
                Assert.That(sequence.Last(), Is.EqualTo("c1:300,c9:99"));
            }
        }

        /// <summary>
        /// F3 (R2): maxAutoRepairSeq 1000, a resume repair of [11, 700] whose first page is empty with
        /// hasMore → the next page starts at 511 (P7 pins the rest). N4: a page that returned only 14
        /// with hasMore continues from 15; an empty one from cursor + limit; an empty one whose window
        /// reaches toSeq ends the repair, settled.
        /// </summary>
        [Test]
        public void F3_R2_an_all_hidden_first_page_continues_from_cursor_plus_limit()
        {
            var store = new RecordingCursorStore().Seed("c1", 10).SeedConversationCursor(T);
            using (var harness = new ImTestHarness(delegate(ImClientOptions o) { o.MaxAutoRepairSeq = 1000; }, store))
            {
                harness.Connect(answerResume: false);
                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", 11L), Rig.Conv("c1", 700, T + 1)));
                Rig.AssertRepair(harness, 11, 700);
                harness.Socket.Reply("msg.sync", ImFrames.SyncPage("c1", true, 700));
                harness.Pump();
                Rig.AssertRepair(harness, 511, 700);
            }
        }

        [Test]
        public void F3_N4_a_short_page_then_two_empty_pages_read_the_whole_range()
        {
            var store = new RecordingCursorStore().Seed("c1", 10).SeedConversationCursor(T);
            using (var harness = new ImTestHarness(delegate(ImClientOptions o) { o.MaxAutoRepairSeq = 1000; }, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect(answerResume: false);
                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", 11L), Rig.Conv("c1", 1010, T + 1)));

                Rig.AssertRepair(harness, 11, 1010);
                harness.Socket.Reply("msg.sync", ImFrames.SyncPage("c1", true, 1010, 14));
                harness.Pump();

                Rig.AssertRepair(harness, 15, 1010);
                harness.Socket.Reply("msg.sync", ImFrames.SyncPage("c1", true, 1010));
                harness.Pump();

                Rig.AssertRepair(harness, 515, 1010);
                Assert.That(harness.Socket.LastBody("msg.sync")["limit"].WireInt(), Is.EqualTo(496));
                harness.Socket.Reply("msg.sync", ImFrames.SyncPage("c1", true, 1010));
                harness.Pump();

                Assert.That(harness.Socket.CountOf("msg.sync"), Is.EqualTo(3), "the window reached toSeq: done");
                Assert.That(Rig.Seqs(delivered), Is.EqualTo(new long[] { 14 }));
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(1010));
                Assert.That(harness.Client.CurrentCursors.ConversationCursor, Is.EqualTo(T + 1), "settled: the run moves it");

                harness.Commit("c1", 1010);
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(1010), "the mark crossed the hidden stretch");
            }
        }
    }

    /// <summary>
    /// Two paths the Dart review (S2: PA1, PA3, PC) found losing messages for good, checked on Unity.
    /// </summary>
    /// <remarks>
    /// <para>
    /// <b>The server does not echo a <c>msg.send</c> to the connection that sent it</b>
    /// (<c>MessageSender.cs</c>: <c>ExcludeConnectionIds = [originConnectionId]</c>; only the socket
    /// <c>msg.send</c> passes a connection id). So the acknowledgement is the only record this process
    /// gets of its own message, and it must count like a received one (§5.5) — first sight adopted at
    /// <c>seq − 1</c> and written, a hole below repaired first. The other send entries are different on
    /// the server: <c>msg.forward</c> and <c>msg.streamComplete</c> go through with no origin connection,
    /// so the sender's own connection gets <c>evt.message</c> like everyone else's and the cursor moves
    /// there; <c>room.send</c> answers seq 0 (<c>RoomService</c>), which moves nothing. Those acks are
    /// therefore not recorded — recording them would drop the echo as a duplicate.
    /// </para>
    /// <para>
    /// <b>Nothing is written while the store could not be read</b> (§5.2(4), §5.8): a failed load is a
    /// snapshot never read, and a write would replace every entry the store holds with the few this
    /// session touched.
    /// </para>
    /// 服务端不把 msg.send 回显给发送连接：回执就是本进程对这条的唯一记录。load 失败期间一律不写存储。
    /// </remarks>
    public sealed class OwnSendAndLoadFailureTests
    {
        private const long T = Rig.T;

        /// <summary>PA1: own send in a new conversation (ack seq 1), others send 2 and 3 while the socket is down.</summary>
        [Test]
        public void PA1_an_own_msg_send_in_a_new_conversation_is_recorded_so_a_reconnect_repairs_what_landed_meanwhile()
        {
            var store = new RecordingCursorStore();
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect();

                Rig.SendAcked(harness, "fresh", 1);
                Assert.That(harness.Client.DeliveredSeqOf("fresh"), Is.EqualTo(1), "the ack counts like a received seq");
                Assert.That(store.Stored.ConvSeqs.ContainsKey("fresh"), Is.True, "first sight adopted at seq − 1 and written");
                Assert.That(store.StoredSeq("fresh"), Is.Zero);

                harness.Reconnect();
                harness.AnswerResume(Rig.Listing(null, Rig.Conv("fresh", 3, T)));
                Rig.AssertRepair(harness, 2, 3, "known: repaired from the mark, not adopted at maxSeq 3");
                harness.Socket.Reply("msg.sync", Rig.Window("fresh", 2, 3));
                harness.Pump();

                Assert.That(Rig.Seqs(delivered), Is.EqualTo(new long[] { 2, 3 }));
                Assert.That(harness.Client.CommittedSeqOf("fresh"), Is.Zero, "nothing adopted over them");
            }
        }

        /// <summary>PA3: the same, but the process dies after the send and a new instance starts on the store.</summary>
        [Test]
        public void PA3_an_own_msg_send_then_a_cold_start_repairs_rather_than_adopts()
        {
            var store = new RecordingCursorStore();
            using (var harness = new ImTestHarness(null, store))
            {
                harness.Connect();
                Rig.SendAcked(harness, "fresh", 1);
            }

            using (var restarted = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(restarted);
                restarted.Connect(answerResume: false);
                restarted.AnswerResume(Rig.Listing(null, Rig.Conv("fresh", 3, T)));
                Rig.AssertRepair(restarted, 1, 3, "a cold start replays from the adoption point, own message included");
                restarted.Socket.Reply("msg.sync", Rig.Window("fresh", 1, 3));
                restarted.Pump();
                Assert.That(Rig.Seqs(delivered), Is.EqualTo(new long[] { 1, 2, 3 }));
            }
        }

        [Test]
        public void A_forward_ack_moves_no_cursor_and_the_servers_echo_is_delivered()
        {
            using (var harness = new ImTestHarness(null, new RecordingCursorStore().Seed("c2", 4)))
            {
                var delivered = Rig.Record(harness);
                harness.Connect();

                var forward = harness.Client.Msg.ForwardAsync(new ImForwardMessagesRequest
                {
                    SourceConversationId = "c1",
                    MessageIds = new List<string> { "1" },
                    TargetConversationIds = new List<string> { "c2" },
                });
                harness.Pump();
                harness.Socket.Reply("msg.forward", Cyaim.Im.Json.JsonValue.NewArray().Add(Cyaim.Im.Json.JsonValue.NewObject()
                    .Set("messageId", 905L).Set("seq", 5L).Set("conversationId", "c2").Set("clientMsgId", "f-1").Set("createTime", T)));
                harness.Pump();
                Assert.That(forward.Result[0].Seq, Is.EqualTo(5));
                Assert.That(harness.Client.DeliveredSeqOf("c2"), Is.EqualTo(4), "the ack is not the record: the echo is");

                // msg.forward reaches the sender's own connection (no origin connection is excluded).
                harness.PushMessage("c2", 5);
                Assert.That(Rig.Seqs(delivered), Is.EqualTo(new long[] { 5 }));
                Assert.That(harness.Client.DeliveredSeqOf("c2"), Is.EqualTo(5));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.Zero);
            }
        }

        [Test]
        public void A_stream_complete_ack_moves_no_cursor_and_the_servers_echo_is_delivered()
        {
            using (var harness = new ImTestHarness(null, new RecordingCursorStore().Seed("c2", 4)))
            {
                var delivered = Rig.Record(harness);
                harness.Connect();

                var complete = harness.Client.Msg.StreamCompleteAsync(new ImCompleteStreamRequest { StreamId = "s1" });
                harness.Pump();
                harness.Socket.Reply("msg.streamComplete", Cyaim.Im.Json.JsonValue.NewObject()
                    .Set("messageId", 905L).Set("seq", 5L).Set("conversationId", "c2").Set("clientMsgId", "s-1").Set("createTime", T));
                harness.Pump();
                Assert.That(complete.Result.Seq, Is.EqualTo(5));
                Assert.That(harness.Client.DeliveredSeqOf("c2"), Is.EqualTo(4));

                harness.PushMessage("c2", 5);
                Assert.That(Rig.Seqs(delivered), Is.EqualTo(new long[] { 5 }), "the completed stream arrives like anyone else's message");
            }
        }

        /// <summary>
        /// PC: the store holds {c1:5, c2:10}; the first load throws, later ones do not. A receives c1 6
        /// and commits it → the store never loses c2; B cold-starts, reports both, repairs c2's 11..15.
        /// </summary>
        [Test]
        public void PC_a_failed_load_writes_nothing_so_a_later_cold_start_keeps_every_entry()
        {
            var store = new SharedCursorStore().Seed("c1", 5).Seed("c2", 10);
            store.FailNextLoad = true;

            using (var a = new ImTestHarness(null, store))
            {
                var failures = new List<ImCursorStoreException>();
                a.Client.CursorStoreFailed += failures.Add;
                a.Connect();
                Assert.That(failures, Has.Count.EqualTo(1), "the failed load is surfaced");

                a.PushMessage("c1", 6);
                a.Commit("c1", 6);
                a.Client.FlushCursors();
                a.Pump();
                a.Advance(TimeSpan.FromSeconds(60));
                Assert.That(a.Client.CommittedSeqOf("c1"), Is.EqualTo(6), "memory only");
                a.Client.Disconnect();
                a.Pump();
            }

            Assert.That(store.Saves, Is.Empty, "a session that never read the store writes nothing to it");
            Assert.That(store.Current.ConvSeqs["c2"], Is.EqualTo(10));

            using (var b = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(b);
                b.Connect(answerResume: false);
                Assert.That(b.LastResume["convSeqs"]["c1"].WireLong(), Is.EqualTo(5));
                Assert.That(b.LastResume["convSeqs"]["c2"].WireLong(), Is.EqualTo(10));
                b.AnswerResume(Rig.Listing(Rig.Gaps("c2", 11L), Rig.Conv("c2", 15, T)));
                Rig.AssertRepair(b, 11, 15, "known: repaired, not adopted at 15");
                b.Socket.Reply("msg.sync", Rig.Window("c2", 11, 15));
                b.Pump();
                Assert.That(Rig.Seqs(delivered), Is.EqualTo(new long[] { 11, 12, 13, 14, 15 }));
            }
        }
    }
}
