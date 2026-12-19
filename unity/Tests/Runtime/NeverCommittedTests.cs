using System;
using System.Collections.Generic;
using Cyaim.Im.Json;
using NUnit.Framework;

namespace Cyaim.Im.Tests
{
    /// <summary>
    /// sdk/CONTRACT.md §5.2 — a conversation the game has been shown but has never committed.
    /// </summary>
    /// <remarks>
    /// <para>
    /// Before this, Unity resumed such a conversation from <c>committedSeq + 1</c>, which is 1: the
    /// reconnect rewound the delivered cursor to 0, the repair judged duplicates against it, and the
    /// whole history was handed over again on every reconnect (ROADMAP row 191). The other four SDKs
    /// fixed it in round 97 with a <b>contiguous received mark</b>: what this process received
    /// without a hole, in memory only, not cleared by the reconnect rewind. These are TypeScript's
    /// <c>never-committed.test.ts</c>, case for case, in the Unity harness.
    /// </para>
    /// <para>
    /// The second half (the "received mark" cases) were unit tests on <c>ImCursors</c> in
    /// TypeScript. Unity keeps its cursors private to <c>ImClient</c>, so they are stated here
    /// through what the mark decides: where the delivered cursor lands after a reconnect, and which
    /// range the resume asks for.
    /// 从不 commit 的会话：重连不再从 1 整段重补，而是从本进程已收到的连续高水位 + 1 补起。
    /// </para>
    /// </remarks>
    public sealed class NeverCommittedTests
    {
        private const long Newest = 1767225600000L;

        // ------------------------------------------------ a conversation that is never committed

        [Test]
        public void Gets_exactly_what_landed_while_disconnected_once_each_and_nothing_it_already_had()
        {
            var store = new RecordingCursorStore();
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Record(harness);
                harness.Connect();

                for (long seq = 1; seq <= 5; seq++)
                {
                    harness.PushMessage("c1", seq);
                }

                // First reconnect: 6..8 were stored server-side while the socket was down.
                harness.Reconnect();
                Assert.That(harness.LastResume["convSeqs"].Has("c1"), Is.False, "never committed, never reported");
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(5), "reset to what this process received, not to zero");

                harness.AnswerResume(Resume("c1", 8));
                AssertRepair(harness, 6, 8);
                harness.Socket.Reply("msg.sync", ImFrames.SyncPage("c1", false, 8, 6, 7, 8));
                harness.Pump();

                // Not adopted: the game still owns every commit for this conversation.
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.Zero);
                Assert.That(store.Stored.ConvSeqs.ContainsKey("c1"), Is.False);

                // Second reconnect: 9..10 landed. Still no replay of 1..8, still no loss.
                harness.Reconnect();
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(8));
                harness.AnswerResume(Resume("c1", 10));
                AssertRepair(harness, 9, 10);
                harness.Socket.Reply("msg.sync", ImFrames.SyncPage("c1", false, 10, 9, 10));
                harness.Pump();

                // Third reconnect with nothing new: no repair at all.
                harness.Reconnect();
                harness.AnswerResume(Resume("c1", 10));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.Zero);

                Assert.That(delivered, Is.EqualTo(new long[] { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }));
            }
        }

        [Test]
        public void Resumes_from_below_a_hole_not_from_the_highest_seq_received()
        {
            using (var harness = new ImTestHarness())
            {
                var delivered = Record(harness);
                harness.Connect();

                harness.PushMessage("c1", 1);
                harness.PushMessage("c1", 2);

                // 4 arrives with 3 missing, and the live repair of 3 fails: 4 is still handed over.
                harness.PushMessage("c1", 4);
                FailRepair(harness);
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(4));

                harness.Reconnect();

                // The contiguous mark is 2 — taking the maximum would resume from 5 and lose 3 for good.
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(2));
                harness.AnswerResume(Resume("c1", 5));
                AssertRepair(harness, 3, 5);
                harness.Socket.Reply("msg.sync", ImFrames.SyncPage("c1", false, 5, 3, 4, 5));
                harness.Pump();

                // 4 again is at-least-once; 3 arriving at all is the point.
                Assert.That(delivered, Is.EqualTo(new long[] { 1, 2, 4, 3, 4, 5 }));
            }
        }

        [Test]
        public void Repairs_a_conversation_adopted_at_zero_which_the_server_never_reports_a_gap_for()
        {
            using (var harness = new ImTestHarness())
            {
                var delivered = Record(harness);

                // An empty conversation is adopted at 0: an entry, but not a position the server
                // will ever report a gap for.
                harness.Connect(answerResume: false);
                harness.AnswerResume(Resume("empty", 0));

                harness.PushMessage("empty", 1);
                harness.PushMessage("empty", 2);

                harness.Reconnect();
                Assert.That(harness.Client.DeliveredSeqOf("empty"), Is.EqualTo(2));
                harness.AnswerResume(Resume("empty", 4));
                AssertRepair(harness, 3, 4);
                harness.Socket.Reply("msg.sync", ImFrames.SyncPage("empty", false, 4, 3, 4));
                harness.Pump();

                Assert.That(delivered, Is.EqualTo(new long[] { 1, 2, 3, 4 }));
            }
        }

        [Test]
        public void Does_not_move_the_mark_past_a_page_that_returned_nothing_but_said_hasMore()
        {
            // An all-hidden page says nothing about how far it read. Moving the mark past it would
            // step over seqs nobody has read; leaving it costs one more repair on the next reconnect.
            using (var harness = new ImTestHarness())
            {
                Record(harness);
                harness.Connect();

                harness.PushMessage("c1", 1);
                harness.PushMessage("c1", 2);

                harness.Reconnect();
                harness.AnswerResume(Resume("c1", 10));
                AssertRepair(harness, 3, 10);
                harness.Socket.Reply("msg.sync", ImFrames.SyncPage("c1", true, 10));
                harness.Pump();

                harness.Reconnect();
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(2), "the mark stayed below what was never read");
                harness.AnswerResume(Resume("c1", 10));
                AssertRepair(harness, 3, 10);
            }
        }

        /// <summary>
        /// The path the round-97 TypeScript supervisor stopped: the live path carries the delivered
        /// cursor past a hole whose own repair failed, and a resume repair judged against the
        /// delivered cursor would drop the hole as "already seen" and then step the mark over it.
        /// </summary>
        [Test]
        public void Hands_over_a_hole_the_live_path_stepped_past_when_the_resume_repair_returns_it()
        {
            using (var harness = new ImTestHarness())
            {
                var delivered = Record(harness);
                harness.Connect();

                for (long seq = 1; seq <= 3; seq++)
                {
                    harness.PushMessage("c1", seq);
                }

                // Reconnect; before conn.sync is answered, 12 arrives live and its own repair of
                // 4..11 fails, so 12 is handed over with the delivered cursor at 12 and the mark at 3.
                harness.Reconnect();
                harness.PushMessage("c1", 12);
                AssertRepair(harness, 4, 11);
                FailRepair(harness);
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(12));

                harness.AnswerResume(Resume("c1", 12));
                AssertRepair(harness, 4, 12);
                harness.Socket.Reply("msg.sync", Window("c1", 4, 12));
                harness.Pump();

                // 4..11 handed over now, each once; 12 a second time (at-least-once).
                Assert.That(delivered, Is.EqualTo(new long[] { 1, 2, 3, 12, 4, 5, 6, 7, 8, 9, 10, 11, 12 }));

                // And the mark is now honestly at 12: the next reconnect asks for nothing.
                harness.Reconnect();
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(12));
                harness.AnswerResume(Resume("c1", 12));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.Zero);
                Assert.That(delivered, Has.Count.EqualTo(13));
            }
        }

        /// <summary>
        /// The path the round-97 Dart supervisor stopped: with no received mark, falling back to the
        /// delivered cursor alone drops the whole repair.
        /// </summary>
        [Test]
        public void With_no_received_mark_repairs_an_adopted_at_zero_conversation_against_a_floor_of_zero()
        {
            // The snapshot holds {c1: 0}; this process first receives 5, so there is no received
            // mark (only seq 1 could start one). The reconnect rewinds the delivered cursor to 0, and
            // at 0 the live path does no gap detection, so 13 arriving while conn.sync is pending
            // pushes it to 13. Judging the resume's repair of 1..12 by the delivered cursor would
            // drop all of it, and the window's full answer would then move the mark to 12 — 1..4
            // and 6..12 lost for good.
            var store = new RecordingCursorStore().Seed("c1", 0);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Record(harness);
                harness.Connect();

                harness.PushMessage("c1", 5);

                harness.Reconnect();
                harness.PushMessage("c1", 13);
                Assert.That(delivered, Has.Count.EqualTo(2));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.Zero, "at a delivered cursor of 0 there is no live gap check");

                harness.AnswerResume(Resume("c1", 12));
                AssertRepair(harness, 1, 12);
                harness.Socket.Reply("msg.sync", Window("c1", 1, 12));
                harness.Pump();
                Assert.That(delivered, Is.EqualTo(new long[] { 5, 13, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 }));

                // 13 arrived above the mark (12), so the next reconnect owes it once more — bounded
                // at-least-once — and nothing below it.
                harness.Reconnect();
                harness.AnswerResume(Resume("c1", 13));
                AssertRepair(harness, 13, 13);
                harness.Socket.Reply("msg.sync", ImFrames.SyncPage("c1", false, 13, 13));
                harness.Pump();

                // After that, nothing is owed at all.
                harness.Reconnect();
                harness.AnswerResume(Resume("c1", 13));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.Zero);
                Assert.That(delivered, Is.EqualTo(new long[] { 5, 13, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13 }));
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.Zero);
            }
        }

        [Test]
        public void Keeps_the_committed_conversation_repair_judging_duplicates_by_the_delivered_cursor()
        {
            // The same live-hole sequence on a conversation that HAS committed (3). Its duplicate test
            // is unchanged: the resume repair of 4..12 hands over only what is above the delivered
            // cursor (12), so 4..11 wait for the next reconnect — which rewinds to the committed seq.
            var store = new RecordingCursorStore().Seed("c1", 3);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Record(harness);
                harness.Connect();

                harness.Reconnect();
                harness.PushMessage("c1", 12);
                AssertRepair(harness, 4, 11);
                FailRepair(harness);
                Assert.That(delivered, Is.EqualTo(new long[] { 12 }));

                harness.AnswerResume(Resume("c1", 12, 4));
                AssertRepair(harness, 4, 12);
                harness.Socket.Reply("msg.sync", Window("c1", 4, 12));
                harness.Pump();
                Assert.That(delivered, Is.EqualTo(new long[] { 12 }), "committed semantics: judged by the delivered cursor");

                harness.Reconnect();
                harness.AnswerResume(Resume("c1", 12, 4));
                AssertRepair(harness, 4, 12);
                harness.Socket.Reply("msg.sync", Window("c1", 4, 12));
                harness.Pump();
                Assert.That(delivered, Is.EqualTo(new long[] { 12, 4, 5, 6, 7, 8, 9, 10, 11, 12 }));
            }
        }

        [Test]
        public void Steps_the_mark_over_a_seq_hidden_from_this_user_so_reconnects_stop_repairing_it()
        {
            // 3 is hidden: the live repair of 3 comes back empty with hasMore false. Without stepping
            // the mark over it, every later reconnect would resume from 3 and replay everything after.
            using (var harness = new ImTestHarness())
            {
                var delivered = Record(harness);
                harness.Connect();

                harness.PushMessage("c1", 1);
                harness.PushMessage("c1", 2);
                harness.PushMessage("c1", 4);
                AssertRepair(harness, 3, 3);
                harness.Socket.Reply("msg.sync", ImFrames.SyncPage("c1", false, 4));
                harness.Pump();
                Assert.That(delivered, Is.EqualTo(new long[] { 1, 2, 4 }));

                for (int round = 0; round < 2; round++)
                {
                    harness.Reconnect();
                    Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(4));
                    harness.AnswerResume(Resume("c1", 4));
                    Assert.That(harness.Socket.CountOf("msg.sync"), Is.Zero, "reconnect " + (round + 1) + " repaired again");
                }

                Assert.That(delivered, Is.EqualTo(new long[] { 1, 2, 4 }));
            }
        }

        [Test]
        public void Resumes_from_a_skipped_to_position_not_from_before_the_declined_range()
        {
            using (var harness = new ImTestHarness(delegate(ImClientOptions o) { o.MaxAutoRepairSeq = 10; }))
            {
                var delivered = Record(harness);
                var reloads = new List<string>();
                harness.Client.ConversationNeedsReload += reloads.Add;
                harness.Connect();

                harness.PushMessage("c1", 1);
                harness.PushMessage("c1", 500);
                Assert.That(delivered, Is.EqualTo(new long[] { 1, 500 }));
                Assert.That(reloads, Is.EqualTo(new[] { "c1" }));

                harness.Reconnect();
                harness.AnswerResume(Resume("c1", 502, 500));
                AssertRepair(harness, 500, 502);
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(499));
            }
        }

        // ------------------------------------------------------------------ the received mark

        [Test]
        public void The_mark_starts_at_the_first_seq_received_and_only_moves_contiguously()
        {
            var store = new RecordingCursorStore();
            using (var harness = new ImTestHarness(null, store))
            {
                Record(harness);
                harness.Connect();

                // 7 starts the mark; 8 moves it; 10 (its repair of 9 failing) does not.
                harness.PushMessage("c1", 7);
                harness.PushMessage("c1", 8);
                harness.PushMessage("c1", 10);
                FailRepair(harness);
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(10));

                harness.Reconnect();
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(8), "a seq past a hole does not move it");

                // A window the server answered in full steps over a seq it did not return (hidden)...
                harness.AnswerResume(Resume("c1", 10));
                AssertRepair(harness, 9, 10);
                harness.Socket.Reply("msg.sync", ImFrames.SyncPage("c1", false, 10, 10));
                harness.Pump();

                // ...but a window above a real hole does not: 12 is handed over past a failed repair
                // of 11, then 15 reveals 13..14 and that window is answered in full.
                harness.PushMessage("c1", 12);
                AssertRepair(harness, 11, 11);
                FailRepair(harness);
                harness.PushMessage("c1", 15);
                AssertRepair(harness, 13, 14);
                harness.Socket.Reply("msg.sync", ImFrames.SyncPage("c1", false, 15, 14));
                harness.Pump();
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(15));

                harness.Reconnect();
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(10), "11 is still owed");

                // Memory only: never written, never reported.
                Assert.That(harness.LastResume["convSeqs"].Has("c1"), Is.False);
                Assert.That(store.Stored.ConvSeqs.ContainsKey("c1"), Is.False);
            }
        }

        [Test]
        public void The_mark_survives_the_reconnect_rewind_and_keeps_the_conversation_known()
        {
            using (var harness = new ImTestHarness())
            {
                Record(harness);
                harness.Connect();

                harness.PushMessage("c1", 1);
                harness.PushMessage("c1", 2);
                harness.PushMessage("c1", 4);
                FailRepair(harness);

                // Two rewinds in a row: the first must not clear what the second resumes from.
                harness.Reconnect();
                harness.AnswerResume();
                harness.Reconnect();
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(2));

                // Known, so repaired from past the mark rather than adopted at the server's maxSeq.
                harness.AnswerResume(Resume("c1", 4));
                AssertRepair(harness, 3, 4);
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.Zero, "not adopted");
            }
        }

        [Test]
        public void A_committed_conversation_still_rewinds_to_its_committed_seq()
        {
            var store = new RecordingCursorStore().Seed("c1", 3);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Record(harness);
                harness.Connect();

                harness.PushMessage("c1", 4);
                harness.PushMessage("c1", 5);

                harness.Reconnect();
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(3), "at-least-once redelivery past the commit is kept");

                harness.AnswerResume(Resume("c1", 5));
                AssertRepair(harness, 4, 5);
                harness.Socket.Reply("msg.sync", ImFrames.SyncPage("c1", false, 5, 4, 5));
                harness.Pump();
                Assert.That(delivered, Is.EqualTo(new long[] { 4, 5, 4, 5 }));
            }
        }

        /// <summary>
        /// A skip moves the mark too. In Unity a skip also commits (there is nothing for the game to
        /// store), so the commit is what a reconnect resumes from; this pins that the declined range
        /// is never asked for again and the seq right after the skip is contiguous.
        /// </summary>
        [Test]
        public void A_skip_is_the_new_contiguous_base()
        {
            using (var harness = new ImTestHarness(delegate(ImClientOptions o) { o.MaxAutoRepairSeq = 10; }))
            {
                var delivered = Record(harness);
                harness.Connect();

                harness.PushMessage("c1", 1);
                harness.PushMessage("c1", 101);
                harness.PushMessage("c1", 102);
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.Zero, "100 was skipped to; 101 and 102 are contiguous");
                Assert.That(delivered, Is.EqualTo(new long[] { 1, 101, 102 }));

                harness.Reconnect();
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(100));
                harness.AnswerResume(Resume("c1", 102));
                AssertRepair(harness, 101, 102);
            }
        }

        [Test]
        public void An_adoption_at_zero_owes_everything_from_one()
        {
            using (var harness = new ImTestHarness())
            {
                var delivered = Record(harness);
                harness.Connect(answerResume: false);
                harness.AnswerResume(Resume("empty", 0));

                // 2 arrives first. An adoption at 0 is a mark of 0, not "no mark": 2 does not start
                // it, because 1 is still owed.
                harness.PushMessage("empty", 2);

                harness.Reconnect();
                Assert.That(harness.Client.DeliveredSeqOf("empty"), Is.Zero, "1 is still owed");
                harness.AnswerResume(Resume("empty", 2));
                AssertRepair(harness, 1, 2);
                harness.Socket.Reply("msg.sync", ImFrames.SyncPage("empty", false, 2, 1, 2));
                harness.Pump();
                Assert.That(delivered, Is.EqualTo(new long[] { 2, 1, 2 }));

                // Now it holds 1..2 without a hole.
                harness.Reconnect();
                Assert.That(harness.Client.DeliveredSeqOf("empty"), Is.EqualTo(2));
                harness.AnswerResume(Resume("empty", 2));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.Zero);
            }
        }

        [Test]
        public void Nothing_received_does_not_make_a_conversation_known()
        {
            using (var harness = new ImTestHarness())
            {
                Record(harness);
                harness.Connect();

                // A seq-0 message (typing, presence) touches the conversation but receives nothing.
                harness.PushMessage("c1", 0);

                harness.Reconnect();
                harness.AnswerResume(Resume("c1", 9));

                Assert.That(harness.Socket.CountOf("msg.sync"), Is.Zero, "first sight is adopted, not repaired");
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(9));
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(9));
            }
        }

        // ------------------------------------------------------------------------- helpers

        private static List<long> Record(ImTestHarness harness)
        {
            var seqs = new List<long>();
            harness.Client.MessageReceived += delegate(ImMessage message) { seqs.Add(message.Seq); };
            return seqs;
        }

        /// <summary>A <c>conn.sync</c> answer listing one conversation, with an optional gapsFrom.</summary>
        private static JsonValue Resume(string conversationId, long maxSeq, long gapFrom = 0)
        {
            var gaps = JsonValue.NewObject();
            if (gapFrom > 0)
            {
                gaps.Set(conversationId, gapFrom);
            }

            return ImFrames.ResumePage(
                JsonValue.NewArray().Add(ImFrames.Conversation(conversationId, maxSeq, Newest)),
                gaps);
        }

        /// <summary>A complete <c>msg.sync</c> answer for <c>[fromSeq, toSeq]</c>.</summary>
        private static JsonValue Window(string conversationId, long fromSeq, long toSeq)
        {
            var seqs = new long[toSeq - fromSeq + 1];
            for (long seq = fromSeq; seq <= toSeq; seq++)
            {
                seqs[seq - fromSeq] = seq;
            }

            return ImFrames.SyncPage(conversationId, false, toSeq, seqs);
        }

        /// <summary>Asserts the oldest unanswered <c>msg.sync</c> asks for exactly this range.</summary>
        private static void AssertRepair(ImTestHarness harness, long fromSeq, long toSeq)
        {
            Assert.That(harness.Socket.HasUnanswered("msg.sync"), Is.True, "expected a repair of " + fromSeq + ".." + toSeq);
            var body = harness.Socket.LastBody("msg.sync");
            Assert.That(body["fromSeq"].WireLong(), Is.EqualTo(fromSeq));
            Assert.That(body["toSeq"].WireLong(), Is.EqualTo(toSeq));
        }

        /// <summary>Fails the repair in flight, as a socket dying mid-sync or a refusal would.</summary>
        private static void FailRepair(ImTestHarness harness)
        {
            harness.Socket.Reply("msg.sync", JsonValue.Null, ImErrorCode.RateLimited);
            harness.Pump();
        }
    }
}
