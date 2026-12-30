// node --test ui/tests/
//
// The MIDI clock in the window: the two switches show what the engine does
// and send one wish each, and the tempo field gives way to the clock that leads.
import { after, before, beforeEach, test } from 'node:test';
import assert from 'node:assert/strict';
import { openWindow, tagOf, textOf, type TestWindow } from './window.ts';

let w: TestWindow;
let clock: any;
let paramStore: any;
let P: Record<string, number>;

/** As io/ws_clock.zig writes it. */
const STATE = { type: 'clock_state', available: true, follow: false, send: false, port: false, heard: false, leading: false, running: false, bpm: 0, dropped: 0 };
const pressed = (html: string, testid: string) => /aria-pressed="true"/.test(tagOf(html, testid)!);

/** A metering frame that says `tempo` and who leads it (1: not the parameter, 2: a MIDI clock). */
function meter(tempo: number, flags: number): void {
  const bytes = new ArrayBuffer(4148);
  const view = new DataView(bytes);
  view.setFloat32(4140, tempo, true);
  view.setUint32(4144, flags, true);
  w.frame(bytes);
}

before(async () => {
  w = await openWindow();
  ({ clockStore: clock } = await w.load('stores/clock.svelte.ts'));
  ({ paramStore } = await w.load('stores/params.svelte.ts'));
  ({ P } = await w.load('params/engine.ts'));
});
after(() => w?.close());
beforeEach(() => {
  clock.dismissError();
  w.say(STATE);
  meter(0, 0);
  w.sent();
});

test('in a plugin there is no MIDI clock to switch', async () => {
  w.say({ ...STATE, available: false });
  assert.equal(tagOf(await w.draw('ClockIn'), 'clock-in'), null);
});

test('each switch shows the engine, and its tempo is read whether it is followed or not', async () => {
  let html = await w.draw('ClockIn');
  assert.deepEqual([pressed(html, 'btn-clock-sync'), pressed(html, 'btn-clock-out'), textOf(html, 'clock-bpm')], [false, false, '---']);
  w.say({ ...STATE, heard: true, running: true, bpm: 97.5 });
  html = await w.draw('ClockIn');
  assert.deepEqual([pressed(html, 'btn-clock-sync'), textOf(html, 'clock-bpm')], [false, '97.5']);
  // On, and no clock comes: the switch is the wish, not what leads.
  w.say({ ...STATE, follow: true });
  assert.equal(pressed(await w.draw('ClockIn'), 'btn-clock-sync'), true);
  w.say({ ...STATE, follow: true, heard: true, leading: true, running: true, bpm: 97.5 });
  assert.equal(pressed(await w.draw('ClockIn'), 'btn-clock-sync'), true);
});

test('a clock that is sent nowhere is marked and says why', async () => {
  w.say({ ...STATE, send: true, port: false });
  let tag = tagOf(await w.draw('ClockIn'), 'btn-clock-out')!;
  assert.match(tag, /\bfault\b/);
  assert.match(tag, /no MIDI output/);
  // The engine looks for one by itself: nobody has to switch.
  assert.match(tag, /looked for every second/);
  w.say({ ...STATE, send: true, port: true });
  tag = tagOf(await w.draw('ClockIn'), 'btn-clock-out')!;
  assert.doesNotMatch(tag, /\bfault\b/);
});

test('the lamp of SYNC tells a clock that leads and runs from one that was not started', async () => {
  const lamp = async (state: object) => {
    w.say({ ...STATE, follow: true, bpm: 120, ...state });
    return /class="(led[^"]*)"/.exec(await w.draw('ClockIn'))![1].split(/\s+/).filter((name) => name === 'lit' || name === 'waits');
  };
  assert.deepEqual(await lamp({ heard: false }), []);
  assert.deepEqual(await lamp({ heard: true, leading: true, running: false }), ['lit', 'waits']);
  assert.deepEqual(await lamp({ heard: true, leading: true, running: true }), ['lit']);
});

test('a switch asks for itself alone', () => {
  clock.setFollow(true);
  clock.setSend(true);
  clock.setFollow(false);
  assert.deepEqual(w.sent(), [{ cmd: 'clock_set', follow: true }, { cmd: 'clock_set', send: true }, { cmd: 'clock_set', follow: false }]);
});

test('a refusal stays while the clock goes on, until it is read or a switch is used', async () => {
  const refuse = () => w.say({ ok: false, action: 'clock_set', error: 'not saved: the disk is full' });
  refuse();
  w.say({ ...STATE, heard: true, bpm: 120 });
  assert.equal(textOf(await w.draw('ClockIn'), 'clock-error'), 'not saved: the disk is full');
  clock.dismissError();
  assert.equal(tagOf(await w.draw('ClockIn'), 'clock-error'), null);
  refuse();
  clock.setSend(false);
  assert.equal(clock.refused, '');
  w.say({ ok: false, error: 'preset: no such file' });
  assert.equal(clock.refused, '');
});

test('the tempo field shows the tempo in effect and whose it is, and its own again afterwards', async () => {
  paramStore.receive(P.tempo, 140);
  const field = async () => {
    const html = await w.draw('TempoField');
    const tag = tagOf(html, 'field-tempo')!;
    return [/aria-valuenow="([^"]*)"/.exec(tag)![1], /aria-readonly="([^"]*)"/.exec(tag)![1], /class="tempo-label[^"]*">([^<]*)</.exec(html)![1]];
  };
  assert.deepEqual(await field(), ['140', 'false', 'BPM']);
  meter(97.5, 5); // a MIDI clock's, which leads as a host does
  assert.deepEqual(await field(), ['97.5', 'true', 'CLK']);
  meter(97.5, 1); // a host's
  assert.deepEqual(await field(), ['97.5', 'true', 'BPM']);
  meter(140, 0);
  assert.deepEqual(await field(), ['140', 'false', 'BPM']);
});
