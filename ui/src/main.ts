import { mount } from 'svelte';
import App from './App.svelte';
import './app.css';
import { bridge } from '$lib/bridge';

const app = mount(App, { target: document.getElementById('app')! });

// WP-193: Bridge IMMER global exponieren (nicht nur DEV). WebKit-Transport
// ruft window.__bridge._receiveSceneState / _receiveParamValues via
// evaluate_javascript vom Host — braucht stabile Referenz in Production.
(window as unknown as Record<string, unknown>).__bridge = bridge;

if (import.meta.env.DEV) {
  // Auto-load layout overrides in dev mode (WP-127)
  import('$lib/stores/layout.svelte').then(({ layoutStore }) => {
    layoutStore.load();
  });
}

export default app;
