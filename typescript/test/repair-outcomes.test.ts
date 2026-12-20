import assert from 'node:assert/strict';
import { afterEach, beforeEach, describe, it } from 'node:test';

import { REPAIR_RETRY_MAX_MS, repairRetryDelay } from '../src/backoff.js';
import { ImErrorCode } from '../src/protocol.js';
import { FakeSocket, message, until } from './fake-socket.js';
import { emptySnapshot, type ImCursorSnapshot, type ImCursorStore } from '../src/cursors.js';
import { ImClient } from '../src/client.js';
import { ManualTimers, RecordingCursorStore, clientOptions, closeAll, openClient, opened } from './doubles.js';

/**
 * CONTRACT §10 K5, K6, K8, K10 — a repair has an outcome (rule C) and a failed one is retried on the
 * same connection (rule D). Same names in all five SDKs; written here first.
 *
 * 契约 §10 的 K5、K6、K8、K10：补洞有成败（未 settle 不推 conversationCursor）、失败的补洞在同一连接上退避重试。
 */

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

/** Lets queued work run out when the assertion is that something did *not* happen. */
function settle(ms = 40): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function count(seqs: number[], seq: number): number {
  return seqs.filter((s) => s === seq).length;
}

describe('delivery rules (CONTRACT §10 K5, K6, K8, K10)', () => {
  beforeEach(() => FakeSocket.reset());
  afterEach(closeAll);

  it('K5 failedRepairHoldsConversationCursor', async () => {
    const store = new RecordingCursorStore({ convSeqs: { c1: 10, c2: 5 }, conversationCursor: T });
    const timers = new ManualTimers();
    const { client, delivered } = await openClient({ cursorStore: store, timers }, null);
    let socket = FakeSocket.latest;
    await until(() => socket.requestsTo('conn.sync').length > 0);
    socket.replyLatest('conn.sync', {
      conversations: [
        { conversationId: 'c1', maxSeq: 12, updatedAt: T + 10 },
        { conversationId: 'c2', maxSeq: 7, updatedAt: T + 20 },
      ],
      gapsFrom: { c1: 11, c2: 6 },
      hasMore: false,
    });

    // c1's repair fails (retryable); c2's settles.
    await until(() => socket.requestsTo('msg.sync').length === 1);
    const first = socket.requestsTo('msg.sync')[0]!;
    assert.equal(first.body.conversationId, 'c1');
    socket.reply(first.id, 'msg.sync', null, ImErrorCode.InternalError);
    await until(() => socket.requestsTo('msg.sync').length === 2);
    const second = socket.requestsTo('msg.sync')[1]!;
    assert.equal(second.body.conversationId, 'c2');
    socket.reply(second.id, 'msg.sync', { conversationId: 'c2', messages: window('c2', 6, 7), maxSeq: 7, hasMore: false });
    await until(() => delivered.length === 2);
    await settle();
    await client.flushCursors();

    assert.equal(client.cursorSnapshot().conversationCursor, T, 'one repair did not settle: the run does not move it');
    assert.ok(store.saves.every((s) => s.conversationCursor === T), 'no write carried a newer conversationCursor');

    // The next run carries the old value, so the server lists c1 again even if it has gone quiet.
    socket = await reconnect();
    assert.equal(timers.pending, 0, 'the pending retry died with its socket');
    assert.equal(socket.requestsTo('conn.sync')[0]!.body.conversationCursor, T);
    socket.replyLatest('conn.sync', {
      conversations: [
        { conversationId: 'c1', maxSeq: 12, updatedAt: T + 10 },
        { conversationId: 'c2', maxSeq: 7, updatedAt: T + 20 },
      ],
      gapsFrom: { c1: 11, c2: 6 },
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length === 1);
    const repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.conversationId, 'c1', 'c2 is at its baseline: nothing owed');
    assert.equal(repair.body.fromSeq, 11);
    socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 11, 12), maxSeq: 12, hasMore: false });

    // Every repair of this run settled: now it moves, to the newest updatedAt across the run.
    await until(() => client.cursorSnapshot().conversationCursor === T + 20);
    await client.flushCursors();
    assert.equal(store.last?.conversationCursor, T + 20);
    assert.deepEqual(delivered.map((m) => `${m.conversationId}:${m.seq}`), ['c2:6', 'c2:7', 'c1:11', 'c1:12']);
  });

  it('K6 failedRepairRetriesOnSameConnection', async () => {
    const store = new RecordingCursorStore({ convSeqs: { c1: 3 }, conversationCursor: 0 });
    const timers = new ManualTimers();
    const { client, delivered } = await openClient({ cursorStore: store, timers });
    const socket = FakeSocket.latest;
    const sockets = FakeSocket.instances.length;

    socket.push('evt.message', message('c1', 4));
    await until(() => delivered.length === 1);

    // 8 reveals 5..7; that repair fails, and 8 is handed over above the hole.
    socket.push('evt.message', message('c1', 8));
    await until(() => socket.requestsTo('msg.sync').length === 1);
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, ImErrorCode.InternalError);
    await until(() => delivered.length === 2);
    assert.deepEqual(delivered.map((m) => m.seq), [4, 8]);
    assert.equal(timers.pending, 1, 'one retry armed');
    const [delay] = timers.delays;
    assert.ok(delay! >= 800 && delay! <= 1200, `first retry after 1 s ± 20 %, got ${delay}`);

    // Nothing before its time…
    timers.advance(delay! - 1);
    await settle();
    assert.equal(socket.requestsTo('msg.sync').length, 1);

    // …and a fake clock advanced to 1 s retries, on the same socket.
    timers.advance(1000 - (delay! - 1));
    await until(() => socket.requestsTo('msg.sync').length === 2);
    const retry = socket.requestsTo('msg.sync')[1]!;
    assert.equal(retry.body.fromSeq, 5, 'from mark + 1');
    assert.equal(retry.body.toSeq, 8, 'to max(deliveredSeq, toSeq of the failed repair)');
    socket.reply(retry.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 5, 8), maxSeq: 8, hasMore: false });
    // 5, 6, 7 for the first time; 8 a second time — above the hole, at-least-once (§5.2(2)).
    await until(() => delivered.length === 6);
    assert.deepEqual(delivered.map((m) => m.seq), [4, 8, 5, 6, 7, 8]);

    const seqs = delivered.map((m) => m.seq);
    for (const seq of [5, 6, 7]) assert.equal(count(seqs, seq), 1, `hole seq ${seq} handed over exactly once`);
    assert.equal(FakeSocket.instances.length, sockets, 'no reconnect');
    assert.equal(timers.pending, 0, 'settled: no further retry');

    // The hole is closed: a commit of 8 lands at once.
    client.commit('c1', 8);
    assert.equal(client.committedSeq('c1'), 8);
    timers.advance(120_000);
    await settle();
    assert.equal(socket.requestsTo('msg.sync').length, 2);
  });

  it('K8 terminalRefusalSettlesLikeOversized', async () => {
    // One scenario, five refusals: a terminal code settles exactly like an oversized range; the held
    // codes (§7.3: 1101 without a token refresh, 1201, 2101, 2102) neither settle nor are retried here.
    const cases: { code: number; settles: boolean }[] = [
      { code: ImErrorCode.NotGroupMember, settles: true },
      { code: ImErrorCode.TokenExpired, settles: false },
      { code: ImErrorCode.AppDisabled, settles: false },
      { code: 2101 /* AppSuspended */, settles: false },
      { code: 2102 /* AppDeleted */, settles: false },
    ];

    for (const { code, settles } of cases) {
      FakeSocket.reset();
      const store = new RecordingCursorStore({ convSeqs: { c1: 10 }, conversationCursor: T });
      const timers = new ManualTimers();
      const { client, delivered, reloads } = await openClient({ cursorStore: store, timers }, null);
      const socket = FakeSocket.latest;
      await until(() => socket.requestsTo('conn.sync').length > 0);
      socket.replyLatest('conn.sync', {
        conversations: [{ conversationId: 'c1', maxSeq: 15, updatedAt: T + 5 }],
        gapsFrom: { c1: 11 },
        hasMore: false,
      });
      await until(() => socket.requestsTo('msg.sync').length === 1);
      socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, code);
      await settle();
      await client.flushCursors();

      if (settles) {
        assert.deepEqual(reloads, ['c1'], `${code}: conversationNeedsReload once`);
        assert.equal(client.deliveredSeq('c1'), 15, `${code}: deliveredSeq at toSeq`);
        assert.equal(client.committedSeq('c1'), 15, `${code}: committedSeq at toSeq`);
        assert.equal(store.last?.convSeqs['c1'], 15);
        assert.equal(client.cursorSnapshot().conversationCursor, T + 5, `${code}: conversationCursor advances as normal`);
        assert.equal(store.last?.conversationCursor, T + 5);
      } else {
        assert.deepEqual(reloads, [], `${code}: no conversationNeedsReload`);
        assert.equal(client.deliveredSeq('c1'), 10, `${code}: deliveredSeq does not move`);
        assert.equal(client.committedSeq('c1'), 10, `${code}: committedSeq does not move`);
        assert.equal(client.cursorSnapshot().conversationCursor, T, `${code}: conversationCursor does not move`);
        assert.ok(store.saves.every((s) => s.convSeqs['c1'] === 10 && s.conversationCursor === T), `${code}: nothing written`);
      }

      // Neither outcome is retried on this connection.
      assert.equal(timers.pending, 0, `${code}: no retry armed`);
      timers.advance(120_000);
      await settle();
      assert.equal(socket.requestsTo('msg.sync').length, 1, `${code}: no same-connection retry`);
      assert.equal(delivered.length, 0);
      client.disconnect();
    }
  });

  it('K10 failedResumeRepairRetriesOnSameConnection', async () => {
    const store = new RecordingCursorStore({ convSeqs: { c1: 10 }, conversationCursor: T });
    const timers = new ManualTimers();
    const { client, delivered } = await openClient({ cursorStore: store, timers }, null);
    let socket = FakeSocket.latest;
    const sockets = FakeSocket.instances.length;
    await until(() => socket.requestsTo('conn.sync').length > 0);
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 15, updatedAt: T + 5 }],
      gapsFrom: { c1: 11 },
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length === 1);
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, ImErrorCode.ServiceUnavailable);
    await until(() => timers.pending === 1);
    // The run just reset deliveredSeq to the baseline: the hole lies entirely above it.
    assert.equal(client.deliveredSeq('c1'), 10);

    timers.advance(1000);
    await until(() => socket.requestsTo('msg.sync').length === 2);
    const retry = socket.requestsTo('msg.sync')[1]!;
    assert.equal(retry.body.fromSeq, 11, 'mark + 1');
    assert.equal(retry.body.toSeq, 15, 'the failed repair’s toSeq, though deliveredSeq is only 10');
    socket.reply(retry.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 11, 15), maxSeq: 15, hasMore: false });
    await until(() => delivered.length === 5);
    assert.deepEqual(delivered.map((m) => m.seq), [11, 12, 13, 14, 15]);
    assert.equal(FakeSocket.instances.length, sockets, 'no reconnect');
    await settle();
    await client.flushCursors();

    // The retry succeeded, but the run that failed is over: conversationCursor stays for the next run.
    assert.equal(client.cursorSnapshot().conversationCursor, T);
    assert.ok(store.saves.every((s) => s.conversationCursor === T));

    socket = await reconnect();
    assert.equal(socket.requestsTo('conn.sync')[0]!.body.conversationCursor, T);
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 15, updatedAt: T + 5 }],
      gapsFrom: { c1: 11 },
      hasMore: false,
    });
    await until(() => client.cursorSnapshot().conversationCursor === T + 5);
    assert.equal(socket.requestsTo('msg.sync').length, 0, 'nothing owed: the baseline is the mark');
    assert.equal(delivered.length, 5, 'nothing handed over again');
  });
});

describe('repair retry schedule (CONTRACT §5.10)', () => {
  it('starts at 1 s, doubles, pins the base at 30 s, ±20 % around it', () => {
    assert.equal(Math.round(repairRetryDelay(1, () => 0.5)), 1000);
    assert.equal(Math.round(repairRetryDelay(2, () => 0.5)), 2000);
    assert.equal(Math.round(repairRetryDelay(5, () => 0.5)), 16000);
    assert.equal(Math.round(repairRetryDelay(6, () => 0.5)), REPAIR_RETRY_MAX_MS);
    assert.equal(Math.round(repairRetryDelay(1_000_000, () => 0.5)), REPAIR_RETRY_MAX_MS, 'the exponent cannot run away');
    assert.equal(Math.round(repairRetryDelay(1, () => 0)), 800);
    assert.equal(Math.round(repairRetryDelay(1, () => 1)), 1200);
    assert.equal(Math.round(repairRetryDelay(9, () => 0)), 24000);
    assert.equal(Math.round(repairRetryDelay(9, () => 1)), 36000);
  });
});

/**
 * Adversarial probes for C and D, alone and with A, B and E: for each, a timing that would lose a
 * message for good, or hand the same message over twice in one process where the contract does not
 * allow it (a seq *above* a hole may come twice — §5.2(2); the hole itself, never).
 *
 * C、D 及其与 A、B、E 组合的对抗探针：找「永久收不到」或「同一进程里交两次」（洞上方的 seq 允许两次，洞本身不许）的时序。
 */
describe('repair outcomes — adversarial probes', () => {
  beforeEach(() => FakeSocket.reset());
  afterEach(closeAll);

  it('C across pages: a failure on page 1 holds the cursor even when page 2 settles, and the next run lists it again', async () => {
    const store = new RecordingCursorStore({ convSeqs: { c1: 10, c2: 5 }, conversationCursor: T });
    const { client, delivered } = await openClient({ cursorStore: store, timers: new ManualTimers() }, null);
    let socket = FakeSocket.latest;
    await until(() => socket.requestsTo('conn.sync').length > 0);
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 12, updatedAt: T + 30 }],
      gapsFrom: { c1: 11 },
      hasMore: true,
      nextCursor: 'p2',
    });
    await until(() => socket.requestsTo('msg.sync').length === 1);
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, ImErrorCode.Timeout);
    await until(() => socket.requestsTo('conn.sync').length === 2);
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c2', maxSeq: 7, updatedAt: T + 20 }],
      gapsFrom: { c2: 6 },
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length === 2);
    socket.reply(socket.requestsTo('msg.sync')[1]!.id, 'msg.sync', { conversationId: 'c2', messages: window('c2', 6, 7), maxSeq: 7, hasMore: false });
    await until(() => delivered.length === 2);
    await settle();
    assert.equal(client.cursorSnapshot().conversationCursor, T, 'page 1 did not settle');

    // c1 goes quiet. The next run still carries T, so the server lists c1 and it is repaired.
    socket = await reconnect();
    assert.equal(socket.requestsTo('conn.sync')[0]!.body.conversationCursor, T);
    socket.replyLatest('conn.sync', {
      conversations: [
        { conversationId: 'c1', maxSeq: 12, updatedAt: T + 30 },
        { conversationId: 'c2', maxSeq: 7, updatedAt: T + 20 },
      ],
      gapsFrom: { c1: 11 },
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length === 1);
    const repair = socket.requestsTo('msg.sync')[0]!;
    socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 11, 12), maxSeq: 12, hasMore: false });
    await until(() => client.cursorSnapshot().conversationCursor === T + 30);
    assert.deepEqual(delivered.map((m) => `${m.conversationId}:${m.seq}`), ['c2:6', 'c2:7', 'c1:11', 'c1:12']);
  });

  it('C + 1201: a held repair is taken over by the first run after re-enabling, nothing skipped', async () => {
    const store = new RecordingCursorStore({ convSeqs: { c1: 10 }, conversationCursor: T });
    const { client, delivered, reloads } = await openClient({ cursorStore: store, timers: new ManualTimers() }, null);
    let socket = FakeSocket.latest;
    await until(() => socket.requestsTo('conn.sync').length > 0);
    socket.replyLatest('conn.sync', { conversations: [{ conversationId: 'c1', maxSeq: 15, updatedAt: T + 5 }], gapsFrom: { c1: 11 }, hasMore: false });
    await until(() => socket.requestsTo('msg.sync').length === 1);
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, ImErrorCode.AppDisabled);

    // A live message lands while the app is disabled for repairs: handed over, but the mark stays at
    // 10 — the commit of 16 is held, and the next run starts from 11.
    socket.push('evt.message', message('c1', 16));
    await until(() => delivered.length === 1);
    client.commit('c1', 16);
    assert.equal(client.committedSeq('c1'), 10);

    socket = await reconnect();
    assert.deepEqual(socket.requestsTo('conn.sync')[0]!.body.convSeqs, { c1: 10 });
    socket.replyLatest('conn.sync', { conversations: [{ conversationId: 'c1', maxSeq: 16, updatedAt: T + 6 }], gapsFrom: { c1: 11 }, hasMore: false });
    await until(() => socket.requestsTo('msg.sync').length === 1);
    const repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, 11);
    socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 11, 16), maxSeq: 16, hasMore: false });
    await until(() => client.committedSeq('c1') === 16);
    assert.deepEqual(reloads, []);
    const seqs = delivered.map((m) => m.seq);
    for (let seq = 11; seq <= 15; seq++) assert.equal(count(seqs, seq), 1, `seq ${seq} exactly once`);
  });

  it('D: a retry armed on a socket that dies never fires on the next one — the hole is handed over once', async () => {
    const store = new RecordingCursorStore({ convSeqs: { c1: 3 }, conversationCursor: 0 });
    const timers = new ManualTimers();
    const { delivered } = await openClient({ cursorStore: store, timers });
    let socket = FakeSocket.latest;
    socket.push('evt.message', message('c1', 8));
    await until(() => socket.requestsTo('msg.sync').length === 1);
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, ImErrorCode.InternalError);
    await until(() => timers.pending === 1);

    socket = await reconnect();
    assert.equal(timers.pending, 0);
    socket.replyLatest('conn.sync', { conversations: [{ conversationId: 'c1', maxSeq: 8, updatedAt: T }], gapsFrom: { c1: 4 }, hasMore: false });
    await until(() => socket.requestsTo('msg.sync').length === 1);
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 4, 8), maxSeq: 8, hasMore: false });
    await until(() => delivered.length === 6);

    timers.advance(120_000);
    await settle();
    assert.equal(socket.requestsTo('msg.sync').length, 1, 'no stale retry on the new socket');
    const seqs = delivered.map((m) => m.seq);
    for (const seq of [4, 5, 6, 7]) assert.equal(count(seqs, seq), 1, `hole seq ${seq} exactly once`);
  });

  it('D: a retry whose own request dies with the socket is not re-armed on the next one', async () => {
    const store = new RecordingCursorStore({ convSeqs: { c1: 3 }, conversationCursor: 0 });
    const timers = new ManualTimers();
    await openClient({ cursorStore: store, timers });
    const socket = FakeSocket.latest;
    socket.push('evt.message', message('c1', 8));
    await until(() => socket.requestsTo('msg.sync').length === 1);
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, ImErrorCode.InternalError);
    await until(() => timers.pending === 1);
    timers.advance(1000);
    await until(() => socket.requestsTo('msg.sync').length === 2);

    // The retry's request is in flight; the socket dies (pending requests fail with 1004 — retryable).
    const next = await reconnect();
    await settle();
    assert.equal(timers.pending, 0, 'not re-armed for a socket that is gone');
    next.replyLatest('conn.sync', { conversations: [], gapsFrom: {}, hasMore: false });
  });

  it('D: two failed live repairs in one conversation fold into one retry; each hole seq once', async () => {
    const store = new RecordingCursorStore({ convSeqs: { c1: 4 }, conversationCursor: 0 });
    const timers = new ManualTimers();
    const { client, delivered } = await openClient({ cursorStore: store, timers });
    const socket = FakeSocket.latest;

    socket.push('evt.message', message('c1', 8));
    await until(() => socket.requestsTo('msg.sync').length === 1);
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, ImErrorCode.InternalError);
    await until(() => delivered.length === 1);
    socket.push('evt.message', message('c1', 12));
    await until(() => socket.requestsTo('msg.sync').length === 2);
    assert.equal(socket.requestsTo('msg.sync')[1]!.body.fromSeq, 9);
    socket.reply(socket.requestsTo('msg.sync')[1]!.id, 'msg.sync', null, ImErrorCode.RateLimited);
    await until(() => delivered.length === 2);
    assert.equal(timers.pending, 1, 'one retry per conversation');

    // E: the application commits 12 while both holes are open — held.
    client.commit('c1', 12);
    assert.equal(client.committedSeq('c1'), 4);

    timers.advance(1000);
    await until(() => socket.requestsTo('msg.sync').length === 3);
    const retry = socket.requestsTo('msg.sync')[2]!;
    assert.equal(retry.body.fromSeq, 5);
    assert.equal(retry.body.toSeq, 12);
    socket.reply(retry.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 5, 12), maxSeq: 12, hasMore: false });
    await until(() => client.committedSeq('c1') === 12);
    assert.equal(timers.pending, 0);
    const seqs = delivered.map((m) => m.seq);
    for (const seq of [5, 6, 7, 9, 10, 11]) assert.equal(count(seqs, seq), 1, `hole seq ${seq} exactly once`);
    assert.ok(count(seqs, 8) <= 2 && count(seqs, 12) <= 2);
  });

  it('D backs off: a retry that fails again waits twice as long, and a later success lands the held commit (D + E)', async () => {
    const store = new RecordingCursorStore({ convSeqs: { c1: 3 }, conversationCursor: 0 });
    const timers = new ManualTimers();
    const { client, delivered } = await openClient({ cursorStore: store, timers });
    const socket = FakeSocket.latest;
    socket.push('evt.message', message('c1', 6));
    await until(() => socket.requestsTo('msg.sync').length === 1);
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, ImErrorCode.InternalError);
    await until(() => delivered.length === 1);
    client.commit('c1', 6);

    timers.advance(1000);
    await until(() => socket.requestsTo('msg.sync').length === 2);
    socket.reply(socket.requestsTo('msg.sync')[1]!.id, 'msg.sync', null, ImErrorCode.Timeout);
    await until(() => timers.pending === 1);
    assert.equal(timers.delays[0], 1600, 'second retry: 2 s − 20 % with random() = 0');

    timers.advance(1599);
    await settle();
    assert.equal(socket.requestsTo('msg.sync').length, 2);
    timers.advance(1);
    await until(() => socket.requestsTo('msg.sync').length === 3);
    socket.reply(socket.requestsTo('msg.sync')[2]!.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 4, 6), maxSeq: 6, hasMore: false });
    await until(() => client.committedSeq('c1') === 6);
    await client.flushCursors();
    assert.equal(store.last?.convSeqs['c1'], 6);
  });

  it('D: a terminal refusal of the retry settles it like oversized and stops retrying', async () => {
    const store = new RecordingCursorStore({ convSeqs: { c1: 3 }, conversationCursor: 0 });
    const timers = new ManualTimers();
    const { client, reloads } = await openClient({ cursorStore: store, timers });
    const socket = FakeSocket.latest;
    socket.push('evt.message', message('c1', 8));
    await until(() => socket.requestsTo('msg.sync').length === 1);
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, ImErrorCode.InternalError);
    await until(() => timers.pending === 1);
    timers.advance(1000);
    await until(() => socket.requestsTo('msg.sync').length === 2);
    socket.reply(socket.requestsTo('msg.sync')[1]!.id, 'msg.sync', null, ImErrorCode.NotGroupMember);
    await until(() => reloads.length === 1);
    assert.equal(client.committedSeq('c1'), 8, 'both cursors at the retry’s toSeq');
    assert.equal(timers.pending, 0);
    timers.advance(120_000);
    await settle();
    assert.equal(socket.requestsTo('msg.sync').length, 2);
  });

  it('D + paging: a retry after a failure on page 2 of a repair continues from the mark, page 1 not handed over again', async () => {
    const store = new RecordingCursorStore({ convSeqs: { c1: 10 }, conversationCursor: 0 });
    const timers = new ManualTimers();
    const { delivered } = await openClient({ cursorStore: store, timers }, null);
    const socket = FakeSocket.latest;
    await until(() => socket.requestsTo('conn.sync').length > 0);
    socket.replyLatest('conn.sync', { conversations: [{ conversationId: 'c1', maxSeq: 30, updatedAt: T }], gapsFrom: { c1: 11 }, hasMore: false });
    await until(() => socket.requestsTo('msg.sync').length === 1);
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 11, 15), maxSeq: 30, hasMore: true });
    await until(() => socket.requestsTo('msg.sync').length === 2);
    socket.reply(socket.requestsTo('msg.sync')[1]!.id, 'msg.sync', null, ImErrorCode.InternalError);
    await until(() => timers.pending === 1);

    timers.advance(1000);
    await until(() => socket.requestsTo('msg.sync').length === 3);
    const retry = socket.requestsTo('msg.sync')[2]!;
    assert.equal(retry.body.fromSeq, 16);
    assert.equal(retry.body.toSeq, 30);
    socket.reply(retry.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 16, 30), maxSeq: 30, hasMore: false });
    await until(() => delivered.length === 20);
    assert.deepEqual(delivered.map((m) => m.seq), Array.from({ length: 20 }, (_, i) => 11 + i));
  });

  it('D + B: a first-sight conversation whose later gap repair fails is retried from its adoption point', async () => {
    const timers = new ManualTimers();
    const { client, delivered } = await openClient({ timers });
    const socket = FakeSocket.latest;
    socket.push('evt.message', message('c9', 301));
    await until(() => delivered.length === 1);
    assert.equal(client.committedSeq('c9'), 300);
    socket.push('evt.message', message('c9', 304));
    await until(() => socket.requestsTo('msg.sync').length === 1);
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, ImErrorCode.InternalError);
    await until(() => delivered.length === 2);
    timers.advance(1000);
    await until(() => socket.requestsTo('msg.sync').length === 2);
    const retry = socket.requestsTo('msg.sync')[1]!;
    assert.equal(retry.body.fromSeq, 302);
    assert.equal(retry.body.toSeq, 304);
    socket.reply(retry.id, 'msg.sync', { conversationId: 'c9', messages: window('c9', 302, 304), maxSeq: 304, hasMore: false });
    await until(() => delivered.length === 5);
    assert.deepEqual(delivered.map((m) => m.seq), [301, 304, 302, 303, 304]);
  });

  it('D: disconnect() and logout() leave no retry timer behind', async () => {
    for (const leave of ['disconnect', 'logout'] as const) {
      FakeSocket.reset();
      const timers = new ManualTimers();
      const { client } = await openClient({ cursorStore: new RecordingCursorStore({ convSeqs: { c1: 3 }, conversationCursor: 0 }), timers });
      const socket = FakeSocket.latest;
      socket.push('evt.message', message('c1', 8));
      await until(() => socket.requestsTo('msg.sync').length === 1);
      socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, ImErrorCode.InternalError);
      await until(() => timers.pending === 1);
      if (leave === 'disconnect') client.disconnect();
      else await client.logout();
      assert.equal(timers.pending, 0, `${leave}: timer cleared`);
    }
  });

  it('D on real timers: the default clock retries after about a second', async () => {
    const store = new RecordingCursorStore({ convSeqs: { c1: 3 }, conversationCursor: 0 });
    const { delivered } = await openClient({ cursorStore: store, timers: undefined });
    const socket = FakeSocket.latest;
    socket.push('evt.message', message('c1', 6));
    await until(() => socket.requestsTo('msg.sync').length === 1);
    const failedAt = Date.now();
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, ImErrorCode.InternalError);
    await until(() => socket.requestsTo('msg.sync').length === 2, 3000);
    const waited = Date.now() - failedAt;
    assert.ok(waited >= 700, `waited ${waited} ms`);
    socket.reply(socket.requestsTo('msg.sync')[1]!.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 4, 6), maxSeq: 6, hasMore: false });
    await until(() => delivered.length === 4);
  });
});

/**
 * P1–P8 (CONTRACT §10): the 2026-12-20 review's probes, kept as conformance cases every SDK carries
 * under the same names. P1, P7 and P8 pin fixes made after the review (a commit before connect for a
 * conversation with no record; an all-hidden page with `hasMore`; a failed adoption write); P6 pins
 * the held codes 2101 / 2102; the rest pin behaviour the review confirmed.
 *
 * 契约 §10 的 P1–P8：监工探针固化成五份同名的正式用例。
 */
describe('delivery rules (CONTRACT §10 P1–P8)', () => {
  beforeEach(() => FakeSocket.reset());
  afterEach(closeAll);

  it('P1 commitBeforeConnectForUnrecordedConversationIsKept', async () => {
    const store = new RecordingCursorStore();
    const client = new ImClient(clientOptions({ cursorStore: store }));
    opened.push(client);
    const delivered: number[] = [];
    client.onMessage((m) => delivered.push(m.seq));

    // The app re-derives its cursor from its own database before connecting; the SDK has no record.
    client.commit('c1', 50);
    void client.connect();
    await until(() => FakeSocket.instances.length > 0);
    const socket = FakeSocket.latest;
    socket.open();
    await until(() => socket.requestsTo('conn.sync').length > 0);
    assert.deepEqual(socket.requestsTo('conn.sync')[0]!.body.convSeqs, { c1: 50 }, 'the commit is the position');
    socket.replyLatest('conn.sync', { conversations: [{ conversationId: 'c1', maxSeq: 80, updatedAt: T }], gapsFrom: { c1: 51 }, hasMore: false });

    await until(() => socket.requestsTo('msg.sync').length === 1);
    const repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, 51, 'repaired from above the commit, not adopted at maxSeq');
    assert.equal(repair.body.toSeq, 80);
    socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 51, 80), maxSeq: 80, hasMore: false });
    await until(() => delivered.length === 30);
    assert.deepEqual(delivered, Array.from({ length: 30 }, (_, i) => 51 + i));
    assert.equal(client.committedSeq('c1'), 50, 'nothing adopted over it');
  });

  it('P2 ownSendHoleRetriedOnSameConnection', async () => {
    const K = 20;
    const timers = new ManualTimers();
    const store = new RecordingCursorStore({ convSeqs: { c1: K }, conversationCursor: 0 });
    const { client, delivered } = await openClient({ cursorStore: store, timers });
    const socket = FakeSocket.latest;
    const pending = client.msg.send({ conversationId: 'c1', content: { text: 'hi' } });
    await until(() => socket.requestsTo('msg.send').length > 0);
    const request = socket.requestsTo('msg.send')[0]!;
    socket.reply(request.id, 'msg.send', { messageId: 9, seq: K + 3, conversationId: 'c1', clientMsgId: request.body.clientMsgId, createTime: 1 });
    await pending;
    client.commit('c1', K + 3);
    await until(() => socket.requestsTo('msg.sync').length === 1);
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, ImErrorCode.ServiceUnavailable);
    await until(() => client.deliveredSeq('c1') === K + 3);
    assert.equal(client.committedSeq('c1'), K, 'the commit is held over the hole');
    socket.push('evt.message', message('c1', K + 4));
    await until(() => delivered.length === 1);

    timers.advance(1000);
    await until(() => socket.requestsTo('msg.sync').length === 2);
    const retry = socket.requestsTo('msg.sync')[1]!;
    assert.equal(retry.body.fromSeq, K + 1);
    assert.equal(retry.body.toSeq, K + 4, 'max(deliveredSeq, toSeq of the failed repair)');
    socket.reply(retry.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', K + 1, K + 4), maxSeq: K + 4, hasMore: false });
    await until(() => client.committedSeq('c1') === K + 3);
    const seqs = delivered.map((m) => m.seq);
    assert.equal(count(seqs, K + 1), 1);
    assert.equal(count(seqs, K + 2), 1);
    assert.equal(FakeSocket.instances.length, 1, 'no reconnect');
    assert.equal(timers.pending, 0);
  });

  it('P3 terminalRetryLandsHeldCommitAboveFailedToSeq', async () => {
    const timers = new ManualTimers();
    const store = new RecordingCursorStore({ convSeqs: { c1: 4 }, conversationCursor: 0 });
    const { client, delivered, reloads } = await openClient({ cursorStore: store, timers });
    const socket = FakeSocket.latest;
    socket.push('evt.message', message('c1', 8));
    await until(() => socket.requestsTo('msg.sync').length === 1);
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, ImErrorCode.Timeout);
    await until(() => delivered.length === 1);
    socket.push('evt.message', message('c1', 9));
    socket.push('evt.message', message('c1', 10));
    await until(() => delivered.length === 3);
    client.commit('c1', 10);
    assert.equal(client.committedSeq('c1'), 4);

    timers.advance(1000);
    await until(() => socket.requestsTo('msg.sync').length === 2);
    const retry = socket.requestsTo('msg.sync')[1]!;
    assert.equal(retry.body.toSeq, 10, 'the retry reaches deliveredSeq, above the failed toSeq of 7');
    socket.reply(retry.id, 'msg.sync', null, ImErrorCode.NotGroupMember);
    await until(() => reloads.length === 1);
    await settle();
    assert.deepEqual(reloads, ['c1']);
    assert.equal(client.committedSeq('c1'), 10, 'the held commit lands');
    assert.equal(timers.pending, 0);
  });

  it('P4 reconnectDuringResumeRepair', async () => {
    const timers = new ManualTimers();
    const store = new RecordingCursorStore({ convSeqs: { c1: 10, c2: 20 }, conversationCursor: T });
    const { client, delivered } = await openClient({ cursorStore: store, timers }, null);
    let socket = FakeSocket.latest;
    await until(() => socket.requestsTo('conn.sync').length > 0);
    const listing = {
      conversations: [
        { conversationId: 'c1', maxSeq: 15, updatedAt: T + 1 },
        { conversationId: 'c2', maxSeq: 25, updatedAt: T + 2 },
      ],
      gapsFrom: { c1: 11, c2: 21 },
      hasMore: false,
    };
    socket.replyLatest('conn.sync', listing);
    await until(() => socket.requestsTo('msg.sync').length === 1);

    // c1's repair is in flight; the socket drops.
    socket = await reconnect();
    socket.replyLatest('conn.sync', listing);
    const answered = new Set<string>();
    await until(() => {
      for (const r of socket.requestsTo('msg.sync')) {
        if (answered.has(r.id)) continue;
        answered.add(r.id);
        const c = r.body.conversationId as string;
        socket.reply(r.id, 'msg.sync', { conversationId: c, messages: window(c, r.body.fromSeq as number, r.body.toSeq as number), maxSeq: c === 'c1' ? 15 : 25, hasMore: false });
      }
      return client.cursorSnapshot().conversationCursor === T + 2;
    });
    await settle();
    const c1 = delivered.filter((m) => m.conversationId === 'c1').map((m) => m.seq);
    const c2 = delivered.filter((m) => m.conversationId === 'c2').map((m) => m.seq);
    for (let seq = 11; seq <= 15; seq++) assert.equal(count(c1, seq), 1, `c1 ${seq} exactly once`);
    for (let seq = 21; seq <= 25; seq++) assert.equal(count(c2, seq), 1, `c2 ${seq} exactly once`);
    assert.equal(timers.pending, 0);
  });

  it('P5 oversizedLiveJumpWhileRetryArmed', async () => {
    const timers = new ManualTimers();
    const store = new RecordingCursorStore({ convSeqs: { c1: 4 }, conversationCursor: 0 });
    const { client, delivered, reloads } = await openClient({ cursorStore: store, timers });
    const socket = FakeSocket.latest;
    socket.push('evt.message', message('c1', 8));
    await until(() => socket.requestsTo('msg.sync').length === 1);
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, ImErrorCode.InternalError);
    await until(() => delivered.length === 1);
    client.commit('c1', 8);
    assert.equal(timers.pending, 1);

    socket.push('evt.message', message('c1', 700)); // gap [9, 699] is over 500
    await until(() => delivered.length === 2);
    assert.deepEqual(reloads, ['c1']);
    assert.equal(client.committedSeq('c1'), 699, 'skipped to the far end; the held commit is covered');

    timers.advance(120_000);
    await settle();
    assert.equal(socket.requestsTo('msg.sync').length, 1, 'the retry found nothing owed');
    assert.equal(timers.pending, 0);
  });

  it('P6 repairRefusedWithAppSuspendedIsHeld', async () => {
    for (const code of [2101, 2102]) {
      FakeSocket.reset();
      const timers = new ManualTimers();
      const store = new RecordingCursorStore({ convSeqs: { c1: 10 }, conversationCursor: T });
      const { client, delivered, reloads } = await openClient({ cursorStore: store, timers }, null);
      let socket = FakeSocket.latest;
      await until(() => socket.requestsTo('conn.sync').length > 0);
      const listing = { conversations: [{ conversationId: 'c1', maxSeq: 15, updatedAt: T + 1 }], gapsFrom: { c1: 11 }, hasMore: false };
      socket.replyLatest('conn.sync', listing);
      await until(() => socket.requestsTo('msg.sync').length === 1);
      socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, code);
      await settle();
      await client.flushCursors();
      assert.deepEqual(reloads, [], `${code}: no reload`);
      assert.equal(client.committedSeq('c1'), 10, `${code}: not stepped over`);
      assert.equal(client.cursorSnapshot().conversationCursor, T, `${code}: conversationCursor held`);
      assert.equal(timers.pending, 0, `${code}: not retried on this connection`);

      // The application comes back: the next run repairs.
      socket = await reconnect();
      socket.replyLatest('conn.sync', listing);
      await until(() => socket.requestsTo('msg.sync').length === 1);
      const repair = socket.requestsTo('msg.sync')[0]!;
      assert.equal(repair.body.fromSeq, 11);
      socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 11, 15), maxSeq: 15, hasMore: false });
      await until(() => delivered.length === 5);
      client.disconnect();
    }
  });

  it('P7 allHiddenPageWithHasMoreContinues', async () => {
    const store = new RecordingCursorStore({ convSeqs: { c1: 10 }, conversationCursor: T });
    const { client, delivered } = await openClient({ cursorStore: store, maxAutoRepairSeq: 1000, timers: new ManualTimers() }, null);
    const socket = FakeSocket.latest;
    await until(() => socket.requestsTo('conn.sync').length > 0);
    socket.replyLatest('conn.sync', { conversations: [{ conversationId: 'c1', maxSeq: 700, updatedAt: T + 1 }], gapsFrom: { c1: 11 }, hasMore: false });
    await until(() => socket.requestsTo('msg.sync').length === 1);
    const first = socket.requestsTo('msg.sync')[0]!;
    assert.equal(first.body.limit, 500);
    // 500 raw rows, 11..510, all hidden from this user; the server says hasMore.
    socket.reply(first.id, 'msg.sync', { conversationId: 'c1', messages: [], maxSeq: 700, hasMore: true });

    await until(() => socket.requestsTo('msg.sync').length === 2);
    const second = socket.requestsTo('msg.sync')[1]!;
    assert.equal(second.body.fromSeq, 511, 'continues right after the hidden page');
    assert.equal(second.body.toSeq, 700);
    socket.reply(second.id, 'msg.sync', { conversationId: 'c1', messages: window('c1', 511, 700), maxSeq: 700, hasMore: false });
    await until(() => delivered.length === 190);
    await until(() => client.cursorSnapshot().conversationCursor === T + 1);

    // The mark crossed the hidden stretch: a commit of 700 lands at once.
    client.commit('c1', 700);
    assert.equal(client.committedSeq('c1'), 700);
  });

  it('P8 failedAdoptionWriteIsRetried', async () => {
    class FailOnce extends RecordingCursorStore {
      failed = false;
      override save(snapshot: ImCursorSnapshot): void {
        if (!this.failed && 'c1' in snapshot.convSeqs) {
          this.failed = true;
          throw new Error('transient');
        }
        super.save(snapshot);
      }
    }
    const store = new FailOnce();
    const { delivered, errors } = await openClient({ cursorStore: store, cursorFlushIntervalMs: 20 });
    FakeSocket.latest.push('evt.message', message('c1', 301));
    await until(() => delivered.length === 1);
    assert.ok(errors.some((e) => /cursor store save failed/.test(e)), 'the failure is surfaced');

    // Nothing else writes (no commit, no reconnect) — the adoption entry still reaches the store.
    await until(() => store.saves.some((s) => s.convSeqs['c1'] === 300), 3000);
  });
});

describe('repair retry ceiling (CONTRACT §5.10)', () => {
  beforeEach(() => FakeSocket.reset());
  afterEach(closeAll);

  it('reports once through onError when the backoff reaches 30 s, and keeps retrying', async () => {
    const timers = new ManualTimers();
    const store = new RecordingCursorStore({ convSeqs: { c1: 3 }, conversationCursor: 0 });
    const { errors } = await openClient({ cursorStore: store, timers });
    const socket = FakeSocket.latest;
    socket.push('evt.message', message('c1', 6));
    await until(() => socket.requestsTo('msg.sync').length === 1);
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, ImErrorCode.InternalError);

    const ceilingReports = () => errors.filter((e) => /still failing/.test(e));
    // Retries 1..5 fail (bases 1, 2, 4, 8, 16 s); arming the 6th reaches the 30 s base.
    for (let attempt = 1; attempt <= 5; attempt++) {
      await until(() => timers.pending === 1);
      assert.equal(ceilingReports().length, 0, `nothing reported before the ceiling (attempt ${attempt})`);
      timers.advance(timers.delays[0]!);
      await until(() => socket.requestsTo('msg.sync').length === attempt + 1);
      socket.reply(socket.requestsTo('msg.sync')[attempt]!.id, 'msg.sync', null, ImErrorCode.RateLimited);
    }
    await until(() => timers.pending === 1);
    assert.equal(Math.round(timers.delays[0]!), 24000, '30 s − 20 % with random() = 0');
    assert.equal(ceilingReports().length, 1);
    assert.match(ceilingReports()[0]!, /^1003:/, 'carries the last failure\'s code');

    // Two more failures at the ceiling: no further report, and it keeps retrying.
    for (let attempt = 6; attempt <= 7; attempt++) {
      timers.advance(timers.delays[0]!);
      await until(() => socket.requestsTo('msg.sync').length === attempt + 1);
      socket.reply(socket.requestsTo('msg.sync')[attempt]!.id, 'msg.sync', null, ImErrorCode.InternalError);
      await until(() => timers.pending === 1);
    }
    assert.equal(ceilingReports().length, 1, 'once per retry, not every 30 s');
  });
});

/**
 * A store shared the way a real one is: `load` returns what was last saved, and one save can be made
 * to fail. Two clients on it in one process are what a re-login or a rebuilt client looks like.
 */
class SharedStore implements ImCursorStore {
  readonly saves: ImCursorSnapshot[] = [];
  failNext = false;

  constructor(private current: ImCursorSnapshot = emptySnapshot()) {}

  load(): ImCursorSnapshot {
    return structuredClone(this.current);
  }

  save(snapshot: ImCursorSnapshot): void {
    if (this.failNext) {
      this.failNext = false;
      throw new Error('disk busy');
    }
    this.current = structuredClone(snapshot);
    this.saves.push(structuredClone(snapshot));
  }
}

describe('delivery rules (CONTRACT §10 P9–P10)', () => {
  beforeEach(() => FakeSocket.reset());
  afterEach(closeAll);

  it('P9 commitBeforeLoadDoesNotClobberStore', async () => {
    const store = new SharedStore({ convSeqs: { c2: 10 }, conversationCursor: 0 });
    const client = new ImClient(clientOptions({ cursorStore: store }));
    opened.push(client);

    // Before connect() — before the store has been read — the app re-derives c1 from its database.
    client.commit('c1', 50);
    await settle();
    assert.equal(store.saves.length, 0, 'nothing is written before the snapshot has been read');

    void client.connect();
    await until(() => FakeSocket.instances.length > 0);
    const socket = FakeSocket.latest;
    socket.open();
    await until(() => socket.requestsTo('conn.sync').length > 0);
    assert.deepEqual(socket.requestsTo('conn.sync')[0]!.body.convSeqs, { c1: 50, c2: 10 }, 'merged, then reported');
    assert.ok(store.saves.length >= 1, 'the merged state was written once the load finished');
    assert.ok(store.saves.every((s) => s.convSeqs['c2'] === 10), 'c2 never left the store');
    assert.equal(store.load().convSeqs['c1'], 50);
  });

  it('P10 disposedClientStopsWriteRetries', async () => {
    const store = new SharedStore();
    const timers = new ManualTimers();
    const a = await openClient({ cursorStore: store, cursorFlushIntervalMs: 50, timers });
    const socketA = FakeSocket.latest;
    socketA.push('evt.message', message('c1', 301));
    socketA.push('evt.message', message('c1', 302));
    await until(() => a.delivered.length === 2);
    assert.equal(store.load().convSeqs['c1'], 300, 'first sight adopted and flushed');

    // 302 is committed but still inside the debounce; the write disconnect() makes fails.
    a.client.commit('c1', 302);
    store.failNext = true;
    a.client.disconnect();
    await until(() => a.errors.some((e) => /cursor store save failed/.test(e)));

    // A new client on the same store (a re-login) sees c9 for the first time and adopts it.
    FakeSocket.reset();
    const b = await openClient({ cursorStore: store, timers: new ManualTimers() });
    FakeSocket.latest.push('evt.message', message('c9', 100));
    await until(() => b.delivered.length === 1);
    assert.deepEqual(store.load().convSeqs, { c1: 300, c9: 99 });

    // Long past the closed client's retry delay: it must not have written its own old snapshot.
    await settle(300);
    assert.ok(!store.saves.some((s) => s.convSeqs['c1'] === 302), 'the disposed client wrote nothing after its failed flush');
    assert.deepEqual(store.load().convSeqs, { c1: 300, c9: 99 }, "c9's adoption entry survives");
    assert.equal(a.errors.filter((e) => /cursor store save failed/.test(e)).length, 1, 'the one flush was attempted and reported');
  });
});
