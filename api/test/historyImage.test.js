/* History images as bytes: historyList image_mode=inline, historyImage, historyImageDownload.
   Uses the in-memory fakes in harness.js: image_url "blob:<name>" is an image in Blob Storage. */
const test = require('node:test');
const assert = require('node:assert/strict');
const { calls, data, call, get } = require('./harness');

data.history = [
  { history_id: 1, slip_no: 'A', status: 'Notified', created_at: '2026-11-01T00:03:00Z', image_url: 'blob:one.jpg' },
  { history_id: 2, slip_no: 'B', status: 'Notified', created_at: '2026-11-01T00:02:00Z', image_url: '/Shared%20Documents/x.jpg' },
  { history_id: 3, slip_no: 'C', status: 'Notified', created_at: '2026-11-01T00:01:00Z', image_url: 'blob:broken' },
];

test('historyList image_mode=inline: preview bytes, no storage URL, image_in_blob', async () => {
  const r = await call('historyList', { image_mode: 'inline' });
  assert.equal(r.status, 200);
  const [one, sp, broken] = r.jsonBody.value;
  assert.equal(one.preview_url, 'data:image/jpeg;base64,one.jpg');
  assert.equal(one.image_url, null);
  assert.equal(one.image_in_blob, true);
  assert.equal(one.image_download_url, null);
  // SharePoint image: kept as it was, no bytes
  assert.equal(sp.image_url, '/Shared%20Documents/x.jpg');
  assert.equal(sp.image_in_blob, false);
  assert.equal(sp.preview_url, null);
  // An unreadable preview does not fail the page; the full image can still be asked for.
  assert.equal(broken.preview_url, null);
  assert.equal(broken.image_url, null);
  assert.equal(broken.image_in_blob, true);
});

test('historyList without image_mode keeps the link fields (callers not updated)', async () => {
  const r = await call('historyList', {});
  assert.equal(r.jsonBody.value[0].image_url, 'blob:one.jpg');
  assert.equal(r.jsonBody.value[0].image_in_blob, undefined);
});

test('historyImage returns the full image as a data URI', async () => {
  const r = await get('historyImage', { id: '1' });
  assert.equal(r.status, 200);
  assert.deepEqual(r.jsonBody, { image: 'data:image/png;base64,AAAA', content_type: 'image/png', bytes: 3, original: true });
  assert.deepEqual(calls[0], { proc: 'dbo.sp_history_image_get', p: { history_id: 1 } });
});

test('historyImage: 404 for an unknown row or an image outside Blob Storage, 400 for a bad id', async () => {
  assert.equal((await get('historyImage', { id: '99' })).status, 404);
  assert.equal((await get('historyImage', { id: '2' })).status, 404);
  assert.equal((await get('historyImage', { id: 'x' })).status, 400);
  assert.equal((await get('historyImage', { id: '0' })).status, 400);
});

test('historyImageDownload returns a new link each time it is asked', async () => {
  const r = await get('historyImageDownload', { id: '1' });
  assert.equal(r.status, 200);
  assert.equal(r.jsonBody.fileName, 'one.jpg');
  assert.match(r.jsonBody.url, /\/files\/image-downloads\/one\.jpg\?/);
  assert.equal(r.headers['Cache-Control'], 'no-store');
  assert.equal((await get('historyImageDownload', { id: '2' })).status, 404);
  assert.equal((await get('historyImageDownload', { id: '99' })).status, 404);
});
