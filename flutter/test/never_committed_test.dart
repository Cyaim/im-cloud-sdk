import 'dart:async';

import 'package:cyaim_im/cyaim_im.dart';
import 'package:cyaim_im/src/cursors.dart';
import 'package:test/test.dart';

import 'delivery_support.dart' as ds;

import 'support.dart';

/// CONTRACT §5.2 — a conversation the application has been shown but has never committed.
///
/// Found on a rolling gateway restart (round 96 D3): a client that never calls `commit` received
/// 150 of 151 messages — seq 76 was lost for good and 77–105 arrived twice. The reconnect reset
/// `deliveredSeq` back to a committed position that did not exist, `knows()` answered from the
/// committed table only, so the conversation was "first sight" again and adopted the server's
/// `maxSeq`, stepping over everything that landed while the socket was down. The server could not
/// have reported the gap either: `ConnController.Sync` emits `gapsFrom` only for a `convSeqs`
/// position above zero.
///
/// Ported from `SDK/typescript/test/never-committed.test.ts`.
///
/// 从不 commit 的会话：重连时被当成首见、按服务端 maxSeq 采纳，断线期间落库的消息被永久跳过。
void main() {
  group('a conversation that is never committed', () {
    test('gets exactly what landed while disconnected, once each, and nothing it already had',
        () async {
      final RecordingCursorStore store = RecordingCursorStore();
      final FakeGateway gateway = FakeGateway();
      gateway.script('conn.sync', <FakeReply>[
        FakeData(resumePage()),
        FakeData(resumePage(conversations: <Map<String, dynamic>>[
          conversationView('c1', maxSeq: 8, updatedAt: 10),
        ])),
        FakeData(resumePage(conversations: <Map<String, dynamic>>[
          conversationView('c1', maxSeq: 10, updatedAt: 11),
        ])),
        FakeData(resumePage(conversations: <Map<String, dynamic>>[
          conversationView('c1', maxSeq: 10, updatedAt: 11),
        ])),
      ]);
      gateway.on('msg.sync', serveRange);

      final ImClient client = await connectedClient(gateway, cursorStore: store);
      final List<int> delivered = <int>[];
      client.messages.listen((ImMessage m) => delivered.add(m.seq));

      for (int seq = 1; seq <= 5; seq++) {
        gateway.socket.deliver(push('evt.message', message('c1', seq)));
      }
      await pumpUntil(() => delivered.length == 5, because: 'the live messages never arrived');

      // First reconnect: 6..8 were stored server-side while the socket was down.
      await reconnect(gateway);
      // Live first sight of seq 1 is an adoption at 0 (CONTRACT §5.5): an entry, never anything
      // above it. (Until 2026-12-20: `isEmpty`, 'never committed, never reported'.)
      expect(gateway.requestsTo('conn.sync')[1].body['convSeqs'], <String, dynamic>{'c1': 0},
          reason: 'never committed, reported at the adoption point');
      await pumpUntil(() => delivered.length == 8, because: '6..8 were not repaired');

      FakeRequest repair = gateway.requestsTo('msg.sync').single;
      expect(repair.body['fromSeq'], 6, reason: 'reset to what this process received, not to 0');
      expect(repair.body['toSeq'], 8);

      // Not adopted past the live first sight: the application still owns every commit above 0.
      expect(client.committedSeq('c1'), 0);
      expect(store.writes.any((ImCursorSnapshot s) => (s.convSeqs['c1'] ?? 0) != 0), isFalse);

      // Second reconnect: 9..10 landed. Still no replay of 1..8, still no loss.
      await reconnect(gateway);
      await pumpUntil(() => delivered.length == 10, because: '9..10 were not repaired');
      repair = gateway.requestsTo('msg.sync')[1];
      expect(repair.body['fromSeq'], 9);
      expect(repair.body['toSeq'], 10);

      // Third reconnect with nothing new: no repair at all.
      await reconnect(gateway);
      await settle(20);
      expect(gateway.callsTo('msg.sync'), 2);

      expect(delivered, <int>[1, 2, 3, 4, 5, 6, 7, 8, 9, 10]);
      await client.dispose();
    });

    test('repairs the hole below our own send on the same connection, then resumes from above it',
        () async {
      // CONTRACT §5.5 (K11): an acknowledgement above a hole repairs the hole first, then
      // advances. Until 2026-12-20 this case was 'resumes from below a hole, not from the highest
      // seq delivered': the send advanced deliveredSeq to 4 at once, and the hole at 3 waited for
      // the reconnect, whose repair was [3, 5].
      final FakeGateway gateway = FakeGateway();
      gateway.script('conn.sync', <FakeReply>[
        FakeData(resumePage()),
        FakeData(resumePage(conversations: <Map<String, dynamic>>[
          conversationView('c1', maxSeq: 5, updatedAt: 10),
        ])),
      ]);
      // 3 was stored but its live push was lost; our own send got 4.
      gateway.on(
        'msg.send',
        (FakeRequest _) => const FakeData(<String, dynamic>{
          'messageId': '1004',
          'seq': 4,
          'conversationId': 'c1',
          'clientMsgId': 'mine',
          'createTime': 1,
        }),
      );
      gateway.on('msg.sync', serveRange);

      final ImClient client = await connectedClient(gateway);
      final List<int> delivered = <int>[];
      client.messages.listen((ImMessage m) => delivered.add(m.seq));

      gateway.socket.deliver(push('evt.message', message('c1', 1)));
      gateway.socket.deliver(push('evt.message', message('c1', 2)));
      await pumpUntil(() => delivered.length == 2);

      await client.sendRequest(ImSendMessageRequest.text('hi', conversationId: 'c1'));
      await pumpUntil(() => client.deliveredSeq('c1') == 4, because: 'the ack never advanced');
      final FakeRequest hole = gateway.requestsTo('msg.sync').single;
      expect(hole.body['fromSeq'], 3, reason: 'the hole below our own send, without reconnecting');
      expect(hole.body['toSeq'], 3);
      expect(delivered, <int>[1, 2, 3]);

      // Everything up to our own 4 is contiguous now: the reconnect owes only 5.
      await reconnect(gateway);
      await pumpUntil(() => delivered.length == 4, because: '5 was not repaired');

      final FakeRequest repair = gateway.requestsTo('msg.sync')[1];
      expect(repair.body['fromSeq'], 5);
      expect(repair.body['toSeq'], 5);
      expect(delivered, <int>[1, 2, 3, 5]);
      await client.dispose();
    });

    test('repairs a conversation adopted at zero, which the server also never reports a gap for',
        () async {
      // An empty conversation is adopted at 0, so the snapshot holds `{empty: 0}` — an entry, but
      // not a position the server will report a gap for.
      final FakeGateway gateway = FakeGateway();
      gateway.script('conn.sync', <FakeReply>[
        FakeData(resumePage(conversations: <Map<String, dynamic>>[
          conversationView('empty', maxSeq: 0, updatedAt: 10),
        ])),
        FakeData(resumePage(conversations: <Map<String, dynamic>>[
          conversationView('empty', maxSeq: 4, updatedAt: 11),
        ])),
      ]);
      gateway.on('msg.sync', serveRange);

      final ImClient client = await connectedClient(gateway);
      final List<int> delivered = <int>[];
      client.messages.listen((ImMessage m) => delivered.add(m.seq));

      gateway.socket.deliver(push('evt.message', message('empty', 1)));
      gateway.socket.deliver(push('evt.message', message('empty', 2)));
      await pumpUntil(() => delivered.length == 2);

      await reconnect(gateway);
      expect(gateway.requestsTo('conn.sync')[1].body['convSeqs'], <String, dynamic>{'empty': 0});
      await pumpUntil(() => delivered.length == 4, because: '3..4 were not repaired');

      final FakeRequest repair = gateway.requestsTo('msg.sync').single;
      expect(repair.body['fromSeq'], 3);
      expect(repair.body['toSeq'], 4);
      expect(delivered, <int>[1, 2, 3, 4]);
      await client.dispose();
    });

    test('moves the mark over a page that returned nothing but said hasMore by exactly what the '
        'page read', () async {
      // An all-hidden page with `hasMore` read `limit` raw rows from its cursor (CONTRACT §5.9):
      // every seq in [cursor, cursor + limit − 1] is hidden, so the mark crosses that span — and not
      // one seq further. Until 2026-12-20 this case was 'does not move the mark past a page that
      // returned nothing but said hasMore': the next cursor was `page.maxSeq + 1` (the
      // conversation's maximum, not how far the page read) and the mark stayed put, which skipped
      // the rest of the range for good.
      final FakeGateway gateway = FakeGateway();
      gateway.script('conn.sync', <FakeReply>[
        FakeData(resumePage()),
        FakeData(resumePage(conversations: <Map<String, dynamic>>[
          conversationView('c1', maxSeq: 600, updatedAt: 10),
        ])),
      ]);
      // Page 1 is all hidden with more behind it; page 2 never answers.
      gateway.script('msg.sync', <FakeReply>[
        FakeData(syncPage(conversationId: 'c1', seqs: <int>[], hasMore: true, maxSeq: 600)),
        const FakeSilence(),
      ]);

      final ImClient client = await connectedClient(gateway, maxAutoRepairSeq: 1000);
      client.errors.listen((ImException _) {});
      final List<int> delivered = <int>[];
      client.messages.listen((ImMessage m) => delivered.add(m.seq));

      gateway.socket.deliver(push('evt.message', message('c1', 1)));
      gateway.socket.deliver(push('evt.message', message('c1', 2)));
      await pumpUntil(() => delivered.length == 2);

      await reconnect(gateway);
      await pumpUntil(() => gateway.callsTo('msg.sync') == 2);
      expect(gateway.requestsTo('msg.sync')[0].body['fromSeq'], 3);
      expect(gateway.requestsTo('msg.sync')[0].body['limit'], 500);
      expect(gateway.requestsTo('msg.sync')[1].body['fromSeq'], 503,
          reason: 'the next page starts after what was read');

      // The socket dies with page 2 unanswered: the next run resumes from the mark, 502 — not 2,
      // not 600.
      await reconnect(gateway);
      expect(client.deliveredSeq('c1'), 502, reason: 'the mark crossed exactly the hidden span');
      await pumpUntil(() => gateway.callsTo('msg.sync') == 3);
      expect(gateway.requestsTo('msg.sync')[2].body['fromSeq'], 503);
      await client.dispose();
    });

    test('resumes from a declined position, not from before the declined range', () async {
      final FakeGateway gateway = FakeGateway();
      gateway.script('conn.sync', <FakeReply>[
        FakeData(resumePage()),
        FakeData(resumePage(
          conversations: <Map<String, dynamic>>[
            conversationView('c1', maxSeq: 502, updatedAt: 10),
          ],
          gapsFrom: <String, dynamic>{'c1': 500},
        )),
      ]);
      gateway.on('msg.sync', serveRange);

      final ImClient client = await connectedClient(gateway, maxAutoRepairSeq: 10);
      final List<int> delivered = <int>[];
      final List<String> reloads = <String>[];
      client.messages.listen((ImMessage m) => delivered.add(m.seq));
      client.conversationNeedsReload.listen(reloads.add);

      gateway.socket.deliver(push('evt.message', message('c1', 1)));
      await pumpUntil(() => delivered.length == 1);
      gateway.socket.deliver(push('evt.message', message('c1', 500)));
      await pumpUntil(() => delivered.length == 2);
      expect(reloads, <String>['c1']);
      expect(gateway.callsTo('msg.sync'), 0, reason: '498 messages is not a backfill');

      await reconnect(gateway);
      expect(gateway.requestsTo('conn.sync')[1].body['convSeqs'], <String, dynamic>{'c1': 499});
      await pumpUntil(() => gateway.callsTo('msg.sync') == 1);

      // The skip committed 499; 500 was handed over and is the mark. The baseline is
      // max(499, 500), so the self-computed range starts at 501 and beats the server's gapsFrom of
      // 500 (CONTRACT §5.6 step 4). Until 2026-12-20 this asserted fromSeq 500 — 500 handed over a
      // second time.
      final FakeRequest repair = gateway.requestsTo('msg.sync').single;
      expect(repair.body['fromSeq'], 501);
      expect(repair.body['toSeq'], 502);
      expect(client.committedSeq('c1'), 499);
      await client.dispose();
    });

    test('a live gap that fails while conn.sync is pending is repaired by the resume, in full',
        () async {
      // Received 1..3, reconnect; before conn.sync answers, 12 arrives live and the repair of
      // 4..11 fails. The resume's repair then returns 4..12, and every one of them must reach the
      // application — none may be judged a duplicate of a delivery that never happened, and the
      // mark may not be moved past seqs that were dropped (round 96 S1 review, TypeScript).
      final FakeGateway gateway = FakeGateway();
      final List<FakeRequest> pendingSyncs = <FakeRequest>[];
      int syncCalls = 0;
      gateway.on('conn.sync', (FakeRequest request) {
        syncCalls++;
        if (syncCalls == 2) {
          pendingSyncs.add(request);
          return const FakeSilence();
        }
        return FakeData(resumePage(conversations: <Map<String, dynamic>>[
          if (syncCalls > 2) conversationView('c1', maxSeq: 12, updatedAt: 11),
        ]));
      });
      gateway.on('msg.sync', (FakeRequest request) {
        if (request.body['fromSeq'] == 4 && request.body['toSeq'] == 11) {
          return const FakeFail(1000);
        }
        return serveRange(request);
      });

      final ImClient client = await connectedClient(gateway);
      final List<int> delivered = <int>[];
      client.messages.listen((ImMessage m) => delivered.add(m.seq));

      for (int seq = 1; seq <= 3; seq++) {
        gateway.socket.deliver(push('evt.message', message('c1', seq)));
      }
      await pumpUntil(() => delivered.length == 3);

      await reconnect(gateway);
      gateway.socket.deliver(push('evt.message', message('c1', 12)));
      await pumpUntil(() => gateway.callsTo('msg.sync') == 1, because: 'no live repair of 4..11');
      await settle();

      final FakeRequest pending = pendingSyncs.single;
      gateway.socket.deliver(reply(
        pending.id,
        'conn.sync',
        resumePage(conversations: <Map<String, dynamic>>[
          conversationView('c1', maxSeq: 12, updatedAt: 10),
        ]),
      ));
      await pumpUntil(() => gateway.callsTo('msg.sync') == 2, because: 'the resume did not repair');
      expect(gateway.requestsTo('msg.sync')[1].body['fromSeq'], 4);
      expect(gateway.requestsTo('msg.sync')[1].body['toSeq'], 12);
      await pumpUntil(() => delivered.contains(11), because: '4..11 were dropped');
      await settle(20);

      // Another reconnect finds nothing owed. 12 came twice: once live past the failed repair
      // (a failed repair no longer withholds the message that revealed it — the mark keeps the hole
      // owed, CONTRACT §5.2(2), §5.10), and again above the hole in the resume's window
      // (at-least-once). Until 2026-12-20: [1, …, 12], the live 12 withheld.
      await reconnect(gateway);
      await settle(20);
      expect(gateway.callsTo('msg.sync'), 2);
      expect(delivered, <int>[1, 2, 3, 12, 4, 5, 6, 7, 8, 9, 10, 11, 12]);
      await client.dispose();
    });

    test('the hole below our own send is repaired at once, not dropped as a duplicate of it',
        () async {
      // CONTRACT §5.5 (K11). Until 2026-12-20 the send advanced deliveredSeq to 12 at once and the
      // hole 4..11 was left to the resume, judged by the mark; now the acknowledgement repairs
      // 4..11 first, on this connection, and the resume owes nothing.
      // The Dart-reachable form of the case above: a failed live repair does not deliver the
      // message that triggered it here, but our own send's seq is marked delivered. Received
      // 1..3, reconnect; while conn.sync is pending we send and get 12 (4..11 landed while the
      // socket was down). Judging the resume's repair by deliveredSeq would drop 4..11 as
      // duplicates of 12, then the window's full answer would move the mark to 12 — lost for good.
      final FakeGateway gateway = FakeGateway();
      final List<FakeRequest> pendingSyncs = <FakeRequest>[];
      int syncCalls = 0;
      gateway.on('conn.sync', (FakeRequest request) {
        syncCalls++;
        if (syncCalls == 2) {
          pendingSyncs.add(request);
          return const FakeSilence();
        }
        return FakeData(resumePage(conversations: <Map<String, dynamic>>[
          if (syncCalls > 2) conversationView('c1', maxSeq: 12, updatedAt: 11),
        ]));
      });
      gateway.on(
        'msg.send',
        (FakeRequest _) => const FakeData(<String, dynamic>{
          'messageId': '1012',
          'seq': 12,
          'conversationId': 'c1',
          'clientMsgId': 'mine',
          'createTime': 1,
        }),
      );
      gateway.on('msg.sync', serveRange);

      final ImClient client = await connectedClient(gateway);
      final List<int> delivered = <int>[];
      client.messages.listen((ImMessage m) => delivered.add(m.seq));

      for (int seq = 1; seq <= 3; seq++) {
        gateway.socket.deliver(push('evt.message', message('c1', seq)));
      }
      await pumpUntil(() => delivered.length == 3);

      await reconnect(gateway);
      await client.sendRequest(ImSendMessageRequest.text('hi', conversationId: 'c1'));
      await pumpUntil(() => client.deliveredSeq('c1') == 12, because: 'the ack never advanced');
      expect(gateway.requestsTo('msg.sync')[0].body['fromSeq'], 4);
      expect(gateway.requestsTo('msg.sync')[0].body['toSeq'], 11);
      expect(delivered, <int>[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]);

      gateway.socket.deliver(reply(
        pendingSyncs.single.id,
        'conn.sync',
        resumePage(conversations: <Map<String, dynamic>>[
          conversationView('c1', maxSeq: 12, updatedAt: 10),
        ]),
      ));
      await settle(20);
      expect(gateway.callsTo('msg.sync'), 1, reason: 'the resume owes nothing above 12');

      await reconnect(gateway);
      await settle(20);
      expect(gateway.callsTo('msg.sync'), 1, reason: 'nothing is owed after a complete repair');
      expect(delivered, <int>[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]);
      await client.dispose();
    });

    test('a hole the server answers as empty is closed for good: no repair on later reconnects',
        () async {
      // Live 1, 2, 4; the repair of 3 comes back empty with no next page (3 is hidden from this
      // user). The window was answered in full, so the mark steps over 3 and later reconnects owe
      // nothing.
      final FakeGateway gateway = FakeGateway();
      gateway.script('conn.sync', <FakeReply>[
        FakeData(resumePage()),
        FakeData(resumePage(conversations: <Map<String, dynamic>>[
          conversationView('c1', maxSeq: 4, updatedAt: 10),
        ])),
      ]);
      gateway.on(
        'msg.sync',
        (FakeRequest _) =>
            FakeData(syncPage(conversationId: 'c1', seqs: <int>[], hasMore: false, maxSeq: 4)),
      );

      final ImClient client = await connectedClient(gateway);
      final List<int> delivered = <int>[];
      client.messages.listen((ImMessage m) => delivered.add(m.seq));

      gateway.socket.deliver(push('evt.message', message('c1', 1)));
      gateway.socket.deliver(push('evt.message', message('c1', 2)));
      gateway.socket.deliver(push('evt.message', message('c1', 4)));
      await pumpUntil(() => delivered.length == 3);
      expect(gateway.requestsTo('msg.sync').single.body['fromSeq'], 3);

      await reconnect(gateway);
      await settle(20);
      await reconnect(gateway);
      await settle(20);

      expect(gateway.callsTo('msg.sync'), 1);
      expect(client.deliveredSeq('c1'), 4);
      expect(delivered, <int>[1, 2, 4]);
      await client.dispose();
    });

    test('a frozen store accumulates the mark but neither adopts nor repairs by itself', () async {
      // §5.8: with a store that would not load the SDK moves nothing on its own, and the
      // self-computed range is the SDK moving something.
      final FakeGateway gateway = FakeGateway();
      gateway.script('conn.sync', <FakeReply>[
        FakeData(resumePage()),
        FakeData(resumePage(conversations: <Map<String, dynamic>>[
          conversationView('c1', maxSeq: 5, updatedAt: 10),
        ])),
      ]);
      gateway.on('msg.sync', serveRange);

      final ImClient client = await connectedClient(
        gateway,
        cursorStore: RecordingCursorStore(failLoad: true),
      );
      client.errors.listen((ImException _) {});
      final List<int> delivered = <int>[];
      client.messages.listen((ImMessage m) => delivered.add(m.seq));
      expect(client.cursorsFrozen, isTrue);

      gateway.socket.deliver(push('evt.message', message('c1', 1)));
      gateway.socket.deliver(push('evt.message', message('c1', 2)));
      await pumpUntil(() => delivered.length == 2);

      await reconnect(gateway);
      await settle(20);
      expect(gateway.callsTo('msg.sync'), 0);
      expect(client.committedSeq('c1'), 0);
      await client.dispose();
    });

    test('logout forgets the marks: the next session resumes from the stored position, not the mark',
        () async {
      // Live first sight of 1 is now an adoption at 0, written to the store (CONTRACT §5.5), so
      // the conversation has an entry and is not first sight in the next session. What logout must
      // still do is forget the marks: the next run resumes from committedSeq (0), as a cold start
      // would, and not from what the previous session was shown (2). Until 2026-12-20 this case
      // was 'the next session adopts as on first sight' (no msg.sync, committedSeq 5).
      final FakeGateway gateway = FakeGateway();
      gateway.script('conn.sync', <FakeReply>[
        FakeData(resumePage()),
        FakeData(resumePage(conversations: <Map<String, dynamic>>[
          conversationView('c1', maxSeq: 5, updatedAt: 10),
        ])),
      ]);
      gateway.on('msg.sync', serveRange);

      final ImClient client = await connectedClient(gateway);
      final List<int> delivered = <int>[];
      client.messages.listen((ImMessage m) => delivered.add(m.seq));

      gateway.socket.deliver(push('evt.message', message('c1', 1)));
      gateway.socket.deliver(push('evt.message', message('c1', 2)));
      await pumpUntil(() => delivered.length == 2);

      await client.logout();
      unawaited(client.connect());
      await pumpUntil(() => gateway.sockets.length >= 2, timeout: const Duration(seconds: 6));
      gateway.openLatest();
      await pumpUntil(() => gateway.callsTo('conn.sync') >= 2, timeout: const Duration(seconds: 6));
      await settle(20);

      final FakeRequest repair = gateway.requestsTo('msg.sync').single;
      expect(repair.body['fromSeq'], 1, reason: 'from the stored position, the mark forgotten');
      expect(repair.body['toSeq'], 5);
      expect(client.committedSeq('c1'), 0, reason: 'not adopted over the stored entry');
      await client.dispose();
    });
  });

  group('a conversation adopted at zero whose first live seq was not 1', () {
    test('a live message during the conn.sync round trip does not turn the repair into duplicates',
        () async {
      // S2 review P3. The snapshot holds {c1: 0}; this process first receives 5, so the mark stays
      // at its base of 0 (only seq 1 could move it). The conversation is known, so 5 reveals a gap
      // of 1..4 (CONTRACT §5.7) — and that live repair fails, so 5 is handed over with the mark
      // still 0. The reconnect resets deliveredSeq to 0; 13 arriving while conn.sync is pending
      // reveals 1..12, whose live repair fails too, and is handed over with deliveredSeq at 13.
      // Judging the resume's repair of 1..12 by deliveredSeq would drop all of it, and the window's
      // full answer would then move the mark to 12 — 1..4 and 6..12 lost for good.
      // Until 2026-12-20 the live path did no gap check at deliveredSeq 0 (so the two live repairs
      // below did not happen), and 13 came once more on the *next reconnect*; now the failed live
      // repair of 1..12 is retried on this connection and brings 13 once more there.
      final FakeClock clock = FakeClock();
      final ds.Opened opened = await ds.openClient(
        ds.manualGateway(),
        clock: clock,
        store: RecordingCursorStore(
          initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 0}),
        ),
      );
      opened.replyResume(ds.listing(<Map<String, dynamic>>[]));

      opened.push('c1', 5);
      await pumpUntil(() => opened.on('msg.sync').isNotEmpty);
      FakeRequest live = opened.on('msg.sync')[0];
      expect(live.body['fromSeq'], 1, reason: 'adopted at 0 and known: 5 owes 1..4');
      expect(live.body['toSeq'], 4);
      opened.refuse(live, ImErrorCode.internalError);
      await pumpUntil(() => opened.delivered.length == 1);

      await ds.reconnect(opened, clock: clock);
      expect(opened.client.deliveredSeq('c1'), 0);
      opened.push('c1', 13);
      await pumpUntil(() => opened.on('msg.sync').isNotEmpty);
      live = opened.on('msg.sync')[0];
      expect(live.body['fromSeq'], 1);
      expect(live.body['toSeq'], 12);
      opened.refuse(live, ImErrorCode.internalError);
      await pumpUntil(() => opened.delivered.length == 2);
      expect(opened.client.deliveredSeq('c1'), 13);

      opened.replyResume(ds.listing(<Map<String, dynamic>>[
        conversationView('c1', maxSeq: 12, updatedAt: 10),
      ]));
      await pumpUntil(() => opened.on('msg.sync').length == 2, because: 'the resume did not repair');
      final FakeRequest repair = opened.on('msg.sync')[1];
      expect(repair.body['fromSeq'], 1);
      expect(repair.body['toSeq'], 12);
      opened.reply(repair, ds.window('c1', 1, 12));
      await pumpUntil(() => opened.delivered.length == 14,
          because: 'the repair was dropped as duplicates');
      expect(opened.seqs, <int>[5, 13, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]);

      // 13 arrived above the mark (12): the same-connection retry of the failed live repair owes
      // it once more — bounded at-least-once — and nothing below it.
      await settle();
      await clock.advance(clock.delays.single);
      await pumpUntil(() => opened.on('msg.sync').length == 3);
      final FakeRequest retry = opened.on('msg.sync')[2];
      expect(retry.body['fromSeq'], 13);
      expect(retry.body['toSeq'], 13);
      opened.reply(retry, ds.window('c1', 13, 13));
      await pumpUntil(() => opened.delivered.length == 15);

      // After that, nothing is owed at all.
      await ds.reconnect(opened, clock: clock);
      opened.replyResume(ds.listing(<Map<String, dynamic>>[
        conversationView('c1', maxSeq: 13, updatedAt: 11),
      ]));
      await settle(20);
      expect(opened.on('msg.sync'), isEmpty);
      expect(opened.seqs, <int>[5, 13, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13]);
      expect(opened.client.committedSeq('c1'), 0);
    });
  });

  group('the received mark', () {
    Future<(ImCursors, RecordingCursorStore)> loaded([ImCursorSnapshot? initial]) async {
      final RecordingCursorStore store = RecordingCursorStore(initial: initial);
      final ImCursors cursors = ImCursors(
        store,
        scope: ImCursorScope.of(endpoint: 'wss://im.test', appId: 'demo', userId: 'alice'),
        debounce: Duration.zero,
        onWarning: (String _) {},
      );
      await cursors.load();
      return (cursors, store);
    }

    test('starts at the first seq received and only moves contiguously', () async {
      final (ImCursors cursors, RecordingCursorStore store) = await loaded();

      cursors.markDelivered('c1', 7);
      expect(cursors.receivedOf('c1'), 7);
      cursors.markDelivered('c1', 8);
      cursors.markDelivered('c1', 10);
      expect(cursors.receivedOf('c1'), 8, reason: 'a seq past a hole does not move it');
      expect(cursors.deliveredOf('c1'), 10);
      expect(cursors.knows('c1'), isTrue);

      // A range the server answered in full steps over seqs it did not return (hidden ones)...
      cursors.markRangeReceived('c1', 9, 10);
      expect(cursors.receivedOf('c1'), 10);
      // ...but a range above a real hole does not.
      cursors.markRangeReceived('c1', 12, 20);
      expect(cursors.receivedOf('c1'), 10);

      // Memory only: never written, never reported.
      await cursors.flush();
      expect(cursors.snapshot.convSeqs, isEmpty);
      expect(cursors.convSeqs, isEmpty);
      expect(store.writes, isEmpty);
    });

    test(
        'survives the reconnect reset, and becomes the delivered position for a never-committed '
        'conversation', () async {
      final (ImCursors cursors, _) = await loaded();

      cursors.markDelivered('c1', 1);
      cursors.markDelivered('c1', 2);
      cursors.markDelivered('c1', 4);
      cursors.resetDeliveredToBaseline();

      expect(cursors.deliveredOf('c1'), 2);
      expect(cursors.receivedOf('c1'), 2);
      expect(cursors.baselineOf('c1'), 2);
      expect(cursors.knows('c1'), isTrue);
    });

    test('resets a committed conversation to the mark as well, not back to committedSeq',
        () async {
      // CONTRACT §5.2(2), rule A: one baseline for every conversation. Until 2026-12-20 a committed
      // conversation reset to committedSeq (3 here) and handed 4 and 5 over again on every
      // reconnect.
      final (ImCursors cursors, _) =
          await loaded(const ImCursorSnapshot(convSeqs: <String, int>{'c1': 3}));

      cursors.markDelivered('c1', 4);
      cursors.markDelivered('c1', 5);
      cursors.markDelivered('c1', 7);
      expect(cursors.receivedOf('c1'), 5);
      cursors.resetDeliveredToBaseline();

      expect(cursors.deliveredOf('c1'), 5,
          reason: 'max(committedSeq, mark) — and never past the hole at 6');
      expect(cursors.baselineOf('c1'), 5);
      expect(cursors.markOf('c1'), 5);
      expect(cursors.committedOf('c1'), 3, reason: 'the reset commits nothing');
    });

    test('is moved by skipTo', () async {
      final (ImCursors cursors, _) = await loaded();

      cursors.markDelivered('c1', 1);
      await cursors.skipTo('c1', 100);
      expect(cursors.receivedOf('c1'), 100);
      cursors.markDelivered('c1', 101);
      expect(cursors.receivedOf('c1'), 101);
    });

    test('is moved by adopt, and an adoption at zero owes everything from 1', () async {
      final (ImCursors cursors, _) = await loaded();

      cursors.adopt('c1', 50);
      expect(cursors.receivedOf('c1'), 50);
      cursors.markDelivered('c1', 52);
      expect(cursors.receivedOf('c1'), 50);
      cursors.markDelivered('c1', 51);
      expect(cursors.receivedOf('c1'), 51);

      cursors.adopt('empty', 0);
      expect(cursors.knows('empty'), isTrue);
      cursors.markDelivered('empty', 2);
      expect(cursors.receivedOf('empty'), 0, reason: '1 is still owed');
      cursors.markDelivered('empty', 1);
      cursors.markDelivered('empty', 2);
      expect(cursors.receivedOf('empty'), 2);
      expect(cursors.baselineOf('empty'), 2);
    });

    test('a snapshot entry of zero is a record, not the absence of one', () async {
      final (ImCursors cursors, _) =
          await loaded(const ImCursorSnapshot(convSeqs: <String, int>{'empty': 0}));

      cursors.markDelivered('empty', 3);
      expect(cursors.receivedOf('empty'), 0, reason: '1 and 2 are still owed');
      expect(cursors.baselineOf('empty'), 0);
    });

    test('does not make a conversation known before anything is received', () async {
      final (ImCursors cursors, _) = await loaded();
      expect(cursors.knows('c1'), isFalse);
      expect(cursors.baselineOf('c1'), 0);
    });

    test('the mark a repair is judged by sits below a delivered seq past a hole', () async {
      // A repair hands over everything above the mark (CONTRACT §5.2(2)), for every conversation.
      // (Until 2026-12-20 this was `repairFloorOf`, a separate floor for never-committed
      // conversations only; the mark is now the one duplicate test.)
      final (ImCursors cursors, _) = await loaded();

      cursors.markDelivered('c1', 3);
      cursors.markDelivered('c1', 12);
      expect(cursors.deliveredOf('c1'), 12);
      expect(cursors.markOf('c1'), 3);
    });

    test('a record of 0 is a mark of 0, and no record is no mark at all', () async {
      final (ImCursors cursors, _) =
          await loaded(const ImCursorSnapshot(convSeqs: <String, int>{'c1': 0}));

      // A record of 0 only lets seq 1 move the mark, so 12 leaves it at 0...
      cursors.markDelivered('c1', 12);
      expect(cursors.deliveredOf('c1'), 12);
      expect(cursors.receivedOf('c1'), 0);
      // ...and every repaired seq above 0 is then handed over.
      expect(cursors.markOf('c1'), 0);
      // With no record at all the answer is "none", not 0 (§5.2(2)).
      expect(cursors.markOf('unknown'), isNull);
    });

    test('forgetReceived and clear drop the marks', () async {
      final (ImCursors cursors, _) = await loaded();

      cursors.markDelivered('c1', 1);
      cursors.forgetReceived();
      expect(cursors.knows('c1'), isFalse);
      expect(cursors.receivedOf('c1'), 0);

      cursors.markDelivered('c2', 1);
      await cursors.clear();
      expect(cursors.knows('c2'), isFalse);
    });
  });
}

/// Drops the socket and opens the next one, returning once its `conn.sync` is out.
Future<void> reconnect(FakeGateway gateway) async {
  final int sockets = gateway.sockets.length;
  final int syncs = gateway.callsTo('conn.sync');
  await gateway.socket.die();
  await pumpUntil(() => gateway.sockets.length > sockets, timeout: const Duration(seconds: 6));
  gateway.openLatest();
  await pumpUntil(() => gateway.callsTo('conn.sync') > syncs, timeout: const Duration(seconds: 6));
}

/// Answers `msg.sync` with every seq in the requested window, in one page.
FakeReply serveRange(FakeRequest request) {
  final int from = request.body['fromSeq'] as int;
  final int to = request.body['toSeq'] as int;
  return FakeData(syncPage(
    conversationId: request.body['conversationId'] as String,
    seqs: <int>[for (int seq = from; seq <= to; seq++) seq],
    hasMore: false,
    maxSeq: to,
  ));
}
