/* blobImages.inlineImageFields / fullImage with real sharp and a fake Blob Storage SDK.
   Skipped when sharp cannot load (it is a native module). Run: cd api && node --test */
const test = require('node:test');
const assert = require('node:assert/strict');
const Module = require('node:module');

let sharp = null;
try { sharp = require('sharp'); } catch { /* skipped below */ }

const ACCOUNT = 'https://acct.blob.core.windows.net';
const blobs = new Map(); // blob path -> Buffer
process.env.BLOB_ACCOUNT_URL = ACCOUNT;
process.env.BLOB_CONTAINER = 'history-images';
process.env.FULL_IMAGE_MAX_BYTES = String(60 * 1024);

// history-images blobs live in `blobs` (path -> Buffer); other containers in `stores`,
// with the properties the one-time download uses (etag, createdOn, metadata).
const stores = new Map(); // "container/path" -> { buffer, etag, createdOn, metadata, contentType }
let etagSeq = 0;
const notFound = () => Object.assign(new Error('BlobNotFound'), { statusCode: 404 });
const mismatch = () => Object.assign(new Error('ConditionNotMet'), { statusCode: 412 });
const fakeBlobSdk = {
  BlobServiceClient: class {
    getContainerClient(name) {
      const key = (p) => `${name}/${p}`;
      const client = (p) => ({
        downloadToBuffer: async (offset, count, opts) => {
          if (name === 'history-images') {
            if (!blobs.has(p)) throw notFound();
            return blobs.get(p);
          }
          const b = stores.get(key(p));
          if (!b) throw notFound();
          if (opts?.conditions?.ifMatch && opts.conditions.ifMatch !== b.etag) throw mismatch();
          return b.buffer;
        },
        getProperties: async () => {
          const b = stores.get(key(p));
          if (!b) throw notFound();
          return { etag: b.etag, createdOn: b.createdOn, metadata: b.metadata, contentType: b.contentType };
        },
        delete: async (opts) => {
          const b = stores.get(key(p));
          if (!b) throw notFound();
          if (opts?.conditions?.ifMatch && opts.conditions.ifMatch !== b.etag) throw mismatch();
          stores.delete(key(p));
        },
        uploadData: async (buffer, opts) => {
          stores.set(key(p), {
            buffer, etag: `"e${++etagSeq}"`, createdOn: new Date(),
            metadata: opts?.metadata || {}, contentType: opts?.blobHTTPHeaders?.blobContentType,
          });
        },
      });
      return { getBlobClient: client, getBlockBlobClient: client };
    }
  },
};
const origLoad = Module._load;
Module._load = function load(request, ...rest) {
  if (request === '@azure/storage-blob') return fakeBlobSdk;
  if (request === '@azure/identity') return { DefaultAzureCredential: class {} };
  return origLoad.call(this, request, ...rest);
};
const blobImages = require('../src/blobImages');

const url = (p) => `${ACCOUNT}/history-images/${p}`;
const decode = (dataUri) => Buffer.from(dataUri.split(',')[1], 'base64');
// Random pixels compress badly, so a modest size gives a large file.
const noise = (w, h) => sharp(Buffer.from(Array.from({ length: w * h * 3 }, () => Math.floor(Math.random() * 256))),
  { raw: { width: w, height: h, channels: 3 } });

test('inlineImageFields: preview bytes, storage URL hidden; other URLs untouched', { skip: !sharp }, async () => {
  const preview = await noise(32, 24).jpeg().toBuffer();
  blobs.set('2026/11/p1_preview.jpg', preview);
  const f = await blobImages.inlineImageFields(url('2026/11/p1.png'));
  assert.equal(f.image_url, null);
  assert.equal(f.image_blob_url, null);
  assert.ok(f.preview_url.startsWith('data:image/jpeg;base64,'));
  assert.deepEqual(decode(f.preview_url), preview);

  assert.deepEqual(await blobImages.inlineImageFields('https://contoso.sharepoint.com/x.jpg'),
    { preview_url: null, image_blob_url: null });
  // a blob without its preview: still hidden, preview null
  assert.deepEqual(await blobImages.inlineImageFields(url('2026/11/nopreview.png')),
    { image_url: null, preview_url: null, image_blob_url: null });
});

test('fullImage: a small browser image comes back as its exact original bytes', { skip: !sharp }, async () => {
  const png = await noise(60, 40).png().toBuffer();
  assert.ok(png.length < 60 * 1024);
  blobs.set('2026/11/small.png', png);
  const img = await blobImages.fullImage(url('2026/11/small.png'));
  assert.equal(img.original, true);
  assert.equal(img.content_type, 'image/png');
  assert.equal(img.bytes, png.length);
  assert.ok(img.data_uri.startsWith('data:image/png;base64,'));
  assert.deepEqual(decode(img.data_uri), png);
});

test('fullImage: an image over FULL_IMAGE_MAX_BYTES is re-encoded as a JPEG that fits', { skip: !sharp }, async () => {
  const big = await noise(400, 300).png().toBuffer();
  assert.ok(big.length > 60 * 1024);
  blobs.set('2026/11/big.png', big);
  const img = await blobImages.fullImage(url('2026/11/big.png'));
  assert.equal(img.original, false);
  assert.equal(img.content_type, 'image/jpeg');
  assert.ok(img.bytes <= 60 * 1024, `${img.bytes} B`);
  assert.equal((await sharp(decode(img.data_uri)).metadata()).format, 'jpeg');
});

test('fullImage: a format browsers cannot show is converted to JPEG', { skip: !sharp }, async () => {
  const tiff = await noise(40, 30).tiff().toBuffer();
  blobs.set('2026/11/scan.bin', tiff);
  const img = await blobImages.fullImage(url('2026/11/scan.bin'));
  assert.equal(img.original, false);
  assert.equal(img.content_type, 'image/jpeg');
});

test('fullImage: null for a missing blob or a non-blob URL', { skip: !sharp }, async () => {
  assert.equal(await blobImages.fullImage(url('2026/11/gone.png')), null);
  assert.equal(await blobImages.fullImage('https://contoso.sharepoint.com/x.jpg'), null);
  assert.equal(await blobImages.fullImage(null), null);
});

/* ---- one-time downloads ---- */

test('storeDownload + takeDownload: the file comes back once with its name, then null', async () => {
  const { token, expiresOn } = await blobImages.storeDownload('history_20261117_100000.csv', '﻿a,b\r\n1,2\r\n');
  assert.match(token, /^[A-Za-z0-9_-]{43}$/);
  assert.ok(new Date(expiresOn) > new Date());
  assert.ok(stores.has(`history-exports/download/${token}`));

  const file = await blobImages.takeDownload(token);
  assert.equal(file.fileName, 'history_20261117_100000.csv');
  assert.equal(file.contentType, 'text/csv; charset=utf-8');
  assert.equal(file.buffer.toString('utf8'), '﻿a,b\r\n1,2\r\n');
  assert.equal(stores.has(`history-exports/download/${token}`), false, 'deleted when taken');
  assert.equal(await blobImages.takeDownload(token), null, 'second take');
});

test('takeDownload: two simultaneous requests for one token, only one gets the file', async () => {
  const { token } = await blobImages.storeDownload('x.csv', 'data');
  const results = await Promise.all([blobImages.takeDownload(token), blobImages.takeDownload(token)]);
  assert.equal(results.filter(Boolean).length, 1);
});

test('takeDownload: expired after DOWNLOAD_LINK_MINUTES (and deleted), malformed or unknown token -> null', async () => {
  const { token } = await blobImages.storeDownload('old.csv', 'data');
  stores.get(`history-exports/download/${token}`).createdOn = new Date(Date.now() - 6 * 60 * 1000);
  assert.equal(await blobImages.takeDownload(token), null);
  assert.equal(stores.has(`history-exports/download/${token}`), false);

  assert.equal(await blobImages.takeDownload('../2026/11/abc/history.csv'), null);
  assert.equal(await blobImages.takeDownload('short'), null);
  assert.equal(await blobImages.takeDownload('A'.repeat(43)), null);
});
