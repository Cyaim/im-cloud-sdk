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
    assert.deepEqual(socket.requestsTo('conn.sync')[0]!.body.convSeqs, {}, 'never committed, never reported');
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

    // Not adopted: the application still owns every commit for this conversation.
    assert.equal(client.committedSeq('c1'), 0);
    assert.equal(store.saves.some((s) => 'c1' in s.convSeqs), false);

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

  it('does not move the mark past a page that returned nothing but said hasMore', async () => {
    // An all-hidden page falls back to `page.maxSeq` for its next cursor, and that is the
    // conversation's maximum, not how far the page scanned. Moving the mark to it would step over
    // seqs nobody has read; leaving it costs one more repair on the next reconnect.
    const { client, delivered } = await openClient();
    let socket = FakeSocket.latest;

    socket.push('evt.message', message('c1', 1));
    socket.push('evt.message', message('c1', 2));
    await until(() => delivered.length === 2);

    socket = await reconnect();
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 10, updatedAt: 1767225600000 }],
      gapsFrom: {},
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length > 0);
    const repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, 3);
    socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: [], maxSeq: 10, hasMore: true });
    await new Promise((resolve) => setTimeout(resolve, 40));

    socket = await reconnect();
    assert.equal(client.deliveredSeq('c1'), 2, 'the mark stayed below what was never read');
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 10, updatedAt: 1767225600000 }],
      gapsFrom: {},
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length > 0);
    assert.equal(socket.requestsTo('msg.sync')[0]!.body.fromSeq, 3);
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
    // The snapshot holds {c1: 0}; this process first receives 5, so there is no received mark (only
    // seq 1 could start one). The reconnect resets deliveredSeq to 0, and at 0 the live path does no
    // gap detection, so 13 arriving while conn.sync is pending pushes it to 13. Judging the resume's
    // repair of 1..12 by deliveredSeq would drop all of it, and the window's full answer would then
    // move the mark to 12 — 1..4 and 6..12 lost for good.
    const store = new RecordingCursorStore({ convSeqs: { c1: 0 }, conversationCursor: 0 });
    const { client, delivered } = await openClient({ cursorStore: store });
    let socket = FakeSocket.latest;

    socket.push('evt.message', message('c1', 5));
    await until(() => delivered.length === 1);

    socket = await reconnect();
    socket.push('evt.message', message('c1', 13));
    await until(() => delivered.length === 2);
    assert.equal(socket.requestsTo('msg.sync').length, 0, 'at deliveredSeq 0 there is no live gap check');

    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 12, updatedAt: 1767225600000 }],
      gapsFrom: {},
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length > 0);
    let repair = socket.requestsTo('msg.sync')[0]!;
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

  it('keeps the committed conversation repair judging duplicates by deliveredSeq', async () => {
    // The same live-hole sequence on a conversation that HAS committed (3). Its duplicate test is
    // unchanged: the resume repair of 4..12 hands over only what is above deliveredSeq (12), so
    // 4..11 wait for the next reconnect — which resets to committedSeq and gets them from gapsFrom.
    const store = new RecordingCursorStore({ convSeqs: { c1: 3 }, conversationCursor: 0 });
    const { delivered } = await openClient({ cursorStore: store });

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
    let repair = socket.requestsTo('msg.sync')[1]!;
    assert.equal(repair.body.fromSeq, 4);
    socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: window, maxSeq: 12, hasMore: false });
    await new Promise((resolve) => setTimeout(resolve, 40));
    assert.deepEqual(delivered.map((m) => m.seq), [12], 'committed semantics: judged by deliveredSeq');

    socket = await reconnect();
    socket.replyLatest('conn.sync', {
      conversations: [{ conversationId: 'c1', maxSeq: 12, updatedAt: 1767225600000 }],
      gapsFrom: { c1: 4 },
      hasMore: false,
    });
    await until(() => socket.requestsTo('msg.sync').length > 0);
    repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, 4);
    socket.reply(repair.id, 'msg.sync', { conversationId: 'c1', messages: window, maxSeq: 12, hasMore: false });
    await until(() => delivered.length === 10);
    assert.deepEqual(delivered.map((m) => m.seq), [12, 4, 5, 6, 7, 8, 9, 10, 11, 12]);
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

    await until(() => socket.requestsTo('msg.sync').length > 0);
    const repair = socket.requestsTo('msg.sync')[0]!;
    assert.equal(repair.body.fromSeq, 500);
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
    cursors.resetDeliveredToCommitted();

    assert.equal(cursors.deliveredSeq('c1'), 2);
    assert.equal(cursors.receivedSeq('c1'), 2);
    assert.equal(cursors.baselineSeq('c1'), 2);
    assert.equal(cursors.knows('c1'), true);
  });

  it('leaves a committed conversation resetting to committedSeq', async () => {
    const { cursors } = await loaded({ convSeqs: { c1: 3 }, conversationCursor: 0 });

    cursors.markDelivered('c1', 4);
    cursors.markDelivered('c1', 5);
    assert.equal(cursors.receivedSeq('c1'), 5);
    cursors.resetDeliveredToCommitted();

    assert.equal(cursors.deliveredSeq('c1'), 3, 'at-least-once redelivery past the commit is kept');
    assert.equal(cursors.baselineSeq('c1'), 3);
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
