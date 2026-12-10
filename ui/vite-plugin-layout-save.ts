/** Vite dev-server plugin for layout.json persistence (WP-127) */
import type { Plugin } from 'vite';
import { readFileSync, writeFileSync, existsSync } from 'node:fs';
import { resolve } from 'node:path';

export function layoutSavePlugin(): Plugin {
  const layoutPath = resolve(process.cwd(), 'layout.json');

  return {
    name: 'worldsynth-layout-save',
    apply: 'serve',

    configureServer(server) {
      server.middlewares.use('/api/save-layout', (req, res) => {
        if (req.method === 'POST') {
          let body = '';
          req.on('data', (chunk: string) => { body += chunk; });
          req.on('end', () => {
            try {
              JSON.parse(body);
              writeFileSync(layoutPath, body, 'utf-8');
              res.writeHead(200, { 'Content-Type': 'application/json' });
              res.end('{"ok":true}');
            } catch {
              res.writeHead(400, { 'Content-Type': 'application/json' });
              res.end('{"error":"Invalid JSON"}');
            }
          });
        } else if (req.method === 'GET') {
          if (existsSync(layoutPath)) {
            res.writeHead(200, { 'Content-Type': 'application/json' });
            res.end(readFileSync(layoutPath, 'utf-8'));
          } else {
            res.writeHead(200, { 'Content-Type': 'application/json' });
            res.end('{}');
          }
        } else {
          res.writeHead(405, { 'Content-Type': 'application/json' });
          res.end('{"error":"Method not allowed"}');
        }
      });
    },
  };
}
