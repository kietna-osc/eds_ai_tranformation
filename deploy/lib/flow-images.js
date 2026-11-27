/* History images as bytes in the API flow (EDS-APIManagement1 and its copies).
   Used by update-dev-flow.ps1 (dev's flow, in place) and flows-net.js (the -net copy).

     node flow-images.js <live.json> <out.json>
       live.json: the flow as the Power Automate management API returns it
       out.json:  { properties: { definition } }, the body to PATCH the same flow with

   Changes, all in Switch_table > History > History_Route, safe to apply again:
     historyList           Query_history also passes image_mode from content, so the app
                           can ask for previews as bytes (image_mode=inline).
     historyImage          new: content {"history_id": n} -> GET <api>/history/{n}/image
     historyImageDownload  new: content {"history_id": n} -> GET <api>/history/{n}/image/download-link
   Both new actions answer like the others: { response: <API body as text>, action }, or
   { error } when the call fails. The API base and the token come from Query_history. */
const fs = require('fs');

function addHistoryImages(def, flowName) {
  const must = (v, what) => { if (!v) throw new Error(`${flowName}: ${what} not found; the flow changed, update flow-images.js`); return v; };
  const route = must(def.actions?.Switch_table?.cases?.History?.actions?.History_Route, 'Switch_table > History > History_Route');
  const list = must(route.cases?.historyList?.actions?.Query_history, 'historyList > Query_history');
  const exportCase = must(route.cases?.historyExport?.actions, 'historyExport');
  const okTemplate = must(exportCase.Respond_export, 'historyExport > Respond_export');
  const errTemplate = must(exportCase.Respond_export_1, 'historyExport > Respond_export_1');
  const m = must(/^(https:\/\/.+)\/history$/.exec(list.inputs.uri), 'Query_history URI ending in /history');
  const apiBase = m[1];

  list.inputs.queries.image_mode = "@{coalesce(body('Parse_list_params')?['image_mode'], '')}";

  const clone = (o) => JSON.parse(JSON.stringify(o));
  const makeCase = (action, prefix, pathSuffix, errorText) => {
    const parse = `Parse_${prefix}_params`;
    const call = `Get_${prefix}`;
    const ok = clone(okTemplate);
    ok.runAfter = { [call]: ['Succeeded'] };
    ok.inputs.body = { response: `@{body('${call}')}`, action: "@{triggerBody()?['text_2']}" };
    const err = clone(errTemplate);
    err.runAfter = { [call]: ['TimedOut', 'Skipped', 'Failed'] };
    err.inputs.body = { error: errorText };
    return {
      case: action,
      actions: {
        [parse]: {
          runAfter: {},
          type: 'ParseJson',
          inputs: {
            content: "@triggerBody()?['text_1']",
            schema: { type: 'object', properties: { history_id: { type: 'integer' } }, required: ['history_id'] },
          },
        },
        [call]: {
          runAfter: { [parse]: ['Succeeded'] },
          type: 'Http',
          inputs: {
            uri: `${apiBase}/history/@{body('${parse}')?['history_id']}${pathSuffix}`,
            method: 'GET',
            headers: clone(list.inputs.headers),
            retryPolicy: { type: 'none' },
          },
        },
        [`Respond_${prefix}`]: ok,
        [`Respond_${prefix}_error`]: err,
      },
    };
  };
  route.cases.historyImage = makeCase('historyImage', 'history_image', '/image',
    '画像を読み込めませんでした。しばらくしてから再度お試しください。');
  route.cases.historyImageDownload = makeCase('historyImageDownload', 'history_image_download', '/image/download-link',
    'ダウンロードリンクを取得できませんでした。しばらくしてから再度お試しください。');
  return def;
}

module.exports = { addHistoryImages };

if (require.main === module) {
  const [, , inFile, outFile] = process.argv;
  const live = JSON.parse(fs.readFileSync(inFile, 'utf8'));
  const def = addHistoryImages(live.properties.definition, live.properties.displayName);
  fs.writeFileSync(outFile, JSON.stringify({ properties: { definition: def } }), 'utf8');
  console.log(`${live.properties.displayName}: historyList passes image_mode; historyImage and historyImageDownload added`);
}
