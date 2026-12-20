import 'dart:async';
import 'dart:math';

import 'package:cyaim_im/cyaim_im.dart';
import 'package:cyaim_im/src/backoff.dart';
import 'package:test/test.dart';

import 'delivery_support.dart';
import 'support.dart';

/// CONTRACT §10 K5, K6, K8, K10 — a repair has an outcome (rule C) and a failed one is retried on
/// the same connection (rule D); P1–P10; the retry schedule and its ceiling report. Same names in
/// all five SDKs; ported from `SDK/typescript/test/repair-outcomes.test.ts`.
///
/// The retry's jitter draws from a real [Random] — there is no public seam for it, by design — so
/// where TypeScript pins one draw (`random() = 0`) these cases read the armed delay from the fake
/// clock and assert it lies in the contract's band, then advance by exactly that much.
///
/// 契约 §10 的 K5、K6、K8、K10 与 P1–P10：补洞有成败、失败的补洞在同一连接上退避重试。抖动不注入，
/// 用例读假时钟上挂着的延迟、断言它在契约的区间里，再按它推进。
const Duration second = Duration(seconds: 1);

Duration ms(int value) => Duration(milliseconds: value);

/// The one retry timer armed, asserted to lie in `base × [0.8, 1.2]`.
Duration armedRetry(FakeClock clock, Duration base) {
  expect(clock.pending, 1, reason: 'exactly one retry armed');
  final Duration delay = clock.delays.single;
  expect(delay.inMicroseconds, inInclusiveRange(base.inMicroseconds * 0.8, base.inMicroseconds * 1.2),
      reason: 'retry after $base ± 20 %, got $delay');
  return delay;
}

void main() {
  group('delivery rules (CONTRACT §10 K5, K6, K8, K10)', () {
    test('K5 failedRepairHoldsConversationCursor', () async {
      final FakeClock clock = FakeClock();
      final RecordingCursorStore store = RecordingCursorStore(
        initial: const ImCursorSnapshot(
            convSeqs: <String, int>{'c1': 10, 'c2': 5}, conversationCursor: T),
      );
      final Opened opened = await openClient(manualGateway(), store: store, clock: clock);
      opened.replyResume(listing(
        <Map<String, dynamic>>[
          conversationView('c1', maxSeq: 12, updatedAt: T + 10),
          conversationView('c2', maxSeq: 7, updatedAt: T + 20),
        ],
        gapsFrom: <String, dynamic>{'c1': 11, 'c2': 6},
      ));

      // c1's repair fails (retryable); c2's settles.
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      final FakeRequest first = opened.on('msg.sync')[0];
      expect(first.body['conversationId'], 'c1');
      opened.refuse(first, ImErrorCode.internalError);
      await pumpUntil(() => opened.on('msg.sync').length == 2);
      final FakeRequest secondRepair = opened.on('msg.sync')[1];
      expect(secondRepair.body['conversationId'], 'c2');
      opened.reply(secondRepair, window('c2', 6, 7));
      await pumpUntil(() => opened.delivered.length == 2);
      await settle(20);
      await opened.client.flushCursors();

      expect(opened.client.cursors.conversationCursor, T,
          reason: 'one repair did not settle: the run does not move it');
      expect(store.writes.every((ImCursorSnapshot s) => s.conversationCursor == T), isTrue,
          reason: 'no write carried a newer conversationCursor');

      // The next run carries the old value, so the server lists c1 again even if it went quiet.
      await reconnect(opened, clock: clock);
      expect(clock.pending, 0, reason: 'the pending retry died with its socket');
      expect(opened.on('conn.sync').first.body['conversationCursor'], T);
      opened.replyResume(listing(
        <Map<String, dynamic>>[
          conversationView('c1', maxSeq: 12, updatedAt: T + 10),
          conversationView('c2', maxSeq: 7, updatedAt: T + 20),
        ],
        gapsFrom: <String, dynamic>{'c1': 11, 'c2': 6},
      ));
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      final FakeRequest repair = opened.on('msg.sync')[0];
      expect(repair.body['conversationId'], 'c1', reason: 'c2 is at its baseline: nothing owed');
      expect(repair.body['fromSeq'], 11);
      opened.reply(repair, window('c1', 11, 12));

      // Every repair of this run settled: now it moves, to the newest updatedAt across the run.
      await pumpUntil(() => opened.client.cursors.conversationCursor == T + 20);
      await opened.client.flushCursors();
      expect(store.persisted.conversationCursor, T + 20);
      expect(opened.tagged, <String>['c2:6', 'c2:7', 'c1:11', 'c1:12']);
    });

    test('K6 failedRepairRetriesOnSameConnection', () async {
      final FakeClock clock = FakeClock();
      final Opened opened = await openClient(
        manualGateway(),
        clock: clock,
        store: RecordingCursorStore(initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 3})),
      );
      opened.replyResume(listing(<Map<String, dynamic>>[]));
      final int sockets = opened.gateway.sockets.length;

      opened.push('c1', 4);
      await pumpUntil(() => opened.delivered.length == 1);

      // 8 reveals 5..7; that repair fails, and 8 is handed over above the hole.
      opened.push('c1', 8);
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      opened.refuse(opened.on('msg.sync')[0], ImErrorCode.internalError);
      await pumpUntil(() => opened.delivered.length == 2);
      expect(opened.seqs, <int>[4, 8]);
      await settle();
      final Duration delay = armedRetry(clock, second);

      // Nothing before its time…
      await clock.advance(delay - ms(1));
      await settle(20);
      expect(opened.on('msg.sync'), hasLength(1));

      // …and the fake clock advanced to the armed delay retries, on the same socket.
      await clock.advance(ms(1));
      await pumpUntil(() => opened.on('msg.sync').length == 2);
      final FakeRequest retry = opened.on('msg.sync')[1];
      expect(retry.body['fromSeq'], 5, reason: 'from mark + 1');
      expect(retry.body['toSeq'], 8, reason: 'to max(deliveredSeq, toSeq of the failed repair)');
      opened.reply(retry, window('c1', 5, 8));
      // 5, 6, 7 for the first time; 8 a second time — above the hole, at-least-once (§5.2(2)).
      await pumpUntil(() => opened.delivered.length == 6);
      expect(opened.seqs, <int>[4, 8, 5, 6, 7, 8]);

      for (final int seq in <int>[5, 6, 7]) {
        expect(count(opened.seqs, seq), 1, reason: 'hole seq $seq handed over exactly once');
      }
      expect(opened.gateway.sockets.length, sockets, reason: 'no reconnect');
      expect(clock.pending, 0, reason: 'settled: no further retry');

      // The hole is closed: a commit of 8 lands at once.
      await opened.client.commit('c1', 8);
      expect(opened.client.committedSeq('c1'), 8);
      await clock.advance(const Duration(minutes: 2));
      await settle(20);
      expect(opened.on('msg.sync'), hasLength(2));
    });

    test('K8 terminalRefusalSettlesLikeOversized', () async {
      // One scenario, five refusals: a terminal code settles exactly like an oversized range; the
      // held codes (§7.3: 1101 without a token refresh, 1201, 2101, 2102) neither settle nor are
      // retried here.
      final List<(int, bool)> cases = <(int, bool)>[
        (ImErrorCode.notGroupMember, true),
        (ImErrorCode.tokenExpired, false),
        (ImErrorCode.appDisabled, false),
        (2101 /* AppSuspended */, false),
        (2102 /* AppDeleted */, false),
      ];

      for (final (int code, bool settles) in cases) {
        final FakeClock clock = FakeClock();
        final RecordingCursorStore store = RecordingCursorStore(
          initial:
              const ImCursorSnapshot(convSeqs: <String, int>{'c1': 10}, conversationCursor: T),
        );
        final Opened opened = await openClient(manualGateway(), store: store, clock: clock);
        opened.replyResume(listing(
          <Map<String, dynamic>>[conversationView('c1', maxSeq: 15, updatedAt: T + 5)],
          gapsFrom: <String, dynamic>{'c1': 11},
        ));
        await pumpUntil(() => opened.on('msg.sync').length == 1);
        opened.refuse(opened.on('msg.sync')[0], code);
        await settle(20);
        await opened.client.flushCursors();

        if (settles) {
          expect(opened.reloads, <String>['c1'], reason: '$code: conversationNeedsReload once');
          expect(opened.client.deliveredSeq('c1'), 15, reason: '$code: deliveredSeq at toSeq');
          expect(opened.client.committedSeq('c1'), 15, reason: '$code: committedSeq at toSeq');
          expect(store.persisted.convSeqs['c1'], 15);
          expect(opened.client.cursors.conversationCursor, T + 5,
              reason: '$code: conversationCursor advances as normal');
          expect(store.persisted.conversationCursor, T + 5);
        } else {
          expect(opened.reloads, isEmpty, reason: '$code: no conversationNeedsReload');
          expect(opened.client.deliveredSeq('c1'), 10, reason: '$code: deliveredSeq does not move');
          expect(opened.client.committedSeq('c1'), 10, reason: '$code: committedSeq does not move');
          expect(opened.client.cursors.conversationCursor, T,
              reason: '$code: conversationCursor does not move');
          expect(
            store.writes.every((ImCursorSnapshot s) =>
                s.convSeqs['c1'] == 10 && s.conversationCursor == T),
            isTrue,
            reason: '$code: nothing written',
          );
        }

        // Neither outcome is retried on this connection.
        expect(clock.pending, 0, reason: '$code: no retry armed');
        await clock.advance(const Duration(minutes: 2));
        await settle(20);
        expect(opened.on('msg.sync'), hasLength(1), reason: '$code: no same-connection retry');
        expect(opened.delivered, isEmpty);
        await opened.client.disconnect();
      }
    });

    test('K10 failedResumeRepairRetriesOnSameConnection', () async {
      final FakeClock clock = FakeClock();
      final RecordingCursorStore store = RecordingCursorStore(
        initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 10}, conversationCursor: T),
      );
      final Opened opened = await openClient(manualGateway(), store: store, clock: clock);
      final int sockets = opened.gateway.sockets.length;
      opened.replyResume(listing(
        <Map<String, dynamic>>[conversationView('c1', maxSeq: 15, updatedAt: T + 5)],
        gapsFrom: <String, dynamic>{'c1': 11},
      ));
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      opened.refuse(opened.on('msg.sync')[0], ImErrorCode.serviceUnavailable);
      await pumpUntil(() => clock.pending == 1);
      // The run just reset deliveredSeq to the baseline: the hole lies entirely above it.
      expect(opened.client.deliveredSeq('c1'), 10);

      await clock.advance(armedRetry(clock, second));
      await pumpUntil(() => opened.on('msg.sync').length == 2);
      final FakeRequest retry = opened.on('msg.sync')[1];
      expect(retry.body['fromSeq'], 11, reason: 'mark + 1');
      expect(retry.body['toSeq'], 15, reason: "the failed repair's toSeq, though deliveredSeq is only 10");
      opened.reply(retry, window('c1', 11, 15));
      await pumpUntil(() => opened.delivered.length == 5);
      expect(opened.seqs, <int>[11, 12, 13, 14, 15]);
      expect(opened.gateway.sockets.length, sockets, reason: 'no reconnect');
      await settle(20);
      await opened.client.flushCursors();

      // The retry succeeded, but the run that failed is over: conversationCursor stays for the
      // next run.
      expect(opened.client.cursors.conversationCursor, T);
      expect(store.writes.every((ImCursorSnapshot s) => s.conversationCursor == T), isTrue);

      await reconnect(opened, clock: clock);
      expect(opened.on('conn.sync').first.body['conversationCursor'], T);
      opened.replyResume(listing(
        <Map<String, dynamic>>[conversationView('c1', maxSeq: 15, updatedAt: T + 5)],
        gapsFrom: <String, dynamic>{'c1': 11},
      ));
      await pumpUntil(() => opened.client.cursors.conversationCursor == T + 5);
      expect(opened.on('msg.sync'), isEmpty, reason: 'nothing owed: the baseline is the mark');
      expect(opened.delivered, hasLength(5), reason: 'nothing handed over again');
    });
  });

  group('repair retry schedule (CONTRACT §5.10)', () {
    test('starts at 1 s, doubles, pins the base at 30 s, ±20 % around it', () {
      double half() => 0.5;
      expect(repairRetryDelay(1, half), second);
      expect(repairRetryDelay(2, half), const Duration(seconds: 2));
      expect(repairRetryDelay(5, half), const Duration(seconds: 16));
      expect(repairRetryDelay(6, half), repairRetryCeiling);
      expect(repairRetryDelay(1000000, half), repairRetryCeiling,
          reason: 'the exponent cannot run away');
      expect(repairRetryDelay(1, () => 0), ms(800));
      expect(repairRetryDelay(1, () => 1), ms(1200));
      expect(repairRetryDelay(9, () => 0), const Duration(seconds: 24));
      expect(repairRetryDelay(9, () => 1), const Duration(seconds: 36));
    });
  });

  /// Adversarial probes for C and D, alone and with A, B and E: for each, a timing that would lose
  /// a message for good, or hand the same message over twice in one process where the contract
  /// does not allow it (a seq *above* a hole may come twice — §5.2(2); the hole itself, never).
  ///
  /// C、D 及其与 A、B、E 组合的对抗探针。
  group('repair outcomes — adversarial probes', () {
    test(
        'C across pages: a failure on page 1 holds the cursor even when page 2 settles, and the '
        'next run lists it again', () async {
      final FakeClock clock = FakeClock();
      final Opened opened = await openClient(
        manualGateway(),
        clock: clock,
        store: RecordingCursorStore(
          initial: const ImCursorSnapshot(
              convSeqs: <String, int>{'c1': 10, 'c2': 5}, conversationCursor: T),
        ),
      );
      opened.replyResume(listing(
        <Map<String, dynamic>>[conversationView('c1', maxSeq: 12, updatedAt: T + 30)],
        gapsFrom: <String, dynamic>{'c1': 11},
        hasMore: true,
        nextCursor: 'p2',
      ));
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      opened.refuse(opened.on('msg.sync')[0], ImErrorCode.timeout);
      await pumpUntil(() => opened.on('conn.sync').length == 2);
      opened.replyResume(listing(
        <Map<String, dynamic>>[conversationView('c2', maxSeq: 7, updatedAt: T + 20)],
        gapsFrom: <String, dynamic>{'c2': 6},
      ));
      await pumpUntil(() => opened.on('msg.sync').length == 2);
      opened.reply(opened.on('msg.sync')[1], window('c2', 6, 7));
      await pumpUntil(() => opened.delivered.length == 2);
      await settle(20);
      expect(opened.client.cursors.conversationCursor, T, reason: 'page 1 did not settle');

      // c1 goes quiet. The next run still carries T, so the server lists c1 and it is repaired.
      await reconnect(opened, clock: clock);
      expect(opened.on('conn.sync').first.body['conversationCursor'], T);
      opened.replyResume(listing(
        <Map<String, dynamic>>[
          conversationView('c1', maxSeq: 12, updatedAt: T + 30),
          conversationView('c2', maxSeq: 7, updatedAt: T + 20),
        ],
        gapsFrom: <String, dynamic>{'c1': 11},
      ));
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      opened.reply(opened.on('msg.sync')[0], window('c1', 11, 12));
      await pumpUntil(() => opened.client.cursors.conversationCursor == T + 30);
      expect(opened.tagged, <String>['c2:6', 'c2:7', 'c1:11', 'c1:12']);
    });

    test('C + 1201: a held repair is taken over by the first run after re-enabling, nothing skipped',
        () async {
      final FakeClock clock = FakeClock();
      final Opened opened = await openClient(
        manualGateway(),
        clock: clock,
        store: RecordingCursorStore(
          initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 10}, conversationCursor: T),
        ),
      );
      opened.replyResume(listing(
        <Map<String, dynamic>>[conversationView('c1', maxSeq: 15, updatedAt: T + 5)],
        gapsFrom: <String, dynamic>{'c1': 11},
      ));
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      opened.refuse(opened.on('msg.sync')[0], ImErrorCode.appDisabled);
      await settle();

      // A live message lands while the app is disabled for repairs: handed over, but the mark stays
      // at 10 — the commit of 16 is held, and the next run starts from 11. (Its own live gap repair
      // is refused the same way.)
      opened.push('c1', 16);
      await pumpUntil(() => opened.on('msg.sync').length == 2);
      opened.refuse(opened.on('msg.sync')[1], ImErrorCode.appDisabled);
      await pumpUntil(() => opened.delivered.length == 1);
      await opened.client.commit('c1', 16);
      expect(opened.client.committedSeq('c1'), 10);
      expect(clock.pending, 0, reason: 'held: not retried on this connection');

      await reconnect(opened, clock: clock);
      expect(opened.on('conn.sync').first.body['convSeqs'], <String, dynamic>{'c1': 10});
      opened.replyResume(listing(
        <Map<String, dynamic>>[conversationView('c1', maxSeq: 16, updatedAt: T + 6)],
        gapsFrom: <String, dynamic>{'c1': 11},
      ));
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      final FakeRequest repair = opened.on('msg.sync')[0];
      expect(repair.body['fromSeq'], 11);
      opened.reply(repair, window('c1', 11, 16));
      await pumpUntil(() => opened.client.committedSeq('c1') == 16);
      expect(opened.reloads, isEmpty);
      for (int seq = 11; seq <= 15; seq++) {
        expect(count(opened.seqs, seq), 1, reason: 'seq $seq exactly once');
      }
    });

    test('D: a retry armed on a socket that dies never fires on the next one — the hole is handed '
        'over once', () async {
      final FakeClock clock = FakeClock();
      final Opened opened = await openClient(
        manualGateway(),
        clock: clock,
        store: RecordingCursorStore(initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 3})),
      );
      opened.replyResume(listing(<Map<String, dynamic>>[]));
      opened.push('c1', 8);
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      opened.refuse(opened.on('msg.sync')[0], ImErrorCode.internalError);
      await pumpUntil(() => clock.pending == 1);

      await reconnect(opened, clock: clock);
      expect(clock.pending, 0);
      opened.replyResume(listing(
        <Map<String, dynamic>>[conversationView('c1', maxSeq: 8, updatedAt: T)],
        gapsFrom: <String, dynamic>{'c1': 4},
      ));
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      opened.reply(opened.on('msg.sync')[0], window('c1', 4, 8));
      await pumpUntil(() => opened.delivered.length == 6);

      await clock.advance(const Duration(minutes: 2));
      await settle(20);
      expect(opened.on('msg.sync'), hasLength(1), reason: 'no stale retry on the new socket');
      for (final int seq in <int>[4, 5, 6, 7]) {
        expect(count(opened.seqs, seq), 1, reason: 'hole seq $seq exactly once');
      }
    });

    test('D: a retry whose own request dies with the socket is not re-armed on the next one',
        () async {
      final FakeClock clock = FakeClock();
      final Opened opened = await openClient(
        manualGateway(),
        clock: clock,
        store: RecordingCursorStore(initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 3})),
      );
      opened.replyResume(listing(<Map<String, dynamic>>[]));
      opened.push('c1', 8);
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      opened.refuse(opened.on('msg.sync')[0], ImErrorCode.internalError);
      await pumpUntil(() => clock.pending == 1);
      await clock.advance(armedRetry(clock, second));
      await pumpUntil(() => opened.on('msg.sync').length == 2);

      // The retry's request is in flight; the socket dies (pending requests fail with 1004 —
      // retryable).
      await reconnect(opened, clock: clock);
      await settle(20);
      expect(clock.pending, 0, reason: 'not re-armed for a socket that is gone');
      opened.replyResume(listing(<Map<String, dynamic>>[]));
    });

    test('D: two failed live repairs in one conversation fold into one retry; each hole seq once',
        () async {
      final FakeClock clock = FakeClock();
      final Opened opened = await openClient(
        manualGateway(),
        clock: clock,
        store: RecordingCursorStore(initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 4})),
      );
      opened.replyResume(listing(<Map<String, dynamic>>[]));

      opened.push('c1', 8);
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      opened.refuse(opened.on('msg.sync')[0], ImErrorCode.internalError);
      await pumpUntil(() => opened.delivered.length == 1);
      opened.push('c1', 12);
      await pumpUntil(() => opened.on('msg.sync').length == 2);
      expect(opened.on('msg.sync')[1].body['fromSeq'], 9);
      opened.refuse(opened.on('msg.sync')[1], ImErrorCode.rateLimited);
      await pumpUntil(() => opened.delivered.length == 2);
      await settle();
      final Duration delay = armedRetry(clock, second);

      // E: the application commits 12 while both holes are open — held.
      await opened.client.commit('c1', 12);
      expect(opened.client.committedSeq('c1'), 4);

      await clock.advance(delay);
      await pumpUntil(() => opened.on('msg.sync').length == 3);
      final FakeRequest retry = opened.on('msg.sync')[2];
      expect(retry.body['fromSeq'], 5);
      expect(retry.body['toSeq'], 12);
      opened.reply(retry, window('c1', 5, 12));
      await pumpUntil(() => opened.client.committedSeq('c1') == 12);
      expect(clock.pending, 0);
      for (final int seq in <int>[5, 6, 7, 9, 10, 11]) {
        expect(count(opened.seqs, seq), 1, reason: 'hole seq $seq exactly once');
      }
      expect(count(opened.seqs, 8) <= 2 && count(opened.seqs, 12) <= 2, isTrue);
    });

    test(
        'D backs off: a retry that fails again waits twice as long, and a later success lands the '
        'held commit (D + E)', () async {
      final FakeClock clock = FakeClock();
      final RecordingCursorStore store =
          RecordingCursorStore(initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 3}));
      final Opened opened = await openClient(manualGateway(), clock: clock, store: store);
      opened.replyResume(listing(<Map<String, dynamic>>[]));
      opened.push('c1', 6);
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      opened.refuse(opened.on('msg.sync')[0], ImErrorCode.internalError);
      await pumpUntil(() => opened.delivered.length == 1);
      await opened.client.commit('c1', 6);

      await clock.advance(armedRetry(clock, second));
      await pumpUntil(() => opened.on('msg.sync').length == 2);
      opened.refuse(opened.on('msg.sync')[1], ImErrorCode.timeout);
      await pumpUntil(() => clock.pending == 1);
      final Duration delay = armedRetry(clock, const Duration(seconds: 2));

      await clock.advance(delay - ms(1));
      await settle(20);
      expect(opened.on('msg.sync'), hasLength(2));
      await clock.advance(ms(1));
      await pumpUntil(() => opened.on('msg.sync').length == 3);
      opened.reply(opened.on('msg.sync')[2], window('c1', 4, 6));
      await pumpUntil(() => opened.client.committedSeq('c1') == 6);
      await opened.client.flushCursors();
      expect(store.persisted.convSeqs['c1'], 6);
    });

    test('D: a terminal refusal of the retry settles it like oversized and stops retrying',
        () async {
      final FakeClock clock = FakeClock();
      final Opened opened = await openClient(
        manualGateway(),
        clock: clock,
        store: RecordingCursorStore(initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 3})),
      );
      opened.replyResume(listing(<Map<String, dynamic>>[]));
      opened.push('c1', 8);
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      opened.refuse(opened.on('msg.sync')[0], ImErrorCode.internalError);
      await pumpUntil(() => clock.pending == 1);
      await clock.advance(armedRetry(clock, second));
      await pumpUntil(() => opened.on('msg.sync').length == 2);
      opened.refuse(opened.on('msg.sync')[1], ImErrorCode.notGroupMember);
      await pumpUntil(() => opened.reloads.length == 1);
      expect(opened.client.committedSeq('c1'), 8, reason: "both cursors at the retry's toSeq");
      expect(clock.pending, 0);
      await clock.advance(const Duration(minutes: 2));
      await settle(20);
      expect(opened.on('msg.sync'), hasLength(2));
    });

    test(
        'D + paging: a retry after a failure on page 2 of a repair continues from the mark, page 1 '
        'not handed over again', () async {
      final FakeClock clock = FakeClock();
      final Opened opened = await openClient(
        manualGateway(),
        clock: clock,
        store: RecordingCursorStore(initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 10})),
      );
      opened.replyResume(listing(
        <Map<String, dynamic>>[conversationView('c1', maxSeq: 30, updatedAt: T)],
        gapsFrom: <String, dynamic>{'c1': 11},
      ));
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      opened.reply(opened.on('msg.sync')[0], window('c1', 11, 15, hasMore: true, maxSeq: 30));
      await pumpUntil(() => opened.on('msg.sync').length == 2);
      opened.refuse(opened.on('msg.sync')[1], ImErrorCode.internalError);
      await pumpUntil(() => clock.pending == 1);

      await clock.advance(armedRetry(clock, second));
      await pumpUntil(() => opened.on('msg.sync').length == 3);
      final FakeRequest retry = opened.on('msg.sync')[2];
      expect(retry.body['fromSeq'], 16);
      expect(retry.body['toSeq'], 30);
      opened.reply(retry, window('c1', 16, 30));
      await pumpUntil(() => opened.delivered.length == 20);
      expect(opened.seqs, <int>[for (int i = 0; i < 20; i++) 11 + i]);
    });

    test('D + B: a first-sight conversation whose later gap repair fails is retried from its '
        'adoption point', () async {
      final FakeClock clock = FakeClock();
      final Opened opened = await openClient(manualGateway(), clock: clock);
      opened.replyResume(listing(<Map<String, dynamic>>[]));
      opened.push('c9', 301);
      await pumpUntil(() => opened.delivered.length == 1);
      expect(opened.client.committedSeq('c9'), 300);
      opened.push('c9', 304);
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      opened.refuse(opened.on('msg.sync')[0], ImErrorCode.internalError);
      await pumpUntil(() => opened.delivered.length == 2);
      await settle();
      await clock.advance(armedRetry(clock, second));
      await pumpUntil(() => opened.on('msg.sync').length == 2);
      final FakeRequest retry = opened.on('msg.sync')[1];
      expect(retry.body['fromSeq'], 302);
      expect(retry.body['toSeq'], 304);
      opened.reply(retry, window('c9', 302, 304));
      await pumpUntil(() => opened.delivered.length == 5);
      expect(opened.seqs, <int>[301, 304, 302, 303, 304]);
    });

    test('D: disconnect(), logout() and dispose() leave no retry timer behind', () async {
      for (final String leave in <String>['disconnect', 'logout', 'dispose']) {
        final FakeClock clock = FakeClock();
        final Opened opened = await openClient(
          manualGateway(),
          clock: clock,
          store:
              RecordingCursorStore(initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 3})),
        );
        opened.replyResume(listing(<Map<String, dynamic>>[]));
        opened.push('c1', 8);
        await pumpUntil(() => opened.on('msg.sync').length == 1);
        opened.refuse(opened.on('msg.sync')[0], ImErrorCode.internalError);
        await pumpUntil(() => clock.pending == 1);
        switch (leave) {
          case 'disconnect':
            await opened.client.disconnect();
          case 'logout':
            await opened.client.logout();
          default:
            await opened.client.dispose();
        }
        await settle();
        expect(clock.pending, 0, reason: '$leave: timer cleared');
        final int requests = opened.gateway.requests.length;
        await clock.advance(const Duration(minutes: 2));
        await settle(20);
        expect(opened.gateway.requests, hasLength(requests), reason: '$leave: nothing fires later');
      }
    });

    test('D on real timers: the default clock retries after about a second', () async {
      final Opened opened = await openClient(
        manualGateway(),
        store: RecordingCursorStore(initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 3})),
      );
      opened.replyResume(listing(<Map<String, dynamic>>[]));
      opened.push('c1', 6);
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      final Stopwatch failedAt = Stopwatch()..start();
      opened.refuse(opened.on('msg.sync')[0], ImErrorCode.internalError);
      await pumpUntil(() => opened.on('msg.sync').length == 2);
      expect(failedAt.elapsedMilliseconds, greaterThanOrEqualTo(700),
          reason: 'waited ${failedAt.elapsedMilliseconds} ms');
      opened.reply(opened.on('msg.sync')[1], window('c1', 4, 6));
      await pumpUntil(() => opened.delivered.length == 4);
    });
  });

  /// P1–P10 (CONTRACT §10): the 2026-12-20 review's probes, kept as conformance cases every SDK
  /// carries under the same names. P9 and P10 come from the second review round (written into the
  /// contract with the TypeScript fix that follows `5b33aa1`).
  ///
  /// 契约 §10 的 P1–P10：监工探针固化成五份同名的正式用例。
  group('delivery rules (CONTRACT §10 P1–P10)', () {
    test('P1 commitBeforeConnectForUnrecordedConversationIsKept', () async {
      final RecordingCursorStore store = RecordingCursorStore();
      // The app re-derives its cursor from its own database before connecting; the SDK has no
      // record.
      final Opened opened = await openClient(
        manualGateway(),
        store: store,
        beforeConnect: (ImClient client) => unawaited(client.commit('c1', 50)),
      );
      expect(opened.on('conn.sync').first.body['convSeqs'], <String, dynamic>{'c1': 50},
          reason: 'the commit is the position');
      opened.replyResume(listing(
        <Map<String, dynamic>>[conversationView('c1', maxSeq: 80, updatedAt: T)],
        gapsFrom: <String, dynamic>{'c1': 51},
      ));

      await pumpUntil(() => opened.on('msg.sync').length == 1);
      final FakeRequest repair = opened.on('msg.sync')[0];
      expect(repair.body['fromSeq'], 51, reason: 'repaired from above the commit, not adopted at maxSeq');
      expect(repair.body['toSeq'], 80);
      opened.reply(repair, window('c1', 51, 80));
      await pumpUntil(() => opened.delivered.length == 30);
      expect(opened.seqs, <int>[for (int i = 0; i < 30; i++) 51 + i]);
      expect(opened.client.committedSeq('c1'), 50, reason: 'nothing adopted over it');
    });

    test('P2 ownSendHoleRetriedOnSameConnection', () async {
      final FakeClock clock = FakeClock();
      final FakeGateway gateway = manualGateway();
      ackSendsWith(gateway, 'c1', k + 3);
      final Opened opened = await openClient(
        gateway,
        clock: clock,
        store: RecordingCursorStore(initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': k})),
      );
      opened.replyResume(listing(<Map<String, dynamic>>[]));
      await settle();

      await clock.run(() =>
          opened.client.msg.send(ImSendMessageRequest.text('hi', conversationId: 'c1')));
      await opened.client.commit('c1', k + 3);
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      opened.refuse(opened.on('msg.sync')[0], ImErrorCode.serviceUnavailable);
      await pumpUntil(() => opened.client.deliveredSeq('c1') == k + 3);
      expect(opened.client.committedSeq('c1'), k, reason: 'the commit is held over the hole');
      opened.push('c1', k + 4);
      await pumpUntil(() => opened.delivered.length == 1);
      await settle();

      await clock.advance(armedRetry(clock, second));
      await pumpUntil(() => opened.on('msg.sync').length == 2);
      final FakeRequest retry = opened.on('msg.sync')[1];
      expect(retry.body['fromSeq'], k + 1);
      expect(retry.body['toSeq'], k + 4, reason: 'max(deliveredSeq, toSeq of the failed repair)');
      opened.reply(retry, window('c1', k + 1, k + 4));
      await pumpUntil(() => opened.client.committedSeq('c1') == k + 3);
      expect(count(opened.seqs, k + 1), 1);
      expect(count(opened.seqs, k + 2), 1);
      expect(opened.gateway.sockets, hasLength(1), reason: 'no reconnect');
      expect(clock.pending, 0);
    });

    test('P3 terminalRetryLandsHeldCommitAboveFailedToSeq', () async {
      final FakeClock clock = FakeClock();
      final Opened opened = await openClient(
        manualGateway(),
        clock: clock,
        store: RecordingCursorStore(initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 4})),
      );
      opened.replyResume(listing(<Map<String, dynamic>>[]));
      opened.push('c1', 8);
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      opened.refuse(opened.on('msg.sync')[0], ImErrorCode.timeout);
      await pumpUntil(() => opened.delivered.length == 1);
      opened.push('c1', 9);
      opened.push('c1', 10);
      await pumpUntil(() => opened.delivered.length == 3);
      await opened.client.commit('c1', 10);
      expect(opened.client.committedSeq('c1'), 4);

      await clock.advance(armedRetry(clock, second));
      await pumpUntil(() => opened.on('msg.sync').length == 2);
      final FakeRequest retry = opened.on('msg.sync')[1];
      expect(retry.body['toSeq'], 10, reason: 'the retry reaches deliveredSeq, above the failed toSeq of 7');
      opened.refuse(retry, ImErrorCode.notGroupMember);
      await pumpUntil(() => opened.reloads.length == 1);
      await settle(20);
      expect(opened.reloads, <String>['c1']);
      expect(opened.client.committedSeq('c1'), 10, reason: 'the held commit lands');
      expect(clock.pending, 0);
    });

    test('P4 reconnectDuringResumeRepair', () async {
      final FakeClock clock = FakeClock();
      final FakeGateway gateway = manualGateway();
      final Opened opened = await openClient(
        gateway,
        clock: clock,
        store: RecordingCursorStore(
          initial: const ImCursorSnapshot(
              convSeqs: <String, int>{'c1': 10, 'c2': 20}, conversationCursor: T),
        ),
      );
      final Map<String, dynamic> owed = listing(
        <Map<String, dynamic>>[
          conversationView('c1', maxSeq: 15, updatedAt: T + 1),
          conversationView('c2', maxSeq: 25, updatedAt: T + 2),
        ],
        gapsFrom: <String, dynamic>{'c1': 11, 'c2': 21},
      );
      opened.replyResume(owed);
      await pumpUntil(() => opened.on('msg.sync').length == 1);

      // c1's repair is in flight; the socket drops. Every repair on the new socket is answered.
      gateway.on('msg.sync', (FakeRequest r) {
        final String c = r.body['conversationId'] as String;
        return FakeData(window(c, r.body['fromSeq'] as int, r.body['toSeq'] as int,
            maxSeq: c == 'c1' ? 15 : 25));
      });
      await reconnect(opened, clock: clock);
      opened.replyResume(owed);
      await pumpUntil(() => opened.client.cursors.conversationCursor == T + 2);
      await settle(20);
      final List<int> c1 = <int>[
        for (final ImMessage m in opened.delivered)
          if (m.conversationId == 'c1') m.seq
      ];
      final List<int> c2 = <int>[
        for (final ImMessage m in opened.delivered)
          if (m.conversationId == 'c2') m.seq
      ];
      for (int seq = 11; seq <= 15; seq++) {
        expect(count(c1, seq), 1, reason: 'c1 $seq exactly once');
      }
      for (int seq = 21; seq <= 25; seq++) {
        expect(count(c2, seq), 1, reason: 'c2 $seq exactly once');
      }
      expect(clock.pending, 0);
    });

    test('P5 oversizedLiveJumpWhileRetryArmed', () async {
      final FakeClock clock = FakeClock();
      final Opened opened = await openClient(
        manualGateway(),
        clock: clock,
        store: RecordingCursorStore(initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 4})),
      );
      opened.replyResume(listing(<Map<String, dynamic>>[]));
      opened.push('c1', 8);
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      opened.refuse(opened.on('msg.sync')[0], ImErrorCode.internalError);
      await pumpUntil(() => opened.delivered.length == 1);
      await opened.client.commit('c1', 8);
      await settle();
      expect(clock.pending, 1);

      opened.push('c1', 700); // gap [9, 699] is over 500
      await pumpUntil(() => opened.delivered.length == 2);
      expect(opened.reloads, <String>['c1']);
      expect(opened.client.committedSeq('c1'), 699,
          reason: 'skipped to the far end; the held commit is covered');

      await clock.advance(const Duration(minutes: 2));
      await settle(20);
      expect(opened.on('msg.sync'), hasLength(1), reason: 'the retry found nothing owed');
      expect(clock.pending, 0);
    });

    test('P6 repairRefusedWithAppSuspendedIsHeld', () async {
      for (final int code in <int>[2101, 2102]) {
        final FakeClock clock = FakeClock();
        final Opened opened = await openClient(
          manualGateway(),
          clock: clock,
          store: RecordingCursorStore(
            initial:
                const ImCursorSnapshot(convSeqs: <String, int>{'c1': 10}, conversationCursor: T),
          ),
        );
        final Map<String, dynamic> owed = listing(
          <Map<String, dynamic>>[conversationView('c1', maxSeq: 15, updatedAt: T + 1)],
          gapsFrom: <String, dynamic>{'c1': 11},
        );
        opened.replyResume(owed);
        await pumpUntil(() => opened.on('msg.sync').length == 1);
        opened.refuse(opened.on('msg.sync')[0], code);
        await settle(20);
        await opened.client.flushCursors();
        expect(opened.reloads, isEmpty, reason: '$code: no reload');
        expect(opened.client.committedSeq('c1'), 10, reason: '$code: not stepped over');
        expect(opened.client.cursors.conversationCursor, T, reason: '$code: conversationCursor held');
        expect(clock.pending, 0, reason: '$code: not retried on this connection');

        // The application comes back: the next run repairs.
        await reconnect(opened, clock: clock);
        opened.replyResume(owed);
        await pumpUntil(() => opened.on('msg.sync').length == 1);
        final FakeRequest repair = opened.on('msg.sync')[0];
        expect(repair.body['fromSeq'], 11);
        opened.reply(repair, window('c1', 11, 15));
        await pumpUntil(() => opened.delivered.length == 5);
        await opened.client.disconnect();
      }
    });

    test('P7 allHiddenPageWithHasMoreContinues', () async {
      final FakeClock clock = FakeClock();
      final Opened opened = await openClient(
        manualGateway(),
        clock: clock,
        maxAutoRepairSeq: 1000,
        store: RecordingCursorStore(
          initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 10}, conversationCursor: T),
        ),
      );
      opened.replyResume(listing(
        <Map<String, dynamic>>[conversationView('c1', maxSeq: 700, updatedAt: T + 1)],
        gapsFrom: <String, dynamic>{'c1': 11},
      ));
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      final FakeRequest first = opened.on('msg.sync')[0];
      expect(first.body['limit'], 500);
      // 500 raw rows, 11..510, all hidden from this user; the server says hasMore.
      opened.reply(first,
          syncPage(conversationId: 'c1', seqs: const <int>[], hasMore: true, maxSeq: 700));

      await pumpUntil(() => opened.on('msg.sync').length == 2);
      final FakeRequest secondPage = opened.on('msg.sync')[1];
      expect(secondPage.body['fromSeq'], 511, reason: 'continues right after the hidden page');
      expect(secondPage.body['toSeq'], 700);
      opened.reply(secondPage, window('c1', 511, 700));
      await pumpUntil(() => opened.delivered.length == 190);
      await pumpUntil(() => opened.client.cursors.conversationCursor == T + 1);

      // The mark crossed the hidden stretch: a commit of 700 lands at once.
      await opened.client.commit('c1', 700);
      expect(opened.client.committedSeq('c1'), 700);
    });

    test('P8 failedAdoptionWriteIsRetried', () async {
      final FakeClock clock = FakeClock();
      bool failed = false;
      final RecordingCursorStore store = RecordingCursorStore(failSave: (ImCursorSnapshot s) {
        if (!failed && s.convSeqs.containsKey('c1')) {
          failed = true;
          return true;
        }
        return false;
      });
      final Opened opened =
          await openClient(manualGateway(), store: store, clock: clock, debounce: ms(20));
      opened.replyResume(listing(<Map<String, dynamic>>[]));
      opened.push('c1', 301);
      await pumpUntil(() => opened.delivered.length == 1);
      expect(
        opened.errors.any((ImException e) => e.message.contains('cursor store failed to save')),
        isTrue,
        reason: 'the failure is surfaced',
      );
      expect(store.writes.any((ImCursorSnapshot s) => s.convSeqs.containsKey('c1')), isFalse);

      // Nothing else writes (no commit, no reconnect) — the adoption entry still reaches the store.
      await settle();
      expect(clock.delays, <Duration>[ms(20)], reason: 'retried after the debounce interval');
      await clock.advance(ms(20));
      await pumpUntil(() => store.writes.any((ImCursorSnapshot s) => s.convSeqs['c1'] == 300));
      expect(clock.pending, 0, reason: 'a write that succeeds is not retried again');
    });

    test('P9 commitBeforeLoadDoesNotClobberStore', () async {
      // The store already holds another conversation's position. A commit before connect (the app
      // re-deriving c1 from its own database) must not write a snapshot holding only c1 over it.
      final RecordingCursorStore store = RecordingCursorStore(
        initial: const ImCursorSnapshot(convSeqs: <String, int>{'c2': 10}, conversationCursor: T),
      );
      final ImClient client = ImClient(optionsFor(FakeGateway().connect, cursorStore: store));
      addTearDown(client.dispose);
      await client.commit('c1', 50);
      await settle();
      expect(store.writes, isEmpty, reason: 'nothing is written before the store has been read');

      final FakeGateway gateway = manualGateway();
      final Opened opened = await openClient(
        gateway,
        store: store,
        beforeConnect: (ImClient c) => unawaited(c.commit('c1', 50)),
      );
      expect(opened.on('conn.sync').first.body['convSeqs'], <String, dynamic>{'c1': 50, 'c2': 10});
      expect(store.writes, isNotEmpty, reason: 'written once the load merged it');
      expect(store.writes.every((ImCursorSnapshot s) => s.convSeqs['c2'] == 10), isTrue,
          reason: 'c2 never disappeared from the store');
      expect(store.persisted.convSeqs, <String, int>{'c1': 50, 'c2': 10});
      expect(store.persisted.conversationCursor, T);
    });

    test('P10 disposedClientStopsWriteRetries', () async {
      // Instance A: c1 adopted at 300 (first sight of 301), 302 received and committed with a long
      // debounce, then the next save fails and A disconnects.
      final FakeClock clock = FakeClock();
      final RecordingCursorStore store = RecordingCursorStore();
      final Opened a = await openClient(
        manualGateway(),
        store: store,
        clock: clock,
        debounce: const Duration(seconds: 60),
      );
      a.replyResume(listing(<Map<String, dynamic>>[]));
      a.push('c1', 301);
      a.push('c1', 302);
      await pumpUntil(() => a.delivered.length == 2);
      expect(store.persisted.convSeqs, <String, int>{'c1': 300});
      await a.client.commit('c1', 302);

      int failures = 1;
      store.failSave = (ImCursorSnapshot _) => failures-- > 0;
      // Inside the clock's zone, so a write retry it armed would be one the clock can see.
      await clock.run(a.client.disconnect);
      await settle();
      expect(store.saveAttempts, greaterThanOrEqualTo(2), reason: 'the disconnect still tried once');
      expect(
        a.errors.any((ImException e) => e.message.contains('cursor store failed to save')),
        isTrue,
        reason: 'and its failure is reported as usual',
      );
      expect(clock.pending, 0, reason: 'no write retry left behind by a disconnected instance');

      // Instance B on the same store: first sight of c9, adopted at 99.
      final Opened b = await openClient(manualGateway(), store: store);
      b.replyResume(listing(<Map<String, dynamic>>[]));
      b.push('c9', 100);
      await pumpUntil(() => b.delivered.length == 1);
      expect(store.persisted.convSeqs['c9'], 99);
      final int writes = store.writes.length;

      // A's retry, had it been armed, would now write {c1: 302} over B's entry.
      await clock.advance(const Duration(minutes: 5));
      await settle(20);
      expect(store.writes, hasLength(writes), reason: 'A writes nothing after it was disconnected');
      expect(store.persisted.convSeqs['c9'], 99);
    });

    test('P9 (failed load) a commit while the store failed to load is not written over it', () async {
      // The store holds two conversations; reading it fails once (a transient read error). The
      // snapshot was never read, so memory knows only what this session touches. Writing that whole
      // would replace {c1: 5, c2: 10} with {c1: 6}; the next cold start would then take c2 as first
      // sight at a newer maxSeq and lose 11..15 for good (CONTRACT §5.2(4), as TypeScript's
      // `failed`).
      final RecordingCursorStore store = RecordingCursorStore(
        initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 5, 'c2': 10}),
        failLoad: true,
      );
      final Opened a = await openClient(manualGateway(), store: store);
      expect(a.client.cursorsFrozen, isTrue);
      expect(store.loads, 1, reason: 'the first connect tries once, not again when it opens');
      a.replyResume(listing(<Map<String, dynamic>>[]));
      a.push('c1', 6);
      await pumpUntil(() => a.delivered.length == 1);
      await a.client.commit('c1', 6);
      await settle();
      expect(a.client.committedSeq('c1'), 6, reason: 'the commit is kept in memory');
      await a.client.disconnect();
      await settle();
      expect(store.writes, isEmpty, reason: 'nothing written while the snapshot was never read');
      expect(store.persisted.convSeqs, <String, int>{'c1': 5, 'c2': 10});

      // Cold start, the store reads fine: c2 is known at 10 and 11..15 are repaired.
      store.failLoad = false;
      final Opened b = await openClient(manualGateway(), store: store);
      expect(b.on('conn.sync').first.body['convSeqs'], <String, dynamic>{'c1': 5, 'c2': 10});
      b.replyResume(listing(<Map<String, dynamic>>[
        conversationView('c2', maxSeq: 15, updatedAt: T),
      ]));
      await pumpUntil(() => b.on('msg.sync').isNotEmpty, because: 'c2 was adopted at maxSeq');
      final FakeRequest repair = b.on('msg.sync').first;
      expect(repair.body['conversationId'], 'c2');
      expect(repair.body['fromSeq'], 11);
      expect(repair.body['toSeq'], 15);
      b.reply(repair, window('c2', 11, 15));
      await pumpUntil(() => b.delivered.length == 5);
      expect(b.seqs, <int>[11, 12, 13, 14, 15]);
    });

    test('P9 (failed load) a reconnect does not load the store again, and writes nothing', () async {
      final RecordingCursorStore store = RecordingCursorStore(
        initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 5, 'c2': 10}),
        failLoad: true,
      );
      final Opened opened = await openClient(manualGateway(), store: store);
      expect(opened.client.cursorsFrozen, isTrue);
      opened.replyResume(listing(<Map<String, dynamic>>[]));
      opened.push('c1', 6);
      await pumpUntil(() => opened.delivered.length == 1);
      await opened.client.commit('c1', 6);
      await settle();

      // The store would read fine now; this instance still does not read it again (TypeScript's
      // `failed`): a reload keeping a mark started while frozen would skip a hole (PF below).
      store.failLoad = false;
      await reconnect(opened);
      expect(store.loads, 1, reason: 'no in-process reload');
      expect(opened.client.cursorsFrozen, isTrue);
      await opened.client.flushCursors();
      await opened.client.disconnect();
      await settle();
      expect(store.writes, isEmpty, reason: 'a frozen instance writes nothing, for its whole life');
      expect(store.persisted.convSeqs, <String, int>{'c1': 5, 'c2': 10});
    });

    for (final bool commitWhileFrozen in <bool>[true, false]) {
      test(
          'P9 (failed load) PF: a live seq above a hole while frozen never carries the store over '
          'it; the next cold start repairs it (commit ${commitWhileFrozen ? 'while frozen' : 'after the reconnect'})',
          () async {
        // The store holds c2 at 10; it fails to load once. 11 lands while we are away and is
        // missed; 12 arrives live. Frozen, 12 is handed over with no gap check and starts a mark at
        // 12 with nothing under it. Had the reconnect reloaded and kept that mark, the baseline
        // (and the commit of 12) would pass 11, and 11 would never be asked for again.
        final RecordingCursorStore store = RecordingCursorStore(
          initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 5, 'c2': 10}),
          failLoad: true,
        );
        final Opened a = await openClient(manualGateway(), store: store);
        a.replyResume(listing(<Map<String, dynamic>>[]));
        await settle();
        a.push('c2', 12);
        await pumpUntil(() => a.delivered.length == 1);
        if (commitWhileFrozen) await a.client.commit('c2', 12);

        store.failLoad = false;
        await reconnect(a);
        a.replyResume(listing(
          <Map<String, dynamic>>[conversationView('c2', maxSeq: 12, updatedAt: T + 1)],
          gapsFrom: <String, dynamic>{'c2': 11},
        ));
        await settle(30);
        for (final FakeRequest r in a.on('msg.sync')) {
          a.reply(r, window('c2', r.body['fromSeq'] as int, r.body['toSeq'] as int));
        }
        await settle(30);
        if (!commitWhileFrozen) await a.client.commit('c2', 12);
        await a.client.flushCursors();
        await settle();
        expect(store.writes, isEmpty, reason: 'the store is never written by the frozen instance');
        expect(store.persisted.convSeqs, <String, int>{'c1': 5, 'c2': 10});

        // Cold start on the untouched store: 11 and 12 are repaired from c2's stored 10.
        final Opened b = await openClient(manualGateway(), store: store);
        expect(b.on('conn.sync').first.body['convSeqs'], <String, dynamic>{'c1': 5, 'c2': 10});
        b.replyResume(listing(
          <Map<String, dynamic>>[conversationView('c2', maxSeq: 12, updatedAt: T + 1)],
          gapsFrom: <String, dynamic>{'c2': 11},
        ));
        await pumpUntil(() => b.on('msg.sync').isNotEmpty, because: 'c2 was not repaired');
        final FakeRequest repair = b.on('msg.sync').first;
        expect(repair.body['fromSeq'], 11);
        expect(repair.body['toSeq'], 12);
        b.reply(repair, window('c2', 11, 12));
        await pumpUntil(() => b.delivered.length == 2);
        expect(b.seqs, <int>[11, 12]);
      });
    }
  });

  group('repair retry ceiling (CONTRACT §5.10)', () {
    test('reports once through errors when the backoff reaches 30 s, and keeps retrying', () async {
      final FakeClock clock = FakeClock();
      final Opened opened = await openClient(
        manualGateway(),
        clock: clock,
        store: RecordingCursorStore(initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 3})),
      );
      opened.replyResume(listing(<Map<String, dynamic>>[]));
      opened.push('c1', 6);
      await pumpUntil(() => opened.on('msg.sync').length == 1);
      opened.refuse(opened.on('msg.sync')[0], ImErrorCode.internalError);

      List<ImException> ceilingReports() => <ImException>[
            for (final ImException e in opened.errors)
              if (e.message.contains('still failing')) e
          ];
      // Retries 1..5 fail (bases 1, 2, 4, 8, 16 s); arming the 6th reaches the 30 s base.
      for (int attempt = 1; attempt <= 5; attempt++) {
        await pumpUntil(() => clock.pending == 1);
        expect(ceilingReports(), isEmpty, reason: 'nothing reported before the ceiling ($attempt)');
        await clock.advance(armedRetry(clock, Duration(seconds: pow(2, attempt - 1).toInt())));
        await pumpUntil(() => opened.on('msg.sync').length == attempt + 1);
        opened.refuse(opened.on('msg.sync')[attempt], ImErrorCode.rateLimited);
      }
      await pumpUntil(() => clock.pending == 1);
      armedRetry(clock, repairRetryCeiling);
      expect(ceilingReports(), hasLength(1));
      expect(ceilingReports().single.code, ImErrorCode.rateLimited,
          reason: "carries the last failure's code");

      // Two more failures at the ceiling: no further report, and it keeps retrying.
      for (int attempt = 6; attempt <= 7; attempt++) {
        await clock.advance(clock.delays.single);
        await pumpUntil(() => opened.on('msg.sync').length == attempt + 1);
        opened.refuse(opened.on('msg.sync')[attempt], ImErrorCode.internalError);
        await pumpUntil(() => clock.pending == 1);
        armedRetry(clock, repairRetryCeiling);
      }
      expect(ceilingReports(), hasLength(1), reason: 'once per retry, not every 30 s');
    });
  });
}

const int k = 20;
