<script lang="ts">
  import { onMount } from 'svelte';
  import { bridge, withEngineToken } from '$lib/bridge';
  import { paramStore, inLayer, meteringStore } from '$lib/stores/params.svelte';
  import { ride } from '$lib/utils/ride';

  // ── Types ──────────────────────────────────────────────────────
  interface TestCommand {
    cmd: string;
    action: string;
    text?: string;
    base64?: string; // of the file put_file gives
    selector?: string;
    testid?: string;
    label?: string;
    value?: number;
    points?: [number, number][];
    /** The points of a draw are pixels from the middle of the element, not shares of its size. */
    pixels?: boolean;
    key?: string;
    /** `key`: only press ('down') or only release ('up'); both without. */
    phase?: 'down' | 'up';
    /** `key`: keys held with it ('ctrl', 'shift', 'alt', 'meta'). */
    modifiers?: string[];
    /** `drag`: the control pressed and the one let go over. */
    drag_from?: string;
    drag_to?: string;
    note?: number;
    velocity?: number;
    drag_capture?: boolean;
    delta_y?: number;
    count?: number;
    notes?: number[];
    duration_ms?: number;
    commands?: TestCommand[];
    filter?: string;
    condition?: string;
    expected?: unknown;
    tolerance?: number;
    name?: string;
    note_name?: string;
    /** key_gesture: the heights on the key, 0 its bottom to 1 its top. */
    heights?: number[];
    seq?: number;
    scale?: number;
    frames?: number;
    interval_ms?: number;
    duration_ms_anim?: number;
    probe?: boolean;
    testids?: string[];
    valuetext?: boolean;
    /** `click`, `set_knob`, `select`, `key`: at once, without the cursor's way (a move while something is recorded). */
    instant?: boolean;
    /** `control_state`: the range, the step and the height of the controls as well. */
    reach?: boolean;
    /** `controls`: the first control of the page asked for. */
    offset?: number;
  }

  interface TestResult {
    action: string;
    ok: boolean;
    seq?: number;
    [key: string]: unknown;
  }

  // ── State ──────────────────────────────────────────────────────
  let cursorX = $state(0);
  let cursorY = $state(0);
  let cursorVisible = $state(false);
  let cursorClicking = $state(false);
  let trail = $state<{x: number; y: number; opacity: number}[]>([]);

  let isRecording = false;
  let recordedEvents: {action: string; ts: number; [k: string]: unknown}[] = [];
  let recordStartTime = 0;

  function recordEvent(data: {action: string; [k: string]: unknown}): void {
    if (isRecording) {
      recordedEvents.push({ ...data, ts: Date.now() - recordStartTime });
    }
  }

  let wsLog: Record<string, unknown>[] = [];
  let wsLogging = false;
  let wsLogFilter = '';
  let originalSendParam: typeof paramStore.send | null = null;
  let originalSendExact: typeof paramStore.sendExact | null = null;
  let originalSendMidi: typeof bridge.sendMidi | null = null;

  // ── Helpers ────────────────────────────────────────────────────
  // When a command came and when its answer went, by the clock of the machine, and how long the page stood still in
  // between: an answer that comes late was held up here, or on one of the two ways (#539).
  const BEAT_MS = 100;
  const cameAt = new Map<number, number>();
  let lastBeat = Date.now();
  let stood: { until: number; ms: number }[] = [];

  function beat(): void {
    const now = Date.now();
    if (now - lastBeat > 3 * BEAT_MS) stood = [...stood.slice(-49), { until: now, ms: now - lastBeat }];
    lastBeat = now;
  }

  function sendResult(result: TestResult): void {
    beat();
    const came = result.seq === undefined ? undefined : cameAt.get(result.seq);
    if (came !== undefined) cameAt.delete(result.seq!);
    bridge.sendTestResult({ ...result, times: { came, answered: Date.now(), stood } });
  }

  function sendOk(action: string, extra: Record<string, unknown> = {}, seq?: number): void {
    sendResult({ action, ok: true, seq, ...extra });
  }

  function sendError(action: string, error: string, seq?: number): void {
    sendResult({ action, ok: false, error, seq });
  }

  // The window's control server takes only who brings the window's token.
  // Its port comes as ?ctl= (#623, one per
  // instance); 9099 when the page was not told.
  function localControlPort(): number {
    const port = Number(new URLSearchParams(window.location.search).get('ctl'));
    return Number.isInteger(port) && port > 0 && port < 65536 ? port : 9099;
  }

  async function sendLocalControlCommand(command: Record<string, unknown>): Promise<Record<string, unknown>> {
    return await new Promise((resolve, reject) => {
      const ws = new WebSocket(withEngineToken(`ws://127.0.0.1:${localControlPort()}/`, window.location.search));
      let settled = false;
      const timer = setTimeout(() => {
        if (settled) return;
        settled = true;
        try { ws.close(); } catch { /* ignore */ }
        reject(new Error('Local UI control timeout'));
      }, 10000);

      ws.onopen = () => {
        ws.send(JSON.stringify(command));
      };

      ws.onmessage = (event) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        try {
          resolve(JSON.parse(String(event.data)) as Record<string, unknown>);
        } catch (e) {
          reject(e);
        } finally {
          try { ws.close(); } catch { /* ignore */ }
        }
      };

      ws.onerror = () => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        reject(new Error('Local UI control websocket error'));
      };

      ws.onclose = () => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        reject(new Error('Local UI control websocket closed before reply'));
      };
    });
  }

  /** Wait for DOM to settle after an action (MutationObserver + 100ms min). */
  function waitForDom(): Promise<void> {
    return new Promise((resolve) => {
      let settled = false;
      const timer = setTimeout(() => {
        settled = true;
        observer.disconnect();
        resolve();
      }, 150); // 100ms min + 50ms buffer

      const observer = new MutationObserver(() => {
        // Reset timer on every mutation — wait 80ms after last mutation
        if (!settled) {
          clearTimeout(timer);
          setTimeout(() => {
            settled = true;
            observer.disconnect();
            resolve();
          }, 80);
        }
      });

      observer.observe(document.body, {
        childList: true,
        subtree: true,
        attributes: true,
      });
    });
  }

  /** Find element by text content (buttons, tabs, options). */
  function findByText(text: string): HTMLElement | null {
    const candidates = document.querySelectorAll(
      'button, [role="tab"], [role="radio"], [role="option"], a, label, select option'
    );
    for (const el of candidates) {
      if (el.textContent?.trim() === text) return el as HTMLElement;
    }
    return null;
  }

  // ── Cursor Animation ───────────────────────────────────────────

  async function moveCursorTo(el: HTMLElement, click = true): Promise<void> {
    const rect = el.getBoundingClientRect();
    const targetX = rect.left + rect.width / 2;
    const targetY = rect.top + rect.height / 2;
    // Add current position to trail (keep up to 12 points for smooth line)
    if (cursorVisible) {
      trail = [{ x: cursorX, y: cursorY, opacity: 0.7 }, ...trail.slice(0, 11)];
    }
    cursorX = targetX;
    cursorY = targetY;
    cursorVisible = true;
    cursorClicking = false;
    await new Promise(r => setTimeout(r, 250));
    // Click flash with ripple
    if (click) {
      cursorClicking = true;
      await new Promise(r => setTimeout(r, 200));
      cursorClicking = false;
    }
    // Fade trail
    trail = trail.map((t, i) => ({ ...t, opacity: 0.6 - i * 0.05 })).filter(t => t.opacity > 0.02);
  }

  async function moveCursorToPoint(x: number, y: number): Promise<void> {
    if (cursorVisible) {
      trail = [{ x: cursorX, y: cursorY, opacity: 0.5 }, ...trail.slice(0, 15)];
    }
    cursorX = x;
    cursorY = y;
    cursorVisible = true;
  }

  // ── Action Handlers ────────────────────────────────────────────

  async function handleClick(cmd: TestCommand): Promise<void> {
    let el: HTMLElement | null = null;
    if (cmd.testid) el = document.querySelector(`[data-testid="${cmd.testid}"]`);
    if (!el && cmd.selector) el = document.querySelector(cmd.selector);
    if (!el && cmd.text) el = findByText(cmd.text);
    if (!el) return sendError('click', `Element not found: ${cmd.testid || cmd.text || cmd.selector}`, cmd.seq);
    if (!cmd.instant) await moveCursorTo(el);
    el.click();
    if (!cmd.instant) await waitForDom();
    recordEvent({ action: 'click', text: cmd.text, selector: cmd.selector });
    sendOk('click', { text: cmd.text, selector: cmd.selector }, cmd.seq);
  }

  // A double click as the pointer gives it: the knobs and sliders go to the
  // engine's default on one (#539 A22), which the harness could not reach.
  async function handleDblClick(cmd: TestCommand): Promise<void> {
    let el: HTMLElement | null = null;
    if (cmd.testid) el = document.querySelector(`[data-testid="${cmd.testid}"]`);
    if (!el && cmd.selector) el = document.querySelector(cmd.selector);
    if (!el) return sendError('dblclick', `Element not found: ${cmd.testid || cmd.selector}`, cmd.seq);
    await moveCursorTo(el);
    const rect = el.getBoundingClientRect();
    const at = { bubbles: true, cancelable: true, clientX: rect.left + rect.width / 2, clientY: rect.top + rect.height / 2 };
    el.dispatchEvent(new MouseEvent('dblclick', { ...at, detail: 2 }));
    await waitForDom();
    recordEvent({ action: 'dblclick', testid: cmd.testid, selector: cmd.selector });
    sendOk('dblclick', { testid: cmd.testid }, cmd.seq);
  }

  // Text into a field as typing puts it there: the value, then an input
  // event (what bind:value listens to). Names of presets (#540).
  async function handleFill(cmd: TestCommand): Promise<void> {
    const el = cmd.testid ? document.querySelector(`[data-testid="${cmd.testid}"]`) : null;
    if (!(el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement)) {
      return sendError('fill', `Field not found: ${cmd.testid}`, cmd.seq);
    }
    await moveCursorTo(el);
    el.focus();
    el.value = cmd.text ?? '';
    el.dispatchEvent(new Event('input', { bubbles: true }));
    el.dispatchEvent(new Event('change', { bubbles: true }));
    await waitForDom();
    recordEvent({ action: 'fill', testid: cmd.testid, text: cmd.text });
    sendOk('fill', { testid: cmd.testid }, cmd.seq);
  }

  /** Give a file field or a place to drop files on a file, as the desktop does (no test can work its chooser). */
  async function handlePutFile(cmd: TestCommand): Promise<void> {
    const el = cmd.testid ? document.querySelector<HTMLElement>(`[data-testid="${cmd.testid}"]`) : null;
    if (!el) return sendError('put_file', `Not found: ${cmd.testid}`, cmd.seq);
    if (!cmd.name) return sendError('put_file', 'put_file requires a name', cmd.seq);
    const content = cmd.base64 !== undefined ? Uint8Array.from(atob(cmd.base64), (c) => c.charCodeAt(0)) : (cmd.text ?? '');
    const held = new DataTransfer();
    held.items.add(new File([content], cmd.name));
    if (el instanceof HTMLInputElement && el.type === 'file') {
      el.files = held.files;
      el.dispatchEvent(new Event('change', { bubbles: true }));
    } else {
      // A place that takes files says so by keeping the browser from its own way with them.
      const drag = (type: string) => !el.dispatchEvent(new DragEvent(type, { bubbles: true, cancelable: true, dataTransfer: held }));
      if (!drag('dragover')) return sendError('put_file', `Takes no files: ${cmd.testid}`, cmd.seq);
      drag('drop');
    }
    await waitForDom();
    recordEvent({ action: 'put_file', testid: cmd.testid, text: cmd.name });
    sendOk('put_file', { testid: cmd.testid, name: cmd.name }, cmd.seq);
  }

  /** The control sets it, as a turn of it would: its own range, its own steps, its own parameter. The value used to
   *  be sent from here as well, to the parameter the control names, and what the control itself sent was never seen. */
  function turnTo(el: HTMLElement, value: number): boolean {
    if (!el.dispatchEvent(new CustomEvent('testsetvalue', { detail: value, bubbles: false, cancelable: true }))) return true;
    if (!(el instanceof HTMLInputElement && el.type === 'range' && !el.disabled)) return false;
    // A plain slider (the amount of a mod route): the browser holds it to its range and steps, as under the hand.
    el.value = String(value);
    el.dispatchEvent(new Event('input', { bubbles: true }));
    el.dispatchEvent(new Event('change', { bubbles: true }));
    return true;
  }

  async function handleSetKnob(cmd: TestCommand): Promise<void> {
    if ((!cmd.label && !cmd.testid) || cmd.value === undefined) {
      return sendError('set_knob', 'set_knob requires (label or testid) and value', cmd.seq);
    }
    // Find the knob by data-testid (preferred) or aria-label (fallback)
    let el: HTMLElement | null = null;
    if (cmd.testid) el = document.querySelector(`[data-testid="${cmd.testid}"]`);
    if (!el && cmd.label) el = document.querySelector(`[aria-label="${cmd.label}"]`);
    if (!el) return sendError('set_knob', `Knob not found: "${cmd.testid || cmd.label}"`, cmd.seq);
    if (!cmd.instant) await moveCursorTo(el);

    if (!turnTo(el, cmd.value)) return sendError('set_knob', `Takes no value: "${cmd.testid || cmd.label}"`, cmd.seq);

    if (!cmd.instant) await waitForDom();
    recordEvent({ action: 'set_knob', label: cmd.label, value: cmd.value });
    // What the control made of it, within its range and steps, is the engine's to say (sync_params).
    sendOk('set_knob', { label: cmd.label, asked: cmd.value }, cmd.seq);
  }

  async function handleSelect(cmd: TestCommand): Promise<void> {
    if ((!cmd.label && !cmd.testid) || cmd.value === undefined) {
      return sendError('select', 'select requires (label or testid) and value', cmd.seq);
    }
    let found: HTMLSelectElement | null = null;
    // Try data-testid first (most reliable)
    if (cmd.testid) {
      found = document.querySelector(`[data-testid="${cmd.testid}"]`) as HTMLSelectElement;
    }
    // Fallback: aria-label
    if (!found) {
      const selects = document.querySelectorAll('select');
      for (const sel of selects) {
        if (sel.getAttribute('aria-label') === cmd.label ||
            sel.closest(`[aria-label="${cmd.label}"]`)) {
          found = sel;
          break;
        }
      }
      // Fallback: find by preceding label text
      if (!found) {
        for (const sel of selects) {
          const prev = sel.previousElementSibling;
          if (prev?.textContent?.trim() === cmd.label) {
            found = sel;
            break;
          }
        }
      }
    }
    if (!found) return sendError('select', `Select not found: "${cmd.testid || cmd.label}"`, cmd.seq);

    // Some choices are a group of buttons and not a <select> (the quality
    // tier: ECO / HIGH / ULTRA). They are chosen by clicking the button whose
    // text is the value, or by position for a numeric value. Without this the
    // command failed on `found.options` and took the whole batch with it.
    if (!(found instanceof HTMLSelectElement)) {
      const group = found as HTMLElement;
      const buttons = Array.from(group.querySelectorAll<HTMLElement>('button, [role="radio"]'));
      const want = String(cmd.value).trim().toLowerCase();
      let target = buttons.find((b) => b.textContent?.trim().toLowerCase() === want);
      if (!target && /^\d+$/.test(want)) target = buttons[Number(want)];
      if (!target) {
        return sendError('select', `No option "${cmd.value}" in "${cmd.testid || cmd.label}"`, cmd.seq);
      }
      if (!cmd.instant) await moveCursorTo(target);
      target.click();
      if (!cmd.instant) await waitForDom();
      recordEvent({ action: 'select', label: cmd.label, value: cmd.value });
      return sendOk('select', { label: cmd.label, value: cmd.value }, cmd.seq);
    }

    // Move cursor to dropdown before changing value
    if (!cmd.instant) await moveCursorTo(found);

    // Find option by text content OR by value
    let matched = false;
    for (const opt of found.options) {
      if (opt.textContent?.trim() === String(cmd.value) || opt.value === String(cmd.value)) {
        found.value = opt.value;
        matched = true;
        break;
      }
    }
    // A value the list does not have would leave it empty, and what listens to it would send no number at all.
    if (!matched) return sendError('select', `No option "${cmd.value}" in "${cmd.testid || cmd.label}"`, cmd.seq);
    found.dispatchEvent(new Event('change', { bubbles: true }));
    if (!cmd.instant) await waitForDom();
    recordEvent({ action: 'select', label: cmd.label, value: cmd.value });
    sendOk('select', { label: cmd.label, value: cmd.value }, cmd.seq);
  }

  async function handleDraw(cmd: TestCommand): Promise<void> {
    if (!cmd.points || cmd.points.length < 2) {
      return sendError('draw', 'draw requires points array with >= 2 entries', cmd.seq);
    }
    let canvas: HTMLElement | null = null;
    if (cmd.testid) canvas = document.querySelector(`[data-testid="${cmd.testid}"]`);
    if (!canvas) canvas = document.querySelector('.draw-canvas');
    if (!canvas) return sendError('draw', 'Draw canvas not found', cmd.seq);

    const rect = canvas.getBoundingClientRect();
    // The middle of a point stays where it is while the point grows or shrinks; its size does not.
    const points = cmd.pixels
      ? cmd.points.map(([x, y]) => [0.5 + x / rect.width, 0.5 + y / rect.height])
      : cmd.points;

    // pointerdown on first point + cursor
    const [x0, y0] = points[0];
    const cx0 = rect.left + x0 * rect.width;
    const cy0 = rect.top + y0 * rect.height;
    await moveCursorToPoint(cx0, cy0);
    canvas.dispatchEvent(new PointerEvent('pointerdown', {
      clientX: cx0, clientY: cy0, bubbles: true, pointerId: 1,
    }));

    // pointermove for remaining points + cursor trail
    for (let i = 1; i < points.length; i++) {
      const [x, y] = points[i];
      const cx = rect.left + x * rect.width;
      const cy = rect.top + y * rect.height;
      await moveCursorToPoint(cx, cy);
      canvas.dispatchEvent(new PointerEvent('pointermove', {
        clientX: cx, clientY: cy, bubbles: true, pointerId: 1,
      }));
    }

    // pointerup
    canvas.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, pointerId: 1 }));
    await waitForDom();
    recordEvent({ action: 'draw', points: cmd.points });
    sendOk('draw', { point_count: points.length }, cmd.seq);
  }

  function handleKey(cmd: TestCommand): void {
    if (!cmd.key) return sendError('key', 'key requires key string', cmd.seq);
    // A key goes to the control that has the keyboard, as a real one does.
    // With a testid that control is given the keyboard first; without one
    // the key goes to the document, where the shortcuts listen.
    let target: EventTarget = document;
    if (cmd.testid) {
      const control = document.querySelector<HTMLElement>(`[data-testid="${cmd.testid}"]`);
      if (!control) return sendError('key', `Control not found: "${cmd.testid}"`, cmd.seq);
      control.focus();
      target = control;
    }
    // The physical key as well: what was struck is released by it.
    const code = /^[a-z]$/i.test(cmd.key) ? `Key${cmd.key.toUpperCase()}` : cmd.key;
    // Held with it: Ctrl with + changes the size of the UI, shift makes the
    // steps of the drawn controls finer.
    const mods = cmd.modifiers ?? [];
    const held = {
      ctrlKey: mods.includes('ctrl'), shiftKey: mods.includes('shift'),
      altKey: mods.includes('alt'), metaKey: mods.includes('meta'),
    };
    if (cmd.phase !== 'up') {
      target.dispatchEvent(new KeyboardEvent('keydown', { key: cmd.key, code, ...held, bubbles: true, cancelable: true }));
    }
    if (cmd.phase !== 'down') {
      setTimeout(() => {
        // The control may have been moved in the meantime; the one that has the keyboard gets the release.
        const now = cmd.testid ? (document.activeElement ?? document) : document;
        now.dispatchEvent(new KeyboardEvent('keyup', { key: cmd.key, code, ...held, bubbles: true }));
      }, cmd.phase === 'up' ? 0 : 50);
    }
    if (cmd.instant) return sendOk('key', { key: cmd.key, focused: document.activeElement?.getAttribute('data-testid') ?? null }, cmd.seq);
    // What has the keyboard once the UI has done what the key asked for
    // (a control that was moved is put in its new place, and given the
    // keyboard back, after this function returns).
    void waitForDom().then(() => {
      sendOk('key', { key: cmd.key!, focused: document.activeElement?.getAttribute('data-testid') ?? null }, cmd.seq);
    });
  }

  /** Press the pointer on one control and let it go over another, as a hand does. */
  // The wheel over a control (the EQ's Q on its point): `delta_y` as a real
  // wheel gives it, negative up; `count` notches.
  function handleWheel(cmd: TestCommand): void {
    const el = document.querySelector<HTMLElement>(`[data-testid="${cmd.testid}"]`);
    if (!el) return sendError('wheel', `Control not found: "${cmd.testid}"`, cmd.seq);
    const r = el.getBoundingClientRect();
    const n = Math.max(1, Math.round(cmd.count ?? 1));
    for (let i = 0; i < n; i++) {
      el.dispatchEvent(new WheelEvent('wheel', { deltaY: cmd.delta_y ?? -100, clientX: r.left + r.width / 2, clientY: r.top + r.height / 2, bubbles: true, cancelable: true }));
    }
    void waitForDom().then(() => sendOk('wheel', { testid: cmd.testid!, count: n }, cmd.seq));
  }

  function handleDrag(cmd: TestCommand): void {
    const from = document.querySelector<HTMLElement>(`[data-testid="${cmd.drag_from}"]`);
    const to = document.querySelector<HTMLElement>(`[data-testid="${cmd.drag_to}"]`);
    if (!from || !to) return sendError('drag', `Control not found: "${from ? cmd.drag_to : cmd.drag_from}"`, cmd.seq);
    const a = from.getBoundingClientRect();
    const b = to.getBoundingClientRect();
    const at = (x: number, y: number, buttons: number) => ({
      bubbles: true, cancelable: true, clientX: x, clientY: y, pointerId: 1, pointerType: 'mouse', isPrimary: true, button: 0, buttons,
    });
    const bx = b.left + b.width / 2;
    const by = b.top + b.height / 2;
    from.dispatchEvent(new PointerEvent('pointerdown', at(a.left + a.width / 2, a.top + a.height / 2, 1)));
    // The browser sends move and release to what is under the pointer; a
    // control that took the pointer (setPointerCapture: a knob, a slider)
    // gets them itself (`drag_capture`).
    const under = cmd.drag_capture ? from : (document.elementFromPoint(bx, by) ?? to);
    under.dispatchEvent(new PointerEvent('pointermove', at(bx, by, 1)));
    under.dispatchEvent(new PointerEvent('pointerup', at(bx, by, 0)));
    // What lay under the release point: a target outside its scrolled box is not hit there.
    const hit = document.elementFromPoint(bx, by)?.closest<HTMLElement>('[data-testid]')?.dataset.testid ?? null;
    void waitForDom().then(() => sendOk('drag', { from: cmd.drag_from!, to: cmd.drag_to!, under: hit }, cmd.seq));
  }

  async function handleNoteViaUi(cmd: TestCommand): Promise<void> {
    const noteName = (cmd as any).note_name ?? 'C4';
    const dur = cmd.duration_ms ?? 1000;
    const key = document.querySelector(`button.key[aria-label="${noteName}"]`) as HTMLElement;
    if (!key) return sendError('note_via_ui', `Key not found: "${noteName}"`, cmd.seq);
    await moveCursorTo(key);
    const rect = key.getBoundingClientRect();
    const cx = rect.left + rect.width / 2;
    const cy = rect.top + rect.height / 2;
    key.dispatchEvent(new PointerEvent('pointerdown', { clientX: cx, clientY: cy, bubbles: true }));
    await new Promise(r => setTimeout(r, dur));
    key.dispatchEvent(new PointerEvent('pointerup', { clientX: cx, clientY: cy, bubbles: true }));
    recordEvent({ action: 'note_via_ui', note_name: noteName, duration_ms: dur });
    sendOk('note_via_ui', { note_name: noteName, duration_ms: dur }, cmd.seq);
  }

  /** A held key of the screen keyboard and the pointer moved over it, from
   *  height to height (0 its bottom, 1 its top), then let go (#541). */
  async function handleKeyGesture(cmd: TestCommand): Promise<void> {
    const noteName = cmd.note_name ?? 'C4';
    const heights = cmd.heights ?? [0.5];
    const key = document.querySelector(`button.key[aria-label="${noteName}"]`) as HTMLElement | null;
    if (!key) return sendError('key_gesture', `Key not found: "${noteName}"`, cmd.seq);
    await moveCursorTo(key);
    const rect = key.getBoundingClientRect();
    const cx = rect.left + rect.width / 2;
    const yAt = (h: number) => rect.bottom - Math.max(0, Math.min(1, h)) * rect.height;
    key.dispatchEvent(new PointerEvent('pointerdown', { clientX: cx, clientY: yAt(heights[0]), bubbles: true }));
    for (const h of heights) {
      await new Promise((r) => setTimeout(r, 30));
      key.dispatchEvent(new PointerEvent('pointermove', { clientX: cx, clientY: yAt(h), bubbles: true }));
    }
    await new Promise((r) => setTimeout(r, 30));
    key.dispatchEvent(new PointerEvent('pointerup', { clientX: cx, clientY: yAt(heights[heights.length - 1]), bubbles: true }));
    recordEvent({ action: 'key_gesture', note_name: noteName, heights });
    sendOk('key_gesture', { note_name: noteName, count: heights.length }, cmd.seq);
  }

  function handleNoteOn(cmd: TestCommand): void {
    const note = cmd.note ?? 60;
    const vel = cmd.velocity ?? 100;
    bridge.sendNoteOn(note, vel);
    recordEvent({ action: 'note_on', note, velocity: vel });
    sendOk('note_on', { note, velocity: vel }, cmd.seq);
  }

  function handleNoteOff(cmd: TestCommand): void {
    const note = cmd.note ?? 60;
    bridge.sendNoteOff(note);
    recordEvent({ action: 'note_off', note });
    sendOk('note_off', { note }, cmd.seq);
  }

  function handleChord(cmd: TestCommand): void {
    if (!cmd.notes?.length) return sendError('chord', 'chord requires notes array', cmd.seq);
    const vel = cmd.velocity ?? 100;
    // One message: the notes begin in the same block.
    bridge.sendNotes(true, cmd.notes, vel);
    recordEvent({ action: 'chord', notes: cmd.notes, velocity: vel });
    sendOk('chord', { notes: cmd.notes, velocity: vel }, cmd.seq);
  }

  /** A take's notes, each at its time from one base (ws_server
   *  notes_plan): the UI hands the plan to the engine, as the engine path does,
   *  and every note lands on the same sample in every take. */
  function handleNotesPlan(cmd: TestCommand): void {
    const events = (cmd as unknown as { events?: unknown[] }).events;
    if (!Array.isArray(events) || events.length === 0) return sendError('notes_plan', 'notes_plan requires events', cmd.seq);
    bridge.sendCommand({ cmd: 'notes_plan', events });
    recordEvent({ action: 'notes_plan', count: events.length });
    sendOk('notes_plan', { count: events.length }, cmd.seq);
  }

  /** A control led through a take, `points` of [ms, value], and the take's notes (`events`, as in notes_plan), both from
   *  one moment by the clock of the page: sent one by one from outside, each value came as late as its own way was long.
   *  The answer says when each value really went. */
  async function handleRide(cmd: TestCommand): Promise<void> {
    const find = () => document.querySelector<HTMLElement>(`[data-testid="${cmd.testid}"]`);
    const { points } = cmd;
    if (!cmd.testid || !points?.length) return sendError('ride', 'ride requires testid and points', cmd.seq);
    let el = find();
    if (!el) return sendError('ride', `Knob not found: "${cmd.testid}"`, cmd.seq);
    const events = (cmd as unknown as { events?: unknown[] }).events;
    if (events?.length) bridge.sendCommand({ cmd: 'notes_plan', events });
    const went = await ride(points, (value) => {
      if (!el?.isConnected) el = find(); // its section was made anew
      return el !== null && turnTo(el, value);
    });
    if (went.length < points.length) return sendError('ride', `"${cmd.testid}" took ${went.length} of ${points.length} values`, cmd.seq);
    recordEvent({ action: 'ride', testid: cmd.testid, count: went.length });
    sendOk('ride', { testid: cmd.testid, went: went.map((ms) => Math.round(ms * 100) / 100) }, cmd.seq);
  }

  function handleChordOff(cmd: TestCommand): void {
    if (!cmd.notes?.length) return sendError('chord_off', 'chord_off requires notes array', cmd.seq);
    bridge.sendNotes(false, cmd.notes);
    recordEvent({ action: 'chord_off', notes: cmd.notes });
    sendOk('chord_off', { notes: cmd.notes }, cmd.seq);
  }

  function handleNoteHold(cmd: TestCommand): void {
    const note = cmd.note ?? 60;
    const vel = cmd.velocity ?? 100;
    const dur = cmd.duration_ms ?? 1000;
    bridge.sendNoteOn(note, vel);
    setTimeout(() => {
      bridge.sendNoteOff(note);
      sendOk('note_hold', { note, duration_ms: dur }, cmd.seq);
    }, dur);
  }

  async function handleSequence(cmd: TestCommand): Promise<void> {
    if (!cmd.commands?.length) return sendError('sequence', 'sequence requires commands array', cmd.seq);
    for (const sub of cmd.commands) {
      await dispatch(sub);
    }
    sendOk('sequence', { count: cmd.commands.length }, cmd.seq);
  }

  async function handleParallel(cmd: TestCommand): Promise<void> {
    if (!cmd.commands?.length) return sendError('parallel', 'parallel requires commands array', cmd.seq);
    const t0 = performance.now();
    await Promise.all(cmd.commands.map(sub => dispatch(sub)));
    const elapsed = Math.round(performance.now() - t0);
    sendOk('parallel', { count: cmd.commands.length, elapsed_ms: elapsed }, cmd.seq);
  }

  /** Build a hierarchical UI map from the DOM. Every element with aria-label,
   *  role, or meaningful class gets an entry with its bounding rect and properties. */
  function handleGetLayout(cmd: TestCommand): void {
    interface LayoutNode {
      tag: string;
      label?: string;
      role?: string;
      cls?: string;
      tid?: string;
      pid?: number;
      x: number; y: number; w: number; h: number;
      value?: string | number;
      active?: boolean;
      visible: boolean;
      children?: LayoutNode[];
    }

    function scanNode(el: Element, depth: number): LayoutNode | null {
      if (depth > 8) return null; // prevent infinite recursion
      const html = el as HTMLElement;
      const label = el.getAttribute('aria-label');
      const role = el.getAttribute('role');
      const testId = el.getAttribute('data-testid');
      const paramId = el.getAttribute('data-param-id');
      const cls = el.className && typeof el.className === 'string'
        ? el.className.split(' ').filter(c =>
            !c.startsWith('s-') && // skip Svelte hash classes
            c.length > 1
          ).join(' ')
        : '';

      // Skip elements without any identifying info (unless they have labeled children)
      const isIdentifiable = label || role || testId || (cls && /section|panel|row|strip|header|knob|slider|btn|tab|grid|canvas|keyboard/.test(cls));

      const rect = html.getBoundingClientRect();
      const visible = rect.width > 0 && rect.height > 0;

      // Scan children
      const children: LayoutNode[] = [];
      for (const child of el.children) {
        if (child instanceof HTMLElement && !child.hasAttribute('data-test-cursor')) {
          const cn = scanNode(child, depth + 1);
          if (cn) children.push(cn);
        }
      }

      // Include if this node is identifiable OR has identifiable children
      if (!isIdentifiable && children.length === 0) return null;

      const node: LayoutNode = {
        tag: el.tagName.toLowerCase(),
        x: Math.round(rect.left),
        y: Math.round(rect.top),
        w: Math.round(rect.width),
        h: Math.round(rect.height),
        visible,
      };

      if (label) node.label = label;
      if (role) node.role = role;
      if (cls) node.cls = cls;
      if (testId) node.tid = testId;
      if (paramId) node.pid = parseInt(paramId);

      // Extract value for interactive elements
      if (role === 'slider') {
        node.value = parseFloat(el.getAttribute('aria-valuenow') ?? '0');
      }
      if (el.tagName === 'SELECT') {
        node.value = (el as HTMLSelectElement).value;
      }
      if (el.getAttribute('aria-pressed')) {
        node.active = el.getAttribute('aria-pressed') === 'true';
      }
      if (el.getAttribute('aria-selected')) {
        node.active = el.getAttribute('aria-selected') === 'true';
      }
      if (el.classList.contains('active')) {
        node.active = true;
      }

      if (children.length > 0) node.children = children;

      return node;
    }

    const root = document.querySelector('main') ?? document.body;
    const tree = scanNode(root, 0);

    // Flatten to a simple map: label → {x, y, w, h, value, active, role}
    // This keeps the response small enough for WS broadcast
    const flat: Record<string, unknown> = {};
    function flatten(node: LayoutNode, parentLabel?: string): void {
      const key = node.label ?? node.role ?? node.cls?.split(' ')[0] ?? '';
      if ((key || node.tid) && node.visible) {
        const entry: Record<string, unknown> = {
          x: node.x, y: node.y, w: node.w, h: node.h,
        };
        if (node.value !== undefined) entry.v = node.value;
        if (node.active) entry.a = true;
        if (node.role) entry.r = node.role;
        if (parentLabel) entry.p = parentLabel;
        if (node.tid) entry.tid = node.tid;
        if (node.pid !== undefined) entry.pid = node.pid;
        // Primary key: aria-label (backwards compatible)
        if (key) flat[key] = entry;
        // Secondary key: data-testid (new, stable identifier)
        if (node.tid) flat[node.tid] = entry;
      }
      const myLabel = node.label ?? parentLabel;
      for (const child of node.children ?? []) {
        flatten(child, myLabel);
      }
    }
    if (tree) flatten(tree);

    sendOk('get_layout', { layout: flat, count: Object.keys(flat).length }, cmd.seq);
  }

  function handleGetState(_cmd: TestCommand): void {
    // Collect UI state from DOM
    const state: Record<string, unknown> = {};

    // Active drawer tab
    const activeTab = document.querySelector('[role="tab"][aria-selected="true"]');
    state.active_tab = activeTab?.textContent?.trim() ?? null;

    // All knob values
    const knobs: Record<string, number> = {};
    document.querySelectorAll('[role="slider"][aria-label]').forEach((el) => {
      const label = el.getAttribute('aria-label') ?? '';
      const val = parseFloat(el.getAttribute('aria-valuenow') ?? '0');
      if (label) knobs[label] = val;
    });
    state.knobs = knobs;
    // How often the engine's whole state has made the sections anew.
    state.full_sync_epoch = paramStore.fullSyncEpoch;
    // What the metering frames bring: how old the last is, and the largest
    // value of each oscillator's view (#540). A test of a display reads here
    // whether its data arrive at all.
    const oscWaves = meteringStore.oscWaves;
    state.metering = {
      age_ms: meteringStore.arrivedAt > 0 ? Math.round(performance.now() - meteringStore.arrivedAt) : null,
      osc_peaks: oscWaves ? oscWaves.map((w) => w.reduce((peak, v) => Math.max(peak, Math.abs(v)), 0)) : null,
    };

    // Active buttons (toggles, mode buttons)
    const activeButtons: string[] = [];
    document.querySelectorAll('button.active, [role="radio"][aria-checked="true"], [aria-pressed="true"]').forEach((el) => {
      const text = el.textContent?.trim();
      if (text) activeButtons.push(text);
    });
    state.active_buttons = activeButtons;

    // Select/dropdown values
    const selects: Record<string, string> = {};
    document.querySelectorAll('select[aria-label]').forEach((el) => {
      const sel = el as HTMLSelectElement;
      const label = sel.getAttribute('aria-label') ?? '';
      if (label) selects[label] = sel.value;
    });
    state.selects = selects;

    // Draw points (if draw canvas is active)
    // Read from the SVG path in draw-canvas
    const drawPath = document.querySelector('.draw-canvas path');
    if (drawPath) {
      state.has_draw_path = true;
      state.draw_path_d = drawPath.getAttribute('d')?.substring(0, 100) ?? '';
    }

    sendOk('get_state', { state }, _cmd.seq);
  }

  function handleAssert(cmd: TestCommand): void {
    if (!cmd.condition) return sendError('assert', 'assert requires condition', cmd.seq);

    let actual: unknown;
    let pass = false;

    switch (cmd.condition) {
      case 'tab_active': {
        const tab = document.querySelector('[role="tab"][aria-selected="true"]');
        actual = tab?.textContent?.trim() ?? null;
        pass = actual === cmd.expected;
        break;
      }
      case 'knob_value': {
        const knob = document.querySelector(`[role="slider"][aria-label="${cmd.label}"]`);
        actual = parseFloat(knob?.getAttribute('aria-valuenow') ?? 'NaN');
        const tol = cmd.tolerance ?? 0.01;
        pass = typeof actual === 'number' && typeof cmd.expected === 'number'
          && Math.abs(actual - cmd.expected) <= tol;
        break;
      }
      case 'element_visible': {
        const el = cmd.selector ? document.querySelector(cmd.selector) : null;
        actual = el ? el.getBoundingClientRect().width > 0 : false;
        pass = actual === true;
        break;
      }
      case 'element_exists': {
        const el = cmd.selector ? document.querySelector(cmd.selector) : null;
        actual = el !== null;
        pass = actual === true;
        break;
      }
      default:
        return sendError('assert', `Unknown condition: ${cmd.condition}`, cmd.seq);
    }

    if (pass) {
      sendOk('assert', { condition: cmd.condition, actual, expected: cmd.expected }, cmd.seq);
    } else {
      sendError('assert', `Assertion failed: ${cmd.condition} — expected ${JSON.stringify(cmd.expected)}, got ${JSON.stringify(actual)}`, cmd.seq);
    }
  }

  // What the named controls show right now. The layout stops at a depth of
  // eight (its answer has to fit one WebSocket message), so the controls of
  // the FX chain and the LFO never appear in it; this asks for them by id.
  /** What a person can work: the form controls, the drawn ones with a role, and the surfaces that take the pointer (they
   *  carry a parameter). Fields that only exist while something is typed, and the display's parts, are not among them. */
  const OPERABLE = 'button, select, input, textarea, [role="slider"], [role="spinbutton"], [role="switch"], [role="radio"], [role="option"], [role="gridcell"][data-testid], [data-param-id]';

  /** Every control in the window: what it is, which parameters it sets, and what it SHOWS. Nothing here is read from the
   *  parameter store: the suite that turns each control compares this with the engine, and the store would answer for
   *  both. `params` are the engine's numbers (the layer shown is in them). */
  function handleControls(cmd: TestCommand): void {
    const from = cmd.offset ?? 0;
    if (from === 0) taken = takeControls();
    // In pages: the engine hands on at most 64 KB a message. All pages come from the picture taken with the first.
    const page: Record<string, unknown>[] = [];
    let size = 0;
    for (const entry of taken.controls.slice(from)) {
      size += new TextEncoder().encode(JSON.stringify(entry)).length + 1;
      if (page.length > 0 && size > CONTROLS_PAGE_BYTES) break;
      page.push(entry);
    }
    sendOk('controls', { controls: page, total: taken.controls.length, twice: taken.twice }, cmd.seq);
  }

  const CONTROLS_PAGE_BYTES = 48 * 1024;
  let taken: { controls: Record<string, unknown>[]; twice: string[] } = { controls: [], twice: [] };

  function takeControls(): typeof taken {
    const numbers = (text: string | null): (number | string)[] | null =>
      text === null ? null : text.trim() === '' ? [] : text.trim().split(/\s+/).map((t) => (Number.isNaN(Number(t)) ? t : Number(t)));
    const number = (text: string | null): number | null => (text === null || text === '' ? null : parseFloat(text));
    const seen = new Map<string, number>();
    const controls: Record<string, unknown>[] = [];
    for (const el of document.querySelectorAll<HTMLElement | SVGElement>(OPERABLE)) {
      const testid = el.getAttribute('data-testid');
      if (testid !== null) seen.set(testid, (seen.get(testid) ?? 0) + 1);
      const role = el.getAttribute('role');
      const tag = el.tagName.toLowerCase();
      const ids = numbers(el.getAttribute('data-param-id')) as number[] | null;
      const exact = el.hasAttribute('data-param-exact');
      const pressed = el.getAttribute('aria-pressed') ?? el.getAttribute('aria-checked') ?? el.getAttribute('aria-selected');
      const off = numbers(el.getAttribute('data-off'));
      const sets = numbers(el.getAttribute('data-value'));
      const now = el.getAttribute('aria-valuenow');
      const shown = numbers(el.getAttribute('data-shown'));
      const box = el.getBoundingClientRect();
      const entry: Record<string, unknown> = {
        testid, tag, role, label: el.getAttribute('aria-label') ?? el.textContent?.trim().slice(0, 40) ?? '',
        params: (ids ?? []).map((id) => (exact ? id : inLayer(id))),
        // A toggle goes there and back, a choice stays when it is pressed again, `set` is a button without a state.
        kind: el instanceof HTMLSelectElement ? 'select'
          : off !== null ? 'toggle'
          : sets !== null && role !== 'gridcell' ? (pressed !== null ? 'choice' : 'set')
          : sets !== null ? 'route'
          // A handle of a curve shows its value too, but is dragged: what takes a value says its step.
          : (now !== null && el.hasAttribute('data-step')) || (el instanceof HTMLInputElement && (el.type === 'range' || el.type === 'number')) ? 'value'
          : (ids ?? []).length > 0 ? 'surface'
          : el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement ? 'field'
          : 'button',
        visible: el.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true }) && box.width > 0 && box.height > 0,
        disabled: el.hasAttribute('disabled') || el.getAttribute('aria-disabled') === 'true',
        x: box.left + box.width / 2, y: box.top + box.height / 2, w: box.width, h: box.height,
      };
      if (pressed !== null) entry.pressed = pressed === 'true';
      if (sets !== null) entry.sets = sets;
      if (off !== null) entry.off = off;
      // What it sets beside its own parameter, where the player expects it to (LINK brings the right time to the left).
      const moves = numbers(el.getAttribute('data-moves')) as number[] | null;
      if (moves !== null) entry.moves = moves.map((id) => inLayer(id));
      // What the engine sets by it from then on: it does not come back to what it was (the scenes, by the morph).
      const leads = numbers(el.getAttribute('data-leads')) as number[] | null;
      if (leads !== null) entry.leads = leads.map((id) => inLayer(id));
      if (el instanceof HTMLSelectElement) {
        const held = (o: HTMLOptionElement): (number | string)[] | null => numbers(o.getAttribute('data-value'));
        entry.options = [...el.options].map((o) => ({ value: o.value, text: o.textContent?.trim() ?? '', sets: held(o), disabled: o.disabled }));
        entry.value = el.selectedIndex < 0 ? null : el.options[el.selectedIndex].value;
        entry.shows = el.selectedIndex < 0 ? null : held(el.options[el.selectedIndex]);
      } else if (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement) {
        entry.value = el instanceof HTMLInputElement && (el.type === 'range' || el.type === 'number') ? parseFloat(el.value)
          : el instanceof HTMLInputElement && el.type === 'checkbox' ? el.checked : el.value;
      } else if (now !== null) {
        entry.value = parseFloat(now);
      }
      if (shown !== null) entry.shows = shown;
      else if (entry.kind === 'value') entry.shows = [entry.value];
      if (entry.kind === 'value') {
        entry.min = number(el.getAttribute('aria-valuemin') ?? el.getAttribute('min'));
        entry.max = number(el.getAttribute('aria-valuemax') ?? el.getAttribute('max'));
        entry.step = number(el.getAttribute('data-step') ?? el.getAttribute('step'));
      }
      controls.push(entry);
    }
    const twice = [...seen].filter(([, n]) => n > 1).map(([testid]) => testid);
    return { controls, twice };
  }

  function handleControlState(cmd: TestCommand): void {
    const states: Record<string, unknown> = {};
    for (const tid of cmd.testids ?? []) {
      const el = document.querySelector(`[data-testid="${tid}"]`);
      if (!el) {
        states[tid] = null;
        continue;
      }
      const entry: Record<string, unknown> = {
        disabled: el.hasAttribute('disabled') || el.getAttribute('aria-disabled') === 'true',
      };
      if (el instanceof HTMLSelectElement) {
        entry.value = el.value;
        entry.index = el.selectedIndex;
        entry.text = el.selectedOptions[0]?.textContent?.trim() ?? '';
      } else {
        const flag = el.getAttribute('aria-pressed') ?? el.getAttribute('aria-checked') ?? el.getAttribute('aria-selected');
        entry.on = flag !== null ? flag === 'true' : el.classList.contains('active');
        // What a text field holds (the sample card's path field, #648).
        if (el instanceof HTMLInputElement && el.type === 'text') entry.value = el.value;
        const now = el.getAttribute('aria-valuenow');
        if (now !== null) entry.value = parseFloat(now);
        // What a knob says of its value (1/8T, 2x), only where asked for.
        const said = el.getAttribute('aria-valuetext');
        if (cmd.valuetext && said !== null) entry.valuetext = said;
        // A slider or a number field: its value and its range as it stands
        // (a mod route's reach is the max of its amount, #539).
        if (el instanceof HTMLInputElement && (el.type === 'range' || el.type === 'number')) {
          entry.value = parseFloat(el.value);
          if (el.min !== '') entry.min = parseFloat(el.min);
          if (el.max !== '') entry.max = parseFloat(el.max);
        }
      }
      // How far a control goes and how finely, for who compares the engine with what it was asked to set.
      if (cmd.reach) {
        const number = (name: string): number | null => {
          const text = el.getAttribute(name);
          return text === null || text === '' ? null : parseFloat(text);
        };
        entry.min = number('aria-valuemin') ?? entry.min ?? null;
        entry.max = number('aria-valuemax') ?? entry.max ?? null;
        entry.step = number('data-step') ?? number('step');
        const box = el.getBoundingClientRect();
        entry.height = box.height;
        entry.left = box.left;
        entry.width = box.width;
        // A point of a drawing says how far down it goes for one unit of its value, in the drawing's own units; here in pixels.
        const unit = number('data-drag-unit');
        if (unit !== null) entry.unit = unit * ((el instanceof SVGGraphicsElement && el.getScreenCTM()?.d) || 1);
      }
      // What a display says (the drawn pictures a second, what was
      // announced): only where asked for, so that the entries of the
      // controls stay as the tests compare them.
      if (el.hasAttribute('data-test-text')) entry.text = el.textContent?.trim() ?? '';
      // Whether a control says it does not act now, and why (its title): only
      // where asked for, as the text above.
      if (el.hasAttribute('data-test-title')) {
        entry.title = el.getAttribute('title') ?? '';
        entry.disabled = el.getAttribute('aria-disabled') === 'true';
      }
      states[tid] = entry;
    }
    sendOk('control_state', { states }, cmd.seq);
  }

  function handleWsLogStart(cmd: TestCommand): void {
    wsLog = [];
    wsLogging = true;
    wsLogFilter = cmd.filter ?? '';

    // Monkey-patch paramStore.send to capture outgoing params; `id` is the
    // number the engine gets (the active layer's, WP-499).
    if (!originalSendParam) {
      originalSendParam = paramStore.send.bind(paramStore);
      const origSend = originalSendParam;
      paramStore.send = (id: number, val: number) => {
        if (wsLogging) {
          const entry = { type: 'set_param', id: inLayer(id), value: val, ts: Date.now() };
          if (!wsLogFilter || wsLogFilter === 'set_param') {
            wsLog.push(entry);
          }
        }
        origSend(id, val);
      };
    }
    // And what is sent under an engine number as it is (the layer switches).
    if (!originalSendExact) {
      originalSendExact = paramStore.sendExact.bind(paramStore);
      const origExact = originalSendExact;
      paramStore.sendExact = (id: number, val: number) => {
        if (wsLogging && (!wsLogFilter || wsLogFilter === 'set_param')) {
          wsLog.push({ type: 'set_param', id, value: val, ts: Date.now() });
        }
        origExact(id, val);
      };
    }

    // And raw MIDI (a key's pressure, the notes of an MPE channel, #541).
    if (!originalSendMidi) {
      originalSendMidi = bridge.sendMidi.bind(bridge);
      const origMidi = originalSendMidi;
      bridge.sendMidi = (bytes: readonly number[]) => {
        if (wsLogging && (!wsLogFilter || wsLogFilter === 'midi')) {
          wsLog.push({ type: 'midi', bytes: [...bytes], ts: Date.now() });
        }
        origMidi(bytes);
      };
    }

    sendOk('ws_log_start', { filter: wsLogFilter }, cmd.seq);
  }

  function handleWsLogStop(cmd: TestCommand): void {
    wsLogging = false;
    const log = [...wsLog];
    wsLog = [];

    // Restore original paramStore.send and sendExact
    if (originalSendParam) {
      paramStore.send = originalSendParam;
      originalSendParam = null;
    }
    if (originalSendExact) {
      paramStore.sendExact = originalSendExact;
      originalSendExact = null;
    }

    if (originalSendMidi) {
      bridge.sendMidi = originalSendMidi;
      originalSendMidi = null;
    }

    sendOk('ws_log_stop', { log, count: log.length }, cmd.seq);
  }

  // ── Record & Replay ────────────────────────────────────────────

  function handleRecordStart(cmd: TestCommand): void {
    isRecording = true;
    recordedEvents = [];
    recordStartTime = Date.now();
    sendOk('record_start', {}, cmd.seq);
  }

  async function handleRecordStop(cmd: TestCommand): Promise<void> {
    isRecording = false;
    const events = [...recordedEvents];
    const name = cmd.name ?? 'recording';

    try {
      const result = await sendLocalControlCommand({
        cmd: 'save_test_recording',
        id_str: name,
        data: JSON.stringify({
          name,
          events,
          recorded_at: new Date().toISOString(),
        }),
      });
      if (!result.ok) {
        return sendError('record_stop', `Save failed: ${result.error}`, cmd.seq);
      }
      sendOk('record_stop', { events, count: events.length, name, path: result.path }, cmd.seq);
    } catch (e) {
      return sendError('record_stop', `Save failed: ${String(e)}`, cmd.seq);
    }

    recordedEvents = [];
  }

  async function handleReplay(cmd: TestCommand): Promise<void> {
    const events = cmd.commands as unknown as {action: string; ts: number; [k: string]: unknown}[];
    if (!events?.length) return sendError('replay', 'replay requires events array', cmd.seq);

    let prevTs = 0;
    for (const event of events) {
      const delay = (event.ts ?? 0) - prevTs;
      if (delay > 0) await new Promise(r => setTimeout(r, delay));
      prevTs = event.ts ?? 0;
      // Re-dispatch as a test command
      await dispatch({ ...event, cmd: 'ui_test' } as unknown as TestCommand);
    }
    sendOk('replay', { count: events.length }, cmd.seq);
  }

  // ── Screenshot Engine ──────────────────────────────────────────

  /** Recursively copy computed styles from the live DOM to the detached clone. */
  function copyComputedStyles(source: Element, clone: Element): void {
    if (!(source instanceof HTMLElement) || !(clone instanceof HTMLElement)) return;
    const computed = window.getComputedStyle(source);
    // Copy ALL computed style properties (not just a subset)
    for (let i = 0; i < computed.length; i++) {
      const prop = computed[i];
      clone.style.setProperty(prop, computed.getPropertyValue(prop));
    }
    const sourceChildren = Array.from(source.children);
    const cloneChildren = Array.from(clone.children);
    for (let i = 0; i < sourceChildren.length; i++) {
      if (cloneChildren[i]) copyComputedStyles(sourceChildren[i], cloneChildren[i]);
    }
  }

  /** Capture a DOM element as PNG base64 via foreignObject + SVG.
   *  Falls back to canvas-only if foreignObject fails. */
  async function captureElement(target: HTMLElement, scale: number = 1): Promise<string> {
    // Quick path: if target IS a canvas, just toDataURL it
    if (target instanceof HTMLCanvasElement) {
      return target.toDataURL('image/png');
    }
    try {
      return await captureWithForeignObject(target, scale);
    } catch (e) {
      console.warn('[TestHarness] captureElement foreignObject failed, canvas-only fallback:', e);
      return captureCanvasOnly(target, scale);
    }
  }

  async function handleScreenshot(cmd: TestCommand): Promise<void> {
    const scale = cmd.scale ?? 1.0;
    const name = cmd.name ?? 'screenshot';
    try {
      const target = cmd.selector
        ? document.querySelector(cmd.selector) as HTMLElement
        : document.querySelector('main') as HTMLElement ?? document.body;
      if (!target) return sendError('screenshot', `Selector not found: ${cmd.selector}`, cmd.seq);

      // Hide cursor during capture
      const wasCursorVisible = cursorVisible;
      cursorVisible = false;

      const t0 = performance.now();
      let data: string;
      try {
        data = await captureWithForeignObject(target, scale);
      } catch (foErr) {
        console.warn('[TestHarness] foreignObject failed, canvas-only fallback:', foErr);
        data = await captureCanvasOnly(target, scale);
      }

      cursorVisible = wasCursorVisible;
      const ms = Math.round(performance.now() - t0);

      const b64 = data.replace(/^data:image\/[^;]+;base64,/, '');
      const width = Math.round(target.getBoundingClientRect().width * scale);
      const height = Math.round(target.getBoundingClientRect().height * scale);

      const result = await sendLocalControlCommand({
        cmd: 'save_screenshot',
        id_str: name,
        data: b64,
      });

      if (result.ok) {
        // Send only the small path reference over WS
        sendOk('screenshot', { path: result.path, name, width, height, ms }, cmd.seq);
      } else {
        sendError('screenshot', `Save failed: ${result.error}`, cmd.seq);
      }
    } catch (e) {
      sendError('screenshot', `Screenshot failed: ${String(e)}`, cmd.seq);
    }
  }

  /** Full DOM capture using foreignObject + SVG + WebGL compositing. */
  async function captureWithForeignObject(target: HTMLElement, scale: number): Promise<string> {
    const rect = target.getBoundingClientRect();
    const w = Math.round(rect.width);
    const h = Math.round(rect.height);

    // A) Capture WebGL canvases before cloning (toDataURL needs live context)
    const canvasCaptures: { x: number; y: number; w: number; h: number; data: string }[] = [];
    target.querySelectorAll('canvas').forEach((c) => {
      const canvas = c as HTMLCanvasElement;
      try {
        const cRect = canvas.getBoundingClientRect();
        canvasCaptures.push({
          x: cRect.left - rect.left,
          y: cRect.top - rect.top,
          w: cRect.width,
          h: cRect.height,
          data: canvas.toDataURL('image/png'),
        });
      } catch { /* tainted canvas */ }
    });

    // B) Clone DOM and inline ALL computed styles
    const clone = target.cloneNode(true) as HTMLElement;
    copyComputedStyles(target, clone);
    // Replace canvases with dark placeholders in clone
    clone.querySelectorAll('canvas').forEach((c) => {
      const ph = document.createElement('div');
      const rect = (c as HTMLCanvasElement).getBoundingClientRect();
      ph.style.cssText = (c as HTMLElement).style.cssText;
      ph.style.width = `${Math.max(1, Math.round(rect.width))}px`;
      ph.style.height = `${Math.max(1, Math.round(rect.height))}px`;
      ph.style.background = '#08080b';
      c.replaceWith(ph);
    });
    clone.style.width = w + 'px';
    clone.style.height = h + 'px';
    clone.style.position = 'static';
    clone.style.transform = 'none';
    clone.style.overflow = 'hidden';

    // C) Serialize to SVG foreignObject (styles are inlined on clone)
    const serialized = new XMLSerializer().serializeToString(clone);
    const svgXml = `<svg xmlns="http://www.w3.org/2000/svg" width="${w}" height="${h}">
      <foreignObject width="100%" height="100%">
        ${serialized}
      </foreignObject>
    </svg>`;

    // D) SVG → Image (using base64 to avoid encoding issues)
    const svgB64 = btoa(unescape(encodeURIComponent(svgXml)));
    const domImg = await new Promise<HTMLImageElement>((resolve, reject) => {
      const img = new Image();
      img.onload = () => resolve(img);
      img.onerror = (e) => reject(new Error(`SVG image load failed: ${e}`));
      img.src = `data:image/svg+xml;base64,${svgB64}`;
    });

    // E) Composite: DOM + WebGL canvases
    const finalCanvas = document.createElement('canvas');
    finalCanvas.width = Math.round(w * scale);
    finalCanvas.height = Math.round(h * scale);
    const ctx = finalCanvas.getContext('2d')!;
    ctx.scale(scale, scale);
    ctx.drawImage(domImg, 0, 0, w, h);

    for (const cap of canvasCaptures) {
      const capImg = await new Promise<HTMLImageElement>((resolve, reject) => {
        const img = new Image();
        img.onload = () => resolve(img);
        img.onerror = reject;
        img.src = cap.data;
      });
      ctx.drawImage(capImg, cap.x, cap.y, cap.w, cap.h);
    }

    return finalCanvas.toDataURL('image/jpeg', 0.85);
  }

  /** Fallback: capture only WebGL canvases on a dark background. */
  async function captureCanvasOnly(target: HTMLElement, scale: number): Promise<string> {
    const rect = target.getBoundingClientRect();
    const w = Math.round(rect.width);
    const h = Math.round(rect.height);
    const finalCanvas = document.createElement('canvas');
    finalCanvas.width = Math.round(w * scale);
    finalCanvas.height = Math.round(h * scale);
    const ctx = finalCanvas.getContext('2d')!;
    ctx.scale(scale, scale);
    // Dark background
    ctx.fillStyle = '#0e0e11';
    ctx.fillRect(0, 0, w, h);
    // Copy all canvases. querySelectorAll() does not include the target itself.
    const canvases = target instanceof HTMLCanvasElement
      ? [target]
      : Array.from(target.querySelectorAll('canvas')) as HTMLCanvasElement[];
    canvases.forEach((canvas) => {
      try {
        const cRect = canvas.getBoundingClientRect();
        ctx.drawImage(canvas,
          cRect.left - rect.left, cRect.top - rect.top,
          cRect.width, cRect.height);
      } catch { /* ignore tainted */ }
    });
    // JPEG at 80% quality to keep under 512KB WS limit
    return finalCanvas.toDataURL('image/jpeg', 0.8);
  }

  async function handleCaptureAnimation(cmd: TestCommand): Promise<void> {
    const frameCount = cmd.frames ?? 10;
    const intervalMs = cmd.interval_ms ?? 100;
    const scale = cmd.scale ?? 1.0;
    const name = cmd.name ?? 'anim';

    try {
      const target = cmd.selector
        ? document.querySelector(cmd.selector) as HTMLElement
        : document.querySelector('main') as HTMLElement ?? document.body;
      if (!target) return sendError('capture_animation', `Selector not found: ${cmd.selector}`, cmd.seq);

      const probe = cmd.probe ? createAnimationProbe(target) : null;
      try {
        const frames: string[] = [];
        const paths: string[] = [];
        let encodedBytes = 0;
        for (let i = 0; i < frameCount; i++) {
          if (probe) {
            updateAnimationProbe(probe, i, frameCount);
            await new Promise(r => setTimeout(r, 20));
          }
          const data = await captureElement(target, scale);
          const b64 = data.replace(/^data:image\/[^;]+;base64,/, '');
          encodedBytes += b64.length;

          const result = await sendLocalControlCommand({
            cmd: 'save_screenshot',
            id_str: `${name}_${String(i).padStart(3, '0')}`,
            data: b64,
          });
          if (!result.ok) return sendError('capture_animation', `Save failed: ${result.error}`, cmd.seq);
          paths.push(String(result.path));

          // Keep backwards compatibility for small captures, but avoid huge WS payloads.
          if (encodedBytes < 1_500_000) frames.push(b64);
          if (i < frameCount - 1) {
            await new Promise(r => setTimeout(r, intervalMs));
          }
        }

        sendOk('capture_animation', {
          frames,
          paths,
          count: paths.length,
          name,
          encoded_bytes: encodedBytes,
          probe: Boolean(probe),
        }, cmd.seq);
      } finally {
        probe?.cleanup();
      }
    } catch (e) {
      sendError('capture_animation', `Capture failed: ${e}`, cmd.seq);
    }
  }

  async function handleMeasureAnimation(cmd: TestCommand): Promise<void> {
    const durationMs = cmd.duration_ms ?? 1000;
    const selector = cmd.selector ?? 'canvas';

    const target = document.querySelector(selector) as HTMLElement;
    if (!target) {
      return sendError('measure_animation', `Element not found: ${selector}`, cmd.seq);
    }

    const probe = cmd.probe ? createAnimationProbe(target) : null;
    let rafCount = 0;
    let timerCount = 0;
    let running = true;
    updateAnimationProbe(probe, 0, 2);
    const before = await sampleElementPixels(target);

    function countFrame() {
      if (running) {
        rafCount++;
        requestAnimationFrame(countFrame);
      }
    }
    requestAnimationFrame(countFrame);
    const timer = setInterval(() => {
      timerCount++;
      updateAnimationProbe(probe, timerCount, Math.max(2, Math.ceil(durationMs / 16)));
    }, 16);

    await new Promise(r => setTimeout(r, durationMs));
    running = false;
    clearInterval(timer);

    try {
      const after = await sampleElementPixels(target);
      const sampleCount = Math.max(rafCount, timerCount, 1);
      const avgFrameMs = durationMs / sampleCount;
      sendOk('measure_animation', {
        raf_count: rafCount,
        timer_count: timerCount,
        sample_count: sampleCount,
        avg_frame_ms: Math.round(avgFrameMs * 10) / 10,
        pixel_change_pct: measurePixelChange(before, after),
        duration_ms: durationMs,
        probe: Boolean(probe),
      }, cmd.seq);
    } finally {
      probe?.cleanup();
    }
  }

  function createAnimationProbe(target: HTMLElement): { node: HTMLDivElement; cleanup: () => void } | null {
    if (target instanceof HTMLCanvasElement) return null;
    const previousPosition = target.style.position;
    const computedPosition = window.getComputedStyle(target).position;
    if (computedPosition === 'static') target.style.position = 'relative';

    const node = document.createElement('div');
    node.setAttribute('data-test-animation-probe', 'true');
    node.style.cssText = [
      'position:absolute',
      'left:4px',
      'top:4px',
      'width:10px',
      'height:10px',
      'border-radius:999px',
      'background:#00f5ff',
      'box-shadow:0 0 8px #00f5ff',
      'z-index:2147483647',
      'pointer-events:none',
    ].join(';');
    target.appendChild(node);
    return {
      node,
      cleanup: () => {
        node.remove();
        target.style.position = previousPosition;
      },
    };
  }

  function updateAnimationProbe(
    probe: { node: HTMLDivElement; cleanup: () => void } | null,
    index: number,
    total: number,
  ): void {
    if (!probe) return;
    const denom = Math.max(1, total - 1);
    const phase = index / denom;
    probe.node.style.transform = `translate(${Math.round(phase * 44)}px, ${Math.round(Math.sin(phase * Math.PI * 2) * 5)}px)`;
    probe.node.style.opacity = String(0.35 + phase * 0.65);
  }

  async function sampleElementPixels(target: HTMLElement): Promise<Uint8ClampedArray> {
    const size = 32;
    const canvas = document.createElement('canvas');
    canvas.width = size;
    canvas.height = size;
    const ctx = canvas.getContext('2d', { willReadFrequently: true })!;
    try {
      if (target instanceof HTMLCanvasElement) {
        ctx.drawImage(target, 0, 0, size, size);
      } else {
        const data = await captureElement(target, 1);
        const img = await new Promise<HTMLImageElement>((resolve, reject) => {
          const image = new Image();
          image.onload = () => resolve(image);
          image.onerror = reject;
          image.src = data;
        });
        ctx.drawImage(img, 0, 0, size, size);
      }
      return ctx.getImageData(0, 0, size, size).data;
    } catch {
      return new Uint8ClampedArray(size * size * 4);
    }
  }

  function measurePixelChange(before: Uint8ClampedArray, after: Uint8ClampedArray): number {
    const pixels = Math.min(before.length, after.length) / 4;
    if (pixels <= 0) return 0;
    let changed = 0;
    for (let i = 0; i < pixels; i++) {
      const idx = i * 4;
      const delta =
        Math.abs(before[idx] - after[idx]) +
        Math.abs(before[idx + 1] - after[idx + 1]) +
        Math.abs(before[idx + 2] - after[idx + 2]) +
        Math.abs(before[idx + 3] - after[idx + 3]);
      if (delta > 18) changed++;
    }
    return Math.round((changed / pixels) * 1000) / 10;
  }

  function handleHideCursor(cmd: TestCommand): void {
    cursorVisible = false;
    cursorClicking = false;
    trail = [];
    sendOk('hide_cursor', {}, cmd.seq);
  }

  // ── Dispatcher ─────────────────────────────────────────────────

  async function dispatch(cmd: TestCommand): Promise<void> {
    switch (cmd.action) {
      case 'click': return handleClick(cmd);
      case 'dblclick': return handleDblClick(cmd);
      case 'fill': return handleFill(cmd);
      case 'put_file': return handlePutFile(cmd);
      case 'set_knob': return handleSetKnob(cmd);
      case 'select': return handleSelect(cmd);
      case 'draw': return handleDraw(cmd);
      case 'key': return handleKey(cmd);
      case 'drag': return handleDrag(cmd);
      case 'wheel': return handleWheel(cmd);
      case 'key_gesture': return handleKeyGesture(cmd);
      case 'note_via_ui': return handleNoteViaUi(cmd);
      case 'note_on': return handleNoteOn(cmd);
      case 'note_off': return handleNoteOff(cmd);
      case 'chord': return handleChord(cmd);
      case 'chord_off': return handleChordOff(cmd);
      case 'notes_plan': return handleNotesPlan(cmd);
      case 'ride': return handleRide(cmd);
      case 'note_hold': return handleNoteHold(cmd);
      case 'sequence': return handleSequence(cmd);
      case 'parallel': return handleParallel(cmd);
      case 'get_state': return handleGetState(cmd);
      case 'get_layout': return handleGetLayout(cmd);
      case 'control_state': return handleControlState(cmd);
      case 'controls': return handleControls(cmd);
      case 'reload': location.reload(); return;
      case 'assert': return handleAssert(cmd);
      case 'ws_log_start': return handleWsLogStart(cmd);
      case 'ws_log_stop': return handleWsLogStop(cmd);
      case 'record_start': return handleRecordStart(cmd);
      case 'record_stop': return handleRecordStop(cmd);
      case 'replay': return handleReplay(cmd);
      case 'screenshot':
        console.log('[TestHarness] screenshot command received', cmd);
        return handleScreenshot(cmd);
      case 'capture_animation': return handleCaptureAnimation(cmd);
      case 'measure_animation': return handleMeasureAnimation(cmd);
      case 'hide_cursor': return handleHideCursor(cmd);
      default:
        return sendError(cmd.action, `Unknown action: ${cmd.action}`, cmd.seq);
    }
  }

  // ── Mount: Listen for test commands ────────────────────────────

  onMount(() => {
    function onCommand(e: Event): void {
      const cmd = (e as CustomEvent<TestCommand>).detail;
      if (!cmd?.action) return;
      if (cmd.seq !== undefined) cameAt.set(cmd.seq, Date.now());
      dispatch(cmd).catch((err) => {
        console.error('[TestHarness] dispatch error:', err);
        sendError(cmd.action, String(err), cmd.seq);
      });
    }

    window.addEventListener('test:command', onCommand);
    lastBeat = Date.now();
    const beats = setInterval(beat, BEAT_MS);
    console.info('[TestHarness] Ready — listening for ui_test commands');

    // Send ready signal
    sendOk('ready', { version: 1 });

    return () => {
      window.removeEventListener('test:command', onCommand);
      clearInterval(beats);
      // Restore patched send if still active
      if (originalSendParam) {
        paramStore.send = originalSendParam;
        originalSendParam = null;
      }
    };
  });
</script>

<!-- Test Cursor: Hand pointer with trail line and click ripple -->
{#if cursorVisible}
  <!-- Trail: glowing line with fading dots -->
  {#if trail.length > 0}
    <svg class="test-trail-svg" data-test-cursor>
      <defs>
        <filter id="trail-glow">
          <feGaussianBlur stdDeviation="2" result="blur"/>
          <feMerge>
            <feMergeNode in="blur"/>
            <feMergeNode in="SourceGraphic"/>
          </feMerge>
        </filter>
      </defs>
      <!-- Glow line behind -->
      {#if trail.length > 1}
        <polyline
          points={`${cursorX},${cursorY} ${trail.map(t => `${t.x},${t.y}`).join(' ')}`}
          fill="none"
          stroke="rgba(255,255,255,0.15)"
          stroke-width="4"
          stroke-linecap="round"
          stroke-linejoin="round"
          filter="url(#trail-glow)"
        />
      {/if}
      <!-- Sharp line on top -->
      {#if trail.length > 1}
        <polyline
          points={`${cursorX},${cursorY} ${trail.map(t => `${t.x},${t.y}`).join(' ')}`}
          fill="none"
          stroke="rgba(255,255,255,0.5)"
          stroke-width="1.5"
          stroke-linecap="round"
          stroke-linejoin="round"
        />
      {/if}
      <!-- Fading dots at trail points -->
      {#each trail as t, i}
        <circle cx={t.x} cy={t.y} r={2.5 - i * 0.15} fill="rgba(255,255,255,{t.opacity * 0.6})" />
      {/each}
    </svg>
  {/if}

  <!-- Click ripple -->
  {#if cursorClicking}
    <div class="test-ripple" style:left="{cursorX}px" style:top="{cursorY}px" data-test-cursor></div>
  {/if}

  <!-- Hand cursor: outlined, neon glow, drop shadow (36x44) -->
  <div class="test-cursor" class:clicking={cursorClicking} style:left="{cursorX}px" style:top="{cursorY}px" data-test-cursor>
    <svg width="36" height="44" viewBox="0 0 36 44" fill="none" xmlns="http://www.w3.org/2000/svg">
      <defs>
        <!-- Neon glow filter -->
        <filter id="neon" x="-50%" y="-50%" width="200%" height="200%">
          <feGaussianBlur in="SourceGraphic" stdDeviation="1.5" result="blur"/>
          <feMerge>
            <feMergeNode in="blur"/>
            <feMergeNode in="SourceGraphic"/>
          </feMerge>
        </filter>
        <!-- Drop shadow -->
        <filter id="shadow" x="-20%" y="-10%" width="140%" height="140%">
          <feDropShadow dx="1" dy="2" stdDeviation="2" flood-color="rgba(0,0,0,0.6)"/>
        </filter>
      </defs>
      <g filter="url(#shadow)">
        <!-- Hand outline — pointing index finger, clean modern style -->
        <path d="
          M16 2 C16 0.9 16.7 0 17.5 0 C18.3 0 19 0.9 19 2 L19 15
          L21 15 L21 5 C21 3.9 21.7 3 22.5 3 C23.3 3 24 3.9 24 5 L24 15
          L26 15 L26 7 C26 5.9 26.7 5 27.5 5 C28.3 5 29 5.9 29 7 L29 15
          L31 15 L31 10 C31 8.9 31.5 8 32 8 C32.5 8 33 8.6 33 10 L33 26
          C33 33 29 39 23 39 L19 39 C13 39 9 33 9 26 L9 18
          L6 18 C4 18 3.5 16 5 14 L9 10 C10 9 11 9.5 11 11 L11 15
          L16 15 Z
        "
          fill="none"
          stroke="white"
          stroke-width="1.5"
          stroke-linejoin="round"
          stroke-linecap="round"
          filter="url(#neon)"
        />
        <!-- Inner fill (very subtle, transparent) -->
        <path d="
          M16 2 C16 0.9 16.7 0 17.5 0 C18.3 0 19 0.9 19 2 L19 15
          L21 15 L21 5 C21 3.9 21.7 3 22.5 3 C23.3 3 24 3.9 24 5 L24 15
          L26 15 L26 7 C26 5.9 26.7 5 27.5 5 C28.3 5 29 5.9 29 7 L29 15
          L31 15 L31 10 C31 8.9 31.5 8 32 8 C32.5 8 33 8.6 33 10 L33 26
          C33 33 29 39 23 39 L19 39 C13 39 9 33 9 26 L9 18
          L6 18 C4 18 3.5 16 5 14 L9 10 C10 9 11 9.5 11 11 L11 15
          L16 15 Z
        "
          fill="rgba(255,255,255,0.08)"
        />
      </g>
    </svg>
  </div>
{/if}

<style>
/* ══ TESTHARNESS ═══════════════════════════════════════════
 * WAS: In-App Test-Framework (WS Commands + Cursor + Screenshots)
 * STIL: .test-cursor, .test-trail-svg, .test-ripple
 * FIXIERT: Cursor-Overlay z-index 99999, wird bei Screenshots ausgeblendet
 * BODY: Command-State, Cursor-Position, Trail
 * ══════════════════════════════════════════════════════════ */
  .test-cursor {
    position: fixed;
    z-index: 99999;
    pointer-events: none;
    transform: translate(-16px, 0px);
    transition: left 0.22s cubic-bezier(0.25, 0.1, 0.25, 1), top 0.22s cubic-bezier(0.25, 0.1, 0.25, 1);
  }
  .test-cursor.clicking {
    transform: translate(-16px, 2px) scale(0.9);
    transition: transform 0.06s ease-in;
  }
  .test-trail-svg {
    position: fixed;
    top: 0;
    left: 0;
    width: 100%;
    height: 100%;
    z-index: 99997;
    pointer-events: none;
  }
  .test-ripple {
    position: fixed;
    z-index: 99998;
    pointer-events: none;
    width: 40px;
    height: 40px;
    border-radius: 50%;
    border: 2px solid rgba(255,255,255,0.6);
    transform: translate(-50%, -50%) scale(0.3);
    animation: ripple-out 0.4s ease-out forwards;
  }
  @keyframes ripple-out {
    0% { transform: translate(-50%, -50%) scale(0.3); opacity: 1; }
    100% { transform: translate(-50%, -50%) scale(1.5); opacity: 0; }
  }
</style>
