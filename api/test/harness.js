/* Loads src/index.js with @azure/functions, the database (db.js), Blob Storage
   (blobImages.js) and fuzzyMatch replaced by in-memory fakes, so handler tests need
   no npm install, no Azure and no database.

   The fake database emulates the stored procedures the handlers call:
     sp_history_list_v2  filters status / data_type / employee_id / notified_* / delivered_*
                         (inclusive, like the SQL), newest created_at first, then pages
     sp_employee_list    department_name exact (unused by the handlers now), ordered by
                         full_name, then pages
     sp_set_delivered    rows_updated 1; history_id 404 -> 0, history_id 400 -> 50001
     sp_history_image_get image_url of data.history's row with that history_id
     sp_employee_upsert  INSERT / UPDATE per row (UPDATE when the id is in data.employees);
                         id DROP throws a retryable error, BOOM a non-retryable one
   Set `data.history` / `data.employees` before calling a handler. */
const Module = require('node:module');
const path = require('node:path');

const handlers = {};
const calls = [];
const stored = [];
const data = { history: [], employees: [] };

const inRange = (v, from, to) => {
  if (from === null && to === null) return true;
  if (!v) return false;
  const d = new Date(v);
  return (from === null || d >= from) && (to === null || d <= to);
};

async function exec(proc, params) {
  const p = Object.fromEntries(params.map(([n, , v]) => [n, v ?? null]));
  calls.push({ proc, p });
  let rows;
  if (proc === 'dbo.sp_history_list_v2') {
    rows = data.history.filter((r) => (p.status === null || r.status === p.status)
      && (p.data_type === null || r.data_type === p.data_type)
      && (p.employee_id === null || String(r.employee_id) === String(p.employee_id))
      && inRange(r.notified_at, p.notified_start, p.notified_end)
      && inRange(r.delivered_at, p.delivered_start, p.delivered_end))
      .sort((a, b) => String(b.created_at).localeCompare(String(a.created_at)) || b.history_id - a.history_id);
  } else if (proc === 'dbo.sp_employee_list') {
    rows = data.employees.filter((r) => p.department_name === null || r.department_name === p.department_name)
      .sort((a, b) => String(a.full_name ?? '').localeCompare(String(b.full_name ?? '')) || a.employee_id.localeCompare(b.employee_id));
  } else if (proc === 'dbo.sp_history_image_get') {
    return data.history.filter((r) => r.history_id === p.history_id).map((r) => ({ image_url: r.image_url }));
  } else if (proc === 'dbo.sp_history_insert_v2') {
    return [{ history_id: 101 }];
  } else if (proc === 'dbo.sp_set_delivered') {
    if (p.history_id === 404) return [{ rows_updated: 0 }];
    if (p.history_id === 400) throw Object.assign(new Error('This package has no Planner task, so it cannot be marked delivered.'), { number: 50001 });
    return [{ rows_updated: 1 }];
  } else if (proc === 'dbo.sp_employee_upsert') {
    const incoming = JSON.parse(p.rows);
    if (incoming.some((r) => r.employee_id === 'DROP')) throw Object.assign(new Error('connection reset'), { retryable: true });
    if (incoming.some((r) => r.employee_id === 'BOOM')) throw new Error('deadlock');
    return incoming.map((r) => ({
      employee_id: r.employee_id,
      action: data.employees.some((e) => e.employee_id === r.employee_id) ? 'UPDATE' : 'INSERT',
    }));
  } else if (proc === 'dbo.sp_employee_update') {
    const row = data.employees.find((r) => r.employee_id === p.employee_id);
    return row ? [{ ...row, ...p }] : [];
  } else if (proc === 'dbo.sp_employee_delete') {
    if (p.employee_id === 'IN_USE') throw Object.assign(new Error('FK'), { number: 547 });
    if (p.employee_id === 'BOOM') throw new Error('connection reset');
    return [{ rows_deleted: data.employees.some((r) => r.employee_id === p.employee_id) ? 1 : 0 }];
  } else {
    throw new Error(`unexpected ${proc}`);
  }
  const total = rows.length;
  return rows.slice((p.page - 1) * p.page_size, p.page * p.page_size).map((r) => ({ ...r, total_count: total }));
}

const sqlType = () => 'type';
const sql = new Proxy(sqlType, { get: () => sqlType });
const src = (f) => path.resolve(__dirname, '../src', f);
const fakes = {
  '@azure/functions': { app: { http: (name, o) => { handlers[name] = o.handler; } } },
  [src('db.js')]: { exec, sql, isRetryable: (e) => Boolean(e.retryable) },
  [src('blobImages.js')]: {
    // data.blobDisabled: as if BLOB_ACCOUNT_URL were not set (read per call, so not at load).
    enabled: () => !data.blobDisabled,
    imageUrlFor: (p) => `https://blob/history-images/${p}`,
    imageLinks: async () => ({}),
    // Fake blob images: image_url "blob:<name>" is in Blob Storage; "blob:broken" fails to read.
    pathFromImageUrl: (u) => (typeof u === 'string' && u.startsWith('blob:') ? u.slice(5) : null),
    inlineImageFields: async (u) => {
      if (u === 'blob:broken') throw new Error('read failed');
      if (typeof u === 'string' && u.startsWith('blob:')) {
        return { image_url: null, preview_url: `data:image/jpeg;base64,${u.slice(5)}`, image_blob_url: null, image_download_url: null, image_in_blob: true };
      }
      return { preview_url: null, image_blob_url: null, image_download_url: null, image_in_blob: false };
    },
    fullImage: async (u) => (typeof u === 'string' && u.startsWith('blob:')
      ? { data_uri: 'data:image/png;base64,AAAA', content_type: 'image/png', bytes: 3, original: true } : null),
    imageDownloadLink: async (u) => (typeof u === 'string' && u.startsWith('blob:')
      ? { url: `https://apim/files/image-downloads/${u.slice(5)}?se=1&sig=x`, expiresOn: new Date(0), fileName: u.slice(5) } : null),
    storeExport: async (fileName, text) => {
      if (data.failExport) throw new Error('blob unavailable');
      stored.push({ fileName, text });
      return { url: `https://blob/${fileName}`, expiresOn: '2026-10-13T00:15:00Z' };
    },
  },
  [src('fuzzyMatch.js')]: { fuzzyMatchEmployees: () => [] },
};

const origLoad = Module._load;
Module._load = function load(request, parent, ...rest) {
  if (fakes[request]) return fakes[request];
  if (parent && request.startsWith('.')) {
    const full = Module._resolveFilename(request, parent);
    if (fakes[full]) return fakes[full];
  }
  return origLoad.call(this, request, parent, ...rest);
};
require('../src/index.js');
Module._load = origLoad;

const context = { log() {}, warn() {}, error() {} };

/** Calls a handler with a query (object or URLSearchParams). */
async function call(name, query) {
  calls.length = 0;
  const q = query instanceof URLSearchParams ? query : new URLSearchParams(query);
  return handlers[name]({ query: q }, context);
}

/** Calls a GET handler with route params. */
async function get(name, params, query = {}) {
  calls.length = 0;
  return handlers[name]({ query: new URLSearchParams(query), params }, context);
}

/** Calls a POST/PATCH/DELETE handler with a JSON body and optional route params. */
async function post(name, body, params = {}) {
  calls.length = 0;
  return handlers[name]({ json: async () => body, query: new URLSearchParams(), params }, context);
}

/** CSV text -> data lines (no BOM, no header, no trailing blank). */
const csvLines = (text) => text.replace(/^﻿/, '').trim().split('\r\n').slice(1);

module.exports = { handlers, calls, stored, data, call, get, post, csvLines };
