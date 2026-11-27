/* blobImages.js with BLOB_LINK_BASE_URL (the -net stack): signed APIM links, not SAS. */
const { test } = require('node:test');
const assert = require('node:assert');
const path = require('path');
const { createHmac } = require('crypto');

const KEY = Buffer.alloc(32, 7).toString('base64');
const uploads = [];
const blobs = new Map();   // "<container>/<path>" -> Buffer, for downloads
function loadWith(env) {
  const modPath = path.join(__dirname, '..', 'src', 'blobImages.js');
  delete require.cache[require.resolve(modPath)];
  // Fake SDKs: no network. getUserDelegationKey throws, so a SAS link would fail the test.
  const fakeBlob = {
    BlobServiceClient: class {
      getContainerClient(container) {
        return {
          getBlockBlobClient: (p) => ({ uploadData: async () => { uploads.push(`${container}/${p}`); } }),
          getBlobClient: (p) => ({
            downloadToBuffer: async () => {
              const b = blobs.get(`${container}/${p}`);
              if (!b) throw Object.assign(new Error('BlobNotFound'), { statusCode: 404 });
              return b;
            },
          }),
        };
      }
      async getUserDelegationKey() { throw new Error('SAS must not be used in link mode'); }
    },
  };
  require.cache[require.resolve('@azure/storage-blob')] = { exports: fakeBlob };
  require.cache[require.resolve('@azure/identity')] = { exports: { DefaultAzureCredential: class {} } };
  for (const [k, v] of Object.entries(env)) process.env[k] = v;
  return require(modPath);
}

const env = {
  BLOB_ACCOUNT_URL: 'https://stedsimagesnet.blob.core.windows.net',
  BLOB_CONTAINER: 'history-images',
  BLOB_EXPORT_CONTAINER: 'history-exports',
  BLOB_LINK_BASE_URL: 'https://apim-eds-dev.azure-api.net/eds-net/',
  BLOB_LINK_KEY: KEY,
  BLOB_LINK_IMAGE_SECONDS: '900',
  BLOB_LINK_DOWNLOAD_SECONDS: '60',
};

/** What APIM checks: the signature over "<kind>/<decoded path>\n<se>". */
function check(url, kind) {
  const u = new URL(url);
  const prefix = `/eds-net/files/${kind}/`;
  assert.ok(u.pathname.startsWith(prefix), url);
  const blobPath = decodeURIComponent(u.pathname.slice(prefix.length));
  const se = u.searchParams.get('se');
  const expected = createHmac('sha256', Buffer.from(KEY, 'base64')).update(`${kind}/${blobPath}\n${se}`).digest('base64url');
  assert.strictEqual(u.searchParams.get('sig'), expected);
  return { blobPath, ttl: Number(se) - Math.floor(Date.now() / 1000) };
}

test('imageLinks returns signed APIM links for the original, the preview and the download', async () => {
  const b = loadWith(env);
  const links = await b.imageLinks('https://stedsimagesnet.blob.core.windows.net/history-images/2026/11/ab%20c.jpg');
  const full = check(links.image_blob_url, 'images');
  const prev = check(links.preview_url, 'images');
  const dl = check(links.image_download_url, 'image-downloads');
  assert.strictEqual(full.blobPath, '2026/11/ab c.jpg');
  assert.strictEqual(dl.blobPath, '2026/11/ab c.jpg');
  // A view link's signature does not work as a download link.
  assert.throws(() => check(links.image_blob_url.replace('/files/images/', '/files/image-downloads/'), 'image-downloads'));
  assert.strictEqual(prev.blobPath, '2026/11/ab c_preview.jpg');
  assert.ok(full.ttl > 890 && full.ttl <= 900, `ttl ${full.ttl}`);
});

test('imageLinks stays null for an image that is not in our container', async () => {
  const b = loadWith(env);
  assert.deepStrictEqual(await b.imageLinks('https://contoso.sharepoint.com/x.jpg'),
    { image_blob_url: null, preview_url: null, image_download_url: null });
});

test('storeExport uploads the CSV and returns a short-lived signed link', async () => {
  const b = loadWith(env);
  const r = await b.storeExport('history_20261125.csv', 'a,b\n');
  const { blobPath, ttl } = check(r.url, 'exports');
  assert.match(blobPath, /^\d{4}\/\d{2}\/[0-9a-f-]{36}\/history_20261125\.csv$/);
  assert.ok(ttl > 50 && ttl <= 60, `ttl ${ttl}`);
  assert.ok(r.expiresOn instanceof Date);
  assert.ok(uploads.includes(`history-exports/${blobPath}`));
});

test('a link changed after signing does not verify', async () => {
  const b = loadWith(env);
  const r = await b.storeExport('history_20261125.csv', 'a,b\n');
  assert.throws(() => check(r.url.replace('history_20261125', 'history_20261126'), 'exports'));
});

test('inlineImageFields: the preview as a data URI and no link', async () => {
  const b = loadWith(env);
  blobs.set('history-images/2026/11/p_preview.jpg', Buffer.from('preview'));
  const f = await b.inlineImageFields('https://stedsimagesnet.blob.core.windows.net/history-images/2026/11/p.png');
  assert.deepStrictEqual(f, {
    image_blob_url: null, image_download_url: null, image_url: null,
    preview_url: `data:image/jpeg;base64,${Buffer.from('preview').toString('base64')}`, image_in_blob: true,
  });
  const missing = await b.inlineImageFields('https://stedsimagesnet.blob.core.windows.net/history-images/2026/11/none.jpg');
  assert.strictEqual(missing.preview_url, null);
  assert.strictEqual(missing.image_in_blob, true);
  const sp = await b.inlineImageFields('https://contoso.sharepoint.com/x.jpg');
  assert.strictEqual(sp.image_in_blob, false);
  assert.ok(!('image_url' in sp), 'a SharePoint image_url is kept');
});

test('fullImage: original bytes of a browser format; null when missing', async () => {
  const b = loadWith(env);
  const png = await require('sharp')({ create: { width: 4, height: 3, channels: 3, background: '#f00' } }).png().toBuffer();
  blobs.set('history-images/2026/11/f.png', png);
  const img = await b.fullImage('https://stedsimagesnet.blob.core.windows.net/history-images/2026/11/f.png');
  assert.strictEqual(img.content_type, 'image/png');
  assert.strictEqual(img.original, true);
  assert.strictEqual(img.data_uri, `data:image/png;base64,${png.toString('base64')}`);
  assert.strictEqual(await b.fullImage('https://stedsimagesnet.blob.core.windows.net/history-images/2026/11/gone.png'), null);
  assert.strictEqual(await b.fullImage('https://contoso.sharepoint.com/x.jpg'), null);
});

test('imageDownloadLink: a signed download link that lives BLOB_LINK_DOWNLOAD_SECONDS', async () => {
  const b = loadWith(env);
  const l = await b.imageDownloadLink('https://stedsimagesnet.blob.core.windows.net/history-images/2026/11/d.jpg');
  const { blobPath, ttl } = check(l.url, 'image-downloads');
  assert.strictEqual(blobPath, '2026/11/d.jpg');
  assert.strictEqual(l.fileName, 'd.jpg');
  assert.ok(ttl > 50 && ttl <= 60, `ttl ${ttl}`);
  assert.strictEqual(await b.imageDownloadLink('https://contoso.sharepoint.com/x.jpg'), null);
});
