// Vote rules of ocrVariantVote.js on hand-made DI words (no Azure, no images).
const test = require('node:test');
const assert = require('node:assert');
const { voteLine, applyEdits, weakLines, VARIANTS } = require('../src/ocrVariantVote');
const { cropBox, VARIANTS: OPS } = require('../src/imageVariants');

const rect = (x0, y0, x1, y1) => [x0, y0, x1, y0, x1, y1, x0, y1];
const word = (content, confidence, x0, x1, offset) => ({ content, confidence, polygon: rect(x0, 0, x1, 20), span: { offset, length: content.length } });
const reading = (content, x0, x1, confidence = 0.9) => ({ content, confidence, b: [x0, 0, x1, 20] });
const all = (f) => Object.fromEntries(VARIANTS.map((v, i) => [v, f(v, i)]));

test('majority of variants replaces a weak word', () => {
  const w = word('ロ', 0.4, 10, 30, 0);
  const l = { index: 0, weak: [w], words: [w] };
  // 口 x5 vs ロ x2 + original = 3
  const { words, edits } = voteLine(l, all((v, i) => [reading(i < 5 ? '口' : 'ロ', 10, 30)]));
  assert.equal(words[0].final, '口');
  assert.equal(applyEdits('ロ', edits).text, '口');
});

test('a tie that includes the original keeps the original', () => {
  const w = word('ロ', 0.4, 10, 30, 0);
  const l = { index: 0, weak: [w], words: [w] };
  // 口 x4, ロ x3 + original = 4 -> tie -> original
  const r = voteLine(l, all((v, i) => [reading(i < 4 ? '口' : 'ロ', 10, 30)]));
  assert.equal(r.words[0].final, 'ロ');
  assert.equal(r.edits.length, 0);
});

test('a word covering < 60 % of the weak box does not vote; no reading = no vote', () => {
  const w = word('ロ', 0.4, 10, 30, 0);
  const l = { index: 0, weak: [w], words: [w] };
  const r = voteLine(l, all((v, i) => (i === 0 ? null : [reading('口', 25, 60)])));   // covers 5/20 of the weak box
  assert.equal(r.words[0].final, 'ロ');
  assert.deepEqual(Object.values(r.words[0].votes), VARIANTS.map(() => null));
});

test('split-character rule absorbs the neighbour the winner also covers', () => {
  const a = word('シ', 0.95, 0, 10, 0), b = word('ェ', 0.78, 10, 22, 1);      // DI split 江 into シ + ェ
  const l = { index: 0, weak: [b], words: [a, b] };
  const r = voteLine(l, all((v, i) => [reading(i < 5 ? '江' : 'ェ', 0, 22)]));
  assert.equal(r.words[0].final, '江');
  assert.deepEqual(r.words[0].absorbed, ['シ']);
  assert.equal(applyEdits('シェロ', r.edits).text, '江ロ');
});

test('overlapping edits keep the one with more votes', () => {
  const recA = {}, recB = {};
  const { text, keep } = applyEdits('abcd', [{ s0: 0, s1: 2, final: 'X', n: 5, conf: 1, rec: recA }, { s0: 1, s1: 3, final: 'Y', n: 3, conf: 9, rec: recB }]);
  assert.equal(text, 'Xcd'); assert.equal(keep.length, 1); assert.equal(recB.dropped, true);
});

test('weak = handwritten and confidence < 0.92', () => {
  const a = { content: 'ab', styles: [{ isHandwritten: true, spans: [{ offset: 1, length: 1 }] }], pages: [{ unit: 'pixel',
    words: [word('a', 0.5, 0, 10, 0), word('b', 0.5, 10, 20, 1)], lines: [{ content: 'ab', polygon: rect(0, 0, 20, 20), spans: [{ offset: 0, length: 2 }] }] }] };
  const ls = weakLines(a);
  assert.equal(ls.length, 1); assert.deepEqual(ls[0].weak.map((w) => w.content), ['b']);
});

test('crop box: line box + 20 px, at least 50 px, inside the image', () => {
  assert.deepEqual(cropBox(rect(100, 100, 300, 130), 1000, 1000), [80, 80, 320, 150]);
  assert.deepEqual(cropBox(rect(5, 5, 10, 10), 1000, 1000), [0, 0, 32, 32]);
  assert.deepEqual(cropBox(rect(100, 100, 102, 102), 1000, 1000), [76, 76, 126, 126]);
});

test('bw and gamma variants', () => {
  const rgb = { data: Uint8Array.from([0, 0, 0, 200, 200, 200]), width: 2, height: 1, channels: 3 };
  assert.deepEqual([...OPS.bw(rgb).data], [0, 255]);
  assert.deepEqual([...OPS['gamma0.6'](rgb).data], [0, 0, 0, 170, 170, 170]);
});
