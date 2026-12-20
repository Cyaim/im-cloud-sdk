import assert from 'node:assert/strict';
import { afterEach, beforeEach, describe, it } from 'node:test';

import { ImCursors } from '../src/cursors.js';
import { FakeSocket, message, until } from './fake-socket.js';
import { RecordingCursorStore, closeAll, openClient } from './doubles.js';

/**
 * CONTRACT §5.2 — a conversation the application has been shown but has never committed.
 *
 * Found on a rolling gateway restart (round 96 D3): a TypeScript client that never calls `commit`
 * received 150 of 151 messages — seq 76 was lost for good and 77–105 arrived twice. The reconnect
 * reset `deliveredSeq` back to a committed position that did not exist, `knows()` answered from the
 * committed table only, so the conversation was "first sight" again and adopted the server's
 * `maxSeq`, stepping over everything that landed while the socket was down. The server could not
 * have reported the gap either: `ConnController.Sync` emits `gapsFrom` only for a `convSeqs`
 * position above zero.
 *
 * 从不 commit 的会话：重连时被当成首见、按服务端 maxSeq 采纳，断线期间落库的消息被永久跳过。
 */
describe('a conversation that is never committed', () => {
  beforeEach(() => FakeSocket.reset());
  afterEach(closeAll);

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

  it('gets exactly what landed while disconnected, once each, and nothing it already had', async () => {
    const store = new RecordingCursorStore();
    const { client, delivered } = await openClient({ cursorStore: store });

    for (let seq = 1; seq <= 5; seq++) FakeSocket.latest.push('evt.message', message('c1', seq));
    await until(() => delivered.length === 5);

    // First reconnect: 6..8 were stored server-side while the socket was down.
    let socket = await reconnect();
    // Live first sight of seq 1 is an adoption at 0 (CONTRACT §5.5): an entry, never anything above it.
    assert.deepEqual(socket.requestsTo('conn.sync')[0]!.body.convSeqs, { c1: 0 }, 'never committed, reported at the adoption point');
    assert.equal(client.deliveredSeq('c1'), 5, 'reset to what this process received, not to zero');

    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 8, updatedAt: 1767225600000 }],
      gapsFrom: {},
      hasMore: false,
    });

    await until(() => socket.requestsTo('msg.sync').length > 0);
    let repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, 6);
    assert.equal(repair.body.toSeq, 8);
    socket.reply(repair.id, 'msg.sync', {
      conversationId: 'c1',
      messages: [message('c1', 6), message('c1', 7), message('c1', 8)],
      maxSeq: 8,
      hasMore: false,
    });
    await until(() => delivered.length === 8);

    // Not adopted past the live first sight: the application still owns every commit above 0.
    assert.equal(client.committedSeq('c1'), 0);
    assert.equal(store.saves.some((s) => (s.convSeqs['c1'] ?? 0) !== 0), false);

    // Second reconnect: 9..10 landed. Still no replay of 1..8, still no loss.
    socket = await reconnect();
    assert.equal(client.deliveredSeq('c1'), 8);
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 10, updatedAt: 1767225600001 }],
      gapsFrom: {},
      hasMore: false,
    });

    await until(() => socket.requestsTo('msg.sync').length > 0);
    repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, 9);
    assert.equal(repair.body.toSeq, 10);
    socket.reply(repair.id, 'msg.sync', {
      conversationId: 'c1',
      messages: [message('c1', 9), message('c1', 10)],
      maxSeq: 10,
      hasMore: false,
    });
    await until(() => delivered.length === 10);

    // Third reconnect with nothing new: no repair at all.
    socket = await reconnect();
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 10, updatedAt: 1767225600001 }],
      gapsFrom: {},
      hasMore: false,
    });
    await new Promise((resolve) => setTimeout(resolve, 40));
    assert.equal(socket.requestsTo('msg.sync').length, 0);

    assert.deepEqual(
      delivered.map((m) => m.seq),
      [1, 2, 3, 4, 5, 6, 7, 8, 9, 10],
    );
  });

  it('resumes from below a hole, not from the highest seq received', async () => {
    const { client, delivered } = await openClient();
    let socket = FakeSocket.latest;

    socket.push('evt.message', message('c1', 1));
    socket.push('evt.message', message('c1', 2));
    await until(() => delivered.length === 2);

    // 4 arrives with 3 missing, and the live repair of 3 fails: 4 is still handed over.
    socket.push('evt.message', message('c1', 4));
    await until(() => socket.requestsTo('msg.sync').length > 0);
    socket.reply(socket.requestsTo('msg.sync')[0]!.id, 'msg.sync', null, 1000);
    await until(() => delivered.length === 3);
    assert.equal(client.deliveredSeq('c1'), 4);

    socket = await reconnect();
    // The contiguous mark is 2 — taking the maximum would resume from 5 and lose 3 for good.
    assert.equal(client.deliveredSeq('c1'), 2);
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 5, updatedAt: 1767225600000 }],
      gapsFrom: {},
      hasMore: false,
    });

    await until(() => socket.requestsTo('msg.sync').length > 0);
    const repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, 3);
    assert.equal(repair.body.toSeq, 5);
    socket.reply(repair.id, 'msg.sync', {
      conversationId: 'c1',
      messages: [message('c1', 3), message('c1', 4), message('c1', 5)],
      maxSeq: 5,
      hasMore: false,
    });

    // 4 again is at-least-once; 3 arriving at all is the point.
    await until(() => delivered.length === 6);
    assert.deepEqual(delivered.map((m) => m.seq), [1, 2, 4, 3, 4, 5]);
  });

  it('repairs a conversation adopted at zero, which the server also never reports a gap for', async () => {
    // An empty conversation is adopted at 0, so the snapshot holds `{ empty: 0 }` — an entry, but
    // not a position the server will report a gap for.
    const { client, delivered } = await openClient({}, {
      conversations: [{ conversationId: 'empty', maxSeq: 0, updatedAt: 1767225600000 }],
      gapsFrom: {},
      hasMore: false,
    });
    let socket = FakeSocket.latest;

    socket.push('evt.message', message('empty', 1));
    socket.push('evt.message', message('empty', 2));
    await until(() => delivered.length === 2);

    socket = await reconnect();
    assert.deepEqual(socket.requestsTo('conn.sync')[0]!.body.convSeqs, { empty: 0 });
    assert.equal(client.deliveredSeq('empty'), 2);
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'empty', maxSeq: 4, updatedAt: 1767225600001 }],
      gapsFrom: {},
      hasMore: false,
    });

    await until(() => socket.requestsTo('msg.sync').length > 0);
    const repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, 3);
    assert.equal(repair.body.toSeq, 4);
    socket.reply(repair.id, 'msg.sync', {
      conversationId: 'empty',
      messages: [message('empty', 3), message('empty', 4)],
      maxSeq: 4,
      hasMore: false,
    });
    await until(() => delivered.length === 4);
    assert.deepEqual(delivered.map((m) => m.seq), [1, 2, 3, 4]);
  });

  it('moves the mark over a page that returned nothing but said hasMore by exactly what the page read', async () => {
    // An all-hidden page with `hasMore` read `limit` raw rows from its cursor (CONTRACT §5.9): every
    // seq in [cursor, cursor + limit − 1] is hidden, so the mark crosses that span — and not one seq
    // further. Until 2026-12-20 the next cursor was `page.maxSeq + 1` (the conversation's maximum, not
    // how far the page read) and the mark stayed put; that skipped the rest of the range for good.
    const { client, delivered } = await openClient({ maxAutoRepairSeq: 1000 });
    let socket = FakeSocket.latest;

    socket.push('evt.message', message('c1', 1));
    socket.push('evt.message', message('c1', 2));
    await until(() => delivered.length === 2);

    socket = await reconnect();
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 600, updatedAt: 1767225600000 }],
      gapsFrom: {},
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length > 0);
    const repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, 3);
    assert.equal(repair.body.limit, 500);
    socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: [], maxSeq: 600, hasMore: true });
    await until(() => socket.requestsTo('msg.sync').length === 2);
    assert.equal(socket.requestsTo('msg.sync')[1]!.body.fromSeq, 503, 'the next page starts after what was read');

    // The socket dies with page 2 unanswered: the next run resumes from the mark, 502 — not 2, not 600.
    socket = await reconnect();
    assert.equal(client.deliveredSeq('c1'), 502, 'the mark crossed exactly the hidden span');
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 600, updatedAt: 1767225600000 }],
      gapsFrom: {},
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length > 0);
    assert.equal(socket.requestsTo('msg.sync')[0]!.body.fromSeq, 503);
  });

  it('hands over a hole the live path stepped past, when the resume repair returns it', async () => {
    // Reconnect; before conn.sync is answered, 12 arrives live and its own repair of 4..11 fails, so
    // 12 is handed over with deliveredSeq at 12 and the contiguous mark still at 3. The resume repair
    // of 4..12 then succeeds. Judged against deliveredSeq, 4..11 would be dropped as duplicates and
    // the window would step the mark over them — lost for good.
    const { client, delivered } = await openClient();
    let socket = FakeSocket.latest;

    for (let seq = 1; seq <= 3; seq++) socket.push('evt.message', message('c1', seq));
    await until(() => delivered.length === 3);

    socket = await reconnect();
    socket.push('evt.message', message('c1', 12));
    await until(() => socket.requestsTo('msg.sync').length > 0);
    const live = socket.requestsTo('msg.sync')[0]!;
    assert.equal(live.body.fromSeq, 4);
    assert.equal(live.body.toSeq, 11);
    socket.reply(live.id, 'msg.sync', null, 1000);
    await until(() => delivered.length === 4);
    assert.equal(client.deliveredSeq('c1'), 12);

    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 12, updatedAt: 1767225600000 }],
      gapsFrom: {},
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length > 1);
    const resume = socket.requestsTo('msg.sync')[1]!;
    assert.equal(resume.body.fromSeq, 4);
    assert.equal(resume.body.toSeq, 12);
    const window: Record<string, unknown>[] = [];
    for (let seq = 4; seq <= 12; seq++) window.push(message('c1', seq));
    socket.reply(resume.id, 'msg.sync', { conversationId: 'c1', messages: window, maxSeq: 12, hasMore: false });

    // 4..11 handed over now, each once; 12 a second time (at-least-once).
    await until(() => delivered.length === 13);
    assert.deepEqual(delivered.map((m) => m.seq), [1, 2, 3, 12, 4, 5, 6, 7, 8, 9, 10, 11, 12]);

    // And the mark is now honestly at 12: the next reconnect asks for nothing.
    socket = await reconnect();
    assert.equal(client.deliveredSeq('c1'), 12);
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 12, updatedAt: 1767225600000 }],
      gapsFrom: {},
      hasMore: false,
    });
    await new Promise((resolve) => setTimeout(resolve, 40));
    assert.equal(socket.requestsTo('msg.sync').length, 0);
    assert.equal(delivered.length, 13);
  });

  it('with no received mark, repairs an adopted-at-zero conversation against a floor of 0', async () => {
    // The snapshot holds {c1: 0}; this process first receives 5, so the mark stays at its base of 0
    // (only seq 1 could move it). The conversation is known, so 5 reveals a gap of 1..4 (CONTRACT
    // §5.7) — and that live repair fails, so 5 is handed over with the mark still 0. The reconnect
    // resets deliveredSeq to 0; 13 arriving while conn.sync is pending reveals 1..12, whose live
    // repair fails too, and is handed over with deliveredSeq at 13. Judging the resume's repair of
    // 1..12 by deliveredSeq would drop all of it, and the window's full answer would then move the
    // mark to 12 — 1..4 and 6..12 lost for good.
    // (Until 2026-12-20 the live path did no gap check at deliveredSeq 0, so the two live repairs
    // below did not happen; the resume repair and its judgement are unchanged.)
    const store = new RecordingCursorStore({ convSeqs: { c1: 0 }, conversationCursor: 0 });
    const { client, delivered } = await openClient({ cursorStore: store });
    let socket = FakeSocket.latest;

    socket.push('evt.message', message('c1', 5));
    await until(() => socket.requestsTo('msg.sync').length > 0);
    let live = socket.requestsTo('msg.sync')[0]!;
    assert.equal(live.body.fromSeq, 1, 'adopted at 0 and known: 5 owes 1..4');
    assert.equal(live.body.toSeq, 4);
    socket.reply(live.id, 'msg.sync', null, 1000);
    await until(() => delivered.length === 1);

    socket = await reconnect();
    assert.equal(client.deliveredSeq('c1'), 0);
    socket.push('evt.message', message('c1', 13));
    await until(() => socket.requestsTo('msg.sync').length > 0);
    live = socket.requestsTo('msg.sync')[0]!;
    assert.equal(live.body.fromSeq, 1);
    assert.equal(live.body.toSeq, 12);
    socket.reply(live.id, 'msg.sync', null, 1000);
    await until(() => delivered.length === 2);
    assert.equal(client.deliveredSeq('c1'), 13);

    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 12, updatedAt: 1767225600000 }],
      gapsFrom: {},
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length > 1);
    let repair = socket.requestsTo('msg.sync')[1]!;
    assert.equal(repair.body.fromSeq, 1);
    assert.equal(repair.body.toSeq, 12);
    const window: Record<string, unknown>[] = [];
    for (let seq = 1; seq <= 12; seq++) window.push(message('c1', seq));
    socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: window, maxSeq: 12, hasMore: false });
    await until(() => delivered.length === 14);
    assert.deepEqual(delivered.map((m) => m.seq), [5, 13, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]);

    // 13 arrived above the mark (12), so the next reconnect owes it once more — bounded
    // at-least-once — and nothing below it.
    socket = await reconnect();
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 13, updatedAt: 1767225600001 }],
      gapsFrom: {},
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length > 0);
    repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, 13);
    assert.equal(repair.body.toSeq, 13);
    socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: [message('c1', 13)], maxSeq: 13, hasMore: false });
    await until(() => delivered.length === 15);

    // After that, nothing is owed at all.
    socket = await reconnect();
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 13, updatedAt: 1767225600001 }],
      gapsFrom: {},
      hasMore: false,
    });
    await new Promise((resolve) => setTimeout(resolve, 40));
    assert.equal(socket.requestsTo('msg.sync').length, 0);
    assert.deepEqual(delivered.map((m) => m.seq), [5, 13, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13]);
    assert.equal(client.committedSeq('c1'), 0);
  });

  it('judges a committed conversation repair by the mark too, so the hole is handed over on this run', async () => {
    // The same live-hole sequence on a conversation that HAS committed (3). Since 2026-12-20 its
    // duplicate test is the mark as well (CONTRACT §5.2(2), rule A): the resume repair of 4..12
    // hands over 4..11 now and 12 a second time, and the next reconnect owes nothing. Until then this
    // case pinned the opposite — judged by deliveredSeq, only [12] on this run, 4..11 left for the
    // next reconnect (and 12 handed over a third time there).
    const store = new RecordingCursorStore({ convSeqs: { c1: 3 }, conversationCursor: 0 });
    const { client, delivered } = await openClient({ cursorStore: store });

    let socket = await reconnect();
    socket.push('evt.message', message('c1', 12));
    await until(() => socket.requestsTo('msg.sync').length > 0);
    const live = socket.requestsTo('msg.sync')[0]!;
    assert.equal(live.body.fromSeq, 4);
    socket.reply(live.id, 'msg.sync', null, 1000);
    await until(() => delivered.length === 1);

    const window: Record<string, unknown>[] = [];
    for (let seq = 4; seq <= 12; seq++) window.push(message('c1', seq));

    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 12, updatedAt: 1767225600000 }],
      gapsFrom: { c1: 4 },
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length > 1);
    const repair = socket.requestsTo('msg.sync')[1]!;
    assert.equal(repair.body.fromSeq, 4);
    socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: window, maxSeq: 12, hasMore: false });
    await until(() => delivered.length === 10);
    assert.deepEqual(
      delivered.map((m) => m.seq),
      [12, 4, 5, 6, 7, 8, 9, 10, 11, 12],
      'judged by the mark: the hole on this run, 12 a second time (at-least-once)',
    );

    // The mark is honestly at 12 now: a commit of 12 lands, and the next reconnect owes nothing.
    client.commit('c1', 12);
    assert.equal(client.committedSeq('c1'), 12);
    socket = await reconnect();
    assert.equal(client.deliveredSeq('c1'), 12);
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 12, updatedAt: 1767225600000 }],
      gapsFrom: {},
      hasMore: false,
    });
    await new Promise((resolve) => setTimeout(resolve, 40));
    assert.equal(socket.requestsTo('msg.sync').length, 0);
    assert.equal(delivered.length, 10);
  });

  it('steps the mark over a seq hidden from this user, so reconnects stop repairing it', async () => {
    // 3 is hidden: the live repair of 3 comes back empty with hasMore false. Without stepping the mark
    // over it, every later reconnect would resume from 3 and replay everything after it.
    const { client, delivered } = await openClient();
    let socket = FakeSocket.latest;

    socket.push('evt.message', message('c1', 1));
    socket.push('evt.message', message('c1', 2));
    await until(() => delivered.length === 2);
    socket.push('evt.message', message('c1', 4));
    await until(() => socket.requestsTo('msg.sync').length > 0);
    const repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, 3);
    assert.equal(repair.body.toSeq, 3);
    socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: [], maxSeq: 4, hasMore: false });
    await until(() => delivered.length === 3);

    for (let round = 0; round < 2; round++) {
      socket = await reconnect();
      assert.equal(client.deliveredSeq('c1'), 4);
      socket.replyLatest('conn.sync', {
        conversations: [{ conversationId: 'c1', maxSeq: 4, updatedAt: 1767225600000 }],
        gapsFrom: {},
        hasMore: false,
      });
      await new Promise((resolve) => setTimeout(resolve, 40));
      assert.equal(socket.requestsTo('msg.sync').length, 0, `reconnect ${round + 1} repaired again`);
    }

    assert.deepEqual(delivered.map((m) => m.seq), [1, 2, 4]);
  });

  it('resumes from a skipped-to position, not from before the declined range', async () => {
    const { client, delivered, reloads } = await openClient({ maxAutoRepairSeq: 10 });
    let socket = FakeSocket.latest;

    socket.push('evt.message', message('c1', 1));
    await until(() => delivered.length === 1);
    socket.push('evt.message', message('c1', 500));
    await until(() => delivered.length === 2);
    assert.deepEqual(reloads, ['c1']);

    socket = await reconnect();
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 502, updatedAt: 1767225600000 }],
      gapsFrom: { c1: 500 },
      hasMore: false,
    });

    // The skip committed 499; 500 was handed over and is the mark. The baseline is max(499, 500), so
    // the self-computed range starts at 501 and beats the server's gapsFrom of 500 (CONTRACT §5.6
    // step 4). Until 2026-12-20 this asserted fromSeq 500 — 500 handed over a second time.
    await until(() => socket.requestsTo('msg.sync').length > 0);
    const repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, 501);
    assert.equal(repair.body.toSeq, 502);
    assert.equal(client.committedSeq('c1'), 499);
  });
});

describe('the received mark', () => {
  async function loaded(initial?: { convSeqs: Record<string, number>; conversationCursor: number }) {
    const store = new RecordingCursorStore(initial);
    const cursors = new ImCursors(store, { onWarn: () => {} });
    await cursors.load();
    return { cursors, store };
  }

  it('starts at the first seq received and only moves contiguously', async () => {
    const { cursors, store } = await loaded();

    cursors.markDelivered('c1', 7);
    assert.equal(cursors.receivedSeq('c1'), 7);
    cursors.markDelivered('c1', 8);
    cursors.markDelivered('c1', 10);
    assert.equal(cursors.receivedSeq('c1'), 8, 'a seq past a hole does not move it');
    assert.equal(cursors.deliveredSeq('c1'), 10);
    assert.equal(cursors.knows('c1'), true);

    // A range the server answered in full steps over seqs it did not return (hidden ones)...
    cursors.markRangeReceived('c1', 9, 10);
    assert.equal(cursors.receivedSeq('c1'), 10);
    // ...but a range above a real hole does not.
    cursors.markRangeReceived('c1', 12, 20);
    assert.equal(cursors.receivedSeq('c1'), 10);

    // Memory only: never written, never reported.
    assert.deepEqual(cursors.snapshot().convSeqs, {});
    assert.deepEqual(store.saves, []);
  });

  it('survives the reconnect reset, and becomes the delivered position for a never-committed conversation', async () => {
    const { cursors } = await loaded();

    cursors.markDelivered('c1', 1);
    cursors.markDelivered('c1', 2);
    cursors.markDelivered('c1', 4);
    cursors.resetDeliveredToBaseline();

    assert.equal(cursors.deliveredSeq('c1'), 2);
    assert.equal(cursors.receivedSeq('c1'), 2);
    assert.equal(cursors.baselineSeq('c1'), 2);
    assert.equal(cursors.knows('c1'), true);
  });

  it('resets a committed conversation to the mark as well, not back to committedSeq', async () => {
    // CONTRACT §5.2(2), rule A: one baseline for every conversation. Until 2026-12-20 a committed
    // conversation reset to committedSeq (3 here) and handed 4 and 5 over again on every reconnect.
    const { cursors } = await loaded({ convSeqs: { c1: 3 }, conversationCursor: 0 });

    cursors.markDelivered('c1', 4);
    cursors.markDelivered('c1', 5);
    cursors.markDelivered('c1', 7);
    assert.equal(cursors.receivedSeq('c1'), 5);
    cursors.resetDeliveredToBaseline();

    assert.equal(cursors.deliveredSeq('c1'), 5, 'max(committedSeq, mark) — and never past the hole at 6');
    assert.equal(cursors.baselineSeq('c1'), 5);
    assert.equal(cursors.committedSeq('c1'), 3, 'the reset commits nothing');
  });

  it('is moved by skipTo', async () => {
    const { cursors } = await loaded();

    cursors.markDelivered('c1', 1);
    cursors.skipTo('c1', 100);
    assert.equal(cursors.receivedSeq('c1'), 100);
    cursors.markDelivered('c1', 101);
    assert.equal(cursors.receivedSeq('c1'), 101);
  });

  it('is moved by adopt, and an adoption at zero owes everything from 1', async () => {
    const { cursors } = await loaded();

    await cursors.adopt('c1', 50);
    assert.equal(cursors.receivedSeq('c1'), 50);
    cursors.markDelivered('c1', 52);
    assert.equal(cursors.receivedSeq('c1'), 50);
    cursors.markDelivered('c1', 51);
    assert.equal(cursors.receivedSeq('c1'), 51);

    await cursors.adopt('empty', 0);
    assert.equal(cursors.knows('empty'), true);
    cursors.markDelivered('empty', 2);
    assert.equal(cursors.receivedSeq('empty'), 0, '1 is still owed');
    cursors.markDelivered('empty', 1);
    cursors.markDelivered('empty', 2);
    assert.equal(cursors.receivedSeq('empty'), 2);
    assert.equal(cursors.baselineSeq('empty'), 2);
  });

  it('does not make a conversation known before anything is received', async () => {
    const { cursors } = await loaded();
    assert.equal(cursors.knows('c1'), false);
    assert.equal(cursors.baselineSeq('c1'), 0);
  });
});
