/* Turns a live flow (as returned by the Power Automate management API) into its "-net" copy
   for the network-isolated stack (config.net.ps1). Used by setup-net-flows.ps1.

     node flows-net.js <live.json> <out.json> <vars.json>
     vars.json: { "suffix": "-net", "replace": { "<from>": "<to>", ... }, "apiBase": "https://.../eds-net/" }

   Every flow: the text replacements (API path /eds/ -> /eds-net/), display name + suffix,
   connection references without the solution's logical names (the copies are not in a solution).

   File links need no flow change: the API returns signed APIM links (api/src/blobImages.js)
   that the app opens directly, as it did with SAS links.
     EDS-PlannerStatusSync  posts only failures to the shared Teams channel, marked [EDS-net].
     EDS-APIManagement1     gets the History image actions (flow-images.js), as dev's. */
const fs = require('fs');
const { addHistoryImages } = require('./flow-images');

const [, , inFile, outFile, varsFile] = process.argv;
const live = JSON.parse(fs.readFileSync(inFile, 'utf8'));
const vars = JSON.parse(fs.readFileSync(varsFile, 'utf8'));
const name = live.properties.displayName;

let text = JSON.stringify(live.properties.definition);
for (const [from, to] of Object.entries(vars.replace)) text = text.split(from).join(to);
const def = JSON.parse(text);

const must = (cond, what) => { if (!cond) throw new Error(`${name}: ${what} not found; the live flow changed, update flows-net.js`); };

if (name === 'EDS-PlannerStatusSync') {
  const A = def.actions;
  must(A.Notify_success && A.Notify_failure, 'Notify_success / Notify_failure');
  delete A.Notify_success;   // dev's flow already posts the hourly success to the shared channel
  const p = A.Notify_failure.inputs.parameters;
  p['body/messageBody'] = p['body/messageBody'].split('【EDS】').join('【EDS-net】');
}

if (name === 'EDS-APIManagement1') addHistoryImages(def, name);

if (text.includes('/eds/') && JSON.stringify(def).match(/azure-api\.net\/eds\//)) {
  throw new Error(`${name}: still calls the dev API path /eds/`);
}

const refs = {};
for (const [k, v] of Object.entries(live.properties.connectionReferences || {})) {
  refs[k] = { connectionName: v.connectionName, source: v.source, id: v.id, tier: v.tier };
}
const out = { properties: { displayName: name + vars.suffix, definition: def, connectionReferences: refs, state: 'Started' } };
fs.writeFileSync(outFile, JSON.stringify(out), 'utf8');
console.log(`${name} -> ${out.properties.displayName}`);
