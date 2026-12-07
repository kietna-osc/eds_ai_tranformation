/* OCR with the line-variant vote (POST /ocr/read-voted).
   Same request body as DI prebuilt-read ({ "base64Source": "..." }) and the same response shape as DI's final
   "Get analyze result" ({ status, analyzeResult }), so a flow can swap the DI call + polling loop for this one call
   and keep reading analyzeResult.content.

   1. DI prebuilt-read on the whole image (the first run).
   2. Weak word = handwritten (styles.isHandwritten) and confidence < 0.92. Every line holding one is cropped
      (imageVariants.cropBox) and turned into the variants in VARIANTS; each variant goes to DI on its own.
   3. Vote per weak word: a variant word is a candidate when it covers >= 60 % of the weak word's box; per variant
      only the largest overlap votes; none = no vote. The original reading counts 1 vote; most votes wins; a tie that
      includes the original keeps it; a tie without it goes to the higher summed confidence.
   4. Split-character rule: when the winner differs, a directly neighbouring first-run word on the line is replaced
      too if at least half of the winner's variant boxes cover >= 60 % of it. Overlapping changes: the one with more
      votes, then higher summed confidence, is kept.
   5. analyzeResult.content (and the changed lines' content) carry the corrected text. Word and span offsets stay
      those of the first run. analyzeResult.variantVote lists what was changed and how long each part took.
   Port of experiments/variant_vote (steps 1, 4, 7). DI: VARIANT_DI_ENDPOINT, with VARIANT_DI_KEY or, without it,
   the app's managed identity (role Cognitive Services User on the DI resource). */

const iv = require('./imageVariants');

const WEAK_CONF = 0.92, COVER = 0.6;
const VARIANTS = ['bw', 'gauss1', 'median3', 'close3', 'sharpen', 'gamma0.6', 'adaptive_gauss'];
const API = 'documentintelligence/documentModels/prebuilt-read:analyze?api-version=2024-11-30';
const env = (k, d) => (process.env[k] === undefined || process.env[k] === '' ? d : process.env[k]);

// ---------------------------------------------------------------- DI client
let credential = null;
async function authHeaders() {
  const key = env('VARIANT_DI_KEY');
  if (key) return { 'Ocp-Apim-Subscription-Key': key };
  if (!credential) { const { DefaultAzureCredential } = require('@azure/identity'); credential = new DefaultAzureCredential(); }
  const t = await credential.getToken('https://cognitiveservices.azure.com/.default');
  return { Authorization: `Bearer ${t.token}` };
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/** fetch with retries on 429 / 5xx / network errors, honouring Retry-After; stops at `deadline` (ms epoch). */
async function send(url, init, deadline, stats) {
  for (let k = 0; ; k++) {
    let res;
    try { res = await fetch(url, { ...init, headers: { ...init.headers, ...(await authHeaders()) } }); } catch (e) {
      if (k < 5 && Date.now() + 2 ** k * 500 < deadline) { await sleep(2 ** k * 500); continue; }
      throw e;
    }
    if (res.status === 429 || res.status >= 500) {
      if (res.status === 429) stats.throttled++;
      const wait = Math.min(10000, 1000 * (Number(res.headers.get('retry-after')) || 2 ** k * 0.5));
      if (k < 8 && Date.now() + wait < deadline) { await sleep(wait); continue; }
    }
    return res;
  }
}

/** prebuilt-read on one document; body = JSON { base64Source } or raw image bytes. -> final response JSON. */
async function analyze(body, contentType, deadline, stats) {
  const endpoint = String(env('VARIANT_DI_ENDPOINT', '')).replace(/\/+$/, '');
  if (!endpoint) throw new Error('VARIANT_DI_ENDPOINT is not set');
  if (Date.now() > deadline - 3000) throw new Error('deadline reached, not sent');
  stats.calls++;
  const post = await send(`${endpoint}/${API}`, { method: 'POST', headers: { 'Content-Type': contentType }, body }, deadline, stats);
  if (post.status !== 202) throw new Error(`DI analyze HTTP ${post.status}: ${(await post.text()).slice(0, 300)}`);
  const loc = post.headers.get('operation-location');
  for (let wait = 500; ; wait = Math.min(1000, wait + 250)) {
    if (Date.now() + wait > deadline) throw new Error('DI result not ready before the deadline');
    await sleep(wait);
    const get = await send(loc, { method: 'GET', headers: {} }, deadline, stats);
    if (!get.ok) throw new Error(`DI result HTTP ${get.status}: ${(await get.text()).slice(0, 300)}`);
    const json = await get.json();
    if (json.status === 'succeeded' || json.status === 'failed') return json;
  }
}

/** Runs async jobs with at most `n` in flight. */
async function pool(jobs, n) {
  const out = new Array(jobs.length); let next = 0;
  await Promise.all(Array.from({ length: Math.min(n, jobs.length) }, async () => { while (next < jobs.length) { const i = next++; out[i] = await jobs[i](); } }));
  return out;
}

// ---------------------------------------------------------------- geometry + vote
const box = (p) => { const x = p.filter((_, i) => i % 2 === 0), y = p.filter((_, i) => i % 2 === 1); return [Math.min(...x), Math.min(...y), Math.max(...x), Math.max(...y)]; };
const area = (b) => Math.max(0, b[2] - b[0]) * Math.max(0, b[3] - b[1]);
const inter = (a, b) => area([Math.max(a[0], b[0]), Math.max(a[1], b[1]), Math.min(a[2], b[2]), Math.min(a[3], b[3])]);
const inSpans = (off, spans) => spans.some((s) => off >= s.offset && off < s.offset + s.length);

/** Weak lines of a first-run analyzeResult: [{ index, line, weak: [word], words: [word of the line] }]. */
function weakLines(a) {
  const page = a.pages && a.pages[0];
  if (!page) return [];
  const hw = (a.styles || []).filter((s) => s.isHandwritten).flatMap((s) => s.spans);
  const weak = (page.words || []).filter((w) => w.confidence < WEAK_CONF && inSpans(w.span.offset, hw));
  return (page.lines || []).map((line, index) => ({
    index, line,
    weak: weak.filter((w) => inSpans(w.span.offset, line.spans)),
    words: (page.words || []).filter((w) => inSpans(w.span.offset, line.spans)),
  })).filter((l) => l.weak.length);
}

/** Vote on one line. readings: { variant: [{ content, confidence, b }] } in photo pixels (null = DI failed).
    -> { words: [result per weak word], edits: [{ s0, s1, final, n, conf, rec }] } */
function voteLine(l, readings) {
  const words = [], edits = [];
  for (const w of l.weak) {
    const wb = box(w.polygon), votes = { original: { text: w.content, confidence: w.confidence } };
    for (const v of VARIANTS) {
      const list = readings[v];
      const h = list && list.map((x) => ({ x, o: inter(x.b, wb) })).filter((h) => h.o >= COVER * area(wb)).sort((p, q) => q.o - p.o)[0];
      votes[v] = h ? { text: h.x.content, confidence: h.x.confidence, b: h.x.b } : null;
    }
    const t = {};
    for (const x of Object.values(votes)) if (x) { t[x.text] = t[x.text] || { n: 0, conf: 0 }; t[x.text].n++; t[x.text].conf += x.confidence; }
    const r = Object.entries(t).sort((x, y) => y[1].n - x[1].n || (x[0] === w.content ? -1 : y[0] === w.content ? 1 : 0) || y[1].conf - x[1].conf);
    const top = r[0][1].n, tied = r.filter((x) => x[1].n === top).map((x) => x[0]);
    const final = tied.includes(w.content) ? w.content : r[0][0];
    let s0 = w.span.offset, s1 = w.span.offset + w.span.length; const absorbed = [];
    if (final !== w.content) {
      const voters = VARIANTS.map((v) => votes[v]).filter((x) => x && x.text === final);
      const i = l.words.findIndex((x) => x.span.offset === w.span.offset);
      for (const j of [i - 1, i + 1]) {
        const nb = l.words[j]; if (!nb) continue; const nbb = box(nb.polygon);
        if (voters.filter((x) => inter(x.b, nbb) >= COVER * area(nbb)).length >= Math.ceil(voters.length / 2)) {
          absorbed.push(nb.content); s0 = Math.min(s0, nb.span.offset); s1 = Math.max(s1, nb.span.offset + nb.span.length);
        }
      }
    }
    const rec = { line: l.index, word: w.content, confidence: w.confidence, final, changed: final !== w.content, absorbed,
      tally: r.map(([k, x]) => `${k}×${x.n}`).join(' '),
      votes: Object.fromEntries(VARIANTS.map((v) => [v, votes[v] ? votes[v].text : null])) };
    words.push(rec);
    if (rec.changed) edits.push({ s0, s1, final, n: top, conf: t[final].conf, rec });
  }
  return { words, edits };
}

/** Keeps non-overlapping edits (more votes, then higher summed confidence) and applies them to the text. */
function applyEdits(content, edits) {
  const keep = [];
  for (const e of [...edits].sort((x, y) => y.n - x.n || y.conf - x.conf)) {
    if (keep.every((k) => e.s1 <= k.s0 || e.s0 >= k.s1)) keep.push(e); else e.rec.dropped = true;
  }
  let text = content;
  for (const e of [...keep].sort((x, y) => y.s0 - x.s0)) text = text.slice(0, e.s0) + e.final + text.slice(e.s1);
  return { text, keep };
}
function correctedLine(content, line, keep) {
  const s0 = line.spans[0].offset, last = line.spans[line.spans.length - 1], s1 = last.offset + last.length;
  let t = content.slice(s0, s1);
  for (const e of keep.filter((e) => e.s0 >= s0 && e.s1 <= s1).sort((x, y) => y.s0 - x.s0)) t = t.slice(0, e.s0 - s0) + e.final + t.slice(e.s1 - s0);
  return t;
}

// ---------------------------------------------------------------- the whole run
/** base64 image -> DI-shaped final result with the corrected content. */
async function readVoted(base64, log = () => {}) {
  const t0 = Date.now();
  const deadline = t0 + Number(env('VARIANT_DEADLINE_MS', 60000));         // flows give an HTTP action about 120 s; OpenAI still follows
  const stats = { calls: 0, throttled: 0 };
  const first = await analyze(JSON.stringify({ base64Source: base64 }), 'application/json', deadline, stats);
  const tFirst = Date.now() - t0;
  if (first.status !== 'succeeded') return first;
  const a = first.analyzeResult, vv = { version: 1, variants: VARIANTS, weakWords: 0, lines: 0, changed: [], diCalls: 0, throttled: 0, skipped: null };
  a.variantVote = vv;
  const page = a.pages && a.pages[0];
  const lines = weakLines(a);
  vv.weakWords = lines.reduce((s, l) => s + l.weak.length, 0); vv.lines = lines.length;
  const finish = () => { vv.diCalls = stats.calls; vv.throttled = stats.throttled; vv.ms = { first: tFirst, total: Date.now() - t0 }; return first; };
  if (!lines.length) return finish();
  if (!page || page.unit !== 'pixel') { vv.skipped = `page unit ${page && page.unit} (not an image)`; return finish(); }

  let img;
  try { img = await iv.decode(Buffer.from(base64, 'base64')); } catch (e) { vv.skipped = `image not readable: ${e.message}`; return finish(); }
  if (img.width !== page.width || img.height !== page.height) { vv.skipped = `image ${img.width}x${img.height} differs from DI page ${page.width}x${page.height}`; return finish(); }

  // variants: one PNG per (line, variant), made inside each job so image work overlaps the DI calls in flight
  const jobs = [], slots = [];
  for (const l of lines) {
    const b = iv.cropBox(l.line.polygon, img.width, img.height), rgb = iv.crop(img, b);
    l.readings = {};
    for (const v of VARIANTS) {
      slots.push([l, v]);
      jobs.push(async () => {
        try {
          const png = await iv.encodePng(iv.VARIANTS[v](rgb));
          const r = await analyze(png, 'application/octet-stream', deadline, stats);
          if (r.status !== 'succeeded') return null;
          return ((r.analyzeResult.pages[0] || {}).words || []).map((w) => ({
            content: w.content, confidence: w.confidence, b: box(w.polygon.map((p, i) => p + (i % 2 === 0 ? b[0] : b[1]))) }));
        } catch (e) { log(`variant ${v} line ${l.index}: ${e.message}`); return null; }
      });
    }
  }
  const tVar = Date.now();
  const results = await pool(jobs, Number(env('VARIANT_DI_CONCURRENCY', 12)));
  results.forEach((r, i) => { const [l, v] = slots[i]; l.readings[v] = r; });
  vv.failedVariantCalls = results.filter((r) => r === null).length;

  const edits = [], words = [];
  for (const l of lines) { const r = voteLine(l, l.readings); edits.push(...r.edits); words.push(...r.words); }
  const { text, keep } = applyEdits(a.content, edits);
  for (const l of lines) l.line.content = correctedLine(a.content, l.line, keep);
  a.firstRunContent = a.content;
  a.content = text;
  vv.changed = words.filter((w) => w.changed).map(({ line, word, final, absorbed, tally, dropped }) => ({ line, from: word, alsoReplaced: absorbed, to: final, tally, applied: !dropped }));
  vv.weak = words;
  finish(); vv.ms.variants = Date.now() - tVar;
  return first;
}

module.exports = { readVoted, voteLine, applyEdits, weakLines, VARIANTS };
