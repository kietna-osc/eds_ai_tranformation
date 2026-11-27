/* Turns an unpacked copy of dev's canvas app (pac canvas unpack) into its "-net" copy.
   Used by build-net-app.ps1.

     node app-net.js <src dir> <vars.json>
     vars.json: { "appName": "EDS-App-Desktop-phase2-net", "suffix": "-net",
                  "flows": { "EDS-APIManagement1": "<flow id of EDS-APIManagement1-net>", ... } }

   1. The app calls the -net flows: data sources, connections and every formula. Previews, the
      full image and CSV downloads are signed APIM links that the app opens directly, as it
      did with SAS links (api/src/blobImages.js).
   2. The image viewer (History) gets a download button: each row keeps image_download_url
      (imageDownloadUrl), opening the viewer stores it in gblHistImgDl, and btnHistImgDownload
      next to btnHistImgClose runs Download() with it. Hidden for images that are not in
      Blob Storage (SharePoint, base64), which have no such link. */
const fs = require('fs');
const path = require('path');

const [, , srcDir, varsFile] = process.argv;
const vars = JSON.parse(fs.readFileSync(varsFile, 'utf8'));
const sfx = vars.suffix;
const read = (p) => fs.readFileSync(p, 'utf8');
const write = (p, t) => fs.writeFileSync(p, t, 'utf8');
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

// 1. Flows ---------------------------------------------------------------------
const conn = path.join(srcDir, 'Connections', 'Connections.json');
const connections = JSON.parse(read(conn));
for (const [flow, id] of Object.entries(vars.flows)) {
  const target = flow + sfx;
  const dsOld = path.join(srcDir, 'DataSources', `${flow}.json`);
  if (!fs.existsSync(dsOld)) throw new Error(`DataSources/${flow}.json not found`);
  const ds = JSON.parse(read(dsOld));
  for (const d of ds) { d.FlowNameId = id; d.Name = target; d.WorkflowEntityId = null; }
  write(path.join(srcDir, 'DataSources', `${target}.json`), JSON.stringify(ds, null, 2));
  fs.unlinkSync(dsOld);

  const wadlOld = path.join(srcDir, 'pkgs', 'Wadl', `${flow}.xml`);
  if (fs.existsSync(wadlOld)) {
    write(path.join(srcDir, 'pkgs', 'Wadl', `${target}.xml`), read(wadlOld).split(flow).join(target));
    fs.unlinkSync(wadlOld);
  }

  let found = false;
  for (const c of Object.values(connections)) {
    const ref = c.connectionRef || {};
    if (ref.parameterHints?.workflowDisplayName?.value !== flow) continue;
    for (const h of [ref.parameterHints, ref.parameterHintsV2]) {
      if (!h) continue;
      h.workflowDisplayName = { value: target };
      h.workflowName = { value: id };
      h.workflowEntityId = {};
    }
    c.dataSources = (c.dataSources || []).map((n) => (n === flow ? target : n));
    found = true;
  }
  if (!found) throw new Error(`Connections.json has no connection for ${flow}`);
}
write(conn, JSON.stringify(connections, null, 2));

// Formulas ----------------------------------------------------------------
const formulaFiles = [
  ...filesUnder(path.join(srcDir, 'Src'), /\.(fx\.yaml|json)$/),
  ...filesUnder(path.join(srcDir, 'Other'), /\.pa\.yaml$/),
];
for (const f of formulaFiles) {
  let t = read(f);
  const before = t;
  for (const flow of Object.keys(vars.flows)) t = replaceAll(t, `'${flow}'`, `'${flow}${sfx}'`, `flow call ${flow}`);
  t = replaceAll(t, 'imageBlobUrl:Text(h.Value.image_blob_url)',
    'imageBlobUrl:Text(h.Value.image_blob_url), imageDownloadUrl:Text(h.Value.image_download_url)', 'row download link');
  t = replaceAll(t, 'Set(gblHistImgUrl, full); Set(gblHistImgOpen, true)',
    'Set(gblHistImgUrl, full); Set(gblHistImgDl, ThisItem.imageDownloadUrl); Set(gblHistImgOpen, true)', 'viewer download link');
  if (f.endsWith(path.join('Src', 'srcHistory.fx.yaml'))) t = addDownloadButton(t);
  if (t !== before) write(f, t);
}

/* The button sits left of "✕ 閉じる", same size and row; inserted before it in the screen. */
function addDownloadButton(t) {
  const anchor = '    btnHistImgClose As modernButton:';
  if (!t.includes(anchor)) throw new Error('btnHistImgClose not found in srcHistory.fx.yaml');
  const eol = t.includes('\r\n') ? '\r\n' : '\n';
  const button = [
    '    btnHistImgDownload As modernButton:',
    '        BasePaletteColor: =RGBA(37, 99, 235, 1)',
    '        Color: =RGBA(255, 255, 255, 1)',
    "        Font: =Font.'Segoe UI'",
    '        FontWeight: =FontWeight.Semibold',
    '        Height: =App.Height * If(gblIsMobile, 0.05, 0.045)',
    '        OnSelect: =Download(gblHistImgDl)',
    '        Size: =App.Height * 0.016',
    '        Text: ="⬇ ダウンロード"',
    '        Visible: =gblHistImgOpen && !IsBlank(gblHistImgDl)',
    '        Width: =App.Width * If(gblIsMobile, 0.30, 0.12)',
    '        X: =App.Width * If(gblIsMobile, 0.34, 0.74)',
    '        Y: =App.Height * 0.03',
    '        ZIndex: =103',
    '',
  ].join(eol);
  count('download button', 1);
  return t.replace(anchor, button + eol + anchor);
}

// App name ---------------------------------------------------------------------
const manifestPath = path.join(srcDir, 'CanvasManifest.json');
const manifest = JSON.parse(read(manifestPath));
manifest.Properties.Name = vars.appName;
if (manifest.PublishInfo) manifest.PublishInfo.AppName = vars.appName;
write(manifestPath, JSON.stringify(manifest, null, 2));

for (const [k, v] of Object.entries(counts)) console.log(`${k}: ${v}`);
for (const need of [...Object.keys(vars.flows).map((f) => `flow call ${f}`), 'row download link', 'viewer download link', 'download button']) {
  if (!counts[need]) throw new Error(`No "${need}" found in the app; it changed, update app-net.js`);
}
