/* Images as bytes: historyList with image_mode=inline, and GET /api/history/{id}/image.
   Uses the in-memory fakes in harness.js. Run: cd api && node --test */
const test = require('node:test');
const assert = require('node:assert/strict');
const { data, call, get } = require('./harness');

const row = (history_id, image_url, created) => ({
  history_id,
  slip_no: `SL-${history_id}`,
  status: 'Notified',
  data_type: 'Identified',
  created_at: `2026-11-0${created}T00:00:00.000Z`,
  updated_at: `2026-11-0${created}T00:00:00.000Z`,
  image_url,
});

test.beforeEach(() => {
  data.history = [
    row(1, 'https://blob/2026/11/a.png', 3),
    row(2, 'https://contoso.sharepoint.com/Shared%20Documents/b.jpg', 2),
    row(3, 'https://blob/2026/11/broken.png', 1),
  ];
});

test('historyList without image_mode keeps image_url (SAS mode unchanged)', async () => {
  const res = await call('historyList', {});
  assert.equal(res.status, 200);
  assert.deepEqual(res.jsonBody.value.map((r) => r.image_url), data.history.map((r) => r.image_url));
  assert.ok(res.jsonBody.value.every((r) => !String(r.preview_url ?? '').startsWith('data:')));
});

test('historyList image_mode=inline: blob rows get preview bytes and no storage URL', async () => {
  const res = await call('historyList', { image_mode: 'inline' });
  assert.equal(res.status, 200);
  const [blob, sharepoint, broken] = res.jsonBody.value;
  assert.equal(blob.history_id, 1);
  assert.equal(blob.image_url, null);
  assert.equal(blob.preview_url, 'data:image/jpeg;base64,PREVIEW:2026/11/a.png');
  assert.equal(blob.image_blob_url, null);

  // SharePoint rows keep image_url: the app's fallback thumbnail needs it
  assert.equal(sharepoint.image_url, data.history[1].image_url);
  assert.equal(sharepoint.preview_url, null);

  // an unreadable preview does not fail the page, and still hides the storage URL
  assert.equal(broken.image_url, null);
  assert.equal(broken.preview_url, null);
  assert.ok(!JSON.stringify(res.jsonBody).includes('https://blob/'));
});

test('historyList image_mode is case-insensitive and keeps the page order', async () => {
  const res = await call('historyList', { image_mode: 'INLINE', pageSize: '2' });
  assert.deepEqual(res.jsonBody.value.map((r) => r.history_id), [1, 2]);
  assert.equal(res.jsonBody.totalCount, 3);
});

test('historyImage returns the full image as a data URI', async () => {
  const res = await get('historyImage', { id: '1' });
  assert.equal(res.status, 200);
  assert.deepEqual(res.jsonBody, {
    image: 'data:image/png;base64,FULL:2026/11/a.png', content_type: 'image/png', bytes: 1234, original: true,
  });
});

test('historyImage: bad id 400, unknown row 404, image not in Blob Storage 404', async () => {
  assert.equal((await get('historyImage', { id: 'abc' })).status, 400);
  assert.equal((await get('historyImage', { id: '0' })).status, 400);
  assert.equal((await get('historyImage', { id: '99' })).status, 404);
  assert.equal((await get('historyImage', { id: '2' })).status, 404);
  data.history.push(row(4, 'https://blob/2026/11/missing.png', 4));
  assert.equal((await get('historyImage', { id: '4' })).status, 404);
});
