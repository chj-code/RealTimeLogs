// Workbook documentation is a local annotation, never part of log payloads.
let analyticsDocument = null;
let analyticsDocumentBusy = false;
function workbookXml(text) {
  if (!text || /<!DOCTYPE|<!ENTITY/i.test(text)) throw Error('工作簿 XML 无效');
  const doc = new DOMParser().parseFromString(text, 'application/xml');
  if (doc.getElementsByTagName('parsererror').length) throw Error('工作簿 XML 无法解析');
  return doc;
}
function xmlNodes(node, name) { return [...node.getElementsByTagNameNS('*', name)]; }
function workbookText(node) { return xmlNodes(node, 't').map(n => n.textContent).join(''); }
function parseAnalyticsWorkbook(files, name) {
  const book = workbookXml(files['xl/workbook.xml']);
  const rels = new Map(xmlNodes(workbookXml(files['xl/_rels/workbook.xml.rels']), 'Relationship')
    .filter(n => n.getAttribute('TargetMode') !== 'External')
    .map(n => [n.getAttribute('Id'), n.getAttribute('Target')]));
  const strings = files['xl/sharedStrings.xml'] ? xmlNodes(workbookXml(files['xl/sharedStrings.xml']), 'si').map(workbookText) : [];
  // 事件名以第 2、3 表为准：业务埋点参数定义、清单外-补充埋点。
  // 事件汇总等其它表仅作补充说明，不作为导入成败条件。
  const allowed = new Map([
    ['业务埋点参数定义', 'scenario'], ['清单外-补充埋点', 'scenario'],
    ['事件汇总', 'event'],
    ['参数汇总', 'parameter'], ['action 注册表', 'action'], ['错误码字典', 'error']
  ]);
  const rows = [];
  for (const sheet of xmlNodes(book, 'sheet')) {
    const sheetName = sheet.getAttribute('name'), kind = allowed.get(sheetName);
    if (!kind) continue;
    const id = sheet.getAttributeNS('http://schemas.openxmlformats.org/officeDocument/2006/relationships', 'id');
    const target = rels.get(id);
    if (!target) throw Error('找不到工作表：' + sheetName);
    const path = new URL(target, 'https://workbook.local/xl/workbook.xml').pathname.slice(1);
    const xml = workbookXml(files[path]);
    let headers = null;
    for (const row of xmlNodes(xml, 'row')) {
      const cells = [];
      for (const cell of xmlNodes(row, 'c')) {
        const address = (cell.getAttribute('r') || '').match(/^[A-Z]+/);
        if (!address) continue;
        const col = [...address[0]].reduce((n,c) => n * 26 + c.charCodeAt(0) - 64, 0) - 1;
        const raw = xmlNodes(cell, 'v')[0]?.textContent || '';
        const type = cell.getAttribute('t');
        cells[col] = type === 's' ? strings[Number(raw)] || '' : type === 'inlineStr' ? workbookText(cell) : raw;
      }
      const primary = kind === 'event' ? '事件名' : kind === 'scenario' ? '事件名称' : kind === 'parameter' ? '参数名' : kind === 'action' ? 'action 值' : 'error_code';
      if (!headers) {
        if (cells.some(c => c.trim() === primary)) headers = cells.map(c => (c || '').trim());
        continue;
      }
      const fields = {};
      headers.forEach((h,i) => { if (h && cells[i] != null && String(cells[i]).trim()) fields[h] = String(cells[i]).trim(); });
      const value = fields[primary];
      if (!value) continue;
      const keys = kind === 'event' || kind === 'scenario' ? value.split(/[,，、/\s]+/).filter(v => /^[A-Za-z][A-Za-z0-9_]{0,39}$/.test(v)) : [value];
      if (!keys.length) continue;
      // Excel numeric dates are for display only; preserve textual dates as-is.
      for (const h of headers) if (/时间$/.test(h) && /^\d+(\.\d+)?$/.test(fields[h] || '')) {
        fields[h] = new Date(Date.UTC(1899,11,30) + Number(fields[h]) * 86400000).toISOString().slice(0,10);
      }
      rows.push({kind, keys, fields, sheet:sheetName, row:Number(row.getAttribute('r'))});
    }
  }
  if (!rows.some(r => r.kind === 'scenario' && r.keys.length)) {
    throw Error('未在「业务埋点参数定义 / 清单外-补充埋点」中解析到事件名，请使用项目 docs/埋点文档.xlsx');
  }
  return {version:1, name, importedAt:new Date().toISOString(), rows};
}
/** 事件名目录：优先取业务埋点参数定义、清单外-补充埋点。 */
function analyticsEventKeys(doc = analyticsDocument) {
  if (!doc?.rows?.length) return new Set();
  const keys = new Set();
  for (const r of doc.rows) {
    if (r.kind === 'scenario') for (const k of r.keys) keys.add(k);
  }
  if (keys.size) return keys;
  for (const r of doc.rows) {
    if (r.kind === 'event') for (const k of r.keys) keys.add(k);
  }
  return keys;
}
function validateAnalyticsDocument(doc) {
  if (!doc || doc.version !== 1 || typeof doc.name !== 'string' || !Array.isArray(doc.rows) || doc.rows.length > 10000) throw Error('埋点文档快照无效，请重新导入');
  for (const r of doc.rows) if (!Array.isArray(r.keys) || r.keys.some(k => typeof k !== 'string') || !r.fields || typeof r.fields !== 'object' || Object.values(r.fields).some(v => typeof v !== 'string') || typeof r.sheet !== 'string' || !Number.isInteger(r.row)) throw Error('埋点文档行无效');
  return doc;
}
async function analyticsDocumentCall(action, document) {
  if (!window.flutter_inappwebview?.callHandler) throw Error('请在桌面应用内导入埋点表');
  const result = await window.flutter_inappwebview.callHandler('analyticsDocument', {action, document});
  if (!result || result.error) throw Error(result?.error || '埋点文档操作失败');
  return result;
}
function updateAnalyticsDocumentUi() {
  const status = $('#analyticsDocStatus');
  status.hidden = !analyticsDocument;
  status.textContent = analyticsDocument ? `埋点文档：${analyticsDocument.name} · ${analyticsEventKeys().size} 个事件 · ${new Date(analyticsDocument.importedAt).toLocaleString()} 导入` : '';
  $('#btnAnalyticsDoc').textContent = analyticsDocumentBusy ? '处理中…' : analyticsDocument ? '重新导入埋点表' : '导入埋点表';
  $('#btnAnalyticsDoc').disabled = analyticsDocumentBusy;
  $('#btnClearAnalyticsDoc').hidden = !analyticsDocument;
  $('#btnClearAnalyticsDoc').disabled = analyticsDocumentBusy;
}
async function importAnalyticsDocument() {
  if (analyticsDocumentBusy) return;
  analyticsDocumentBusy = true; updateAnalyticsDocumentUi();
  try {
    const result = await analyticsDocumentCall('import');
    if (result.canceled) return;
    const doc = validateAnalyticsDocument(parseAnalyticsWorkbook(result.files, result.name));
    await analyticsDocumentCall('save', doc);
    analyticsDocument = doc; selectedAnalyticsDocumentation = null; renderDetail(); toast('埋点文档已导入并保存');
  } catch (error) { toast('导入失败：' + error.message, 6000); }
  finally { analyticsDocumentBusy = false; updateAnalyticsDocumentUi(); }
}
async function restoreAnalyticsDocument() {
  if (analyticsDocumentBusy || analyticsDocument) return;
  analyticsDocumentBusy = true;
  try {
    const result = await analyticsDocumentCall('load');
    if (result.document) analyticsDocument = validateAnalyticsDocument(result.document);
    renderDetail();
  } catch (error) { toast('恢复埋点文档失败：' + error.message, 6000); }
  finally { analyticsDocumentBusy = false; updateAnalyticsDocumentUi(); }
}
$('#btnAnalyticsDoc').onclick = importAnalyticsDocument;
$('#btnClearAnalyticsDoc').onclick = async () => {
  if (analyticsDocumentBusy || !confirm('清除本地埋点文档？不会删除原始 Excel 或日志。')) return;
  analyticsDocumentBusy = true; updateAnalyticsDocumentUi();
  try { await analyticsDocumentCall('clear'); analyticsDocument = null; selectedAnalyticsDocumentation = null; renderDetail(); toast('埋点文档已清除'); }
  catch (error) { toast('清除失败：' + error.message); }
  finally { analyticsDocumentBusy = false; updateAnalyticsDocumentUi(); }
};
window.addEventListener('flutterInAppWebViewPlatformReady', restoreAnalyticsDocument);
// Run after the containing viewer script has initialized its state.
setTimeout(() => { if (window.flutter_inappwebview?.callHandler) restoreAnalyticsDocument(); }, 0);

// Only explicit selection may query the workbook. Rendering and log ingestion
// reuse this single selected-item result; no per-log documentation cache grows.
let selectedAnalyticsDocumentation = null;
function selectAnalyticsDocumentation(e) {
  if (!analyticsDocument || e.type !== 'analytics') {
    selectedAnalyticsDocumentation = null;
    return;
  }
  const cached = selectedAnalyticsDocumentation;
  if (cached && cached.entry === e && cached.document === analyticsDocument &&
      cached.data === e.data && cached.message === e.message) return;
  selectedAnalyticsDocumentation = {
    entry:e, document:analyticsDocument, data:e.data, message:e.message,
    html:queryAnalyticsDocumentation(e)
  };
}
function analyticsDocumentationHtml(e) {
  if (!analyticsDocument) return '';
  const cached = selectedAnalyticsDocumentation;
  if (cached && cached.entry === e && cached.document === analyticsDocument &&
      cached.data === e.data && cached.message === e.message) return cached.html;
  return '<div class="blk"><div class="bbody muted">重新点击此埋点日志，查看当前文档说明。</div></div>';
}
function queryAnalyticsDocumentation(e) {
  if (!analyticsDocument) return '';
  const name = analyticsInfo(e).name;
  let payload = {}; try { payload = JSON.parse(e.data || '{}'); } catch (_) {}
  const rows = analyticsDocument.rows;
  // 事件名目录以业务埋点参数定义 / 清单外-补充埋点为主；事件汇总仅作可选补充说明。
  const events = rows.filter(r => r.kind === 'event' && r.keys.includes(name));
  const click = name === 'ui_click';
  const action = typeof payload.action === 'string' ? payload.action.trim() : '';
  const sceneParameters = r => {
    const raw = r.fields['场景参数 / 条件（JSON）'] || '';
    try { return JSON.parse(raw); } catch (_) {}
    try { return JSON.parse(raw.replace(/\\n/g,'\n')); } catch (_) { return null; }
  };
  const scenarios = rows.filter(r => {
    if (r.kind !== 'scenario' || !r.keys.includes(name)) return false;
    // Shared click events must never fall back to all other actions.
    return !click || (action && sceneParameters(r)?.action === action);
  });
  // Within the same action, rank by context without treating example values as
  // strict rules. Other event types keep their existing related-scene behavior.
  const score = r => {
    const example = sceneParameters(r);
    if (!example) return 0;
    return ['action','page_name','source','device_model'].reduce((n,k) => n + (payload[k] != null && example[k] === payload[k] ? 1 : 0), 0);
  };
  scenarios.sort((a,b) => score(b)-score(a));
  const params = rows.filter(r => r.kind === 'parameter' && r.keys.some(k => Object.hasOwn(payload,k)));
  const extra = rows.filter(r => (r.kind === 'action' && r.keys.includes(String(payload.action))) || (r.kind === 'error' && r.keys.includes(String(payload.error_code))));
  const text = value => esc(value.replace(/\\n/g,'\n'));
  const card = (r, open=false) => {
    const titleKey = ['埋点内容','参数名','中文含义'].find(k => r.fields[k]);
    const title = titleKey ? r.fields[titleKey] : r.kind === 'event' ? '事件定义' : r.keys.join(' / ');
    const briefKeys = new Set(['事件名','事件名称','模块','事件类型','状态','App埋点','埋点验收','需求ID','关联需求','分类','类型','域','常量分组','来源','error_code','action 值']);
    const brief = [], dates = [], body = [];
    // Keep the lengthy reporting definition after the other documentation fields.
    const fields = Object.entries(r.fields);
    const orderedFields = [
      ...fields.filter(([key]) => key !== '当前触发与统计口径'),
      ...fields.filter(([key]) => key === '当前触发与统计口径')
    ];
    for (const [key,value] of orderedFields) {
      // Example payloads remain available for scene ranking, not in the notes UI.
      if (key === titleKey || /JSON|示例|报文/i.test(key)) continue;
      const field = `<span class="analytics-doc-label">${esc(key)}</span><span>${text(value)}</span>`;
      if (/创建时间|变更时间|修改时间/.test(key)) {
        const label = /创建/.test(key) ? '创建' : '更新';
        dates.push(`<span><span class="analytics-doc-label">${label}</span>${text(value)}</span>`);
      } else if (briefKeys.has(key) && value.length <= 80 && !/[\r\n]/.test(value)) {
        brief.push(`<span class="analytics-doc-pair">${field}</span>`);
      } else {
        body.push(`<div class="analytics-doc-field"><dt>${esc(key)}</dt><dd>${text(value)}</dd></div>`);
      }
    }
    return `<details class="analytics-doc-row" ${open?'open':''}><summary>${esc(title)}</summary>${brief.length?`<div class="analytics-doc-meta">${brief.join('')}</div>`:''}${dates.length?`<div class="analytics-doc-dates">${dates.join('')}</div>`:''}${body.length?`<dl>${body.join('')}</dl>`:''}<div class="analytics-doc-source">${esc(r.sheet)} · 第 ${r.row} 行</div></details>`;
  };
  const known = analyticsEventKeys().has(name);
  const missEvent = !scenarios.length && !events.length
    ? `<p class="muted">${known ? '未匹配到此事件的场景说明。' : '「业务埋点参数定义 / 清单外-补充埋点」中未找到此事件。'}</p>`
    : '';
  return `<section class="blk analytics-document"><div class="bh" data-act="blkFold"><span class="car">▾</span><span class="bt">埋点文档说明</span></div><div class="bbody"><div class="muted">${esc(analyticsDocument.name)} · 文档注释，非实际上报参数</div>${click ? `<div class="analytics-doc-meta"><span>ui_click</span><span>action：${esc(action || '未携带')}</span></div>` : ''}${scenarios.length?`<h4>相关场景（${scenarios.length}）</h4><p class="muted">${click ? '仅展示当前 action，按页面、来源排序。' : '来自业务埋点参数定义 / 清单外-补充埋点；按相符程度排序。'}</p>${scenarios.map(r=>card(r,click && scenarios.length <= 3)).join('')}`:''}${click && !scenarios.length ? `<p class="muted">${action ? '文档中未找到此 action 的场景说明。' : '本条日志未携带 action，无法定位具体点击场景。'}</p>` : ''}${missEvent}${events.length?`<h4>事件汇总补充（${events.length}）</h4>${events.map(r=>card(r,false)).join('')}`:''}${params.length?`<h4>本条日志参数释义</h4>${params.map(r=>card(r)).join('')}`:''}${extra.map(r=>card(r)).join('')}</div></section>`;
}
