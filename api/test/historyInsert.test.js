/* POST /api/history stores only Blob Storage images: image_blob_path is required and
   image_url is its blob URL. A SharePoint image_url in the body is never stored.
   Run: cd api && node --test */
const test = require('node:test');
const assert = require('node:assert/strict');
const { calls, data, post } = require('./harness');

const PACKAGE = {
  slip_no: 'SL-0001', employee_id: 'E001',
  recipient_name: '山田 太郎', recipient_department_name: 'DX推進部',
  status: 'Notified', data_type: 'Identified', notified_at: '2026-10-16T01:00:00Z',
};
const SHAREPOINT = 'https://contoso.sharepoint.com/sites/x/Shared%20Documents/a.jpg';

test('historyInsert stores the blob URL of image_blob_path', async () => {
  const r = await post('historyInsert', { ...PACKAGE, image_blob_path: '2026/12/abc.jpg' });
  assert.equal(r.status, 201);
  assert.equal(calls[0].p.image_url, 'https://blob/history-images/2026/12/abc.jpg');
});

test('historyInsert ignores a SharePoint image_url when image_blob_path is given', async () => {
  const r = await post('historyInsert', { ...PACKAGE, image_url: SHAREPOINT, image_blob_path: '2026/12/abc.jpg' });
  assert.equal(r.status, 201);
  assert.equal(calls[0].p.image_url, 'https://blob/history-images/2026/12/abc.jpg');
});

test('historyInsert without image_blob_path is refused, with or without image_url', async () => {
  for (const body of [{ ...PACKAGE, image_url: SHAREPOINT }, { ...PACKAGE, image_blob_path: '' }, PACKAGE]) {
    const r = await post('historyInsert', body);
    assert.equal(r.status, 400);
    assert.equal(r.jsonBody.error, 'image_blob_path is required');
    assert.equal(calls.length, 0, 'nothing is written');
  }
});

test('historyInsert without Blob Storage configured is refused, not stored with image_url', async () => {
  data.blobDisabled = true;
  try {
    const r = await post('historyInsert', { ...PACKAGE, image_url: SHAREPOINT, image_blob_path: '2026/12/abc.jpg' });
    assert.equal(r.status, 503);
    assert.equal(calls.length, 0, 'nothing is written');
  } finally {
    data.blobDisabled = false;
  }
});
