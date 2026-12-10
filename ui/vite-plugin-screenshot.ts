/** Vite dev-server plugin for TestHarness screenshot persistence (WP-164) */
import type { Plugin } from 'vite';
import { writeFileSync, mkdirSync } from 'node:fs';
import { resolve, dirname } from 'node:path';

export function screenshotPlugin(): Plugin {
  const screenshotDir = resolve(process.cwd(), '..', 'docs', 'screenshots');

  return {
    name: 'worldsynth-screenshot',
    apply: 'serve',

    configureServer(server) {
      // POST /api/screenshot — save base64 image data to disk
      server.middlewares.use('/api/screenshot', (req, res) => {
        // CORS headers for file:// origin (WebKitGTK)
        res.setHeader('Access-Control-Allow-Origin', '*');
        res.setHeader('Access-Control-Allow-Methods', 'POST, OPTIONS');
        res.setHeader('Access-Control-Allow-Headers', 'Content-Type');
        if (req.method === 'OPTIONS') { res.writeHead(204); res.end(); return; }
        if (req.method !== 'POST') {
          res.writeHead(405, { 'Content-Type': 'application/json' });
          res.end('{"error":"POST only"}');
          return;
        }

        let body = '';
        req.on('data', (chunk: string) => { body += chunk; });
        req.on('end', () => {
          try {
            const { name, data } = JSON.parse(body);
            if (!name || !data) {
              res.writeHead(400, { 'Content-Type': 'application/json' });
              res.end('{"error":"name and data required"}');
              return;
            }

            mkdirSync(screenshotDir, { recursive: true });
            const ts = Date.now();
            const ext = data.length > 100 && data.startsWith('/9j/') ? 'jpg' : 'png';
            const filename = `${name}_${ts}.${ext}`;
            const filepath = resolve(screenshotDir, filename);
            writeFileSync(filepath, Buffer.from(data, 'base64'));

            const relPath = `docs/screenshots/${filename}`;
            console.log(`[screenshot] Saved ${relPath} (${Math.round(data.length * 0.75 / 1024)}KB)`);

            res.writeHead(200, { 'Content-Type': 'application/json' });
            res.end(JSON.stringify({ ok: true, path: relPath, size: data.length }));
          } catch (e) {
            res.writeHead(500, { 'Content-Type': 'application/json' });
            res.end(JSON.stringify({ error: String(e) }));
          }
        });
      });

      // POST /api/test-recording — save recorded test events as JSON
      const testsDir = resolve(process.cwd(), '..', 'tests');
      server.middlewares.use('/api/test-recording', (req, res) => {
        res.setHeader('Access-Control-Allow-Origin', '*');
        res.setHeader('Access-Control-Allow-Methods', 'POST, OPTIONS');
        res.setHeader('Access-Control-Allow-Headers', 'Content-Type');
        if (req.method === 'OPTIONS') { res.writeHead(204); res.end(); return; }
        if (req.method !== 'POST') {
          res.writeHead(405, { 'Content-Type': 'application/json' });
          res.end('{"error":"POST only"}');
          return;
        }
        let body = '';
        req.on('data', (chunk: string) => { body += chunk; });
        req.on('end', () => {
          try {
            const { name, events } = JSON.parse(body);
            mkdirSync(testsDir, { recursive: true });
            const filename = `${name || 'recording'}.json`;
            const filepath = resolve(testsDir, filename);
            writeFileSync(filepath, JSON.stringify({ name, events, recorded_at: new Date().toISOString() }, null, 2));
            console.log(`[test-recording] Saved tests/${filename} (${events.length} events)`);
            res.writeHead(200, { 'Content-Type': 'application/json' });
            res.end(JSON.stringify({ ok: true, path: `tests/${filename}`, count: events.length }));
          } catch (e) {
            res.writeHead(500, { 'Content-Type': 'application/json' });
            res.end(JSON.stringify({ error: String(e) }));
          }
        });
      });
    },
  };
}
