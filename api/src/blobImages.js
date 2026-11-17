/* Scanned images in Azure Blob Storage.

   POST /api/images stores the original and a 320 px JPEG preview; dbo.history.image_url
   keeps the original's blob URL. historyList turns it into short-lived, read-only SAS
   links signed with a user delegation key, so no storage account key is used.
   The container is private.

   Needs the Function App's managed identity to have "Storage Blob Data Contributor"
   on the storage account. Without BLOB_ACCOUNT_URL, enabled() is false: the image
   route is not registered and history rows come back without links.

   With image_mode=inline (the History screen of the -img app), images travel as bytes
   instead: historyList sends each preview as a data URI and GET /api/history/{id}/image
   sends the full image, so the browser never gets a storage URL or SAS.

   App settings:
     BLOB_ACCOUNT_URL       https://<account>.blob.core.windows.net
     BLOB_CONTAINER         container name (default history-images)
     BLOB_SAS_MINUTES       lifetime of read links (default 60)
     BLOB_PREVIEW_WIDTH     preview width in px (default 320)
     BLOB_EXPORT_CONTAINER  container for History CSV downloads (default history-exports)
     BLOB_EXPORT_SAS_MINUTES lifetime of download links (default 15)
     DOWNLOAD_LINK_MINUTES  lifetime of one-time download links (default 5)
     FULL_IMAGE_MAX_BYTES   largest full image sent as its original bytes (default 9 MB);
                            a larger one is re-encoded as JPEG to fit

   One-time downloads (file_mode=download): a CSV is stored as download/<token> in the
   export container; GET /api/download/{token} reads it with the Function App's identity,
   deletes it and sends it, so the browser never gets a storage URL or SAS. */

const { randomUUID, randomBytes } = require('crypto');

const MAX_IMAGE_BYTES = 10 * 1024 * 1024;
const MIME_TO_EXT = { 'image/jpeg': 'jpg', 'image/png': 'png', 'image/webp': 'webp', 'image/heif': 'heic', 'image/gif': 'gif' };
const SHARP_TO_MIME = { jpeg: 'image/jpeg', png: 'image/png', webp: 'image/webp', heif: 'image/heif', gif: 'image/gif' };

const accountUrl = process.env.BLOB_ACCOUNT_URL;
const containerName = process.env.BLOB_CONTAINER || 'history-images';
const sasMinutes = Number(process.env.BLOB_SAS_MINUTES) || 60;
const previewWidth = Number(process.env.BLOB_PREVIEW_WIDTH) || 320;
const exportContainerName = process.env.BLOB_EXPORT_CONTAINER || 'history-exports';
const exportSasMinutes = Number(process.env.BLOB_EXPORT_SAS_MINUTES) || 15;
const downloadLinkMinutes = Number(process.env.DOWNLOAD_LINK_MINUTES) || 5;
const fullImageMaxBytes = Number(process.env.FULL_IMAGE_MAX_BYTES) || 9 * 1024 * 1024;
// Formats an <img> (and so the Power Apps image control) shows in every browser.
const BROWSER_MIME = new Set(['image/jpeg', 'image/png', 'image/webp', 'image/gif']);
const EXT_TO_MIME = Object.fromEntries(Object.entries(MIME_TO_EXT).map(([m, e]) => [e, m]));

const enabled = () => Boolean(accountUrl);

// Loaded on first use, so an app without the setting never loads the storage SDK.
let blob = null;
let serviceClient = null;
function service() {
  if (!serviceClient) {
    blob = require('@azure/storage-blob');
    const { DefaultAzureCredential } = require('@azure/identity');
    serviceClient = new blob.BlobServiceClient(accountUrl, new DefaultAzureCredential());
  }
  return serviceClient;
}
const container = () => service().getContainerClient(containerName);

// A user delegation key is valid for up to 7 days; request one for a day and
// reuse it until an hour before it expires.
let delegation = null;
async function delegationKey() {
  const now = Date.now();
  if (delegation && delegation.renewAfter > now) return delegation.key;
  const expiresOn = new Date(now + 24 * 60 * 60 * 1000);
  const key = await service().getUserDelegationKey(new Date(now - 5 * 60 * 1000), expiresOn);
  delegation = { key, renewAfter: expiresOn.getTime() - 60 * 60 * 1000 };
  return key;
}

/** Read-only https link to one blob, valid for BLOB_SAS_MINUTES; null without a path. */
async function readUrl(blobPath) {
  if (!blobPath || !enabled()) return null;
  return signedUrl(containerName, blobPath, sasMinutes);
}

/* dbo.history.image_url holds the original's blob URL without a SAS, e.g.
   https://<account>.blob.core.windows.net/history-images/2026/10/<id>.jpg.
   The preview sits next to it as <id>_preview.jpg, so it needs no column. */
const containerUrl = () => `${String(accountUrl).replace(/\/+$/, '')}/${containerName}/`;

/** Blob URL to store in image_url for a blob path. */
const imageUrlFor = (blobPath) => `${containerUrl()}${blobPath}`;

/** Blob path inside the image container, or null when image_url is not one of our blobs
 *  (SharePoint URL, base64, empty). */
function pathFromImageUrl(imageUrl) {
  if (!enabled() || typeof imageUrl !== 'string') return null;
  const prefix = containerUrl();
  if (imageUrl.slice(0, prefix.length).toLowerCase() !== prefix.toLowerCase()) return null;
  const blobPath = decodeURIComponent(imageUrl.slice(prefix.length).split('?')[0]);
  return blobPath && !blobPath.includes('..') ? blobPath : null;
}

/** Preview path for an original's blob path. */
const previewPathFor = (blobPath) => blobPath.replace(/\.[^./]+$/, '') + '_preview.jpg';

/** Read links for a history row's image_url: { image_blob_url, preview_url }, both null
 *  when the image is not in Blob Storage. */
async function imageLinks(imageUrl) {
  const blobPath = pathFromImageUrl(imageUrl);
  if (!blobPath) return { image_blob_url: null, preview_url: null };
  return {
    image_blob_url: await readUrl(blobPath),
    preview_url: await readUrl(previewPathFor(blobPath)),
  };
}

/* ---- Images as bytes (image_mode=inline) ---- */

const dataUri = (mime, buffer) => `data:${mime};base64,${buffer.toString('base64')}`;

/** Downloads a blob of the image container; null when it does not exist. */
async function download(blobPath) {
  try {
    return await container().getBlobClient(blobPath).downloadToBuffer();
  } catch (e) {
    if (e.statusCode === 404) return null;
    throw e;
  }
}

/** History row fields when images travel as bytes: image_url (the storage URL) is
 *  hidden and preview_url is the 320 px preview as a data URI. A row whose image is
 *  not in Blob Storage (SharePoint URL, base64) keeps its image_url, preview_url null. */
async function inlineImageFields(imageUrl) {
  const blobPath = pathFromImageUrl(imageUrl);
  if (!blobPath) return { preview_url: null, image_blob_url: null };
  const preview = await download(previewPathFor(blobPath));
  return { image_url: null, preview_url: preview && dataUri('image/jpeg', preview), image_blob_url: null };
}

/* Re-encodes as JPEG until it fits maxBytes: lower quality first, then smaller
   sizes. EXIF orientation is applied, since the result has no EXIF. */
async function shrinkToJpeg(buffer, width, maxBytes) {
  const sharp = require('sharp');
  let out = null;
  for (const quality of [90, 80]) {
    out = await sharp(buffer).rotate().jpeg({ quality, mozjpeg: true }).toBuffer();
    if (out.length <= maxBytes) return out;
  }
  let w = width || 4000;
  for (let i = 0; i < 10; i++) {
    w = Math.max(200, Math.round(w * 0.8));
    out = await sharp(buffer).rotate().resize({ width: w, withoutEnlargement: true }).jpeg({ quality: 80, mozjpeg: true }).toBuffer();
    if (out.length <= maxBytes || w === 200) break;
  }
  return out;
}

/** Full image of a history row's image_url: { data_uri, content_type, bytes, original }.
 *  The original bytes when they are a browser format and at most FULL_IMAGE_MAX_BYTES;
 *  otherwise a JPEG that fits. null when the image is not in Blob Storage or is missing. */
async function fullImage(imageUrl) {
  const blobPath = pathFromImageUrl(imageUrl);
  if (!blobPath) return null;
  const buffer = await download(blobPath);
  if (!buffer) return null;

  let meta = {};
  try { meta = await require('sharp')(buffer).metadata(); } catch { /* not readable by sharp */ }
  const mime = SHARP_TO_MIME[meta.format] || EXT_TO_MIME[(blobPath.split('.').pop() || '').toLowerCase()];
  if (BROWSER_MIME.has(mime) && buffer.length <= fullImageMaxBytes) {
    return { data_uri: dataUri(mime, buffer), content_type: mime, bytes: buffer.length, original: true };
  }
  if (!meta.format) throw new Error(`${blobPath} is not a readable image and cannot be re-encoded`);
  const jpeg = await shrinkToJpeg(buffer, meta.width, fullImageMaxBytes);
  return { data_uri: dataUri('image/jpeg', jpeg), content_type: 'image/jpeg', bytes: jpeg.length, original: false };
}

/* Signs a read-only link. With fileName, the browser saves the blob under that
   name instead of showing it (Content-Disposition: attachment). */
async function signedUrl(containerNameForLink, blobPath, minutes, fileName) {
  const key = await delegationKey();
  const now = Date.now();
  const expiresOn = new Date(now + minutes * 60 * 1000);
  const sas = blob.generateBlobSASQueryParameters({
    containerName: containerNameForLink,
    blobName: blobPath,
    permissions: blob.BlobSASPermissions.parse('r'),
    startsOn: new Date(now - 5 * 60 * 1000),
    expiresOn,
    protocol: blob.SASProtocol.Https,
    ...(fileName ? { contentDisposition: `attachment; filename="${fileName}"` } : {}),
  }, key, new URL(accountUrl).hostname.split('.')[0]);
  const url = `${service().getContainerClient(containerNameForLink).getBlobClient(blobPath).url}?${sas.toString()}`;
  return fileName ? { url, expiresOn } : url;
}

/** Stores a CSV download (fileName must be ASCII) and returns { url, expiresOn }:
 *  a read-only link valid for BLOB_EXPORT_SAS_MINUTES. The container is private;
 *  a lifecycle rule on the storage account removes old files. */
async function storeExport(fileName, text) {
  const now = new Date();
  const folder = `${now.getUTCFullYear()}/${String(now.getUTCMonth() + 1).padStart(2, '0')}`;
  const blobPath = `${folder}/${randomUUID()}/${fileName}`;
  await service().getContainerClient(exportContainerName).getBlockBlobClient(blobPath)
    .uploadData(Buffer.from(text, 'utf8'), { blobHTTPHeaders: { blobContentType: 'text/csv; charset=utf-8' } });
  return signedUrl(exportContainerName, blobPath, exportSasMinutes, fileName);
}

/* ---- One-time downloads (file_mode=download) ---- */

// 32 random bytes in base64url: 43 characters, not guessable.
const TOKEN_RE = /^[A-Za-z0-9_-]{43}$/;
const downloadBlob = (token) => service().getContainerClient(exportContainerName).getBlockBlobClient(`download/${token}`);

/** Stores a CSV (fileName must be ASCII) under a new random token; returns
 *  { token, expiresOn }. Not taken within DOWNLOAD_LINK_MINUTES, it no longer downloads;
 *  the export container's lifecycle rule deletes it. */
async function storeDownload(fileName, text) {
  const token = randomBytes(32).toString('base64url');
  await downloadBlob(token).uploadData(Buffer.from(text, 'utf8'), {
    blobHTTPHeaders: { blobContentType: 'text/csv; charset=utf-8' },
    metadata: { filename: fileName },
  });
  return { token, expiresOn: new Date(Date.now() + downloadLinkMinutes * 60 * 1000) };
}

/** Takes a one-time download: { buffer, fileName, contentType }, or null when the token
 *  is malformed, unknown, already taken or expired. The blob is deleted on condition that
 *  it is the version just read, and returned only when that delete succeeds, so two
 *  requests for one token never both get the file. */
async function takeDownload(token) {
  if (typeof token !== 'string' || !TOKEN_RE.test(token)) return null;
  const blobClient = downloadBlob(token);
  const gone = (e) => e.statusCode === 404 || e.statusCode === 412;
  let props;
  let buffer;
  try {
    props = await blobClient.getProperties();
    buffer = await blobClient.downloadToBuffer(0, undefined, { conditions: { ifMatch: props.etag } });
  } catch (e) {
    if (gone(e)) return null;
    throw e;
  }
  try {
    await blobClient.delete({ conditions: { ifMatch: props.etag } });
  } catch (e) {
    if (gone(e)) return null;
    throw e;
  }
  const created = props.createdOn || props.lastModified;
  if (!created || Date.now() - new Date(created).getTime() > downloadLinkMinutes * 60 * 1000) return null;
  return {
    buffer,
    fileName: props.metadata?.filename || 'download.csv',
    contentType: props.contentType || 'text/csv; charset=utf-8',
  };
}

/** Accepts plain base64 or a data URI; returns { buffer, mime } or { error }. */
function decodeImage(content, contentType) {
  if (typeof content !== 'string' || !content) return { error: 'content (base64 image) is required' };
  let mime = contentType;
  let data = content;
  const m = /^data:([^;,]+)?(;base64)?,/.exec(content);
  if (m) {
    if (!m[2]) return { error: 'data URI must be base64-encoded' };
    mime = mime || m[1];
    data = content.slice(m[0].length);
  }
  const buffer = Buffer.from(data, 'base64');
  if (!buffer.length) return { error: 'content is not valid base64' };
  if (buffer.length > MAX_IMAGE_BYTES) return { error: `image is larger than ${MAX_IMAGE_BYTES / 1024 / 1024} MB` };
  return { buffer, mime };
}

/** Stores the original and its preview. Returns the paths, or { error } for bad input. */
async function storeImage(content, contentType) {
  const decoded = decodeImage(content, contentType);
  if (decoded.error) return decoded;

  // Loaded here, so a problem with the native module only affects this route.
  const sharp = require('sharp');
  let meta;
  try {
    meta = await sharp(decoded.buffer).metadata();
  } catch {
    return { error: 'content is not a supported image' };
  }
  const mime = SHARP_TO_MIME[meta.format] || decoded.mime || 'application/octet-stream';
  const ext = MIME_TO_EXT[mime] || 'bin';

  // .rotate() applies the EXIF orientation, so phone photos are not sideways.
  const preview = await sharp(decoded.buffer)
    .rotate()
    .resize({ width: previewWidth, withoutEnlargement: true })
    .jpeg({ quality: 80, mozjpeg: true })
    .toBuffer();

  const now = new Date();
  const folder = `${now.getUTCFullYear()}/${String(now.getUTCMonth() + 1).padStart(2, '0')}`;
  const id = randomUUID();
  const imagePath = `${folder}/${id}.${ext}`;
  const previewPath = `${folder}/${id}_preview.jpg`;

  const cc = container();
  await cc.getBlockBlobClient(imagePath).uploadData(decoded.buffer, { blobHTTPHeaders: { blobContentType: mime } });
  await cc.getBlockBlobClient(previewPath).uploadData(preview, { blobHTTPHeaders: { blobContentType: 'image/jpeg' } });

  return {
    image_url: imageUrlFor(imagePath),
    image_blob_path: imagePath,
    preview_blob_path: previewPath,
    content_type: mime,
    width: meta.width ?? null,
    height: meta.height ?? null,
    image_bytes: decoded.buffer.length,
    preview_bytes: preview.length,
  };
}

module.exports = {
  enabled, readUrl, imageLinks, imageUrlFor, pathFromImageUrl, storeImage, storeExport,
  inlineImageFields, fullImage, storeDownload, takeDownload,
};
