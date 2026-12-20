using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using Cyaim.Im.Json;
using NUnit.Framework;

namespace Cyaim.Im.Tests
{
    /// <summary>
    /// sdk/CONTRACT.md §10 K1–K4, K7, K9, K11 — one baseline for every conversation (rule A), live first
    /// sight adopted at <c>seq − 1</c> (rule B), commits that never cross a hole (rule E), and the §5.7
    /// gap condition "known", not "<c>deliveredSeq &gt; 0</c>". Same names as TypeScript's
    /// <c>delivery-rules.test.ts</c>, which was written first; the adversarial probes there are carried
    /// over case for case at the end.
    /// 契约 §10 的 K1–K4、K7、K9、K11：所有会话统一基线、实时首见按 seq−1 采纳、提交不越过洞、§5.7 的缺口条件按「已知」。
    /// </summary>
    public sealed class DeliveryRulesTests
    {
        private const long N = 40;
        private const long K = 20;

        /// <summary>K1's scenario, returned so K3 can cold-start on the same store afterwards.</summary>
        private static void K1Scenario(RecordingCursorStore store, out List<ImMessage> deliveredOut, out long committed)
        {
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect(answerResume: false);
                harness.AnswerResume(Rig.Listing(null, Rig.Conv("c1", N, Rig.T)));
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(N));

                for (var seq = N + 1; seq <= N + 3; seq++)
                {
                    harness.PushMessage("c1", seq);
                }

                Assert.That(delivered, Has.Count.EqualTo(3));

                harness.Reconnect();
                Assert.That(harness.LastResume["convSeqs"]["c1"].WireLong(), Is.EqualTo(N), "convSeqs still reports committedSeq");
                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", N + 1), Rig.Conv("c1", N + 5, Rig.T + 1)));

                Rig.AssertRepair(harness, N + 4, N + 5, "from the baseline max(committedSeq, mark) + 1, not from gapsFrom");
                harness.Socket.Reply("msg.sync", Rig.Window("c1", N + 4, N + 5));
                harness.Pump();
                Assert.That(delivered, Has.Count.EqualTo(5));

                deliveredOut = delivered;
                committed = harness.Client.CommittedSeqOf("c1");
            }
        }

        [Test]
        public void K1_reconnectDoesNotReplayWhatWasHandedOver()
        {
            List<ImMessage> delivered;
            long committed;
            K1Scenario(new RecordingCursorStore(), out delivered, out committed);

            Assert.That(Rig.Seqs(delivered), Is.EqualTo(new[] { N + 1, N + 2, N + 3, N + 4, N + 5 }));
            Assert.That(committed, Is.EqualTo(N), "never committed: the reconnect moved nothing durable");
        }

        [Test]
        public void K2_selfComputedFromSeqBeatsGapsFrom()
        {
            var store = new RecordingCursorStore().Seed("c1", K);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect();

                for (var seq = K + 1; seq <= K + 3; seq++)
                {
                    harness.PushMessage("c1", seq);
                }

                Assert.That(delivered, Has.Count.EqualTo(3));
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(K));

                harness.Reconnect();
                Assert.That(harness.LastResume["convSeqs"]["c1"].WireLong(), Is.EqualTo(K));
                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", K + 1), Rig.Conv("c1", K + 5, Rig.T)));

                Rig.AssertRepair(harness, K + 4, K + 5);
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.EqualTo(1), "exactly one repair, not one per source");
            }
        }

        [Test]
        public void K3_coldStartStillReplaysFromCommitted()
        {
            var store = new RecordingCursorStore();
            List<ImMessage> first;
            long committed;
            K1Scenario(store, out first, out committed);
            Assert.That(store.StoredSeq("c1"), Is.EqualTo(N));

            // A new instance on the same store: no mark, so the baseline is committedSeq.
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect(answerResume: false);
                Assert.That(harness.LastResume["convSeqs"]["c1"].WireLong(), Is.EqualTo(N));
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(N));

                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", N + 1), Rig.Conv("c1", N + 5, Rig.T + 1)));
                Rig.AssertRepair(harness, N + 1, N + 5);
                harness.Socket.Reply("msg.sync", Rig.Window("c1", N + 1, N + 5));
                harness.Pump();

                Assert.That(Rig.Seqs(delivered), Is.EqualTo(new[] { N + 1, N + 2, N + 3, N + 4, N + 5 }));
            }
        }

        [Test]
        public void K4_liveFirstSightAdoptsAtSeqMinusOneBeforeHandover()
        {
            var store = new RecordingCursorStore();

            using (var harness = new ImTestHarness(
                delegate(ImClientOptions o) { o.CursorFlushInterval = TimeSpan.FromSeconds(60); },
                store))
            {
                var delivered = Rig.Record(harness);

                // What the store holds at the moment the handler runs — with a debounce long enough
                // that only a synchronous write could have put it there.
                var storedAtHandover = new List<long>();
                harness.Client.MessageReceived += delegate
                {
                    storedAtHandover.Add(store.Stored.ConvSeqs.ContainsKey("c1") ? store.StoredSeq("c1") : -1);
                };
                harness.Connect();

                harness.PushMessage("c1", 301);
                Assert.That(delivered, Has.Count.EqualTo(1));
                Assert.That(storedAtHandover, Is.EqualTo(new long[] { 300 }), "the entry is on disk before the handler is called");
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(300));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.Zero, "first sight is not a gap");
                harness.Client.Disconnect();
                harness.Pump();
            }

            // Cold start: the conversation is known at 300, so the run repairs from 301 instead of adopting.
            using (var restarted = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(restarted);
                restarted.Connect(answerResume: false);
                Assert.That(restarted.LastResume["convSeqs"]["c1"].WireLong(), Is.EqualTo(300));
                restarted.AnswerResume(Rig.Listing(Rig.Gaps("c1", 301), Rig.Conv("c1", 305, Rig.T)));
                Rig.AssertRepair(restarted, 301, 305);
                restarted.Socket.Reply("msg.sync", Rig.Window("c1", 301, 305));
                restarted.Pump();

                Assert.That(delivered, Has.Count.EqualTo(5));
                Assert.That(restarted.Client.CommittedSeqOf("c1"), Is.EqualTo(300), "not adopted at maxSeq");
            }
        }

        [Test]
        public void K7_commitNeverCrossesAHole()
        {
            var store = new RecordingCursorStore().Seed("c1", 3);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect();

                harness.PushMessage("c1", 4);
                harness.Commit("c1", 4);
                Assert.That(store.StoredSeq("c1"), Is.EqualTo(4));

                // 8 reveals 5..7; that repair fails, 8 is handed over anyway — a hole below a delivered seq.
                harness.PushMessage("c1", 8);
                Rig.AssertRepair(harness, 5, 7);
                Rig.Fail(harness, ImErrorCode.InternalError);
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(8));

                // The game stores 8 and commits it. The stored value keeps what it held before that
                // commit — not clamped up to the mark, not past the hole.
                var writes = store.History.Count;
                harness.Commit("c1", 8);
                harness.Client.FlushCursors();
                harness.Pump();
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(4));
                Assert.That(store.StoredSeq("c1"), Is.EqualTo(4));
                Assert.That(store.History.Skip(writes).All(s => s.ConvSeqs["c1"] == 4), Is.True, "no write carries the commit over 5..7");

                // A crash here would cold-start from 4: the next conn.sync — the same thing a new
                // process sends — reports 4, not 8.
                harness.Reconnect();
                Assert.That(harness.LastResume["convSeqs"]["c1"].WireLong(), Is.EqualTo(4));
                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", 5), Rig.Conv("c1", 8, Rig.T)));
                Rig.AssertRepair(harness, 5, 8);
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 5, 8));
                harness.Pump();

                // The hole is repaired: the held commit lands, whole.
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(8));
                Assert.That(store.StoredSeq("c1"), Is.EqualTo(8));
                Assert.That(Rig.Seqs(delivered), Is.EqualTo(new long[] { 4, 8, 5, 6, 7, 8 }));
            }
        }

        [Test]
        public void K9_adoptedAtZeroFirstLiveSeqThreeRepairsFirst()
        {
            using (var harness = new ImTestHarness())
            {
                var delivered = Rig.Record(harness);
                harness.Connect(answerResume: false);
                harness.AnswerResume(Rig.Listing(null, Rig.Conv("empty", 0, Rig.T)));
                Assert.That(harness.Client.CurrentCursors.ConvSeqs["empty"], Is.Zero);
                Assert.That(harness.Client.DeliveredSeqOf("empty"), Is.Zero);

                harness.PushMessage("empty", 3);
                Rig.AssertRepair(harness, 1, 2);
                harness.Socket.Reply("msg.sync", Rig.Window("empty", 1, 2, 3));
                harness.Pump();

                Assert.That(Rig.Seqs(delivered), Is.EqualTo(new long[] { 1, 2, 3 }));
            }
        }

        [Test]
        public void K11_ownSendAboveAHoleRepairsBeforeAdvancing()
        {
            var store = new RecordingCursorStore().Seed("c1", K);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect();
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(K));

                var send = Rig.SendAcked(harness, "c1", K + 3);
                Assert.That(send.IsCompleted, Is.True, "the send does not wait for the repair");

                // Without reconnecting, one msg.sync for the two seqs below our own.
                Rig.AssertRepair(harness, K + 1, K + 2);
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(K), "not advanced before the hole is repaired");
                harness.Socket.Reply("msg.sync", Rig.Window("c1", K + 1, K + 2, K + 3));
                harness.Pump();
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(K + 3));
                Assert.That(Rig.Seqs(delivered), Is.EqualTo(new[] { K + 1, K + 2 }));

                // The echo of our own send is a duplicate; the next live seq is contiguous — no further repair.
                harness.PushMessage("c1", K + 3);
                harness.PushMessage("c1", K + 4);
                Assert.That(Rig.Seqs(delivered), Is.EqualTo(new[] { K + 1, K + 2, K + 4 }));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.EqualTo(1));
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(K), "sending commits nothing");
            }
        }

        [Test]
        public void K11_first_sight_an_own_send_in_an_unknown_conversation_is_adopted_at_seq_minus_one_and_written()
        {
            var store = new RecordingCursorStore();
            using (var harness = new ImTestHarness(
                delegate(ImClientOptions o) { o.CursorFlushInterval = TimeSpan.FromSeconds(60); },
                store))
            {
                harness.Connect();
                Rig.SendAcked(harness, "fresh", 7);

                Assert.That(harness.Client.DeliveredSeqOf("fresh"), Is.EqualTo(7));
                Assert.That(store.StoredSeq("fresh"), Is.EqualTo(6), "adoption at seq − 1, written at once despite the debounce");
                Assert.That(harness.Client.CommittedSeqOf("fresh"), Is.EqualTo(6));
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.Zero, "first sight is not a gap");
            }
        }

        // ---------------------------------------------------------------- adversarial probes
        //
        // For each rule, a timing that would lose a message for good if the rule were implemented
        // carelessly. Each ends by asserting every seq reached the game and the stored cursor never
        // passed a seq that did not.
        // 对抗性探针：每条规则找一个「消息永久收不到」的时序。

        [Test]
        public void Probe_A_a_failed_hole_under_a_repaired_one_on_a_committed_conversation_is_repaired_from_below_both_after_a_reconnect()
        {
            // 1..2 handed; 5 reveals 3..4, repair fails; 9 reveals 6..8, repair succeeds — a window
            // answered in full that starts above the mark. Stepping the mark over it would put the
            // baseline at 9 and 3..4 would never be asked for again.
            var store = new RecordingCursorStore().Seed("c1", 0);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect();

                harness.PushMessage("c1", 1);
                harness.PushMessage("c1", 2);
                harness.Commit("c1", 2);

                harness.PushMessage("c1", 5);
                Rig.AssertRepair(harness, 3, 4);
                Rig.Fail(harness, ImErrorCode.InternalError);
                Assert.That(delivered, Has.Count.EqualTo(3));

                harness.PushMessage("c1", 9);
                Rig.AssertRepair(harness, 6, 8);
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 6, 8, 9));
                harness.Pump();
                Assert.That(delivered, Has.Count.EqualTo(7));

                harness.Commit("c1", 9);
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(2), "held below the hole at 3");

                harness.Reconnect();
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(2), "the baseline is the mark, below the failed hole");
                Assert.That(harness.LastResume["convSeqs"]["c1"].WireLong(), Is.EqualTo(2));
                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", 3), Rig.Conv("c1", 9, Rig.T)));
                Rig.AssertRepair(harness, 3, 9);
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 3, 9));
                harness.Pump();
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(9));

                var seen = new HashSet<long>(Rig.Seqs(delivered));
                for (long seq = 1; seq <= 9; seq++)
                {
                    Assert.That(seen.Contains(seq), Is.True, "seq " + seq + " never reached the game");
                }
            }
        }

        [Test]
        public void Probe_A_a_resume_repair_cut_off_between_pages_continues_from_the_mark_on_the_next_reconnect()
        {
            var store = new RecordingCursorStore().Seed("c1", 10);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect(answerResume: false);
                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", 11), Rig.Conv("c1", 30, Rig.T)));

                // First page: 11..15 and hasMore. Then the socket dies before the second page is answered.
                Rig.AssertRepair(harness, 11, 30);
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 11, 15, 30, hasMore: true));
                harness.Pump();
                Assert.That(harness.Socket.CountOf("msg.sync"), Is.EqualTo(2));
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(15));

                harness.Reconnect();
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(15));
                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", 11), Rig.Conv("c1", 30, Rig.T)));
                Rig.AssertRepair(harness, 16, 30);
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 16, 30));
                harness.Pump();

                Assert.That(Rig.Seqs(delivered), Is.EqualTo(Rig.Range(11, 30)));
            }
        }

        [Test]
        public void Probe_B_live_first_sight_while_a_conn_sync_run_that_lists_the_conversation_is_in_flight_loses_nothing_between()
        {
            var store = new RecordingCursorStore();
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect(answerResume: false);

                // 301 arrives live before the run's answer, which lists the conversation at 305.
                harness.PushMessage("c1", 301);
                Assert.That(delivered, Has.Count.EqualTo(1));
                Assert.That(store.StoredSeq("c1"), Is.EqualTo(300));

                harness.AnswerResume(Rig.Listing(null, Rig.Conv("c1", 305, Rig.T)));
                Rig.AssertRepair(harness, 302, 305, "known now: repaired from the baseline, not adopted at 305");
                harness.Socket.Reply("msg.sync", Rig.Window("c1", 302, 305));
                harness.Pump();

                Assert.That(Rig.Seqs(delivered), Is.EqualTo(new long[] { 301, 302, 303, 304, 305 }));
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(300));
            }
        }

        [Test]
        public void Probe_B_a_live_first_sight_adoption_whose_write_fails_is_surfaced_not_silent()
        {
            // The one remaining way B's entry can be missing at the next cold start. It cannot be made
            // safe inside the SDK (the store is the game's), so it must at least be loud — §5.8's rule.
            var store = new SharedCursorStore { FailAll = true };
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                var errors = new List<ImCursorStoreException>();
                harness.Client.CursorStoreSaveFailed += errors.Add;
                harness.Connect();

                harness.PushMessage("c1", 301);
                Assert.That(delivered, Has.Count.EqualTo(1));
                Assert.That(errors, Is.Not.Empty);
                Assert.That(errors[0].Message, Does.Contain("cursor store save failed"));
            }
        }

        [Test]
        public void Probe_E_and_own_send_a_failed_repair_under_an_own_send_ack_holds_every_commit_above_it_until_a_reconnect_repairs_it()
        {
            var store = new RecordingCursorStore().Seed("c1", K);
            using (var harness = new ImTestHarness(null, store))
            {
                var delivered = Rig.Record(harness);
                harness.Connect();

                // The game commits its own message the moment send returns — that commit must not land
                // above the hole either.
                Rig.SendAcked(harness, "c1", K + 3);
                harness.Commit("c1", K + 3);
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(K));

                Rig.AssertRepair(harness, K + 1, K + 2);
                Rig.Fail(harness, ImErrorCode.InternalError);
                Assert.That(harness.Client.DeliveredSeqOf("c1"), Is.EqualTo(K + 3));

                harness.PushMessage("c1", K + 4);
                Assert.That(delivered, Has.Count.EqualTo(1));
                harness.Commit("c1", K + 4);
                harness.Client.FlushCursors();
                harness.Pump();
                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(K));
                Assert.That(store.History.All(s => s.ConvSeqs["c1"] == K), Is.True, "nothing written past the hole at K+1");

                harness.Reconnect();
                Assert.That(harness.LastResume["convSeqs"]["c1"].WireLong(), Is.EqualTo(K));
                harness.AnswerResume(Rig.Listing(Rig.Gaps("c1", K + 1), Rig.Conv("c1", K + 4, Rig.T)));
                Rig.AssertRepair(harness, K + 1, K + 4);
                harness.Socket.Reply("msg.sync", Rig.Window("c1", K + 1, K + 4));
                harness.Pump();

                Assert.That(harness.Client.CommittedSeqOf("c1"), Is.EqualTo(K + 4));
                var seen = new HashSet<long>(Rig.Seqs(delivered));
                foreach (var seq in new[] { K + 1, K + 2, K + 4 })
                {
                    Assert.That(seen.Contains(seq), Is.True, "seq " + seq + " never reached the game");
                }
            }
        }
    }

    /// <summary>
    /// A store shared the way a real one is: <c>Load</c> returns what was last saved, one save can be
    /// made to fail, and the order of loads and saves is recorded. Two clients on it in one test are
    /// what a re-login or a rebuilt client looks like.
    /// </summary>
    internal sealed class SharedCursorStore : IImCursorStore
    {
        private ImCursorSnapshot _current = new ImCursorSnapshot();

        internal readonly List<ImCursorSnapshot> Saves = new List<ImCursorSnapshot>();
        internal readonly List<string> Calls = new List<string>();

        /// <summary>Makes the next save throw, once.</summary>
        internal bool FailNext;

        /// <summary>Makes every save throw.</summary>
        internal bool FailAll;

        /// <summary>Makes the first save that carries this conversation throw, once.</summary>
        internal string FailFirstSaveCarrying;

        internal SharedCursorStore Seed(string conversationId, long seq)
        {
            _current.ConvSeqs[conversationId] = seq;
            return this;
        }

        internal ImCursorSnapshot Current
        {
            get { return _current.Clone(); }
        }

        /// <summary>Makes the next load throw, once — a transient read error.</summary>
        internal bool FailNextLoad;

        public ImCursorSnapshot Load()
        {
            Calls.Add("load");
            if (FailNextLoad)
            {
                FailNextLoad = false;
                throw new InvalidOperationException("transient read error");
            }

            return _current.Clone();
        }

        public void Save(ImCursorSnapshot snapshot)
        {
            Calls.Add("save");

            if (FailAll)
            {
                throw new InvalidOperationException("disk full");
            }

            if (FailNext)
            {
                FailNext = false;
                throw new InvalidOperationException("disk busy");
            }

            if (FailFirstSaveCarrying != null && snapshot.ConvSeqs.ContainsKey(FailFirstSaveCarrying))
            {
                FailFirstSaveCarrying = null;
                throw new InvalidOperationException("transient");
            }

            _current = snapshot.Clone();
            Saves.Add(snapshot.Clone());
        }
    }

    /// <summary>Shared helpers for the delivery-rule suites.</summary>
    internal static class Rig
    {
        internal const long T = 1767225600000L;

        internal static List<ImMessage> Record(ImTestHarness harness)
        {
            var messages = new List<ImMessage>();
            harness.Client.MessageReceived += messages.Add;
            return messages;
        }

        internal static long[] Seqs(List<ImMessage> messages)
        {
            return messages.Select(m => m.Seq).ToArray();
        }

        internal static string[] Tagged(List<ImMessage> messages)
        {
            return messages.Select(m => m.ConversationId + ":" + m.Seq).ToArray();
        }

        internal static int Count(IEnumerable<long> seqs, long seq)
        {
            return seqs.Count(s => s == seq);
        }

        internal static long[] Range(long from, long to)
        {
            var result = new long[to - from + 1];
            for (var seq = from; seq <= to; seq++)
            {
                result[seq - from] = seq;
            }

            return result;
        }

        internal static JsonValue Conv(string conversationId, long maxSeq, long updatedAt)
        {
            return ImFrames.Conversation(conversationId, maxSeq, updatedAt);
        }

        internal static JsonValue Gaps(params object[] pairs)
        {
            var gaps = JsonValue.NewObject();
            for (var i = 0; i < pairs.Length; i += 2)
            {
                gaps.Set((string)pairs[i], Convert.ToInt64(pairs[i + 1]));
            }

            return gaps;
        }

        internal static JsonValue Listing(JsonValue gaps, params JsonValue[] conversations)
        {
            return ListingPage(gaps, false, null, conversations);
        }

        internal static JsonValue ListingPage(JsonValue gaps, bool hasMore, string nextCursor, params JsonValue[] conversations)
        {
            var array = JsonValue.NewArray();
            foreach (var conversation in conversations)
            {
                array.Add(conversation);
            }

            return ImFrames.ResumePage(array, gaps, hasMore, nextCursor);
        }

        /// <summary>A <c>msg.sync</c> answer returning every seq in <c>[from, to]</c>.</summary>
        internal static JsonValue Window(string conversationId, long from, long to, long maxSeq = 0, bool hasMore = false)
        {
            return ImFrames.SyncPage(conversationId, hasMore, maxSeq > 0 ? maxSeq : to, Range(from, to));
        }

        /// <summary>Asserts the newest <c>msg.sync</c> is unanswered and asks for exactly this range.</summary>
        internal static void AssertRepair(ImTestHarness harness, long fromSeq, long toSeq, string because = null)
        {
            Assert.That(harness.Socket.HasUnanswered("msg.sync"), Is.True, "expected a repair of " + fromSeq + ".." + toSeq);
            var body = harness.Socket.LastBody("msg.sync");
            Assert.That(body["fromSeq"].WireLong(), Is.EqualTo(fromSeq), because);
            Assert.That(body["toSeq"].WireLong(), Is.EqualTo(toSeq), because);
        }

        /// <summary>Refuses the oldest unanswered <c>msg.sync</c> with a business code.</summary>
        internal static void Fail(ImTestHarness harness, int code)
        {
            harness.Socket.Reply("msg.sync", JsonValue.Null, code);
            harness.Pump();
        }

        internal static void FailFor(ImTestHarness harness, string conversationId, int code)
        {
            harness.Socket.ReplyMatching("msg.sync", b => b["conversationId"].AsString() == conversationId, JsonValue.Null, code);
            harness.Pump();
        }

        internal static void ReplyFor(ImTestHarness harness, string conversationId, JsonValue data)
        {
            harness.Socket.ReplyMatching("msg.sync", b => b["conversationId"].AsString() == conversationId, data);
            harness.Pump();
        }

        /// <summary>Answers every <c>msg.sync</c> on the current socket with exactly what it asked for.</summary>
        internal static void AnswerEveryRepair(ImTestHarness harness, Func<string, long> maxSeqOf)
        {
            var answered = new HashSet<FakeTransport.Sent>();
            for (var round = 0; round < 32; round++)
            {
                var pending = harness.Socket.Requests
                    .Where(r => r.Target == "msg.sync" && !answered.Contains(r))
                    .ToList();
                if (pending.Count == 0)
                {
                    return;
                }

                foreach (var request in pending)
                {
                    answered.Add(request);
                    var conversationId = request.Body["conversationId"].AsString();
                    var body = request.Body;
                    harness.Socket.ReplyMatching(
                        "msg.sync",
                        b => ReferenceEquals(b, body),
                        Window(conversationId, body["fromSeq"].AsLong(), body["toSeq"].AsLong(), maxSeqOf(conversationId)));
                    harness.Pump();
                }
            }
        }

        /// <summary>
        /// Starts a send and acknowledges it with <paramref name="seq"/>; the client does not wait for
        /// the cursor work the acknowledgement triggers.
        /// </summary>
        internal static Task<ImSendResult> SendAcked(ImTestHarness harness, string conversationId, long seq)
        {
            var send = harness.Client.Msg.SendAsync(ImTestHarness.TextMessage(ImRecipient.Conversation(conversationId), "hi"));
            harness.Pump();
            harness.Socket.Reply("msg.send", JsonValue.NewObject()
                .Set("messageId", 900L + seq)
                .Set("seq", seq)
                .Set("conversationId", conversationId)
                .Set("clientMsgId", "mine-" + seq)
                .Set("createTime", T));
            harness.Pump();
            return send;
        }

        /// <summary>
        /// Moves the virtual clock forward in one-second steps, answering heartbeats on the way so the
        /// socket is not torn down for being silent — the time a test waits to show nothing happens.
        /// </summary>
        internal static void Quiet(ImTestHarness harness, TimeSpan span)
        {
            var step = TimeSpan.FromSeconds(1);
            var left = span;
            while (left > TimeSpan.Zero)
            {
                var delta = left < step ? left : step;
                harness.Advance(delta);
                AnswerHeartbeats(harness);
                left -= delta;
            }
        }

        /// <summary>
        /// Advances in 50 ms steps until the socket has sent <paramref name="count"/> <c>msg.sync</c>
        /// requests, and returns how long that took — a retry's actual delay, to the step.
        /// </summary>
        internal static double AdvanceUntilRepair(ImTestHarness harness, int count, double maxSeconds)
        {
            const double step = 0.05;
            double elapsed = 0;
            while (harness.Socket.CountOf("msg.sync") < count)
            {
                if (elapsed > maxSeconds)
                {
                    Assert.Fail("no msg.sync number " + count + " within " + maxSeconds + " s");
                }

                harness.Advance(TimeSpan.FromSeconds(step));
                AnswerHeartbeats(harness);
                elapsed += step;
            }

            return elapsed;
        }

        private static void AnswerHeartbeats(ImTestHarness harness)
        {
            while (harness.Socket.HasUnanswered("conn.heartbeat"))
            {
                harness.Socket.Reply("conn.heartbeat", JsonValue.NewObject().Set("serverTime", T));
                harness.Pump();
            }
        }
    }
}
