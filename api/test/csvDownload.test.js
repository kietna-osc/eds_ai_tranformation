/* CSV downloads by one-time link (file_mode=download): historyExport, employeeExport and
   the employeeImport error file return url = DOWNLOAD_BASE_URL/download/<token>, and
   GET /api/download/{token} sends the file once. Without file_mode the SAS link mode is
   unchanged. Uses the in-memory fakes in harness.js. Run: cd api && node --test */
process.env.DOWNLOAD_BASE_URL = 'https://apim.example.net/eds/';
const test = require('node:test');
const assert = require('node:assert/strict');
const { data, stored, downloads, call, post, get } = require('./harness');

const LINK = /^https:\/\/apim\.example\.net\/eds\/download\/([A-Za-z0-9_-]{43})$/;
const tokenOf = (url) => {
  const m = LINK.exec(url);
  assert.ok(m, `not a one-time link: ${url}`);
  return m[1];
};

data.history = Array.from({ length: 3 }, (_, i) => ({
  history_id: i + 1,
  slip_no: `SL-${i + 1}`,
  recipient_name: `受取人${i}`,
  status: 'Notified',
  data_type: 'Identified',
  notified_at: '2026-11-01T01:00:00.000Z',
  created_at: `2026-11-0${i + 1}T00:00:00.000Z`,
  updated_at: `2026-11-0${i + 1}T00:00:00.000Z`,
  image_url: null,
}));
data.employees = [
  { employee_id: 'E001', full_name: '社員 1', email: 'a@example.com', department_name: 'DX推進部' },
  { employee_id: 'E002', full_name: '社員 2', email: 'b@example.com', department_name: 'DX推進部' },
];

test('historyExport file_mode=download: a one-time link on the API, no SAS link stored', async () => {
  stored.length = 0;
  const r = await call('historyExport', { file_mode: 'download' });
  assert.equal(r.status, 200);
  assert.equal(r.jsonBody.rowCount, 3);
  const { file } = r.jsonBody;
  assert.match(file.fileName, /^history_\d{8}_\d{6}\.csv$/);
  assert.ok(!file.url.includes('blob'), file.url);
  const token = tokenOf(file.url);
  assert.equal(downloads.get(token).fileName, file.fileName);
  assert.equal(stored.length, 0);
});

test('fileDownload sends the file once, with its name, then 404', async () => {
  const r = await call('historyExport', { file_mode: 'DOWNLOAD' });
  const token = tokenOf(r.jsonBody.file.url);

  const first = await get('fileDownload', { token });
  assert.equal(first.status, 200);
  assert.equal(first.headers['Content-Type'], 'text/csv; charset=utf-8');
  assert.equal(first.headers['Content-Disposition'], `attachment; filename="${r.jsonBody.file.fileName}"`);
  assert.equal(first.headers['Cache-Control'], 'no-store');
  const text = first.body.toString('utf8');
  assert.ok(text.startsWith('﻿'), 'keeps the BOM for Excel');
  assert.match(text, /受取人2/);

  const second = await get('fileDownload', { token });
  assert.equal(second.status, 404);
  assert.match(second.body, /使用済み/);
});

test('fileDownload: unknown or expired token -> 404', async () => {
  assert.equal((await get('fileDownload', { token: 'x'.repeat(43) })).status, 404);
  const r = await call('employeeExport', { file_mode: 'download' });
  const token = tokenOf(r.jsonBody.file.url);
  downloads.get(token).created -= 6 * 60 * 1000;
  assert.equal((await get('fileDownload', { token })).status, 404);
});

test('employeeExport file_mode=download: one-time link to the employee CSV', async () => {
  const r = await call('employeeExport', { file_mode: 'download' });
  const res = await get('fileDownload', { token: tokenOf(r.jsonBody.file.url) });
  const text = res.body.toString('utf8');
  assert.match(text, /E001/);
  assert.match(text, /社員 2/);
});

test('without file_mode: SAS link mode unchanged', async () => {
  stored.length = 0;
  const r = await call('historyExport', {});
  assert.equal(r.jsonBody.file.url, `https://blob/${r.jsonBody.file.fileName}`);
  assert.equal(stored.length, 1);
});

test('employeeImport error file with file_mode=download: one-time link', async () => {
  const H = '社員番号,社員氏名,メール,部署';
  const bad = Array.from({ length: 6 }, (_, i) => `B${i},,bad,DX`);
  const csv = `﻿${[H, 'N1,テスト,n1@example.com,DX推進部', ...bad].join('\r\n')}\r\n`;
  const r = await post('employeeImport',
    { csv_base64: Buffer.from(csv, 'utf8').toString('base64'), file_name: 'employees.csv' },
    {}, { file_mode: 'download' });
  assert.equal(r.jsonBody.status, 'partial');
  const { errorFile } = r.jsonBody;
  assert.match(errorFile.fileName, /^employee_import_errors_\d{14}\.csv$/);
  const res = await get('fileDownload', { token: tokenOf(errorFile.url) });
  assert.match(res.body.toString('utf8'), /B0/);
});
