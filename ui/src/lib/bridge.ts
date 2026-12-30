// IPC bridge: the UI's side of the engine's commands and metering.
// Framework-agnostic: no Svelte imports, no DOM manipulation.
//
// Transport, chosen by ?transport= (WP-193):
//   ws (default; gtk_window.zig sets it): a WebSocket to the engine's server,
//     src/io/ws_server.zig. Commands are JSON, metering is the binary frame
//     whose one definition is there (WsApp, METERING_*_AT); the offsets here
//     must follow it.
//   webkit (opt-in): script-message handlers (window.webkit.messageHandlers.
//     synth / .sceneCommand) handled in src/io/webkit_bridge.zig, which pushes
//     back through evaluate_javascript(window.__bridge...).
// (src/io/user_message.zig, the WebKit UserMessage API this header named, was
// never used and goes with #640, WP-535.)

import { paramStore, setEngineSampleRate } from './stores/params.svelte';
import { sceneStateStore } from './stores/sceneState.svelte';
import { layerStore } from './stores/layer.svelte';
import { presetStore } from './stores/presets.svelte';
import { tuningStore } from './stores/tuning.svelte';
import { sampleFilesStore } from './stores/sample-files.svelte';
import { undoStore } from './stores/undo.svelte';
import { vocoderInputStore } from './stores/vocoder-input.svelte';
import { midiMappingStore } from './stores/midi-mapping.svelte';
import { inputPitchStore } from './stores/input-pitch.svelte';
import { clockStore } from './stores/clock.svelte';
import { audioErrorStore } from './stores/audioErrors.svelte';
import { modShapesStore } from './stores/mod-shapes.svelte';
import { readLivePicture, readMeteringFrame, readSmallScopes, type LivePicture, type MeteringData, type SmallScopes } from './utils/metering-frame';

export type { MeteringData, RuntimeData, StereoImage } from './utils/metering-frame';

// ── Commands (UI → DSP) ────────────────────────────────────────────

export interface ParamCommand {
  cmd: 'set_param' | 'note_on' | 'note_off' | 'preset_load' | 'pitch_bend' | 'mod_wheel' | 'gesture';
  id: number;
  val: number;
}

/** A chord in one message (ws_server notes_on / notes_off). */
export interface NotesCommand {
  cmd: 'notes_on' | 'notes_off';
  notes: number[];
  val: number;
}

export interface SceneCommand {
  cmd: 'scene_save' | 'scene_recall';
  idx: 0 | 1 | 2 | 3;
  /** The layer whose scenes (WP-499). */
  layer: number;
}

// ── Queries (DSP → UI) ─────────────────────────────────────────────

// ── WebKit Window Extension ─────────────────────────────────────────

declare global {
  interface Window {
    webkit?: {
      messageHandlers: {
        synth?: {
          postMessage(msg: ParamCommand | NotesCommand): void;
        };
        // WP-193: Scene-Commands (registered in gtk_window.zig via
        // webkit_user_content_manager_register_script_message_handler).
        sceneCommand?: {
          postMessage(msg: string): void;
        };
      };
    };
  }
}

// ── Custom Event Types ──────────────────────────────────────────────

export interface SynthMeterEvent extends CustomEvent<MeteringData> {
  type: 'synth:meter';
}

// ── SynthBridge ─────────────────────────────────────────────────────

/**
 * The engine lets in only who brings its token (#536). The GTK window hands
 * it to the page as ?token=; the dev server takes it from VITE_SYNTH_WS_TOKEN.
 * It goes along as the query parameter `token`: a browser cannot set headers
 * on a WebSocket.
 */
export function withEngineToken(wsUrl: string, pageSearch: string, devToken?: string): string {
  const token = new URLSearchParams(pageSearch).get('token') ?? devToken ?? import.meta.env.VITE_SYNTH_WS_TOKEN ?? null;
  if (!token) return wsUrl;
  try {
    const url = new URL(wsUrl);
    url.searchParams.set('token', token);
    return url.toString();
  } catch {
    return wsUrl;
  }
}

export class SynthBridge {
  private listeners: Array<(data: MeteringData) => void> = [];
  private pictureListener: ((picture: LivePicture | SmallScopes) => void) | null = null;
  private ws: WebSocket | null = null;
  private wsReconnectTimer: ReturnType<typeof setTimeout> | null = null;
  private wsPingTimer: ReturnType<typeof setInterval> | null = null;
  private connected = false;
  private _wsRttMs = 0;
  private _pendingPingTs = 0;
  /** WP-193: Transport-Mode aus ?transport-Query-Param, default 'ws'. */
  private readonly transport: 'ws' | 'webkit';

  constructor() {
    // WP-193: Expliziter Runtime-Parameter via Query-Param (race-free).
    // Standalone-GTK-Default setzt ?transport=ws in gtk_window.zig.
    // Only 'webkit' opt-in aktiviert den WebKit-Pfad.
    const t = new URLSearchParams(window.location.search).get('transport');
    this.transport = t === 'webkit' ? 'webkit' : 'ws';
    console.info('[bridge] transport mode:', this.transport);

    // Expose receive-hooks for WebKit evaluate_javascript push
    // (window.__bridge is set by main.ts for stable host access).
    if (this.transport === 'ws') {
      this.connectWebSocket();
    }
  }

  /** WP-193: Host→UI-Push Hook (scene_state). Wird von webkit_bridge.zig
   *  via evaluate_javascript(window.__bridge._receiveSceneState(...)) aufgerufen. */
  _receiveSceneState(payload: { layer?: number; saved: boolean[]; dominant: number; all_saved: boolean }): void {
    sceneStateStore.receive(payload);
  }

  /** WP-193: Host→UI-Push Hook (param_values, 50 Hz throttled). */
  _receiveParamValues(payload: { ids: number[]; values: number[] }): void {
    if (Array.isArray(payload.ids) && Array.isArray(payload.values)) {
      paramStore.receiveBatch(payload.ids, payload.values);
    }
  }

  sendParam(id: number, val: number): void {
    this.postMessage({ cmd: 'set_param', id, val });
  }

  /** A control taken (`begin`) or let go: a plugin tells its host, which
   *  groups the values between into one move (automation, undo; #524). */
  sendGesture(id: number, begin: boolean): void {
    this.postMessage({ cmd: 'gesture', id, val: begin ? 1 : 0 });
  }

  sendNoteOn(note: number, velocity: number): void {
    // The MIDI velocity itself. Sent as velocity / 127 it came back as
    // 99.99… for 100, cut to 99: a key struck through the UI was a step
    // softer than the same key sent to the engine (#513).
    this.postMessage({ cmd: 'note_on', id: note, val: Math.round(Math.min(127, Math.max(1, velocity))) });
  }

  /** WP-193: Scene save to slot 0..3 (Engine snapshots current OSC whitelist). */
  sceneSave(slot: 0 | 1 | 2 | 3): void {
    this.postSceneCommand({ cmd: 'scene_save', idx: slot, layer: layerStore.active });
  }

  /** WP-193: Scene recall — Engine writes scene values + corner morph_x/y atomically. */
  sceneRecall(slot: 0 | 1 | 2 | 3): void {
    this.postSceneCommand({ cmd: 'scene_recall', idx: slot, layer: layerStore.active });
  }

  private postSceneCommand(msg: SceneCommand): void {
    const json = JSON.stringify(msg);
    if (this.shouldUseWebSocketTransport()) {
      if (this.ws?.readyState === WebSocket.OPEN) {
        this.ws.send(json);
      }
      return;
    }
    // WP-193: WebKit-Transport. UserContentManager-Handler wurde in
    // gtk_window.zig als "sceneCommand" registriert.
    if (window.webkit?.messageHandlers?.sceneCommand) {
      window.webkit.messageHandlers.sceneCommand.postMessage(json);
    }
  }

  /** The pitch wheel, -1 to 1; the engine bends by its range (parameter 216). */
  sendPitchBend(value: number): void {
    this.postMessage({ cmd: 'pitch_bend', id: 0, val: Math.max(-1, Math.min(1, value)) });
  }

  /** The modulation wheel, 0 to 1: a source of the modulation matrix. */
  sendModWheel(value: number): void {
    this.postMessage({ cmd: 'mod_wheel', id: 0, val: Math.max(0, Math.min(1, value)) });
  }

  sendNoteOff(note: number): void {
    this.postMessage({ cmd: 'note_off', id: note, val: 0 });
  }

  /** A chord struck or let go at once: one message, and the engine begins
   *  or ends its notes in the same block. As single notes a few milliseconds
   *  apart they fell into different blocks, and a chord sounded different
   *  every time it was played. */
  sendNotes(on: boolean, notes: number[], velocity = 100): void {
    if (notes.length === 0) return;
    const msg: NotesCommand = {
      cmd: on ? 'notes_on' : 'notes_off',
      notes: notes.map((n) => Math.round(n)),
      val: on ? Math.round(Math.min(127, Math.max(1, velocity))) : 0,
    };
    this.postMessage(msg);
  }

  loadPreset(id: number): void {
    this.postMessage({ cmd: 'preset_load', id, val: 0 });
  }

  /** Raw MIDI, one to three bytes, for what the JSON commands have no word
   *  for: a note's own pressure (poly aftertouch) and the notes of an MPE
   *  member channel (#541). The engine takes 1 to 3 bytes with a status
   *  byte as MIDI. Only over the WebSocket, the transport of the UI. */
  sendMidi(bytes: readonly number[]): void {
    if (bytes.length < 1 || bytes.length > 3) return;
    if (this.ws?.readyState === WebSocket.OPEN) {
      this.ws.send(new Uint8Array(bytes.map((b) => Math.round(b) & 0xff)));
    }
  }

  /** A command with fields of its own (the presets name theirs in `id_str`);
   *  only over the WebSocket, the transport of the standalone UI. */
  sendCommand(command: Record<string, unknown>): void {
    if (this.ws?.readyState === WebSocket.OPEN) {
      this.ws.send(JSON.stringify(command));
    }
  }

  midiPanic(): void {
    if (this.ws?.readyState === WebSocket.OPEN) {
      this.ws.send(JSON.stringify({ cmd: 'midi_panic' }));
    }
  }

  /** Send a test harness result back over WebSocket. */
  sendTestResult(data: Record<string, unknown>): void {
    if (this.ws?.readyState === WebSocket.OPEN) {
      this.ws.send(JSON.stringify({ cmd: 'ui_test_result', ...data }));
    }
  }

  setBufferSize(frames: number): void {
    if (this.ws?.readyState === WebSocket.OPEN) {
      this.ws.send(JSON.stringify({ cmd: 'set_buffer_size', val: frames }));
    }
  }

  onMeteringData(callback: (data: MeteringData) => void): () => void {
    this.listeners.push(callback);
    return () => {
      this.listeners = this.listeners.filter((l) => l !== callback);
    };
  }

  /** What the scopes draw between two metering frames, sixty times a second with the frames': levels, spectrum and waveform, and in a message of their own the oscillators and the grains. */
  onLivePicture(callback: (picture: LivePicture | SmallScopes) => void): void {
    this.pictureListener = callback;
  }

  /** Asks for the pictures between the frames while the page is seen: a hidden one draws none. */
  private readonly askForPictures = (): void => {
    if (this.ws?.readyState === WebSocket.OPEN) this.ws.send(JSON.stringify({ cmd: 'live_pictures', val: document.hidden ? 0 : 1 }));
  };

  // Called from Zig via WebKitGTK UserMessage callback
  _receiveMetering(data: MeteringData): void {
    this.dispatchMetering(data);
  }

  private dispatchMetering(data: MeteringData): void {
    for (const listener of this.listeners) {
      listener(data);
    }
    window.dispatchEvent(
      new CustomEvent<MeteringData>('synth:meter', { detail: data }),
    );
  }

  private postMessage(msg: ParamCommand | NotesCommand): void {
    if (this.shouldUseWebSocketTransport()) {
      if (this.ws?.readyState === WebSocket.OPEN) {
        this.ws.send(JSON.stringify(msg));
      }
      return;
    }
    if (window.webkit?.messageHandlers?.synth) {
      window.webkit.messageHandlers.synth.postMessage(msg);
    }
  }

  // ── WebSocket transport (dev mode → Zig WS server directly) ────

  private resolveWsUrl(): string | null {
    const params = new URLSearchParams(window.location.search);
    return params.get('ws')
      ?? (window as any).__SYNTH_WS_URL
      ?? import.meta.env.VITE_SYNTH_WS_URL
      ?? null;
  }

  private shouldUseWebSocketTransport(): boolean {
    // WP-193: Expliziter Transport-Contract via Query-Param hat Vorrang.
    // Fallback bleibt die alte Heuristik fuer Abwaertskompat mit altem GTK-Binary.
    if (this.transport === 'webkit') return false;
    if (this.transport === 'ws') return true;
    return this.resolveWsUrl() !== null || !window.webkit?.messageHandlers?.synth;
  }

  private connectWebSocket(): void {
    // Priority: 1) ?ws= query param (set by GTK window, no race condition)
    //           2) window.__SYNTH_WS_URL (injected via JS, may arrive late)
    //           3) VITE_SYNTH_WS_URL env var
    //           4) localhost fallback
    const engine = this.resolveWsUrl() ?? 'ws://localhost:9090';
    const url = withEngineToken(engine, window.location.search);

    try {
      this.ws = new WebSocket(url);
      this.ws.binaryType = 'arraybuffer';
    } catch {
      this.scheduleReconnect();
      return;
    }

    this.ws.onopen = () => {
      this.connected = true;
      console.info('[bridge] WebSocket connected to engine at', engine);  // not `url`: the token is in it
      // The engine keeps running while the UI comes and goes: ask for the
      // values the controls have to show (answered as `param_values`).
      this.ws?.send(JSON.stringify({ cmd: 'sync_params' }));
      // And at what rate it runs: the spectrum places its bins by it (#539).
      this.ws?.send(JSON.stringify({ cmd: 'engine_info' }));
      // And which controllers it plays and what it is learning (#540).
      this.ws?.send(JSON.stringify({ cmd: 'midi_map_get' }));
      // And the shapes of the MSEGs and the sequencer's patterns: the engine
      // sends them only when they change (#29).
      modShapesStore.requestAll();
      // And whether a MIDI clock comes in: sent only when that changes.
      this.ws?.send(JSON.stringify({ cmd: 'clock_get' }));
      // And for sixty pictures a second for the scopes (live_picture.zig).
      this.askForPictures();
      document.addEventListener('visibilitychange', this.askForPictures); // the same one: there once, however often it connects
      // Start ping/pong RTT measurement every 2 seconds
      this.wsPingTimer = setInterval(() => this.sendPing(), 2000);
    };

    this.ws.onmessage = (ev) => {
      // Binary frame: what the engine measured (utils/metering-frame.ts)
      if (ev.data instanceof ArrayBuffer) {
        const picture = readLivePicture(ev.data) ?? readSmallScopes(ev.data);
        if (picture) {
          this.pictureListener?.(picture);
          return;
        }
        const frame = readMeteringFrame(ev.data);
        if (frame) this.dispatchMetering({ ...frame, wsRttMs: this._wsRttMs });
        return;
      }

      // Text frame: JSON response to commands (or pong)
      try {
        const msg = JSON.parse(ev.data);
        if (msg.type === 'midi_cc') {
          window.dispatchEvent(
            new CustomEvent('synth:midi_cc', {
              detail: { cc: msg.cc, val: msg.val, channel: msg.ch },
            }),
          );
          return;
        }
        // Test Harness: forward ui_test commands to TestHarness component
        if (msg.cmd === 'ui_test') {
          window.dispatchEvent(new CustomEvent('test:command', { detail: msg }));
          return;
        }
        // Test Harness: ui_test_result from UI back (for other WS listeners)
        if (msg.cmd === 'ui_test_result') {
          window.dispatchEvent(new CustomEvent('test:result_in', { detail: msg }));
          return;
        }
        if (msg.cmd === 'engine_info') {
          setEngineSampleRate(msg.sample_rate);
          return;
        }
        if (msg.cmd === 'pong' && this._pendingPingTs > 0) {
          this._wsRttMs = performance.now() - this._pendingPingTs;
          this._pendingPingTs = 0;
        } else if (msg.type === 'metering') {
          // JSON metering fallback (single snapshot via "metering" command)
          this.dispatchMetering({
            level: [msg.rms ?? 0, msg.rms ?? 0],
            peak: [msg.peak_l ?? 0, msg.peak_r ?? 0],
            fft: new Float32Array(512),
            waveform: new Float32Array(512),
            cpu: (msg.cpu ?? 0) / 100, // server sends percentage, bridge uses 0-1
            activeNotes: new Uint8Array(16),
            audioLatencyMs: 0,
            wsRttMs: this._wsRttMs,
            recPhase: -1,
            tempo: 0,
            tempoFromHost: false,
          });
        } else if (msg.type === 'mod_positions') {
          modShapesStore.receivePositions(msg);
        } else if (msg.type === 'mseg_state') {
          modShapesStore.receiveShape(msg);
        } else if (msg.type === 'seq_state') {
          modShapesStore.receivePattern(msg);
        } else if (msg.type === 'input_pitch') {
          inputPitchStore.receive(msg);
        } else if (msg.type === 'clock_state') {
          clockStore.receive(msg);
        } else if (msg.type === 'audio_error') {
          audioErrorStore.receive(msg);
        } else if (msg.type === 'midi_map') {
          midiMappingStore.receive(msg);
        } else if (msg.type === 'preset_list') {
          presetStore.receiveList(msg);
        } else if (typeof msg.action === 'string' && msg.action.startsWith('preset_') && msg.ok === true) {
          presetStore.receiveDone(msg);
        } else if (msg.ok === false && typeof msg.error === 'string' && msg.error.startsWith('preset')) {
          presetStore.receiveError(msg.error);
        } else if (msg.type === 'preset_measured') {
          presetStore.receiveMeasured(msg);
        } else if (msg.type === 'preset_current') {
          presetStore.receiveCurrent(msg);
        } else if (msg.type === 'undo_state') {
          undoStore.receive(msg);
        } else if (msg.type === 'tuning_state') {
          tuningStore.receive(msg);
        } else if (typeof msg.action === 'string' && msg.action.startsWith('tuning_')) {
          tuningStore.receiveDone();
        } else if (msg.ok === false && typeof msg.error === 'string' && (msg.error.startsWith('tuning') || msg.error === 'no tuning here')) {
          tuningStore.receiveError(msg.error);
        } else if (msg.type === 'audio_in_state') {
          vocoderInputStore.receiveState(typeof msg.file === 'string' ? msg.file : null);
        } else if (typeof msg.action === 'string' && msg.action.startsWith('audio_in_file') && msg.ok === true) {
          vocoderInputStore.receiveDone(msg.action);
        } else if (msg.ok === false && typeof msg.error === 'string' && msg.error.startsWith('audio_in_file')) {
          vocoderInputStore.receiveError(msg.error);
        } else if (msg.type === 'sample_state' && Array.isArray(msg.files)) {
          sampleFilesStore.receiveState(msg.files);
        } else if (typeof msg.action === 'string' && msg.action.startsWith('sample_file') && msg.ok === true) {
          sampleFilesStore.receiveDone(msg);
        } else if (msg.ok === false && typeof msg.error === 'string' && msg.error.startsWith('sample_file')) {
          sampleFilesStore.receiveError(msg.error);
        } else if (msg.type === 'scene_state') {
          // WP-193: Scene save/recall/dominant-change event from Scene-Worker
          sceneStateStore.receive({
            layer: msg.layer ?? 0,
            saved: msg.saved ?? [false, false, false, false],
            dominant: msg.dominant ?? 0,
            all_saved: msg.all_saved ?? false,
          });
        } else if (msg.type === 'param_values') {
          // WP-193: 50 Hz param_values push from Scene-Worker (59 IDs:
          // 56 whitelist + morph_x/y/enable). paramStore.receiveBatch
          // updates Svelte-$state without round-tripping through sendParam.
          if (Array.isArray(msg.ids) && Array.isArray(msg.values)) {
            if (msg.full === true) {
              // Whole state (after connecting or a reset), see paramStore.receiveFull.
              paramStore.receiveFull(msg.ids, msg.values);
            } else {
              paramStore.receiveBatch(msg.ids, msg.values);
            }
          }
        }
      } catch { /* ignore malformed */ }
    };

    this.ws.onclose = () => {
      this.connected = false;
      modShapesStore.disconnected();
      if (this.wsPingTimer) { clearInterval(this.wsPingTimer); this.wsPingTimer = null; }
      // WP-193 Finding (Task 19): Engine-Neustart fuehrt zu stale sceneStateStore
      // im UI (letzter scene_state-Event bleibt sichtbar). Beim Disconnect auf
      // Defaults zuruecksetzen — neuer Engine sendet bei save/recall neue Events,
      // aber ein frisch gestarteter Engine ohne Scenes wuerde sonst stumm bleiben.
      // Every layer's (#540: only A's went back, B to D kept the old state).
      for (let layer = 0; layer < 4; layer++) {
        sceneStateStore.receive({
          layer,
          saved: [false, false, false, false],
          dominant: 0,
          all_saved: false,
        });
      }
      console.info('[bridge] WebSocket disconnected, reconnecting...');
      this.scheduleReconnect();
    };

    this.ws.onerror = () => {
      // onclose will fire after this
    };
  }

  private sendPing(): void {
    if (this.ws?.readyState === WebSocket.OPEN) {
      this._pendingPingTs = performance.now();
      this.ws.send(JSON.stringify({ cmd: 'ping', val: 0 }));
    }
  }

  private scheduleReconnect(): void {
    if (this.wsReconnectTimer) return;
    this.wsReconnectTimer = setTimeout(() => {
      this.wsReconnectTimer = null;
      this.connectWebSocket();
    }, 2000);
  }
}

export const bridge = new SynthBridge();
