import 'dart:async';

import 'package:cyaim_im/cyaim_im.dart';
import 'package:test/test.dart';

import 'support.dart';

/// Helpers for the CONTRACT §10 K / P cases, ported from `SDK/typescript/test/doubles.ts`: the
/// test answers `conn.sync` and `msg.sync` by hand, request by request, the way the TypeScript
/// suite does with `socket.reply`.
///
/// 契约 §10 K / P 用例的辅助：测试逐条手动应答 conn.sync 与 msg.sync，与 TypeScript 那套的 socket.reply 一一对应。

const int T = 1767225600000;

/// A gateway that answers nothing on `conn.sync` and `msg.sync` by itself — the test does.
FakeGateway manualGateway() => FakeGateway()
  ..on('conn.sync', (FakeRequest _) => const FakeSilence())
  ..on('msg.sync', (FakeRequest _) => const FakeSilence());

/// A client the test drives, with everything it handed over recorded.
class Opened {
  Opened(this.client, this.gateway, this.store);

  final ImClient client;
  final FakeGateway gateway;
  final RecordingCursorStore store;

  final List<ImMessage> delivered = <ImMessage>[];
  final List<String> reloads = <String>[];
  final List<ImException> errors = <ImException>[];

  List<int> get seqs => <int>[for (final ImMessage m in delivered) m.seq];

  List<String> get tagged =>
      <String>[for (final ImMessage m in delivered) '${m.conversationId}:${m.seq}'];

  FakeSocket get socket => gateway.socket;

  List<FakeRequest> on(String target) => gateway.requestsOn(gateway.socket, target);

  /// Answers [request] (on the current socket) with [data].
  void reply(FakeRequest request, Map<String, dynamic> data) =>
      gateway.socket.deliver(replyFrame(request.id, request.target, data));

  /// Answers the latest `conn.sync` on the current socket with a page.
  void replyResume(Map<String, dynamic> page) => reply(on('conn.sync').last, page);

  /// Refuses [request] with a business [code].
  void refuse(FakeRequest request, int code) =>
      gateway.socket.deliver(failure(request.id, request.target, code));

  /// Pushes a live message.
  void push(String conversationId, int seq) =>
      gateway.socket.deliver(pushFrame(ImPushTarget.message, message(conversationId, seq)));
}

Map<String, dynamic> replyFrame(String id, String target, Map<String, dynamic> data) =>
    reply(id, target, data);

Map<String, dynamic> pushFrame(String target, Map<String, dynamic> data) => push(target, data);

/// Builds a client on [gateway], records what it hands over, connects, and returns once its first
/// `conn.sync` is on the wire. With a [clock], its timers are virtual. Disposed at teardown.
Future<Opened> openClient(
  FakeGateway gateway, {
  RecordingCursorStore? store,
  FakeClock? clock,
  int maxAutoRepairSeq = 500,
  Duration debounce = Duration.zero,
  void Function(ImClient client)? beforeConnect,
}) async {
  final RecordingCursorStore cursorStore = store ?? RecordingCursorStore();
  ImClient build() => ImClient(optionsFor(
        gateway.connect,
        cursorStore: cursorStore,
        maxAutoRepairSeq: maxAutoRepairSeq,
        cursorSaveDebounce: debounce,
        requestTimeout:
            clock == null ? const Duration(milliseconds: 200) : FakeClock.requestTimeout,
      ));
  final ImClient client = clock == null ? build() : clock.run(build);
  addTearDown(client.dispose);

  final Opened opened = Opened(client, gateway, cursorStore);
  client.messages.listen(opened.delivered.add);
  client.conversationNeedsReload.listen(opened.reloads.add);
  client.errors.listen(opened.errors.add);

  beforeConnect?.call(client);
  final int sockets = gateway.sockets.length;
  unawaited(clock == null ? client.connect() : clock.run(client.connect));
  await pumpUntil(() => gateway.sockets.length > sockets, because: 'no socket was created');
  gateway.openLatest();
  await pumpUntil(() => opened.on('conn.sync').isNotEmpty, because: 'no conn.sync');
  await settle();
  return opened;
}

/// Drops the socket and opens the next one, returning once its `conn.sync` is out. With a
/// [clock], the reconnect backoff (under 1 s for the first attempt) is advanced through.
Future<FakeSocket> reconnect(Opened opened, {FakeClock? clock}) async {
  final FakeGateway gateway = opened.gateway;
  final int sockets = gateway.sockets.length;
  await gateway.socket.die();
  await settle();
  if (clock != null) await clock.advance(const Duration(seconds: 1));
  await pumpUntil(() => gateway.sockets.length > sockets,
      timeout: const Duration(seconds: 6), because: 'no reconnect');
  gateway.openLatest();
  await pumpUntil(() => opened.on('conn.sync').isNotEmpty,
      timeout: const Duration(seconds: 6), because: 'the new socket sent no conn.sync');
  await settle();
  return gateway.socket;
}

/// A complete `msg.sync` answer: every seq in `[from, to]`.
Map<String, dynamic> window(String conversationId, int from, int to,
        {bool hasMore = false, int? maxSeq}) =>
    syncPage(
      conversationId: conversationId,
      seqs: <int>[for (int seq = from; seq <= to; seq++) seq],
      hasMore: hasMore,
      maxSeq: maxSeq ?? to,
    );

/// A `conn.sync` page listing [views] with [gapsFrom].
Map<String, dynamic> listing(
  List<Map<String, dynamic>> views, {
  Map<String, dynamic> gapsFrom = const <String, dynamic>{},
  bool hasMore = false,
  String? nextCursor,
}) =>
    resumePage(conversations: views, gapsFrom: gapsFrom, hasMore: hasMore, nextCursor: nextCursor);

/// How many times [seq] occurs in [seqs].
int count(List<int> seqs, int seq) => seqs.where((int s) => s == seq).length;

/// Answers `msg.send` with [seq] in [conversationId].
void ackSendsWith(FakeGateway gateway, String conversationId, int seq) => gateway.on(
      'msg.send',
      (FakeRequest request) => FakeData(<String, dynamic>{
        'messageId': '9',
        'seq': seq,
        'conversationId': conversationId,
        'clientMsgId': request.body['clientMsgId'] ?? 'mine',
        'createTime': 1,
      }),
    );
