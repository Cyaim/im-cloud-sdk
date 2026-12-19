import 'dart:async';

import 'package:cyaim_im/cyaim_im.dart';
import 'package:cyaim_im/src/cursors.dart';
import 'package:test/test.dart';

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
      expect(gateway.requestsTo('conn.sync')[1].body['convSeqs'], isEmpty,
          reason: 'never committed, never reported');
      await pumpUntil(() => delivered.length == 8, because: '6..8 were not repaired');

      FakeRequest repair = gateway.requestsTo('msg.sync').single;
      expect(repair.body['fromSeq'], 6, reason: 'reset to what this process received, not to 0');
      expect(repair.body['toSeq'], 8);

      // Not adopted: the application still owns every commit for this conversation.
      expect(client.committedSeq('c1'), 0);
      expect(store.writes.any((ImCursorSnapshot s) => s.convSeqs.containsKey('c1')), isFalse);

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

    test('resumes from below a hole, not from the highest seq delivered', () async {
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
      expect(client.deliveredSeq('c1'), 4);

      // The contiguous mark is 2 — taking the maximum would resume from 5 and lose 3 for good.
      await reconnect(gateway);
      await pumpUntil(() => delivered.length == 5, because: 'the hole was not repaired');

      final FakeRequest repair = gateway.requestsTo('msg.sync').single;
      expect(repair.body['fromSeq'], 3);
      expect(repair.body['toSeq'], 5);
      expect(delivered, <int>[1, 2, 3, 4, 5]);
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

    test('does not move the mark past a page that returned nothing but said hasMore', () async {
      // An all-hidden page falls back to `page.maxSeq` for its next cursor, and that is the
      // conversation's maximum, not how far the page scanned. Moving the mark to it would step
      // over seqs nobody has read; leaving it costs one more repair on the next reconnect.
      final FakeGateway gateway = FakeGateway();
      gateway.script('conn.sync', <FakeReply>[
        FakeData(resumePage()),
        FakeData(resumePage(conversations: <Map<String, dynamic>>[
          conversationView('c1', maxSeq: 10, updatedAt: 10),
        ])),
      ]);
      gateway.script('msg.sync', <FakeReply>[
        FakeData(syncPage(conversationId: 'c1', seqs: <int>[], hasMore: true, maxSeq: 10)),
        FakeData(
            syncPage(conversationId: 'c1', seqs: <int>[3, 4, 5, 6, 7, 8, 9, 10], hasMore: false)),
      ]);

      final ImClient client = await connectedClient(gateway);
      final List<int> delivered = <int>[];
      client.messages.listen((ImMessage m) => delivered.add(m.seq));

      gateway.socket.deliver(push('evt.message', message('c1', 1)));
      gateway.socket.deliver(push('evt.message', message('c1', 2)));
      await pumpUntil(() => delivered.length == 2);

      await reconnect(gateway);
      await pumpUntil(() => gateway.callsTo('msg.sync') == 1);
      expect(gateway.requestsTo('msg.sync')[0].body['fromSeq'], 3);
      await settle(20);

      await reconnect(gateway);
      await pumpUntil(() => gateway.callsTo('msg.sync') == 2,
          because: 'the stretch the empty page never read was not repaired again');
      expect(gateway.requestsTo('msg.sync')[1].body['fromSeq'], 3,
          reason: 'the mark stayed below what was never read');
      await pumpUntil(() => delivered.length == 10);
      expect(delivered, <int>[1, 2, 3, 4, 5, 6, 7, 8, 9, 10]);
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

      final FakeRequest repair = gateway.requestsTo('msg.sync').single;
      expect(repair.body['fromSeq'], 500);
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

      // Another reconnect finds nothing owed.
      await reconnect(gateway);
      await settle(20);
      expect(gateway.callsTo('msg.sync'), 2);
      expect(delivered, <int>[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]);
      await client.dispose();
    });

    test('a repair below our own send is delivered, not dropped as a duplicate of it', () async {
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
      expect(client.deliveredSeq('c1'), 12);

      gateway.socket.deliver(reply(
        pendingSyncs.single.id,
        'conn.sync',
        resumePage(conversations: <Map<String, dynamic>>[
          conversationView('c1', maxSeq: 12, updatedAt: 10),
        ]),
      ));
      await pumpUntil(() => gateway.callsTo('msg.sync') == 1, because: 'the resume did not repair');
      expect(gateway.requestsTo('msg.sync')[0].body['fromSeq'], 4);
      await pumpUntil(() => delivered.contains(11), because: '4..11 were dropped as duplicates');
      await settle(20);

      await reconnect(gateway);
      await settle(20);
      expect(gateway.callsTo('msg.sync'), 1, reason: 'nothing is owed after a complete repair');
      expect(delivered, <int>[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]);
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

    test('logout forgets the marks: the next session adopts as on first sight', () async {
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

      expect(gateway.callsTo('msg.sync'), 0);
      expect(client.committedSeq('c1'), 5, reason: 'first sight again: adopted');
      await client.dispose();
    });
  });

  group('a conversation adopted at zero whose first live seq was not 1', () {
    test('a live message during the conn.sync round trip does not turn the repair into duplicates',
        () async {
      // S2 review P3. The snapshot holds {c1: 0}; this process first receives 5, so there is no
      // received mark (only seq 1 could start one). The reconnect resets deliveredSeq to 0, and at
      // 0 the live path does no gap detection, so 13 arriving while conn.sync is pending pushes it
      // to 13. Judging the resume's repair of 1..12 by deliveredSeq would drop all of it and the
      // window's full answer would then move the mark to 12 — 1..4 and 6..12 lost for good.
      final RecordingCursorStore store = RecordingCursorStore(
        initial: const ImCursorSnapshot(convSeqs: <String, int>{'c1': 0}),
      );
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
          if (syncCalls > 2) conversationView('c1', maxSeq: 13, updatedAt: 11),
        ]));
      });
      gateway.on('msg.sync', serveRange);

      final ImClient client = await connectedClient(gateway, cursorStore: store);
      final List<int> delivered = <int>[];
      client.messages.listen((ImMessage m) => delivered.add(m.seq));

      gateway.socket.deliver(push('evt.message', message('c1', 5)));
      await pumpUntil(() => delivered.length == 1);

      await reconnect(gateway);
      gateway.socket.deliver(push('evt.message', message('c1', 13)));
      await pumpUntil(() => delivered.length == 2, because: 'the live 13 never arrived');
      expect(gateway.callsTo('msg.sync'), 0,
          reason: 'at deliveredSeq 0 there is no live gap check');

      gateway.socket.deliver(reply(
        pendingSyncs.single.id,
        'conn.sync',
        resumePage(conversations: <Map<String, dynamic>>[
          conversationView('c1', maxSeq: 12, updatedAt: 10),
        ]),
      ));
      await pumpUntil(() => gateway.callsTo('msg.sync') == 1, because: 'the resume did not repair');
      expect(gateway.requestsTo('msg.sync')[0].body['fromSeq'], 1);
      expect(gateway.requestsTo('msg.sync')[0].body['toSeq'], 12);
      await pumpUntil(() => delivered.length == 14,
          because: 'the repair was dropped as duplicates');
      expect(delivered, <int>[5, 13, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]);
      await settle(20);

      // 13 arrived above the mark (12), so the next reconnect owes it once more — bounded
      // at-least-once — and nothing below it.
      await reconnect(gateway);
      await pumpUntil(() => gateway.callsTo('msg.sync') == 2);
      expect(gateway.requestsTo('msg.sync')[1].body['fromSeq'], 13);
      expect(gateway.requestsTo('msg.sync')[1].body['toSeq'], 13);
      await pumpUntil(() => delivered.length == 15);
      await settle(20);

      // After that, nothing is owed at all.
      await reconnect(gateway);
      await settle(20);
      expect(gateway.callsTo('msg.sync'), 2);
      expect(delivered, <int>[5, 13, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13]);
      expect(client.committedSeq('c1'), 0);
      await client.dispose();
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
      cursors.resetDeliveredToCommitted();

      expect(cursors.deliveredOf('c1'), 2);
      expect(cursors.receivedOf('c1'), 2);
      expect(cursors.baselineOf('c1'), 2);
      expect(cursors.knows('c1'), isTrue);
    });

    test('leaves a committed conversation resetting to committedSeq', () async {
      final (ImCursors cursors, _) =
          await loaded(const ImCursorSnapshot(convSeqs: <String, int>{'c1': 3}));

      cursors.markDelivered('c1', 4);
      cursors.markDelivered('c1', 5);
      expect(cursors.receivedOf('c1'), 5);
      cursors.resetDeliveredToCommitted();

      expect(cursors.deliveredOf('c1'), 3, reason: 'at-least-once redelivery past the commit');
      expect(cursors.baselineOf('c1'), 3);
      expect(cursors.repairFloorOf('c1'), 3);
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

    test('judges a repair of a never-committed conversation by the mark, not by delivered',
        () async {
      final (ImCursors cursors, _) = await loaded();

      cursors.markDelivered('c1', 3);
      cursors.markDelivered('c1', 12);
      expect(cursors.deliveredOf('c1'), 12);
      expect(cursors.repairFloorOf('c1'), 3);
    });

    test('with no mark, the repair floor of a never-committed conversation is 0', () async {
      final (ImCursors cursors, _) =
          await loaded(const ImCursorSnapshot(convSeqs: <String, int>{'c1': 0}));

      // A record of 0 only lets seq 1 start the mark, so 12 leaves no mark at all...
      cursors.markDelivered('c1', 12);
      expect(cursors.deliveredOf('c1'), 12);
      expect(cursors.receivedOf('c1'), 0);
      // ...and every repaired seq must then be handed over: `seq > delivered || seq > 0`.
      expect(cursors.repairFloorOf('c1'), 0);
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
