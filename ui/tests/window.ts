// The window without a browser: the stores, the real bridge and the
// components as vite compiles them, connected to an engine that the test
// plays. What the window sends is kept; what the engine says comes in as the
// socket brings it.
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { svelte } from '@sveltejs/vite-plugin-svelte';
import { createServer } from 'vite';

const UI = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

export interface TestWindow {
  /** A module of the window, by its path under src/lib. */
  load(module: string): Promise<any>;
  /** A component as it is drawn, as HTML. */
  draw(component: string, props?: object): Promise<string>;
  /** The engine says `message`. */
  say(message: object): void;
  /** The engine sends a binary frame (metering). */
  frame(bytes: ArrayBuffer): void;
  /** The commands the window has sent since the last call. */
  sent(): any[];
  /** The connection opens: the window asks for what it has to show. */
  connect(): void;
  /** The engine goes. The window's next try to reach it is not waited for. */
  disconnect(): void;
  close(): Promise<void>;
}

export async function openWindow(): Promise<TestWindow> {
  let socket: any;
  let kept: any[] = [];
  (globalThis as any).WebSocket = class {
    static readonly OPEN = 1;
    readyState = 1;
    constructor() { socket = this; }
    send(data: unknown) { if (typeof data === 'string') kept.push(JSON.parse(data)); }
    close() {}
  };
  (globalThis as any).window = Object.assign(new EventTarget(), { location: { search: '' } });
  const vite = await createServer({
    root: UI,
    configFile: false,
    logLevel: 'error',
    appType: 'custom',
    server: { middlewareMode: true, hmr: false, ws: false, watch: null },
    optimizeDeps: { noDiscovery: true },
    plugins: [svelte()],
    resolve: { alias: { $lib: path.resolve(UI, 'src/lib') } },
  });
  const load = (module: string) => vite.ssrLoadModule(`/src/lib/${module}`);
  // The parameters first: the bridge and they need each other.
  await load('stores/params.svelte.ts');
  // Through vite too: a second copy of Svelte would not know of the components' rendering.
  const { render } = await vite.ssrLoadModule('svelte/server');
  /** Without the timers the window starts in `what`: they would keep the test from ending. */
  const untimed = (what: () => void) => {
    const { setTimeout, setInterval } = globalThis;
    Object.assign(globalThis, { setTimeout: () => 0, setInterval: () => 0 });
    try {
      what();
    } finally {
      Object.assign(globalThis, { setTimeout, setInterval });
    }
  };
  return {
    load,
    draw: async (component, props = {}) => render((await load(`components/${component}.svelte`)).default, { props }).body,
    say: (message) => socket.onmessage({ data: JSON.stringify(message) }),
    frame: (bytes) => socket.onmessage({ data: bytes }),
    sent: () => { const now = kept; kept = []; return now; },
    connect: () => untimed(() => socket.onopen()),
    disconnect: () => untimed(() => socket.onclose()),
    close: () => vite.close(),
  };
}

/** The opening tag of the element `testid` in `html`; null: it is not drawn. */
export const tagOf = (html: string, testid: string): string | null =>
  new RegExp(`<[a-z]+[^>]*data-testid="${testid}"[^>]*>`).exec(html)?.[0] ?? null;

/** Whether the control `testid` is drawn and cannot be used. */
export function isOff(html: string, testid: string): boolean {
  const tag = tagOf(html, testid);
  if (!tag) throw new Error(`${testid} is not drawn`);
  return /\sdisabled(=|\s|>)/.test(tag);
}

/** The text between the tag of `testid` and the next tag. */
export const textOf = (html: string, testid: string): string | null =>
  new RegExp(`data-testid="${testid}"[^>]*>([^<]*)<`).exec(html)?.[1].trim() ?? null;
