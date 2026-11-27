/* History images as bytes in the canvas app (pac canvas unpack of EDS-App-Desktop-phase2).
   Used by build-dev-app.ps1.

     node app-images.js <src dir> [flow name]      flow name: default EDS-APIManagement1

   1. Every historyList call sends "image_mode":"inline": previews come back as data URIs.
   2. Rows keep image_in_blob (imgInBlob) and history_id (hid). The gallery overwrites "no"
      with the row number on the page, so "no" cannot be used as the id.
   3. Clicking a preview of such a row opens the viewer with the preview at once and replaces
      it with the full image (historyImage, bytes) when the flow returns. Other rows
      (SharePoint, base64) open as before.
   4. The viewer gets a download button next to ✕ 閉じる, shown for those rows only. Each click
      asks the flow for a new link (historyImageDownload: 60 s, works once) and opens it with
      Download(). So cancelling the save and clicking again works.
   Fails when a piece it changes is not found exactly as expected. */
const fs = require('fs');
const path = require('path');

const [, , srcDir, flowArg] = process.argv;
const flow = `'${flowArg || 'EDS-APIManagement1'}'`;
const counts = {};
const count = (what, n) => { counts[what] = (counts[what] || 0) + n; };
function filesUnder(dir, re) {
  const out = [];
  for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
    const p = path.join(dir, e.name);
    if (e.isDirectory()) out.push(...filesUnder(p, re));
    else if (re.test(e.name)) out.push(p);
  }
  return out;
}
function replaceAll(text, from, to, what) {
  const n = text.split(from).length - 1;
  if (n) count(what, n);
  return text.split(from).join(to);
}
/* A formula as it appears in the file: in the components' .json files (InvariantScript)
   it is inside a JSON string, so its quotes are escaped. */
const inFile = (f, s) => (f.endsWith('.json') ? JSON.stringify(s).slice(1, -1) : s);

// 3. the viewer, for rows whose image is in Blob Storage
const openBlobImage = [
  'Set(gblHistImgId, ThisItem.hid); Set(gblHistImgUrl, ThisItem.previewUrl); Set(gblHistImgOpen, true); ',
  `Set(gblHistImgUrl, With({r: IfError(${flow}.Run("history", "{""history_id"":" & ThisItem.hid & "}", "historyImage"), Blank())}, `,
  'Coalesce(IfError(Text(ParseJSON(r.response).image), Blank()), ThisItem.previewUrl)))',
].join('');

for (const f of filesUnder(path.join(srcDir, 'Src'), /\.(fx\.yaml|json)$/)) {
  let t = fs.readFileSync(f, 'utf8');
  const before = t;
  // 1.
  t = replaceAll(t, inFile(f, '",""pageSize"":" & gblPageSize & gblHsQuery & "}", "historyList")'),
    inFile(f, '",""pageSize"":" & gblPageSize & ",""image_mode"":""inline""" & gblHsQuery & "}", "historyList")'), 'list call');
  count('list calls with image_mode', t.split(inFile(f, ',""image_mode"":""inline""" & gblHsQuery')).length - 1);
  // 2.
  t = replaceAll(t, 'imageBlobUrl:Text(h.Value.image_blob_url)}',
    'imageBlobUrl:Text(h.Value.image_blob_url), imgInBlob:Coalesce(Boolean(h.Value.image_in_blob), false), hid:Value(h.Value.history_id)}', 'row field');
  // An app built by the first version of this script (2026-11-27): it used "no" as the id.
  t = replaceAll(t, 'imgInBlob:Coalesce(Boolean(h.Value.image_in_blob), false)}',
    'imgInBlob:Coalesce(Boolean(h.Value.image_in_blob), false), hid:Value(h.Value.history_id)}', 'row field');
  t = t.split('\n').map((line) => {
    if (!line.includes('=If(ThisItem.imgInBlob, Set(gblHistImgId, ThisItem.no)')) return line;
    count('viewer OnSelect', 1);
    return line.split('ThisItem.no').join('ThisItem.hid');
  }).join('\n');
  // 3.
  t = t.split('\n').map((line) => {
    if (!line.includes('=With({full: If(!IsBlank(ThisItem.imageBlobUrl)')) return line;
    const eol = line.endsWith('\r') ? '\r' : '';
    let l = eol ? line.slice(0, -1) : line;
    if (!l.includes('Set(gblHistImgUrl, full); Set(gblHistImgOpen, true)')) throw new Error(`unexpected viewer OnSelect in ${f}`);
    l = l.replace('Set(gblHistImgUrl, full); Set(gblHistImgOpen, true)', 'Set(gblHistImgId, Blank()); Set(gblHistImgUrl, full); Set(gblHistImgOpen, true)');
    l = l.replace('=With({full:', `=If(ThisItem.imgInBlob, ${openBlobImage}, With({full:`) + ')';
    count('viewer OnSelect', 1);
    return l + eol;
  }).join('\n');
  // 4.
  if (f.endsWith(path.join('Src', 'srcHistory.fx.yaml'))) t = addDownloadButton(t);
  if (t !== before) fs.writeFileSync(f, t, 'utf8');
}

/* Left of "✕ 閉じる", same size and row; inserted before it in the screen. */
function addDownloadButton(t) {
  const anchor = '    btnHistImgClose As modernButton:';
  if (!t.includes(anchor)) throw new Error('btnHistImgClose not found in srcHistory.fx.yaml');
  if (t.includes('btnHistImgDownload As modernButton:')) { count('download button', 1); return t; }   // built before
  const eol = t.includes('\r\n') ? '\r\n' : '\n';
  const onSelect = `=With({r: IfError(${flow}.Run("history", "{""history_id"":" & gblHistImgId & "}", "historyImageDownload"), Blank())}, `
    + 'With({u: IfError(Text(ParseJSON(r.response).url), "")}, '
    + 'If(IsBlank(u), Notify(Coalesce(r.error, "ダウンロードリンクを取得できませんでした。"), NotificationType.Error), Download(u))))';
  const button = [
    '    btnHistImgDownload As modernButton:',
    '        BasePaletteColor: =RGBA(37, 99, 235, 1)',
    '        Color: =RGBA(255, 255, 255, 1)',
    "        Font: =Font.'Segoe UI'",
    '        FontWeight: =FontWeight.Semibold',
    '        Height: =App.Height * If(gblIsMobile, 0.05, 0.045)',
    '        OnSelect: |-',
    `            ${onSelect}`,
    '        Size: =App.Height * 0.016',
    '        Text: ="⬇ ダウンロード"',
    '        Visible: =gblHistImgOpen && !IsBlank(gblHistImgId)',
    '        Width: =App.Width * If(gblIsMobile, 0.30, 0.12)',
    '        X: =App.Width * If(gblIsMobile, 0.34, 0.74)',
    '        Y: =App.Height * 0.03',
    '        ZIndex: =103',
    '',
  ].join(eol);
  count('download button', 1);
  return t.replace(anchor, button + eol + anchor);
}

for (const [k, v] of Object.entries(counts)) console.log(`${k}: ${v}`);
for (const need of ['list calls with image_mode', 'row field', 'viewer OnSelect', 'download button']) {
  if (!counts[need]) throw new Error(`No "${need}" found in the app; it changed, update app-images.js`);
}
