/** Vite dev-server plugin for layout.json persistence (WP-127) */
import type { Plugin } from 'vite';
import type { IncomingMessage, ServerResponse } from 'node:http';
import { readFileSync, writeFileSync, existsSync } from 'node:fs';
import { resolve } from 'node:path';

const OWN_HOSTS = ['localhost', '127.0.0.1', '[::1]'];

/**
 * Whether a request to write comes from the page this server gives out, on this machine. A browser names the page with
 * every POST. Another port is another program's page; another name may point here too.
 */
export function fromOwnPage(origin: string | undefined, host: string | undefined): boolean {
  try {
    const page = new URL(origin ?? '');
    return /^https?:$/.test(page.protocol) && OWN_HOSTS.includes(page.hostname) && page.host === host;
  } catch {
    return false;
  }
}

/** GET gives the layout saved in `layoutPath`, POST saves it. */
export function layoutHandler(layoutPath: string) {
  return (req: IncomingMessage, res: ServerResponse): void => {
    const answer = (status: number, json: string): void => {
      res.writeHead(status, { 'Content-Type': 'application/json' });
      res.end(json);
    };
    if (req.method === 'GET') {
      answer(200, existsSync(layoutPath) ? readFileSync(layoutPath, 'utf-8') : '{}');
    } else if (req.method !== 'POST') {
      answer(405, '{"error":"Method not allowed"}');
    } else if (!fromOwnPage(req.headers.origin, req.headers.host)) {
      req.resume();
      answer(403, '{"error":"Only the page of this server saves the layout"}');
    } else {
      let body = '';
      req.setEncoding('utf8');  // whole characters, wherever the chunks end
      req.on('data', (chunk: string) => { body += chunk; });
      req.on('end', () => {
        try {
          JSON.parse(body);
          writeFileSync(layoutPath, body, 'utf-8');
          answer(200, '{"ok":true}');
        } catch {
          answer(400, '{"error":"Invalid JSON"}');
        }
      });
    }
  };
}

export function layoutSavePlugin(): Plugin {
  return {
    name: 'worldsynth-layout-save',
    apply: 'serve',

    configureServer(server) {
      server.middlewares.use('/api/save-layout', layoutHandler(resolve(process.cwd(), 'layout.json')));
    },
  };
}
