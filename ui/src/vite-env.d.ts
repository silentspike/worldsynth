/// <reference types="svelte" />
/// <reference types="vite/client" />

interface ImportMetaEnv {
  readonly VITE_SYNTH_WS_URL?: string;
  /** The engine's WebSocket token for the dev server (#536). */
  readonly VITE_SYNTH_WS_TOKEN?: string;
}
