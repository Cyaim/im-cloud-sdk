import 'dart:async';

import 'package:cyaim_im/cyaim_im.dart';
import 'package:test/test.dart';

import 'delivery_support.dart';
import 'support.dart';

/// CONTRACT §10 K1–K4, K7, K9, K11 — one baseline for every conversation (rule A), live first
/// sight adopted at `seq − 1` (rule B), commits that never cross a hole (rule E), and the §5.7 gap
/// condition "known", not "`deliveredSeq > 0`". Same names in all five SDKs; ported from
/// `SDK/typescript/test/delivery-rules.test.ts`.
///
/// 契约 §10 的 K1–K4、K7、K9、K11：所有会话统一基线、实时首见按 seq−1 采纳、提交不越过洞、§5.7 的缺口条件按「已知」。
const int N = 40;
const int K = 20;

/// K1's scenario, returned so K3 can cold-start on the same store afterwards.
Future<Opened> k1Scenario() async {
  final FakeGateway gateway = manualGateway();
  final Opened opened = await openClient(gateway);
  opened.replyResume(listing(<Map<String, dynamic>>[
    conversationView('c1', maxSeq: N, updatedAt: T),
  ]));
  await pumpUntil(() => opened.client.committedSeq('c1') == N);

  for (int seq = N + 1; seq <= N + 3; seq++) {
    opened.push('c1', seq);
  }
  await pumpUntil(() => opened.delivered.length == 3);

  await reconnect(opened);
  expect(opened.on('conn.sync').first.body['convSeqs'], <String, dynamic>{'c1': N},
      reason: 'convSeqs still reports committedSeq');
  opened.replyResume(listing(
    <Map<String, dynamic>>[conversationView('c1', maxSeq: N + 5, updatedAt: T + 1)],
    gapsFrom: <String, dynamic>{'c1': N + 1},
  ));
  await pumpUntil(() => opened.on('msg.sync').isNotEmpty);
  final FakeRequest repair = opened.on('msg.sync').first;
  expect(repair.body['fromSeq'], N + 4,
      reason: 'from the baseline max(committedSeq, mark) + 1, not from gapsFrom');
  expect(repair.body['toSeq'], N + 5);
  opened.reply(repair, window('c1', N + 4, N + 5));
  await pumpUntil(() => opened.delivered.length == 5);
  return opened;
}

void main() {
  group('delivery rules (CONTRACT §10 K1–K4, K7, K9, K11)', () {
    test('K1 reconnectDoesNotReplayWhatWasHandedOver', () async {
      final Opened opened = await k1Scenario();

      await settle(20);
      expect(opened.seqs, <int>[N + 1, N + 2, N + 3, N + 4, N + 5]);
      expect(opened.client.committedSeq('c1'), N,
          reason: 'never committed: the reconnect moved nothing durable');
    });

    test('K2 selfComputedFromSeqBeatsGapsFrom', () async {
      final Opened opened = await openClient(
        manualGateway(),
        store: RecordingCursorStore(
            initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': K})),
      );
      opened.replyResume(listing(<Map<String, dynamic>>[]));

      for (int seq = K + 1; seq <= K + 3; seq++) {
        opened.push('c1', seq);
      }
      await pumpUntil(() => opened.delivered.length == 3);
      expect(opened.client.committedSeq('c1'), K);

      await reconnect(opened);
      expect(opened.on('conn.sync').first.body['convSeqs'], <String, dynamic>{'c1': K});
      opened.replyResume(listing(
        <Map<String, dynamic>>[conversationView('c1', maxSeq: K + 5, updatedAt: T)],
        gapsFrom: <String, dynamic>{'c1': K + 1},
      ));
      await pumpUntil(() => opened.on('msg.sync').isNotEmpty);
      final FakeRequest repair = opened.on('msg.sync').first;
      expect(repair.body['fromSeq'], K + 4);
      expect(repair.body['toSeq'], K + 5);
      await settle(20);
      expect(opened.on('msg.sync'), hasLength(1), reason: 'exactly one repair, not one per source');
    });

    test('K3 coldStartStillReplaysFromCommitted', () async {
      final Opened first = await k1Scenario();
      final ImCursorSnapshot saved = first.store.persisted;
      expect(saved.convSeqs['c1'], N);
      await first.client.disconnect();

      // A new instance on the same store: no mark, so the baseline is committedSeq.
      final Opened restarted = await openClient(
        manualGateway(),
        store: RecordingCursorStore(initial: saved),
      );
      expect(restarted.on('conn.sync').first.body['convSeqs'], <String, dynamic>{'c1': N});
      expect(restarted.client.deliveredSeq('c1'), N);

      restarted.replyResume(listing(
        <Map<String, dynamic>>[conversationView('c1', maxSeq: N + 5, updatedAt: T + 1)],
        gapsFrom: <String, dynamic>{'c1': N + 1},
      ));
      await pumpUntil(() => restarted.on('msg.sync').isNotEmpty);
      final FakeRequest repair = restarted.on('msg.sync').first;
      expect(repair.body['fromSeq'], N + 1);
      expect(repair.body['toSeq'], N + 5);
      restarted.reply(repair, window('c1', N + 1, N + 5));
      await pumpUntil(() => restarted.delivered.length == 5);
      expect(restarted.seqs, <int>[N + 1, N + 2, N + 3, N + 4, N + 5]);
    });

    test('K4 liveFirstSightAdoptsAtSeqMinusOneBeforeHandover', () async {
      final RecordingCursorStore store = RecordingCursorStore();
      final Opened opened = await openClient(
        manualGateway(),
        store: store,
        debounce: const Duration(seconds: 60),
      );
      opened.replyResume(listing(<Map<String, dynamic>>[]));
      await settle();

      // What the store holds at the moment the listener runs — with a debounce long enough that
      // only a synchronous flush could have put it there.
      final List<int?> storedAtHandover = <int?>[];
      opened.client.messages.listen((ImMessage _) => storedAtHandover.add(store.persisted.convSeqs['c1']));

      opened.push('c1', 301);
      await pumpUntil(() => opened.delivered.length == 1);
      expect(storedAtHandover, <int?>[300], reason: 'the entry is on disk before the listener is called');
      expect(opened.client.committedSeq('c1'), 300);
      expect(opened.on('msg.sync'), isEmpty, reason: 'first sight is not a gap');
      final ImCursorSnapshot saved = store.persisted;
      await opened.client.disconnect();

      // Cold start: the conversation is known at 300, so the run repairs from 301 instead of
      // adopting.
      final Opened restarted = await openClient(
        manualGateway(),
        store: RecordingCursorStore(initial: saved),
      );
      expect(restarted.on('conn.sync').first.body['convSeqs'], <String, dynamic>{'c1': 300});
      restarted.replyResume(listing(
        <Map<String, dynamic>>[conversationView('c1', maxSeq: 305, updatedAt: T)],
        gapsFrom: <String, dynamic>{'c1': 301},
      ));
      await pumpUntil(() => restarted.on('msg.sync').isNotEmpty);
      final FakeRequest repair = restarted.on('msg.sync').first;
      expect(repair.body['fromSeq'], 301);
      expect(repair.body['toSeq'], 305);
      restarted.reply(repair, window('c1', 301, 305));
      await pumpUntil(() => restarted.delivered.length == 5);
      expect(restarted.client.committedSeq('c1'), 300, reason: 'not adopted at maxSeq');
    });

    test('K7 commitNeverCrossesAHole', () async {
      final RecordingCursorStore store = RecordingCursorStore(
          initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 3}));
      final FakeClock clock = FakeClock();
      final Opened opened = await openClient(manualGateway(), store: store, clock: clock);
      opened.replyResume(listing(<Map<String, dynamic>>[]));

      opened.push('c1', 4);
      await pumpUntil(() => opened.delivered.length == 1);
      await opened.client.commit('c1', 4);
      await opened.client.flushCursors();
      expect(store.persisted.convSeqs['c1'], 4);

      // 8 reveals 5..7; that repair fails, 8 is handed over anyway — a hole below a delivered seq.
      opened.push('c1', 8);
      await pumpUntil(() => opened.on('msg.sync').isNotEmpty);
      opened.refuse(opened.on('msg.sync').first, ImErrorCode.internalError);
      await pumpUntil(() => opened.delivered.length == 2);
      expect(opened.client.deliveredSeq('c1'), 8);

      // The application stores 8 and commits it. The stored value keeps what it held before that
      // commit — not clamped up to the mark, not past the hole.
      final int writes = store.writes.length;
      await opened.client.commit('c1', 8);
      await opened.client.flushCursors();
      expect(opened.client.committedSeq('c1'), 4);
      expect(store.persisted.convSeqs['c1'], 4);
      expect(store.writes.skip(writes).every((ImCursorSnapshot s) => s.convSeqs['c1'] == 4), isTrue,
          reason: 'no write carries the commit over 5..7');

      // A crash here would cold-start from 4: the next conn.sync — the same thing a new process
      // sends — reports 4, not 8.
      await reconnect(opened, clock: clock);
      expect(opened.on('conn.sync').first.body['convSeqs'], <String, dynamic>{'c1': 4});
      opened.replyResume(listing(
        <Map<String, dynamic>>[conversationView('c1', maxSeq: 8, updatedAt: T)],
        gapsFrom: <String, dynamic>{'c1': 5},
      ));
      await pumpUntil(() => opened.on('msg.sync').isNotEmpty);
      final FakeRequest repair = opened.on('msg.sync').first;
      expect(repair.body['fromSeq'], 5);
      opened.reply(repair, window('c1', 5, 8));

      // The hole is repaired: the held commit lands, whole.
      await pumpUntil(() => opened.client.committedSeq('c1') == 8);
      await opened.client.flushCursors();
      expect(store.persisted.convSeqs['c1'], 8);
      expect(opened.seqs, <int>[4, 8, 5, 6, 7, 8]);
    });

    test('K9 adoptedAtZeroFirstLiveSeqThreeRepairsFirst', () async {
      final Opened opened = await openClient(manualGateway());
      opened.replyResume(listing(<Map<String, dynamic>>[
        conversationView('empty', maxSeq: 0, updatedAt: T),
      ]));
      await pumpUntil(() => opened.client.cursors.convSeqs['empty'] == 0);
      expect(opened.client.deliveredSeq('empty'), 0);

      opened.push('empty', 3);
      await pumpUntil(() => opened.on('msg.sync').isNotEmpty);
      final FakeRequest repair = opened.on('msg.sync').first;
      expect(repair.body['fromSeq'], 1);
      expect(repair.body['toSeq'], 2);
      opened.reply(repair, window('empty', 1, 2, maxSeq: 3));
      await pumpUntil(() => opened.delivered.length == 3);
      expect(opened.seqs, <int>[1, 2, 3]);
    });

    test('K11 ownSendAboveAHoleRepairsBeforeAdvancing', () async {
      final FakeGateway gateway = manualGateway();
      ackSendsWith(gateway, 'c1', K + 3);
      final Opened opened = await openClient(
        gateway,
        store: RecordingCursorStore(
            initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': K})),
      );
      opened.replyResume(listing(<Map<String, dynamic>>[]));
      await settle();
      expect(opened.client.deliveredSeq('c1'), K);

      // Through im.msg.send, the documented way to send: the server does not push our own message
      // back to this connection, so its acknowledgement is the only record we get.
      await opened.client.msg.send(ImSendMessageRequest.text('hi', conversationId: 'c1'));

      // Without reconnecting, one msg.sync for the two seqs below our own.
      await pumpUntil(() => opened.on('msg.sync').isNotEmpty);
      final FakeRequest repair = opened.on('msg.sync').first;
      expect(repair.body['fromSeq'], K + 1);
      expect(repair.body['toSeq'], K + 2);
      expect(opened.client.deliveredSeq('c1'), K, reason: 'not advanced before the hole is repaired');
      opened.reply(repair, window('c1', K + 1, K + 2, maxSeq: K + 3));
      await pumpUntil(() => opened.client.deliveredSeq('c1') == K + 3);
      expect(opened.seqs, <int>[K + 1, K + 2]);

      // The echo of our own send is a duplicate; the next live seq is contiguous — no further
      // repair.
      opened.push('c1', K + 3);
      opened.push('c1', K + 4);
      await pumpUntil(() => opened.delivered.length == 3);
      await settle(20);
      expect(opened.seqs, <int>[K + 1, K + 2, K + 4]);
      expect(opened.on('msg.sync'), hasLength(1));
      expect(opened.client.committedSeq('c1'), K, reason: 'sending commits nothing');
    });

    test('K11 (first sight) an own send in an unknown conversation is adopted at seq − 1 and flushed',
        () async {
      final FakeGateway gateway = manualGateway();
      ackSendsWith(gateway, 'fresh', 7);
      final RecordingCursorStore store = RecordingCursorStore();
      final Opened opened =
          await openClient(gateway, store: store, debounce: const Duration(seconds: 60));
      opened.replyResume(listing(<Map<String, dynamic>>[]));
      await settle();

      await opened.client.msg.send(ImSendMessageRequest.text('hi', conversationId: 'fresh'));
      await pumpUntil(() => opened.client.deliveredSeq('fresh') == 7);
      expect(store.persisted.convSeqs['fresh'], 6,
          reason: 'adoption at seq − 1, written at once despite the debounce');
      expect(opened.client.committedSeq('fresh'), 6);
      expect(opened.on('msg.sync'), isEmpty, reason: 'first sight is not a gap');
    });

    test('K11 (sendRequest) the deprecated path records the acknowledgement through msg.send',
        () async {
      // sendRequest is msg.send now, not msg.send plus a second record of the same seq.
      final FakeGateway gateway = manualGateway();
      ackSendsWith(gateway, 'c1', K + 3);
      final Opened opened = await openClient(
        gateway,
        store: RecordingCursorStore(
            initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': K})),
      );
      opened.replyResume(listing(<Map<String, dynamic>>[]));
      await settle();

      await opened.client.sendRequest(ImSendMessageRequest.text('hi', conversationId: 'c1'));
      await pumpUntil(() => opened.on('msg.sync').isNotEmpty);
      opened.reply(opened.on('msg.sync').first, window('c1', K + 1, K + 2, maxSeq: K + 3));
      await pumpUntil(() => opened.client.deliveredSeq('c1') == K + 3);
      await settle(20);
      expect(opened.seqs, <int>[K + 1, K + 2]);
      expect(opened.on('msg.sync'), hasLength(1));
    });

    test(
        'K11 (first sight, reconnect) a conversation started with msg.send is known on the next '
        'conn.sync, and what others wrote meanwhile is repaired', () async {
      // Empty store. Our send opens conversation `fresh` at seq 1; the server does not echo it to
      // this connection. While the socket is down the other side writes 2 and 3. Unrecorded, the
      // reconnect would list `fresh` as first sight, adopt maxSeq 3 and hand over nothing — 2 and
      // 3 lost for good, within one process.
      final FakeGateway gateway = manualGateway();
      ackSendsWith(gateway, 'fresh', 1);
      final RecordingCursorStore store = RecordingCursorStore();
      final Opened opened = await openClient(gateway, store: store);
      opened.replyResume(listing(<Map<String, dynamic>>[]));
      await settle();

      await opened.client.msg.send(ImSendMessageRequest.text('hi', conversationId: 'fresh'));
      await pumpUntil(() => opened.client.deliveredSeq('fresh') == 1);
      expect(store.persisted.convSeqs, <String, int>{'fresh': 0},
          reason: 'first sight adopted at seq − 1 and written');

      await reconnect(opened);
      expect(opened.on('conn.sync').first.body['convSeqs'], <String, dynamic>{'fresh': 0});
      opened.replyResume(listing(<Map<String, dynamic>>[
        conversationView('fresh', maxSeq: 3, updatedAt: T),
      ]));
      await pumpUntil(() => opened.on('msg.sync').isNotEmpty, because: 'the hole was not repaired');
      final FakeRequest repair = opened.on('msg.sync').first;
      expect(repair.body['fromSeq'], 2, reason: 'from the mark: our own 1 is not handed back');
      expect(repair.body['toSeq'], 3);
      opened.reply(repair, window('fresh', 2, 3));
      await pumpUntil(() => opened.delivered.length == 2);
      expect(opened.seqs, <int>[2, 3]);
      expect(opened.client.committedSeq('fresh'), 0, reason: 'nothing adopted over them');
    });

    test(
        'K11 (first sight, cold start) a conversation started with msg.send is replayed from its '
        'adoption on the next process', () async {
      final FakeGateway first = manualGateway();
      ackSendsWith(first, 'fresh', 1);
      final RecordingCursorStore store = RecordingCursorStore();
      final Opened a = await openClient(first, store: store);
      a.replyResume(listing(<Map<String, dynamic>>[]));
      await settle();
      await a.client.msg.send(ImSendMessageRequest.text('hi', conversationId: 'fresh'));
      await pumpUntil(() => a.client.deliveredSeq('fresh') == 1);
      // The process dies here: no disconnect, no further write.

      final Opened b = await openClient(manualGateway(), store: store);
      expect(b.on('conn.sync').first.body['convSeqs'], <String, dynamic>{'fresh': 0});
      b.replyResume(listing(<Map<String, dynamic>>[
        conversationView('fresh', maxSeq: 3, updatedAt: T),
      ]));
      await pumpUntil(() => b.on('msg.sync').isNotEmpty, because: 'fresh was adopted at maxSeq');
      final FakeRequest repair = b.on('msg.sync').first;
      expect(repair.body['fromSeq'], 1, reason: 'a cold start replays from committedSeq');
      expect(repair.body['toSeq'], 3);
      b.reply(repair, window('fresh', 1, 3));
      await pumpUntil(() => b.delivered.length == 3);
      expect(b.seqs, <int>[1, 2, 3]);
    });
  });

  /// Adversarial probes: for each rule, a timing that would lose a message for good if the rule
  /// were implemented carelessly. Each ends by asserting every seq reached the application and the
  /// stored cursor never passed a seq that did not.
  ///
  /// 对抗性探针：每条规则找一个「消息永久收不到」的时序，断言最终每个 seq 都交到了应用、落盘游标没越过没交出的 seq。
  group('delivery rules — adversarial probes', () {
    test(
        'A: a failed hole under a repaired one, on a committed conversation, is repaired from below '
        'both after a reconnect', () async {
      // 1..2 handed; 5 reveals 3..4, repair fails; 9 reveals 6..8, repair succeeds — a window
      // answered in full that starts above the mark. Stepping the mark over it would put the
      // baseline at 9 and 3..4 would never be asked for again.
      final FakeClock clock = FakeClock();
      final Opened opened = await openClient(
        manualGateway(),
        clock: clock,
        store: RecordingCursorStore(
            initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 0})),
      );
      opened.replyResume(listing(<Map<String, dynamic>>[]));

      opened.push('c1', 1);
      opened.push('c1', 2);
      await pumpUntil(() => opened.delivered.length == 2);
      await opened.client.commit('c1', 2);

      opened.push('c1', 5);
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      opened.refuse(opened.on('msg.sync')[0], ImErrorCode.internalError);
      await pumpUntil(() => opened.delivered.length == 3);

      opened.push('c1', 9);
      await pumpUntil(() => opened.on('msg.sync').length == 2);
      final FakeRequest second = opened.on('msg.sync')[1];
      expect(second.body['fromSeq'], 6);
      opened.reply(second, window('c1', 6, 8, maxSeq: 9));
      await pumpUntil(() => opened.delivered.length == 7);

      await opened.client.commit('c1', 9);
      expect(opened.client.committedSeq('c1'), 2, reason: 'held below the hole at 3');

      await reconnect(opened, clock: clock);
      expect(opened.client.deliveredSeq('c1'), 2,
          reason: 'the baseline is the mark, below the failed hole');
      expect(opened.on('conn.sync').first.body['convSeqs'], <String, dynamic>{'c1': 2});
      opened.replyResume(listing(
        <Map<String, dynamic>>[conversationView('c1', maxSeq: 9, updatedAt: T)],
        gapsFrom: <String, dynamic>{'c1': 3},
      ));
      await pumpUntil(() => opened.on('msg.sync').isNotEmpty);
      final FakeRequest repair = opened.on('msg.sync').first;
      expect(repair.body['fromSeq'], 3);
      opened.reply(repair, window('c1', 3, 9));
      await pumpUntil(() => opened.client.committedSeq('c1') == 9);

      for (int seq = 1; seq <= 9; seq++) {
        expect(opened.seqs, contains(seq), reason: 'seq $seq never reached the application');
      }
    });

    test('A: a resume repair cut off between pages continues from the mark on the next reconnect',
        () async {
      final FakeClock clock = FakeClock();
      final Opened opened = await openClient(
        manualGateway(),
        clock: clock,
        store: RecordingCursorStore(
            initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 10})),
      );
      opened.replyResume(listing(
        <Map<String, dynamic>>[conversationView('c1', maxSeq: 30, updatedAt: T)],
        gapsFrom: <String, dynamic>{'c1': 11},
      ));
      await pumpUntil(() => opened.on('msg.sync').isNotEmpty);
      // First page: 11..15 and hasMore. Then the socket dies before the second page is answered.
      opened.reply(opened.on('msg.sync')[0], window('c1', 11, 15, hasMore: true, maxSeq: 30));
      await pumpUntil(() => opened.on('msg.sync').length == 2);
      expect(opened.client.deliveredSeq('c1'), 15);

      await reconnect(opened, clock: clock);
      expect(opened.client.deliveredSeq('c1'), 15);
      opened.replyResume(listing(
        <Map<String, dynamic>>[conversationView('c1', maxSeq: 30, updatedAt: T)],
        gapsFrom: <String, dynamic>{'c1': 11},
      ));
      await pumpUntil(() => opened.on('msg.sync').isNotEmpty);
      final FakeRequest repair = opened.on('msg.sync').first;
      expect(repair.body['fromSeq'], 16);
      opened.reply(repair, window('c1', 16, 30));
      await pumpUntil(() => opened.delivered.length == 20);
      expect(opened.seqs, <int>[for (int i = 0; i < 20; i++) 11 + i]);
    });

    test(
        'B: live first sight while a conn.sync run that lists the conversation is in flight loses '
        'nothing between', () async {
      final RecordingCursorStore store = RecordingCursorStore();
      final Opened opened = await openClient(manualGateway(), store: store);

      // 301 arrives live before the run's answer, which lists the conversation at 305.
      opened.push('c1', 301);
      await pumpUntil(() => opened.delivered.length == 1);
      expect(store.persisted.convSeqs['c1'], 300);

      opened.replyResume(listing(<Map<String, dynamic>>[
        conversationView('c1', maxSeq: 305, updatedAt: T),
      ]));
      await pumpUntil(() => opened.on('msg.sync').isNotEmpty);
      final FakeRequest repair = opened.on('msg.sync').first;
      expect(repair.body['fromSeq'], 302,
          reason: 'known now: repaired from the baseline, not adopted at 305');
      opened.reply(repair, window('c1', 302, 305));
      await pumpUntil(() => opened.delivered.length == 5);
      expect(opened.seqs, <int>[301, 302, 303, 304, 305]);
      expect(opened.client.committedSeq('c1'), 300);
    });

    test('B: a live first-sight adoption whose write fails is surfaced, not silent', () async {
      // The one remaining way B's entry can be missing at the next cold start: it must at least be
      // loud — §5.8's rule — and it is retried (P8).
      final FakeClock clock = FakeClock();
      final RecordingCursorStore store =
          RecordingCursorStore(failSave: (ImCursorSnapshot s) => s.convSeqs.containsKey('c1'));
      final Opened opened = await openClient(manualGateway(), store: store, clock: clock);
      opened.replyResume(listing(<Map<String, dynamic>>[]));

      opened.push('c1', 301);
      await pumpUntil(() => opened.delivered.length == 1);
      expect(
        opened.errors.any((ImException e) => e.message.contains('cursor store failed to save')),
        isTrue,
        reason: opened.errors.join('\n'),
      );
    });

    test(
        'E + own send: a failed repair under an own-send ack holds every commit above it until a '
        'reconnect repairs it', () async {
      final FakeClock clock = FakeClock();
      final FakeGateway gateway = manualGateway();
      ackSendsWith(gateway, 'c1', K + 3);
      final RecordingCursorStore store = RecordingCursorStore(
          initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': K}));
      final Opened opened = await openClient(gateway, store: store, clock: clock);
      opened.replyResume(listing(<Map<String, dynamic>>[]));
      await settle();

      // The application commits its own message the moment send returns — before the SDK has even
      // looked at the acknowledgement. That commit must not land above the hole either.
      await clock.run(() => opened.client
          .sendRequest(ImSendMessageRequest.text('hi', conversationId: 'c1')));
      await opened.client.commit('c1', K + 3);
      expect(opened.client.committedSeq('c1'), K);

      await pumpUntil(() => opened.on('msg.sync').isNotEmpty);
      opened.refuse(opened.on('msg.sync')[0], ImErrorCode.internalError);
      await pumpUntil(() => opened.client.deliveredSeq('c1') == K + 3);

      opened.push('c1', K + 4);
      await pumpUntil(() => opened.delivered.length == 1);
      await opened.client.commit('c1', K + 4);
      await opened.client.flushCursors();
      expect(opened.client.committedSeq('c1'), K);
      expect(store.writes.every((ImCursorSnapshot s) => s.convSeqs['c1'] == K), isTrue,
          reason: 'nothing written past the hole at K+1');

      await reconnect(opened, clock: clock);
      expect(opened.on('conn.sync').first.body['convSeqs'], <String, dynamic>{'c1': K});
      opened.replyResume(listing(
        <Map<String, dynamic>>[conversationView('c1', maxSeq: K + 4, updatedAt: T)],
        gapsFrom: <String, dynamic>{'c1': K + 1},
      ));
      await pumpUntil(() => opened.on('msg.sync').isNotEmpty);
      final FakeRequest repair = opened.on('msg.sync').first;
      expect(repair.body['fromSeq'], K + 1);
      opened.reply(repair, window('c1', K + 1, K + 4));
      await pumpUntil(() => opened.client.committedSeq('c1') == K + 4);
      for (final int seq in <int>[K + 1, K + 2, K + 4]) {
        expect(opened.seqs, contains(seq), reason: 'seq $seq never reached the application');
      }
    });
  });
}
