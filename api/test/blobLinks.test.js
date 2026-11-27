/* blobImages.js with BLOB_LINK_BASE_URL (the -net stack): signed APIM links, not SAS. */
const { test } = require('node:test');
const assert = require('node:assert');
const path = require('path');
const { createHmac } = require('crypto');

const KEY = Buffer.alloc(32, 7).toString('base64');
const uploads = [];
function loadWith(env) {
  const modPath = path.join(__dirname, '..', 'src', 'blobImages.js');
  delete require.cache[require.resolve(modPath)];
  // Fake SDKs: no network. getUserDelegationKey throws, so a SAS link would fail the test.
  const fakeBlob = {
    BlobServiceClient: class {
      getContainerClient(container) {
        return { getBlockBlobClient: (p) => ({ uploadData: async () => { uploads.push(`${container}/${p}`); } }) };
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
