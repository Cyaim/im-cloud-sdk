import assert from 'node:assert/strict';
import { afterEach, beforeEach, describe, it } from 'node:test';

import type { ImCursorSnapshot } from '../src/cursors.js';
import { FakeSocket, message, until } from './fake-socket.js';
import { RecordingCursorStore, closeAll, openClient } from './doubles.js';

/**
 * CONTRACT §10 K1–K4, K7, K9, K11 — one baseline for every conversation (rule A), live first sight
 * adopted at `seq − 1` (rule B), commits that never cross a hole (rule E), and the §5.7 gap condition
 * "known", not "`deliveredSeq > 0`". Same names in all five SDKs; written here first.
 *
 * 契约 §10 的 K1–K4、K7、K9、K11：所有会话统一基线、实时首见按 seq−1 采纳、提交不越过洞、§5.7 的缺口条件按「已知」。
 */

const N = 40;
const K = 20;
const T = 1767225600000;

/** Drops the socket and opens the next one, returning it once its `conn.sync` is out. */
async function reconnect(): Promise<FakeSocket> {
  const count = FakeSocket.instances.length;
  FakeSocket.latest.die();
  await until(() => FakeSocket.instances.length > count);
  const next = FakeSocket.latest;
  next.open();
  await until(() => next.requestsTo('conn.sync').length > 0);
  return next;
}

function window(conversationId: string, from: number, to: number): Record<string, unknown>[] {
  const messages: Record<string, unknown>[] = [];
  for (let seq = from; seq <= to; seq++) messages.push(message(conversationId, seq));
  return messages;
}

/** K1's scenario, returned so K3 can cold-start on the same store afterwards. */
async function k1Scenario() {
  const store = new RecordingCursorStore();
  const opened = await openClient({ cursorStore: store }, {
    conversations: [{ conversationId: 'c1', maxSeq: N, updatedAt: T }],
    gapsFrom: {},
    hasMore: false,
  });
  const { client, delivered } = opened;
  await until(() => client.committedSeq('c1') === N);

  for (let seq = N + 1; seq <= N + 3; seq++) FakeSocket.latest.push('evt.message', message('c1', seq));
  await until(() => delivered.length === 3);

  const socket = await reconnect();
  assert.deepEqual(socket.requestsTo('conn.sync')[0]!.body.convSeqs, { c1: N }, 'convSeqs still reports committedSeq');
  socket.replyLatest('conn.sync', {
    conversations: [{ conversationId: 'c1', maxSeq: N + 5, updatedAt: T + 1 }],
    gapsFrom: { c1: N + 1 },
    hasMore: false,
  });
  await until(() => socket.requestsTo('msg.sync').length > 0);
  const repair = socket.requestsTo('msg.sync')[0]!;
  assert.equal(repair.body.fromSeq, N + 4, 'from the baseline max(committedSeq, mark) + 1, not from gapsFrom');
  assert.equal(repair.body.toSeq, N + 5);
  socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', N + 4, N + 5), maxSeq: N + 5, hasMore: false });
  await until(() => delivered.length === 5);

  return { store, ...opened };
}

describe('delivery rules (CONTRACT §10 K1–K4, K7, K9, K11)', () => {
  beforeEach(() => FakeSocket.reset());
  afterEach(closeAll);

  it('K1 reconnectDoesNotReplayWhatWasHandedOver', async () => {
    const { client, delivered } = await k1Scenario();

    await new Promise((resolve) => setTimeout(resolve, 40));
    assert.deepEqual(delivered.map((m) => m.seq), [N + 1, N + 2, N + 3, N + 4, N + 5]);
    assert.equal(client.committedSeq('c1'), N, 'never committed: the reconnect moved nothing durable');
  });

  it('K2 selfComputedFromSeqBeatsGapsFrom', async () => {
    const store = new RecordingCursorStore({ convSeqs: { c1: K }, conversationCursor: 0 });
    const { client, delivered } = await openClient({ cursorStore: store });

    for (let seq = K + 1; seq <= K + 3; seq++) FakeSocket.latest.push('evt.message', message('c1', seq));
    await until(() => delivered.length === 3);
    assert.equal(client.committedSeq('c1'), K);

    const socket = await reconnect();
    assert.deepEqual(socket.requestsTo('conn.sync')[0]!.body.convSeqs, { c1: K });
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: K + 5, updatedAt: T }],
      gapsFrom: { c1: K + 1 },
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length > 0);
    const repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, K + 4);
    assert.equal(repair.body.toSeq, K + 5);
    assert.equal(socket.requestsTo('msg.sync').length, 1, 'exactly one repair, not one per source');
  });

  it('K3 coldStartStillReplaysFromCommitted', async () => {
    const first = await k1Scenario();
    const saved: ImCursorSnapshot = first.store.last ?? { convSeqs: {}, conversationCursor: 0 };
    assert.equal(saved.convSeqs['c1'], N);
    first.client.disconnect();

    // A new instance on the same store: no mark, so the baseline is committedSeq.
    FakeSocket.reset();
    const { client, delivered } = await openClient({ cursorStore: new RecordingCursorStore(saved) }, null);
    const socket = FakeSocket.latest;
    await until(() => socket.requestsTo('conn.sync').length > 0);
    assert.deepEqual(socket.requestsTo('conn.sync')[0]!.body.convSeqs, { c1: N });
    assert.equal(client.deliveredSeq('c1'), N);

    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: N + 5, updatedAt: T + 1 }],
      gapsFrom: { c1: N + 1 },
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length > 0);
    const repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, N + 1);
    assert.equal(repair.body.toSeq, N + 5);
    socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', N + 1, N + 5), maxSeq: N + 5, hasMore: false });
    await until(() => delivered.length === 5);
    assert.deepEqual(delivered.map((m) => m.seq), [N + 1, N + 2, N + 3, N + 4, N + 5]);
  });

  it('K4 liveFirstSightAdoptsAtSeqMinusOneBeforeHandover', async () => {
    const store = new RecordingCursorStore();
    const { client, delivered } = await openClient({ cursorStore: store, cursorFlushIntervalMs: 60_000 });

    // What the store holds at the moment the listener runs — with a debounce long enough that only a
    // synchronous flush could have put it there.
    const storedAtHandover: (number | undefined)[] = [];
    client.onMessage(() => storedAtHandover.push(store.last?.convSeqs['c1']));

    FakeSocket.latest.push('evt.message', message('c1', 301));
    await until(() => delivered.length === 1);
    assert.deepEqual(storedAtHandover, [300], 'the entry is on disk before the listener is called');
    assert.equal(client.committedSeq('c1'), 300);
    assert.equal(FakeSocket.latest.requestsTo('msg.sync').length, 0, 'first sight is not a gap');
    const saved = store.last!;
    client.disconnect();

    // Cold start: the conversation is known at 300, so the run repairs from 301 instead of adopting.
    FakeSocket.reset();
    const restarted = await openClient({ cursorStore: new RecordingCursorStore(saved) }, null);
    const socket = FakeSocket.latest;
    await until(() => socket.requestsTo('conn.sync').length > 0);
    assert.deepEqual(socket.requestsTo('conn.sync')[0]!.body.convSeqs, { c1: 300 });
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 305, updatedAt: T }],
      gapsFrom: { c1: 301 },
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length > 0);
    const repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, 301);
    assert.equal(repair.body.toSeq, 305);
    socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 301, 305), maxSeq: 305, hasMore: false });
    await until(() => restarted.delivered.length === 5);
    assert.equal(restarted.client.committedSeq('c1'), 300, 'not adopted at maxSeq');
  });

  it('K7 commitNeverCrossesAHole', async () => {
    const store = new RecordingCursorStore({ convSeqs: { c1: 3 }, conversationCursor: 0 });
    const { client, delivered } = await openClient({ cursorStore: store });
    let socket = FakeSocket.latest;

    socket.push('evt.message', message('c1', 4));
    await until(() => delivered.length === 1);
    client.commit('c1', 4);
    await client.flushCursors();
    assert.equal(store.last?.convSeqs['c1'], 4);

    // 8 reveals 5..7; that repair fails, 8 is handed over anyway — a hole below a delivered seq.
    socket.push('evt.message', message('c1', 8));
    await until(() => socket.requestsTo('msg.sync').length > 0);
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, 1000);
    await until(() => delivered.length === 2);
    assert.equal(client.deliveredSeq('c1'), 8);

    // The application stores 8 and commits it. The stored value keeps what it held before that
    // commit — not clamped up to the mark, not past the hole.
    const writes = store.saves.length;
    client.commit('c1', 8);
    await client.flushCursors();
    assert.equal(client.committedSeq('c1'), 4);
    assert.equal(store.last?.convSeqs['c1'], 4);
    assert.ok(store.saves.slice(writes).every((s) => s.convSeqs['c1'] === 4), 'no write carries the commit over 5..7');

    // A crash here would cold-start from 4: the next conn.sync — the same thing a new process sends —
    // reports 4, not 8.
    socket = await reconnect();
    assert.deepEqual(socket.requestsTo('conn.sync')[0]!.body.convSeqs, { c1: 4 });
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 8, updatedAt: T }],
      gapsFrom: { c1: 5 },
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length > 0);
    const repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, 5);
    socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 5, 8), maxSeq: 8, hasMore: false });

    // The hole is repaired: the held commit lands, whole.
    await until(() => client.committedSeq('c1') === 8);
    await client.flushCursors();
    assert.equal(store.last?.convSeqs['c1'], 8);
    assert.deepEqual(delivered.map((m) => m.seq), [4, 8, 5, 6, 7, 8]);
  });

  it('K9 adoptedAtZeroFirstLiveSeqThreeRepairsFirst', async () => {
    const { client, delivered } = await openClient({}, {
      conversations: [{ conversationId: 'empty', maxSeq: 0, updatedAt: T }],
      gapsFrom: {},
      hasMore: false,
    });
    const socket = FakeSocket.latest;
    await until(() => client.cursorSnapshot().convSeqs['empty'] === 0);
    assert.equal(client.deliveredSeq('empty'), 0);

    socket.push('evt.message', message('empty', 3));
    await until(() => socket.requestsTo('msg.sync').length > 0);
    const repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, 1);
    assert.equal(repair.body.toSeq, 2);
    socket.reply(repair.id, 'msg.sync', { conversationId: 'empty', messages: window('empty', 1, 2), maxSeq: 3, hasMore: false });
    await until(() => delivered.length === 3);
    assert.deepEqual(delivered.map((m) => m.seq), [1, 2, 3]);
  });

  it('K11 ownSendAboveAHoleRepairsBeforeAdvancing', async () => {
    const store = new RecordingCursorStore({ convSeqs: { c1: K }, conversationCursor: 0 });
    const { client, delivered } = await openClient({ cursorStore: store });
    const socket = FakeSocket.latest;
    assert.equal(client.deliveredSeq('c1'), K);

    const pending = client.msg.send({ conversationId: 'c1', content: { text: 'hi' } });
    await until(() => socket.requestsTo('msg.send').length > 0);
    const request = socket.requestsTo('msg.send')[0]!;
    socket.reply(request.id, 'msg.send', {
      messageId: 9,
      seq: K + 3,
      conversationId: 'c1',
      clientMsgId: request.body.clientMsgId,
      createTime: 1,
    });
    await pending;

    // Without reconnecting, one msg.sync for the two seqs below our own.
    await until(() => socket.requestsTo('msg.sync').length > 0);
    const repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, K + 1);
    assert.equal(repair.body.toSeq, K + 2);
    assert.equal(client.deliveredSeq('c1'), K, 'not advanced before the hole is repaired');
    socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', K + 1, K + 2), maxSeq: K + 3, hasMore: false });
    await until(() => client.deliveredSeq('c1') === K + 3);
    assert.deepEqual(delivered.map((m) => m.seq), [K + 1, K + 2]);

    // The echo of our own send is a duplicate; the next live seq is contiguous — no further repair.
    socket.push('evt.message', message('c1', K + 3));
    socket.push('evt.message', message('c1', K + 4));
    await until(() => delivered.length === 3);
    await new Promise((resolve) => setTimeout(resolve, 40));
    assert.deepEqual(delivered.map((m) => m.seq), [K + 1, K + 2, K + 4]);
    assert.equal(socket.requestsTo('msg.sync').length, 1);
    assert.equal(client.committedSeq('c1'), K, 'sending commits nothing');
  });

  it('K11 (first sight) an own send in an unknown conversation is adopted at seq − 1 and flushed', async () => {
    const store = new RecordingCursorStore();
    const { client } = await openClient({ cursorStore: store, cursorFlushIntervalMs: 60_000 });
    const socket = FakeSocket.latest;

    const pending = client.msg.send({ conversationId: 'fresh', content: { text: 'hi' } });
    await until(() => socket.requestsTo('msg.send').length > 0);
    const request = socket.requestsTo('msg.send')[0]!;
    socket.reply(request.id, 'msg.send', { messageId: 9, seq: 7, conversationId: 'fresh', clientMsgId: request.body.clientMsgId, createTime: 1 });
    await pending;

    await until(() => client.deliveredSeq('fresh') === 7);
    assert.equal(store.last?.convSeqs['fresh'], 6, 'adoption at seq − 1, written at once despite the debounce');
    assert.equal(client.committedSeq('fresh'), 6);
    assert.equal(socket.requestsTo('msg.sync').length, 0, 'first sight is not a gap');
  });
});

/**
 * Adversarial probes: for each rule, a timing that would lose a message for good if the rule were
 * implemented carelessly. Each ends by asserting every seq reached the application and the stored
 * cursor never passed a seq that did not.
 *
 * 对抗性探针：每条规则找一个「消息永久收不到」的时序，断言最终每个 seq 都交到了应用、落盘游标没越过没交出的 seq。
 */
describe('delivery rules — adversarial probes', () => {
  beforeEach(() => FakeSocket.reset());
  afterEach(closeAll);

  it('A: a failed hole under a repaired one, on a committed conversation, is repaired from below both after a reconnect', async () => {
    // 1..2 handed; 5 reveals 3..4, repair fails; 9 reveals 6..8, repair succeeds — a window answered
    // in full that starts above the mark. Stepping the mark over it would put the baseline at 9 and
    // 3..4 would never be asked for again.
    const store = new RecordingCursorStore({ convSeqs: { c1: 0 }, conversationCursor: 0 });
    const { client, delivered } = await openClient({ cursorStore: store });
    let socket = FakeSocket.latest;

    socket.push('evt.message', message('c1', 1));
    socket.push('evt.message', message('c1', 2));
    await until(() => delivered.length === 2);
    client.commit('c1', 2);

    socket.push('evt.message', message('c1', 5));
    await until(() => socket.requestsTo('msg.sync').length === 1);
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, 1000);
    await until(() => delivered.length === 3);

    socket.push('evt.message', message('c1', 9));
    await until(() => socket.requestsTo('msg.sync').length === 2);
    const second = socket.requestsTo('msg.sync')[1]!;
    assert.equal(second.body.fromSeq, 6);
    socket.reply(second.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 6, 8), maxSeq: 9, hasMore: false });
    await until(() => delivered.length === 7);

    client.commit('c1', 9);
    assert.equal(client.committedSeq('c1'), 2, 'held below the hole at 3');

    socket = await reconnect();
    assert.equal(client.deliveredSeq('c1'), 2, 'the baseline is the mark, below the failed hole');
    assert.deepEqual(socket.requestsTo('conn.sync')[0]!.body.convSeqs, { c1: 2 });
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 9, updatedAt: T }],
      gapsFrom: { c1: 3 },
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length > 0);
    const repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, 3);
    socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 3, 9), maxSeq: 9, hasMore: false });
    await until(() => client.committedSeq('c1') === 9);

    const seen = new Set(delivered.map((m) => m.seq));
    for (let seq = 1; seq <= 9; seq++) assert.ok(seen.has(seq), `seq ${seq} never reached the application`);
  });

  it('A: a resume repair cut off between pages continues from the mark on the next reconnect', async () => {
    const store = new RecordingCursorStore({ convSeqs: { c1: 10 }, conversationCursor: 0 });
    const { client, delivered } = await openClient({ cursorStore: store }, null);
    let socket = FakeSocket.latest;
    await until(() => socket.requestsTo('conn.sync').length > 0);
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 30, updatedAt: T }],
      gapsFrom: { c1: 11 },
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length > 0);
    // First page: 11..15 and hasMore. Then the socket dies before the second page is answered.
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 11, 15), maxSeq: 30, hasMore: true });
    await until(() => socket.requestsTo('msg.sync').length === 2);
    assert.equal(client.deliveredSeq('c1'), 15);

    socket = await reconnect();
    assert.equal(client.deliveredSeq('c1'), 15);
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 30, updatedAt: T }],
      gapsFrom: { c1: 11 },
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length > 0);
    const repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, 16);
    socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 16, 30), maxSeq: 30, hasMore: false });
    await until(() => delivered.length === 20);
    assert.deepEqual(delivered.map((m) => m.seq), Array.from({ length: 20 }, (_, i) => 11 + i));
  });

  it('B: live first sight while a conn.sync run that lists the conversation is in flight loses nothing between', async () => {
    const store = new RecordingCursorStore();
    const { client, delivered } = await openClient({ cursorStore: store }, null);
    const socket = FakeSocket.latest;
    await until(() => socket.requestsTo('conn.sync').length > 0);

    // 301 arrives live before the run's answer, which lists the conversation at 305.
    socket.push('evt.message', message('c1', 301));
    await until(() => delivered.length === 1);
    assert.equal(store.last?.convSeqs['c1'], 300);

    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 305, updatedAt: T }],
      gapsFrom: {},
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length > 0);
    const repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, 302, 'known now: repaired from the baseline, not adopted at 305');
    socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 302, 305), maxSeq: 305, hasMore: false });
    await until(() => delivered.length === 5);
    assert.deepEqual(delivered.map((m) => m.seq), [301, 302, 303, 304, 305]);
    assert.equal(client.committedSeq('c1'), 300);
  });

  it('B: a live first-sight adoption whose write fails is surfaced, not silent', async () => {
    // The one remaining way B's entry can be missing at the next cold start. It cannot be made safe
    // inside the SDK (the store is the integrator's), so it must at least be loud — §5.8's rule.
    class FailingSaves extends RecordingCursorStore {
      override save(): void {
        throw new Error('disk full');
      }
    }
    const { delivered, errors } = await openClient({ cursorStore: new FailingSaves() });

    FakeSocket.latest.push('evt.message', message('c1', 301));
    await until(() => delivered.length === 1);
    assert.ok(errors.some((e) => /cursor store save failed/.test(e)), errors.join('\n'));
  });

  it('E + own send: a failed repair under an own-send ack holds every commit above it until a reconnect repairs it', async () => {
    const store = new RecordingCursorStore({ convSeqs: { c1: K }, conversationCursor: 0 });
    const { client, delivered } = await openClient({ cursorStore: store });
    let socket = FakeSocket.latest;

    const pending = client.msg.send({ conversationId: 'c1', content: { text: 'hi' } });
    await until(() => socket.requestsTo('msg.send').length > 0);
    const request = socket.requestsTo('msg.send')[0]!;
    // The application commits its own message the moment send returns — before the SDK has even
    // looked at the acknowledgement. That commit must not land above the hole either.
    socket.reply(request.id, 'msg.send', { messageId: 9, seq: K + 3, conversationId: 'c1', clientMsgId: request.body.clientMsgId, createTime: 1 });
    await pending;
    client.commit('c1', K + 3);
    assert.equal(client.committedSeq('c1'), K);

    await until(() => socket.requestsTo('msg.sync').length > 0);
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, 1000);
    await until(() => client.deliveredSeq('c1') === K + 3);

    socket.push('evt.message', message('c1', K + 4));
    await until(() => delivered.length === 1);
    client.commit('c1', K + 4);
    await client.flushCursors();
    assert.equal(client.committedSeq('c1'), K);
    assert.ok(store.saves.every((s) => s.convSeqs['c1'] === K), 'nothing written past the hole at K+1');

    socket = await reconnect();
    assert.deepEqual(socket.requestsTo('conn.sync')[0]!.body.convSeqs, { c1: K });
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: K + 4, updatedAt: T }],
      gapsFrom: { c1: K + 1 },
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length > 0);
    const repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, K + 1);
    socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', K + 1, K + 4), maxSeq: K + 4, hasMore: false });
    await until(() => client.committedSeq('c1') === K + 4);
    const seen = new Set(delivered.map((m) => m.seq));
    for (const seq of [K + 1, K + 2, K + 4]) assert.ok(seen.has(seq), `seq ${seq} never reached the application`);
  });
});
