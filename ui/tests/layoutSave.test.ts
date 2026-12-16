import assert from 'node:assert/strict';
import { createServer, request } from 'node:http';
import type { AddressInfo } from 'node:net';
import { existsSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { fromOwnPage, layoutHandler } from '../vite-plugin-layout-save.ts';

test("the server's own page is told from any other by its origin", () => {
  for (const host of ['localhost:5173', '127.0.0.1:5173', '[::1]:5173']) assert.equal(fromOwnPage(`http://${host}`, host), true, host);
  for (const [other, host] of [
    [undefined, 'localhost:5173'], ['', 'localhost:5173'], ['null', 'localhost:5173'], ['file://', 'localhost:5173'],
    ['https://example.com', 'localhost:5173'], ['http://localhost.example.com:5173', 'localhost:5173'],
    ['http://localhost:3000', 'localhost:5173'],  // the page of another program here
    ['http://example.com:5173', 'example.com:5173'],  // a name that points here
    ['http://localhost:5173', undefined],
  ]) assert.equal(fromOwnPage(other, host), false, `${other} at ${host}`);
});

test("the layout is saved for the server's own page only, and read back as it was", async () => {
  const dir = mkdtempSync(join(tmpdir(), 'layout-'));
  const file = join(dir, 'layout.json');
  const server = createServer(layoutHandler(file));
  await new Promise<void>((done) => server.listen(0, '127.0.0.1', done));
  const own = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  const url = `${own}/`;
  const post = (body: string, headers: Record<string, string>) => fetch(url, { method: 'POST', body, headers });
  try {
    assert.equal(await (await fetch(url)).text(), '{}');
    // Without a preflight too: a plain text body is sent to any server.
    assert.equal((await post('{"version":1}', { origin: 'https://example.com', 'content-type': 'text/plain' })).status, 403);
    assert.equal((await post('{"version":1}', { origin: 'http://127.0.0.1:1' })).status, 403);
    assert.equal((await post('{"version":1}', {})).status, 403);
    assert.equal(existsSync(file), false);

    assert.equal((await post('{"version":1}', { origin: own })).status, 200);
    assert.equal(await (await fetch(url)).text(), '{"version":1}');
    assert.equal((await post('no json', { origin: own })).status, 400);
    assert.equal(readFileSync(file, 'utf-8'), '{"version":1}');
    assert.equal((await fetch(url, { method: 'DELETE' })).status, 405);

    // A character of two bytes, cut between them.
    const bytes = Buffer.from('{"name":"ü"}'), cut = bytes.indexOf(0xc3) + 1;
    const req = request(url, { method: 'POST', headers: { origin: own } });
    const answered = new Promise<void>((done) => req.on('response', (res) => { res.resume(); res.on('end', done); }));
    req.setNoDelay(true);
    req.write(bytes.subarray(0, cut));
    await new Promise((done) => setTimeout(done, 50));
    req.end(bytes.subarray(cut));
    await answered;
    assert.equal(readFileSync(file, 'utf-8'), '{"name":"ü"}');
  } finally {
    server.close();
    rmSync(dir, { recursive: true });
  }
});
