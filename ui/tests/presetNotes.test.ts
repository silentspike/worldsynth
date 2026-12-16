// node --test ui/tests/. What the browser says about the sound files of a preset.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { loadNote, outsideNote, shownName } from '../src/lib/utils/presetNotes.ts';

test('a missing sound file is named with its layer and oscillator', () => {
  const missing = [{ layer: 1, osc: 2, name: 'drums/kick.wav' }];
  assert.match(loadNote(1, missing), /^sound file missing: drums\/kick\.wav \(layer B, oscillator 3\);/);
  assert.doesNotMatch(loadNote(1, missing), /values of the preset/);
  assert.match(loadNote(3, missing), /kick\.wav.*; 2 values of the preset/);
});

test('a preset that loads whole has no note, and one of an engine that names no files has the old one', () => {
  assert.equal(loadNote(0, undefined), '');
  assert.equal(loadNote(undefined, 'x'), '');
  assert.match(loadNote(2, undefined), /^2 values of the preset/);
  assert.match(loadNote(1, [{ layer: 'A' }, null]), /^1 values of the preset/);
});

test('a save that keeps a path says so, any other says nothing', () => {
  assert.equal(outsideNote(undefined), '');
  assert.equal(outsideNote(0), '');
  assert.match(outsideNote(1), /a sound file of it lies outside/);
  assert.match(outsideNote(2), /2 sound files of it lie outside.*without them/);
});

test('a sound of no preset is shown as what it is, not by the name of the one before', () => {
  assert.equal(shownName([], 'user', ''), 'Project');
  assert.equal(shownName([], 'user', 'No File Here'), 'No File Here');
});

test('a factory preset is shown by its name, never by its path, and the list has the last word', () => {
  const list = [
    { name: 'Deep One', bank: 'factory', ref: 'bass/deep-1.wsp' },
    { name: 'bass/deep-1.wsp', bank: 'user', ref: 'bass/deep-1.wsp' },
  ];
  assert.equal(shownName([], 'factory', 'bass/deep-1.wsp'), 'deep-1');
  assert.equal(shownName(list, 'factory', 'bass/deep-1.wsp'), 'Deep One');
  assert.equal(shownName(list, 'factory', 'Deep.wsp'), 'Deep');
  assert.equal(shownName(list, 'user', 'A.wsp'), 'A.wsp');
});
