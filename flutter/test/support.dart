import 'dart:async';
import 'dart:convert';

import 'package:cyaim_im/cyaim_im.dart';
import 'package:test/test.dart';

/// A socket the test drives: it records what was sent, replies on command, and dies on command.
///
/// A real socket cannot be made to fail on demand, and every behaviour worth testing here is
/// defined by what happens when one does.
class FakeSocket implements ImSocket {
  FakeSocket(this.url, {this.onSend});

  final Uri url;

  /// Called for every frame the client writes, before it is recorded. [FakeGateway] uses it to
  /// answer automatically; a test driving the socket by hand leaves it null.
  final void Function(FakeSocket socket, String payload)? onSend;

  final List<String> sent = <String>[];
  final StreamController<dynamic> _incoming = StreamController<dynamic>();
  final Completer<void> _ready = Completer<void>();

  @override
  int? closeCode;

  @override
  String? closeReason;

  /// Order matters in one of the conformance tests: `push.unregister` must be on the wire before
  /// the close, and after the close nothing may be written at all.
  bool get isClosed => _incoming.isClosed;

  @override
  Future<void> get ready => _ready.future;

  @override
  Stream<dynamic> get messages => _incoming.stream;

  @override
  void send(String payload) {
    sent.add(payload);
    onSend?.call(this, payload);
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    closeCode ??= code;
    closeReason ??= reason;
    if (!_incoming.isClosed) await _incoming.close();
  }

  void open() {
    if (!_ready.isCompleted) _ready.complete();
  }

  void refuse(Object error) {
    if (!_ready.isCompleted) _ready.completeError(error);
  }

  void deliver(Object payload) {
    if (!_incoming.isClosed) _incoming.add(jsonEncode(payload));
  }

  /// Simulates the peer closing, optionally with a kick reason.
  Future<void> die({int code = 1006, String? reason}) async {
    closeCode = code;
    closeReason = reason;
    if (!_incoming.isClosed) await _incoming.close();
  }

  /// The most recent request the client sent, decoded with [decodeWire].
  Map<String, dynamic>? get lastRequest =>
      sent.isEmpty ? null : decodeWire(sent.last) as Map<String, dynamic>;

  /// Every request sent on this socket, decoded with [decodeWire], in order.
  List<Map<String, dynamic>> get allRequests => <Map<String, dynamic>>[
        for (final String payload in sent) decodeWire(payload) as Map<String, dynamic>,
      ];
}

/// A JSON number written with a fraction or an exponent (`2.0`, `1e3`), kept apart from an integer.
///
/// **Why the fake decodes into this instead of a `double`.** In Dart `2 == 2.0` is true, so a body
/// decoded plainly lets `expect(body, {'role': 2})` pass a frame that says `"role":2.0` — and the
/// server's socket binder refuses exactly that: it reads an `int` or `long` property with
/// `JsonNode.GetValue<T>()`, which throws on a number with a fraction, and the caller gets status 1 /
/// code 1000 with nothing to say which field. Strings, bools and integers were already told apart by
/// `==`; this was the one JSON kind every body assertion in the suite was blind to.
///
/// 服务端套接字绑定器对 int/long 属性只收整数，`2.0` 会被拒成 1000；而 Dart 里 `2 == 2.0`，
/// 按普通方式解码的请求体让所有断言都看不出这一种 JSON 类型差别。
final class WireFloat {
  const WireFloat(this.value);

  final double value;

  @override
  bool operator ==(Object other) => other is WireFloat && other.value == value;

  @override
  int get hashCode => Object.hash(WireFloat, value);

  @override
  String toString() => '$value (a JSON float)';
}

/// Decodes a frame the client wrote, keeping every JSON kind distinguishable under `==`: a number
/// with a fraction or exponent becomes a [WireFloat], never a `double` that equals an `int`.
Object? decodeWire(String payload) => jsonDecode(
      payload,
      reviver: (Object? key, Object? value) => value is double ? WireFloat(value) : value,
    );

/// Hands out sockets in order and records how many were asked for.
class FakeTransport {
  final List<FakeSocket> created = <FakeSocket>[];

  ImSocket call(Uri url) {
    final FakeSocket socket = FakeSocket(url);
    created.add(socket);
    return socket;
  }

  FakeSocket get latest => created.last;
}

/// What a [FakeGateway] handler answers with.
sealed class FakeReply {
  const FakeReply();
}

/// A successful `ApiResult` carrying [data].
class FakeData extends FakeReply {
  const FakeData([this.data]);

  final Object? data;
}

/// A non-zero business code inside a routed frame.
class FakeFail extends FakeReply {
  const FakeFail(this.code, {this.message = 'refused', this.traceId});

  final int code;
  final String message;
  final String? traceId;
}

/// A transport-level outcome: `status` 1 (the endpoint threw) or 2 (no such target).
class FakeStatus extends FakeReply {
  const FakeStatus(this.status, {this.msg});

  final int status;
  final String? msg;
}

/// Never answer. The client's own timeout is what ends the call.
class FakeSilence extends FakeReply {
  const FakeSilence();
}

/// One request the client sent.
class FakeRequest {
  FakeRequest(this.id, this.target, this.body, [this.socket]);

  final String id;
  final String target;
  final Map<String, dynamic> body;

  /// The socket it was written on.
  final FakeSocket? socket;

  @override
  String toString() => '$target $body';
}

/// A scriptable gateway: it hands out sockets, records every request, and answers from per-target
/// handlers.
///
/// Written because the conformance suite in `sdk/CONTRACT.md` §10 is twenty-six behaviours, most
/// of which need three or four canned replies in a particular order. Driving each one by hand
/// would bury the behaviour under transport bookkeeping.
class FakeGateway {
  final List<FakeSocket> sockets = <FakeSocket>[];
  final List<FakeRequest> requests = <FakeRequest>[];

  final Map<String, FakeReply Function(FakeRequest request)> _handlers =
      <String, FakeReply Function(FakeRequest)>{};
  final Map<String, int> _calls = <String, int>{};

  FakeSocket get socket => sockets.last;

  /// How many times [target] has been called across every socket.
  int callsTo(String target) => _calls[target] ?? 0;

  List<FakeRequest> requestsTo(String target) =>
      requests.where((FakeRequest r) => r.target == target).toList(growable: false);

  /// Requests to [target] written on [socket] only.
  List<FakeRequest> requestsOn(FakeSocket socket, String target) => requests
      .where((FakeRequest r) => r.target == target && identical(r.socket, socket))
      .toList(growable: false);

  List<String> get targets => requests.map((FakeRequest r) => r.target).toList(growable: false);

  /// Registers a handler. Later registrations replace earlier ones.
  void on(String target, FakeReply Function(FakeRequest request) handler) =>
      _handlers[target] = handler;

  /// Answers [target] from [replies] in order, repeating the last one once exhausted.
  void script(String target, List<FakeReply> replies) {
    int index = 0;
    on(target, (FakeRequest _) {
      final FakeReply reply = replies[index < replies.length ? index : replies.length - 1];
      index++;
      return reply;
    });
  }

  /// The transport factory to hand to [ImOptions.socketFactory].
  ImSocket connect(Uri url) {
    final FakeSocket created = FakeSocket(url, onSend: _onSend);
    sockets.add(created);
    return created;
  }

  /// Opens the newest socket's handshake.
  void openLatest() => sockets.last.open();

  void _onSend(FakeSocket source, String payload) {
    // decodeWire, not jsonDecode: `body` is what every body assertion reads, and it must not let
    // `2.0` compare equal to `2`.
    final Map<String, dynamic> frame = decodeWire(payload) as Map<String, dynamic>;
    final FakeRequest request = FakeRequest(
      frame['id'] as String,
      frame['target'] as String,
      (frame['body'] as Map<String, dynamic>?) ?? <String, dynamic>{},
      source,
    );

    requests.add(request);
    _calls[request.target] = (_calls[request.target] ?? 0) + 1;

    final FakeReply reply = (_handlers[request.target] ?? _defaultFor(request.target))(request);
    if (reply is FakeSilence) return;

    // Answered on a later microtask, the way a real socket would: replying inside `send` would
    // hide any ordering bug that depends on the caller having finished registering first.
    scheduleMicrotask(() => source.deliver(_encode(request, reply)));
  }

  FakeReply Function(FakeRequest) _defaultFor(String target) => switch (target) {
        'conn.sync' => (FakeRequest _) => const FakeData(<String, dynamic>{
              'conversations': <dynamic>[],
              'gapsFrom': <String, dynamic>{},
              'hasMore': false,
            }),
        'conn.heartbeat' => (FakeRequest _) =>
            const FakeData(<String, dynamic>{'serverTime': 1, 'intervalSeconds': 30}),
        _ => (FakeRequest _) => const FakeData(),
      };

  static Map<String, dynamic> _encode(FakeRequest request, FakeReply reply) => switch (reply) {
        FakeData(:final Object? data) => <String, dynamic>{
            'id': request.id,
            'target': request.target,
            'status': 0,
            'body': <String, dynamic>{'code': 0, 'serverTime': 1, 'data': data},
          },
        FakeFail(:final int code, :final String message, :final String? traceId) =>
          <String, dynamic>{
            'id': request.id,
            'target': request.target,
            'status': 0,
            'body': <String, dynamic>{
              'code': code,
              'message': message,
              'traceId': traceId,
              'serverTime': 1,
            },
          },
        FakeStatus(:final int status, :final String? msg) => <String, dynamic>{
            'id': request.id,
            'target': request.target,
            'status': status,
            'msg': msg,
          },
        FakeSilence() => throw StateError('unreachable'),
      };
}

/// An [ImCursorStore] a test can inspect, corrupt, and count writes on.
class RecordingCursorStore implements ImCursorStore {
  RecordingCursorStore({
    ImCursorSnapshot? initial,
    this.failLoad = false,
    this.failSave,
  }) : _snapshot = initial ?? ImCursorSnapshot.empty;

  /// Makes [load] throw, which must freeze every cursor rather than look like a fresh install.
  /// Settable, so a store can fail once and then load (a transient read error).
  bool failLoad;

  /// When it answers true for a snapshot, that [save] throws and nothing is stored or recorded.
  bool Function(ImCursorSnapshot snapshot)? failSave;

  ImCursorSnapshot _snapshot;

  /// Every snapshot handed to [save] that was stored, in order. A failed save is not in here.
  final List<ImCursorSnapshot> writes = <ImCursorSnapshot>[];

  /// Every call to [save], failed or not.
  int saveAttempts = 0;

  int loads = 0;

  ImCursorSnapshot get persisted => _snapshot;

  @override
  Future<ImCursorSnapshot> load() async {
    loads++;
    if (failLoad) throw const FormatException('cursor store is corrupt');
    return _snapshot;
  }

  @override
  Future<void> save(ImCursorSnapshot snapshot) async {
    saveAttempts++;
    if (failSave?.call(snapshot) ?? false) throw StateError('disk full');
    writes.add(snapshot);
    _snapshot = snapshot;
  }
}

/// Virtual time for the client's own timers — the same-connection repair retry, the cursor-write
/// retry, the reconnect backoff — built on a [Zone], which is what `fake_async` is built on too.
///
/// A client constructed and connected inside [run] creates its timers here, and none fires until
/// [advance] moves the clock. The test body itself stays outside the zone, so [pumpUntil] and
/// [settle] keep running on real time. Zero-length timers and periodic ones (the heartbeat) go to
/// the real event loop: the first are how microtask-ish work is deferred, the second is never
/// what a test here is about.
///
/// 基于 Zone 的虚拟时间（fake_async 也是这么实现的）：在 [run] 里构造并连接的客户端，其定时器都挂在这里，
/// 只有 [advance] 才会触发；测试主体留在区外，pumpUntil/settle 仍走真实时间。零时长与周期定时器（心跳）交给真实事件循环。
class FakeClock {
  FakeClock() {
    zone = Zone.current.fork(
      specification: ZoneSpecification(
        createTimer: (Zone self, ZoneDelegate parent, Zone zone, Duration duration,
            void Function() callback) {
          if (duration <= Duration.zero) return parent.createTimer(zone, duration, callback);
          final _FakeTimer timer = _FakeTimer(this, _now + duration, duration, callback);
          _timers.add(timer);
          return timer;
        },
        createPeriodicTimer: (Zone self, ZoneDelegate parent, Zone zone, Duration period,
                void Function(Timer) callback) =>
            parent.createPeriodicTimer(zone, period, callback),
      ),
    );
  }

  late final Zone zone;
  Duration _now = Duration.zero;
  final List<_FakeTimer> _timers = <_FakeTimer>[];

  /// Runs [body] in the clock's zone: whatever timers it (and everything it schedules) creates are
  /// virtual.
  T run<T>(T Function() body) => zone.run(body);

  /// Clients on this clock are built with [requestTimeout] (see [optionsFor]): a request timeout
  /// is a virtual timer too, one per request in flight, and the cases here hold requests open by
  /// design. At an hour it never fires within any [advance] a test makes, and [pending] / [delays]
  /// leave out timers that long — they count the client's own short timers only.
  static const Duration requestTimeout = Duration(hours: 1);

  Iterable<_FakeTimer> get _counted =>
      _timers.where((_FakeTimer timer) => timer.length < requestTimeout);

  /// The client's own timers still waiting (repair retry, write retry, reconnect backoff) — a
  /// closed client must leave none behind.
  int get pending => _counted.length;

  /// Delays of those timers, from now.
  List<Duration> get delays =>
      <Duration>[for (final _FakeTimer timer in _counted) timer.at - _now];

  /// Moves the clock by [by] and fires, in time order, everything now due, letting the work each
  /// one starts run before the next fires.
  Future<void> advance(Duration by) async {
    final Duration target = _now + by;
    while (true) {
      _FakeTimer? due;
      for (final _FakeTimer timer in _timers) {
        if (timer.at <= target && (due == null || timer.at < due.at)) due = timer;
      }
      if (due == null) break;
      _timers.remove(due);
      _now = due.at;
      due.fire();
      await settle(4);
    }
    _now = target;
  }
}

class _FakeTimer implements Timer {
  _FakeTimer(this._clock, this.at, this.length, this._callback);

  final FakeClock _clock;
  final Duration at;
  final Duration length;
  final void Function() _callback;
  bool _fired = false;

  void fire() {
    _fired = true;
    _callback();
  }

  @override
  void cancel() => _clock._timers.remove(this);

  @override
  bool get isActive => !_fired && _clock._timers.contains(this);

  @override
  int get tick => _fired ? 1 : 0;
}

ImOptions optionsFor(
  ImSocketFactory socketFactory, {
  ImCursorStore? cursorStore,
  Future<String?> Function()? onTokenExpired,
  int maxAutoRepairSeq = 500,
  Duration cursorSaveDebounce = Duration.zero,
  ImLogger? logger,
  String userId = 'alice',
  Duration requestTimeout = const Duration(milliseconds: 200),
}) =>
    ImOptions(
      endpoint: 'wss://im.test',
      appId: 'demo',
      token: 'token-1',
      deviceId: 'device-1',
      userId: userId,
      cursorStore: cursorStore ?? RecordingCursorStore(),
      platform: ImPlatform.web,
      requestTimeout: requestTimeout,
      maxAutoRepairSeq: maxAutoRepairSeq,
      cursorSaveDebounce: cursorSaveDebounce,
      logger: logger ?? (String _) {},
      onTokenExpired: onTokenExpired,
      socketFactory: socketFactory,
    );

Future<void> pumpUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 3),
  String? because,
}) async {
  final DateTime deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition not met within $timeout${because == null ? '' : ': $because'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Lets every pending microtask and timer-zero callback run.
Future<void> settle([int turns = 8]) async {
  for (int i = 0; i < turns; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// Connects a client against [gateway] and waits until the first `conn.sync` has been answered.
///
/// With a [clock], the client is built and connected inside its zone, so its timers are virtual.
Future<ImClient> connectedClient(
  FakeGateway gateway, {
  ImCursorStore? cursorStore,
  int maxAutoRepairSeq = 500,
  Duration cursorSaveDebounce = Duration.zero,
  Future<String?> Function()? onTokenExpired,
  ImLogger? logger,
  String userId = 'alice',
  FakeClock? clock,
}) async {
  ImClient build() => ImClient(optionsFor(
        gateway.connect,
        cursorStore: cursorStore,
        maxAutoRepairSeq: maxAutoRepairSeq,
        cursorSaveDebounce: cursorSaveDebounce,
        onTokenExpired: onTokenExpired,
        logger: logger,
        userId: userId,
        requestTimeout: clock == null ? const Duration(milliseconds: 200) : FakeClock.requestTimeout,
      ));
  final ImClient client = clock == null ? build() : clock.run(build);

  unawaited(clock == null ? client.connect() : clock.run(client.connect));
  await pumpUntil(() => gateway.sockets.isNotEmpty, because: 'no socket was created');
  gateway.openLatest();
  await pumpUntil(
    () => client.state == ImConnectionState.open,
    because: 'the handshake never completed',
  );
  await pumpUntil(
    () => gateway.callsTo('conn.sync') > 0,
    because: 'the resume never issued conn.sync',
  );
  await settle();
  return client;
}

// ---------------------------------------------------------------------------- frame builders

Map<String, dynamic> reply(String id, String target, Map<String, dynamic> data) =>
    <String, dynamic>{
      'id': id,
      'target': target,
      'status': 0,
      'body': <String, dynamic>{'code': 0, 'serverTime': 1, 'data': data},
    };

/// A reply carrying a non-zero business [code] for request [id].
Map<String, dynamic> failure(String id, String target, int code) => <String, dynamic>{
      'id': id,
      'target': target,
      'status': 0,
      'body': <String, dynamic>{'code': code, 'message': 'refused', 'serverTime': 1},
    };

Map<String, dynamic> push(String target, Map<String, dynamic> data) => <String, dynamic>{
      'id': 'srv-1',
      'target': target,
      'status': 0,
      'body': <String, dynamic>{'code': 0, 'serverTime': 1, 'data': data},
    };

Map<String, dynamic> message(String conversationId, int seq) => <String, dynamic>{
      'appId': 'demo',
      'conversationId': conversationId,
      'conversationType': 1,
      'seq': seq,
      'messageId': 1000 + seq,
      'clientMsgId': 'c$seq',
      'senderId': 'alice',
      'senderPlatform': 5,
      'contentType': 1,
      'content': <String, dynamic>{'text': 'm$seq'},
      'sendTime': 1,
      'createTime': 1,
    };

Map<String, dynamic> conversationView(
  String conversationId, {
  required int maxSeq,
  int updatedAt = 1,
}) =>
    <String, dynamic>{
      'conversationId': conversationId,
      'type': 1,
      'maxSeq': maxSeq,
      'readSeq': 0,
      'unreadCount': 0,
      'updatedAt': updatedAt,
    };

Map<String, dynamic> resumePage({
  List<Map<String, dynamic>> conversations = const <Map<String, dynamic>>[],
  Map<String, dynamic> gapsFrom = const <String, dynamic>{},
  bool hasMore = false,
  String? nextCursor,
}) =>
    <String, dynamic>{
      'conversations': conversations,
      'gapsFrom': gapsFrom,
      'hasMore': hasMore,
      if (nextCursor != null) 'nextCursor': nextCursor,
      'serverTime': 1,
    };

Map<String, dynamic> syncPage({
  required String conversationId,
  required List<int> seqs,
  required bool hasMore,
  int? maxSeq,
}) =>
    <String, dynamic>{
      'conversationId': conversationId,
      'messages': <Map<String, dynamic>>[
        for (final int seq in seqs) message(conversationId, seq),
      ],
      'maxSeq': maxSeq ?? (seqs.isEmpty ? 0 : seqs.last),
      'minSeq': 1,
      'hasMore': hasMore,
    };
