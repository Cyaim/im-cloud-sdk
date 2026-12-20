/**
 * Test doubles for the cursor store and for opening a client against {@link FakeSocket}.
 *
 * The store double records every write rather than only the last one, because half of what
 * CONTRACT §5 specifies is *when* a write happens — adoption before the next `conn.sync` page,
 * nothing at all after a failed load — and a double that only kept the final state could not tell
 * a correct implementation from one that got there late.
 */

import { ImClient, type ImClientOptions, type ImTimers, withRepairTimers } from '../src/client.js';
import { emptySnapshot, type ImCursorSnapshot, type ImCursorStore } from '../src/cursors.js';
import type { ImMessage } from '../src/models.js';
import { FakeSocket, until } from './fake-socket.js';

export class RecordingCursorStore implements ImCursorStore {
  /** Every snapshot handed to `save`, in order. */
  readonly saves: ImCursorSnapshot[] = [];

  loadCount = 0;

  constructor(
    private readonly initial: ImCursorSnapshot = emptySnapshot(),
    private readonly loadFailure: Error | null = null,
  ) {}

  load(): ImCursorSnapshot {
    this.loadCount++;
    if (this.loadFailure) throw this.loadFailure;
    return structuredClone(this.initial);
  }

  save(snapshot: ImCursorSnapshot): void {
    this.saves.push(structuredClone(snapshot));
  }

  get last(): ImCursorSnapshot | undefined {
    return this.saves[this.saves.length - 1];
  }
}

/** A store whose `save` never settles until released, so a debounce can be observed mid-write. */
export class BlockingCursorStore implements ImCursorStore {
  readonly saves: ImCursorSnapshot[] = [];
  private release: (() => void) | null = null;

  load(): ImCursorSnapshot {
    return emptySnapshot();
  }

  save(snapshot: ImCursorSnapshot): Promise<void> {
    this.saves.push(structuredClone(snapshot));
    return new Promise<void>((resolve) => {
      this.release = resolve;
    });
  }

  finish(): void {
    this.release?.();
    this.release = null;
  }
}

/**
 * A fake clock for the same-connection repair retry (attached through the internal `withRepairTimers`). Nothing fires until a
 * test calls {@link advance}, so a failed repair in a test that does not care about the retry behaves
 * exactly as it did before the retry existed — deterministically, rather than racing a real 1 s timer.
 */
export class ManualTimers {
  now = 0;
  private nextId = 1;
  private readonly entries = new Map<number, { at: number; callback: () => void }>();

  setTimeout(callback: () => void, ms: number): unknown {
    const id = this.nextId++;
    this.entries.set(id, { at: this.now + ms, callback });
    return id;
  }

  clearTimeout(handle: unknown): void {
    this.entries.delete(handle as number);
  }

  /** Timers still waiting — a closed client must leave none behind. */
  get pending(): number {
    return this.entries.size;
  }

  /** Delays of the timers still waiting, from now. */
  get delays(): number[] {
    return [...this.entries.values()].map((entry) => entry.at - this.now);
  }

  /** Moves the clock and fires, in time order, everything now due. */
  advance(ms: number): void {
    this.now += ms;
    for (;;) {
      let due: [number, { at: number; callback: () => void }] | undefined;
      for (const candidate of this.entries) {
        if (candidate[1].at <= this.now && (!due || candidate[1].at < due[1].at)) due = candidate;
      }
      if (!due) return;
      this.entries.delete(due[0]);
      due[1].callback();
    }
  }
}

/**
 * What a test may override: the public options plus `timers`, the repair-retry clock. `timers` is not
 * an `ImClientOptions` field — it goes through the internal seam. Pass `timers: undefined` explicitly
 * for the real (default) timers.
 */
export type TestClientOptions = Partial<ImClientOptions> & { timers?: ImTimers };

export function clientOptions(overrides: TestClientOptions = {}): ImClientOptions {
  const { timers, ...rest } = overrides;
  const options = publicClientOptions(rest);
  if ('timers' in overrides && timers === undefined) return options;
  return withRepairTimers(options, timers ?? new ManualTimers());
}

function publicClientOptions(overrides: Partial<ImClientOptions>): ImClientOptions {
  return {
    endpoint: 'wss://im.test',
    appId: 'demo',
    userId: 'alice',
    token: 'token-1',
    deviceId: 'device-1',
    platform: 5,
    requestTimeoutMs: 300,
    cursorStore: new RecordingCursorStore(),
    webSocketImpl: FakeSocket as unknown as typeof WebSocket,
    // Write through, so a test asserting "the store has it" is asserting behaviour rather than
    // waiting out a timer. The debounce itself is covered separately.
    cursorFlushIntervalMs: 0,
    random: () => 0,
    ...overrides,
  };
}

/** Every client a test opened, so teardown can close them. See the note in gap-repair.test.ts. */
export const opened: ImClient[] = [];

export function closeAll(): void {
  while (opened.length) opened.pop()!.disconnect();
}

export interface OpenedClient {
  client: ImClient;
  delivered: ImMessage[];
  reloads: string[];
  errors: string[];
}

/**
 * Opens a client and settles the `conn.sync` that fires on every `open`, so a test starts from a
 * known cursor rather than racing the resume protocol.
 *
 * Pass `resume: null` to leave the first `conn.sync` unanswered — useful when the test wants to
 * drive the paging itself.
 */
export async function openClient(
  overrides: TestClientOptions = {},
  resume: unknown = { conversations: [], gapsFrom: {}, hasMore: false },
): Promise<OpenedClient> {
  const client = new ImClient(clientOptions(overrides));
  opened.push(client);

  const delivered: ImMessage[] = [];
  const reloads: string[] = [];
  const errors: string[] = [];

  client.onMessage((m) => delivered.push(m));
  client.onConversationNeedsReload((id) => reloads.push(id));
  client.onError((e) => errors.push(`${e.code}:${e.message}`));

  void client.connect();
  await until(() => FakeSocket.instances.length > 0);
  FakeSocket.latest.open();
  await until(() => client.state === 'open');

  if (resume !== null) {
    await until(() => FakeSocket.latest.requestsTo('conn.sync').length > 0);
    FakeSocket.latest.replyLatest('conn.sync', resume);
  }

  // Answered here for the same reason `conn.sync` is: the client sends it on every connect, so a
  // double that leaves it hanging leaves one pending request in every test. That is invisible until
  // a test counts pending entries or a scripted responder gets one call further along than it
  // expected — and then it fails somewhere that does not name the cause.
  // 与 conn.sync 同理：每次连接都会发，不答复就在每个用例里留下一条挂起的请求——
  // 它一直看不见，直到某个用例去数挂起项，或某个按脚本回应的替身多走了一步。
  await until(() => FakeSocket.latest.requestsTo('diag.logRequests').length > 0);
  FakeSocket.latest.replyLatest('diag.logRequests', []);

  return { client, delivered, reloads, errors };
}
