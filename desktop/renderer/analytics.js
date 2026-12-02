import { compactTokens, reorderList } from './dom.js';

const chartSeries = {
  input: ['Input', '输入', '#4d9dff'],
  output: ['Output', '输出', '#43c4ab'],
  cache: ['Cache', '缓存', '#f4ae61'],
  reasoning: ['Reasoning', '推理', '#c69aff'],
};
const columns = {
  name: ['Model', '模型'], tokens: ['Total tokens', '总 Token'], cost: ['Est. API cost', '预估 API 成本'],
  cacheHitRate: ['Cache hit rate', '缓存命中率'], recent: ['Last activity', '最近使用'],
  input: ['Input', '输入'], output: ['Output', '输出'], cacheHit: ['Cache hit', '缓存命中'],
  cacheMiss: ['Cache miss', '缓存未命中'], cacheWrite: ['Cache write', '缓存写入'],
  cacheTokens: ['Cache tokens', '缓存 Token'], reasoning: ['Reasoning', '推理'], events: ['Requests', '请求'],
};
const defaultColumns = ['name', 'tokens', 'cost', 'cacheHitRate', 'recent'];
export const dashboardSections = {
  activitySummary: ['Activity summary', '活动摘要'], usageSummary: ['Usage summary', '用量概要'],
  subscriptionQuota: ['Remaining plan allowance', '套餐剩余额度'], dailyActivity: ['Daily activity', '每日活动'],
  tokenDistribution: ['Token distribution', 'Token 分布'], providers: ['CLI providers', 'CLI 提供方'],
  dailyUsage: ['Daily token usage', '每日 Token 用量'], byModel: ['By model', '按模型'],
  byProject: ['By project', '按项目'], cursorAccount: ['Grok Build account usage', 'Grok Build 账户用量'],
  modelCosts: ['Estimated cost by model', '各模型预估成本'], recentConversations: ['Recent conversations', '最近对话'],
};
const layouts = {
  overall: ['activitySummary', 'usageSummary', 'subscriptionQuota', 'dailyActivity', 'tokenDistribution', 'providers', 'dailyUsage', 'byProject', 'modelCosts', 'recentConversations'],
  provider: ['usageSummary', 'subscriptionQuota', 'dailyUsage', 'byModel', 'byProject', 'cursorAccount', 'modelCosts', 'recentConversations'],
};
const fullWidth = new Set(['activitySummary', 'usageSummary', 'subscriptionQuota', 'providers', 'dailyUsage', 'recentConversations', 'cursorAccount']);
const mounted = new WeakMap();
const textFor = (language, pairs) => pairs[/^(zh|simplifiedChinese)/i.test(language || '') ? 1 : 0];
export const sectionLabels = (language) => Object.fromEntries(Object.entries(dashboardSections).map(([key, pair]) => [key, textFor(language, pair)]));

function element(tag, options = {}, ...children) {
  const result = document.createElement(tag);
  for (const [key, value] of Object.entries(options)) {
    if (value == null) continue;
    if (key === 'class') result.className = value;
    else if (key.startsWith('on') && typeof value === 'function') result.addEventListener(key.slice(2), value);
    else if (key === 'style') Object.assign(result.style, value);
    else if (key === 'selected' || key === 'checked' || key === 'disabled' || key === 'hidden' || key === 'open') result[key] = Boolean(value);
    else result.setAttribute(key, value);
  }
  for (const child of children.flat(Infinity)) if (child != null && typeof child !== 'boolean') result.append(child);
  return result;
}
const e = element;
const button = (title, callback, classes = 'button', attrs = {}) => e('button', {type: 'button', class: classes, onclick: callback, ...attrs}, title);

export function providerMark(id, {monochrome = false} = {}) {
  const key = typeof id === 'string' && /^[a-z0-9-]{1,60}$/i.test(id) ? id : '';
  const mark = e('span', {class: 'an-mark' + (monochrome ? ' monochrome' : ''), 'aria-hidden': 'true'},
    e('b', {}, key.slice(0, 1).toUpperCase() || '·'));
  if (key) for (const tone of ['dark', 'light']) {
    const image = e('img', {class: 'an-mark-' + tone, alt: '', loading: 'lazy', decoding: 'async',
      src: '/assets/providers/' + key + '-' + tone + '.png'});
    image.addEventListener('error', () => {
      if (image.dataset.fallback) image.hidden = true;
      else {
        image.dataset.fallback = '1';
        image.src = '/assets/providers/' + key + '.png';
      }
    });
    mark.append(image);
  }
  return mark;
}

function normalizeMetric(entry) {
  return entry && typeof entry === 'object' ? (entry.knownEvents > 0 && !entry.overflowed ? entry.sum : null) : entry ?? null;
}

function select(label, value, entries, onChange) {
  const control = e('select', {'aria-label': label, title: label, onchange: (ev) => onChange(ev.target.value)});
  for (const [id, name] of entries) control.append(e('option', {value: id, selected: id === value}, name));
  return control;
}

function dateStamp(raw) {
  return typeof raw === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(raw) ? new Date(raw + 'T00:00:00') : new Date(raw);
}
function localDay(raw) {
  const date = dateStamp(raw);
  if (Number.isNaN(date.getTime())) return '';
  return [date.getFullYear(), String(date.getMonth() + 1).padStart(2, '0'), String(date.getDate()).padStart(2, '0')].join('-');
}
function offsetDay(raw, days) {
  const date = dateStamp(raw);
  date.setDate(date.getDate() + days);
  return localDay(date);
}
function localTime(raw) {
  const date = dateStamp(raw);
  const day = localDay(date);
  if (!day) return '';
  return day + 'T' + String(date.getHours()).padStart(2,'0') + ':' + String(date.getMinutes()).padStart(2,'0');
}
function rowKey(row) {
  return JSON.stringify([row.provider || '', row.origin || '', row.conversationID || row.name || '', row.modelVendor || '']);
}
function unique(items) {
  return Array.from(new Set(items));
}

function createContext(ctx, state) {
  const language = ctx.language || ctx.data?.settings?.language || 'english';
  const zh = /^(zh|simplifiedChinese)/i.test(language);
  const loc = zh ? 'zh-CN' : 'en-US';
  const n = new Intl.NumberFormat(loc);
  const usd = new Intl.NumberFormat(loc, {style: 'currency', currency: 'USD', minimumFractionDigits: 2, maximumFractionDigits: 6});
  const pct = new Intl.NumberFormat(loc, {style: 'percent', maximumFractionDigits: 2});
  const date = new Intl.DateTimeFormat(loc, {month: 'short', day: 'numeric'});
  const precise = new Intl.DateTimeFormat(loc, {month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit'});
  const month = new Intl.DateTimeFormat(loc, {month: 'short'});
  const data = ctx.data || {};
  const settings = {...data.settings, ...state.settingsPatch};
  const label = (a, b) => zh ? b : a;
  const value = (raw, abbreviated = false) => {
    const measured = normalizeMetric(raw);
    if (!Number.isFinite(measured)) return '—';
    return (abbreviated ? compactTokens(measured, 2) : n.format(measured)) + (raw?.missingEvents > 0 ? ' +' : '');
  };
  const compactRequests = (count) => Number.isFinite(count)
    ? new Intl.NumberFormat(loc, {notation: 'compact', maximumFractionDigits: 2}).format(count) : '—';
  const cost = (entry) => entry?.pricedEvents ? usd.format(entry.estimatedUSD) + (entry.unpricedEvents > 0 ? ' +' : '') : '—';
  const percent = (amount) => Number.isFinite(amount) ? pct.format(amount) : '—';
  const formatDate = (raw, withTime = false) => {
    if (!raw) return '—';
    const parsed = dateStamp(raw);
    return Number.isNaN(parsed.getTime()) ? '—' : (withTime ? precise : date).format(parsed);
  };
  const step = new Map((data.providers || []).map(provider => [provider.id || provider.provider, provider.name]));
  for (const source of data.sources || []) if (!step.has(source.provider)) step.set(source.provider, source.name);
  const providerName = (id) => step.get(id) || id;
  return {...ctx, data, settings, state, l: label, value, compactRequests, cost, percent, loc, formatDate, month, providerName,
    ui: ctx.ui || {}, filters: ctx.filters || {}, section: sectionLabels(language)};
}

function toolbar(view, title, subtitle) {
  const {l, data, filters, providerName, update, request, state} = view;
  const current = filters.period || 'all';
  const currentHost = filters.origin || 'all';
  const providers = data.providers || [];
  const hosts = [['all', l('All hosts', '所有主机')], ['local', l('This computer', '本机')]];
  for (const host of data.hosts || []) {
    const name = host.destination || host.host || host;
    if (typeof name === 'string') hosts.push(['remote:' + name, name]);
  }
  if (!hosts.some(row => row[0] === currentHost)) hosts.push([currentHost, currentHost.replace(/^remote:/, '')]);
  const selected = filters.provider || '';
  const cli = [['', l('All CLIs', '所有 CLI')]];
  const visible = new Set((data.sources || []).filter(row => row.preference?.mode !== 'removed' && (row.detected || row.events > 0 || row.preference?.mode === 'added')).map(row => row.provider));
  providers.forEach(row => {
    const id = row.id || row.provider;
    if (id && (visible.has(id) || row.usage?.eventCount || row.quota?.windows?.length || id === selected)) cli.push([id, row.name || providerName(id)]);
  });
  if (selected && !cli.some(row => row[0] === selected)) cli.push([selected, providerName(selected)]);
  const header = e('header', {class: 'an-heading'},
    e('div', {}, e('h1', {}, title), subtitle && e('p', {class:'muted'}, subtitle)));
  const periodOptions = [['all',l('All time','全部时间')], ['today',l('Today','今天')], ['week',l('7 days','7 天')], ['month',l('30 days','30 天')],['custom',l('Custom range','自定义范围')]];
  const changeFilters = filters => update({filters,ui:{conversationOffset:0}});
  const dates = e('form', {class:'an-range', hidden: current !== 'custom',
    onsubmit: (event) => {
      event.preventDefault();
      if (from.value >= until.value) { until.setCustomValidity(l('The end must follow the start.', '结束时间须晚于开始时间。')); until.reportValidity(); return; }
      changeFilters({period: 'custom', from: dateStamp(from.value).toISOString(), until: dateStamp(until.value).toISOString()});
    }});
  const today = localDay(new Date());
  const from = e('input', {type:'datetime-local', 'aria-label':l('Start date and time','开始日期和时间'), value:localTime(filters.from || today), required:''});
  const until = e('input', {type:'datetime-local', 'aria-label':l('End date and time','结束日期和时间'), value:localTime(filters.until || offsetDay(today,1)), oninput: () => until.setCustomValidity(''), required:''});
  from.addEventListener('input', () => until.setCustomValidity(''));
  dates.append(from, e('span',{class:'muted','aria-hidden':'true'},'–'),until,e('button',{class:'button',type:'submit'},l('Apply','应用')));
  const refresh = button('↻', async () => {
    refresh.disabled = true;
    try {
      if (view.refresh) await view.refresh({provider: filters.provider || null, kind:'all'});
      else {
        await request('refresh', {provider: filters.provider || null});
        await (view.reload?.() ?? update({filters: {...filters}, reload: true}));
      }
    } catch (error) {
      state.inlineError = String(error.message || error);
      state.draw?.();
    } finally { refresh.disabled = false; }
  }, 'button an-refresh', {'aria-label':l('Refresh usage','刷新用量'), title:l('Refresh usage','刷新用量')});
  header.append(e('div',{class:'an-toolbar'},
    select(l('Period','时段'),current,periodOptions,value => {
      if (value === 'custom') { dates.hidden = false; from.focus(); }
      else changeFilters({period:value});
    }),
    select(l('Host','主机'),currentHost,hosts,origin => changeFilters({origin})),
    select(l('Provider','提供方'),selected,cli,provider => changeFilters({provider:provider || null})),
    view.page==='overview' && button(l('Layout','布局'),()=>{
      update({ui:{settingsSection:'layout',layoutScope:filters.provider?'provider':'overall'}});
      view.choosePage('settings');
    }), refresh,dates));
  return header;
}

function panel(title, ...content) {
  return e('section', {class:'panel an-panel'}, title && e('h2', {}, title), content);
}
function empty(view, message) {
  return e('p',{class:'an-empty muted'},message || view.l('No usage for this period.','此时段暂无用量。'));
}
function metricCards(view, summary, expanded = false) {
  const {l,value,cost,percent} = view;
  if (!summary) return empty(view);
  const cards = [
    [l('Total tokens','Token 总数'),value(summary.total,true),'#','#58a6ff',value(summary.total)],
    [l('Est. API cost','预估 API 成本'),cost(summary.cost),'$','#43c4ab'],
    [l('Active days','活跃天数'),value(view.data.activeDays ?? (view.data.activity || []).filter(row => row.total > 0).length),'◷','#c69aff'],
    [l('Cache hit rate','缓存命中率'),percent(summary.cacheHitRate),'◎','#f4ae61'],
  ];
  if (expanded) {
    cards.splice(2,1,[l('Input','输入'),value(summary.input,true),'↘','#58a6ff',value(summary.input)]);
    for (const key of ['output','cacheHit','cacheMiss','cacheWrite','cacheTokens','reasoning','events']) {
      const count = key === 'events' ? summary.eventCount : summary[key];
      const amount = key === 'events' ? view.compactRequests(count) : value(count,true);
      cards.push([textFor(view.loc,columns[key]),amount,'·','#738197',value(count)]);
    }
  }
  return e('div',{class:'an-metrics'},cards.map(([label, amount, icon, color, detail]) =>
    e('div',{class:'an-metric',title:detail},e('span',{class:'an-metric-icon','aria-hidden':'true',style:{color}},icon),
      e('div',{},e('strong',{},amount),e('small',{},label)))));
}

function bucketValues(bucket) {
  const input = normalizeMetric(bucket.input), output = normalizeMetric(bucket.output);
  const hit = normalizeMetric(bucket.cacheHit), write = normalizeMetric(bucket.cacheWrite), reasoning = normalizeMetric(bucket.reasoning);
  const cache = hit == null && write == null ? null : (hit || 0) + (write || 0);
  return {input: input == null ? null : Math.max(0,input-(cache || 0)), output: output == null ? null : Math.max(0,output-(reasoning || 0)), cache, reasoning};
}

function bucketTitle(view, bucket, hourly = false) {
  return view.formatDate(bucket.date,hourly)+' · '+view.value(bucket.total)+' '+view.l('tokens','Token');
}

function activityPanel(view) {
  const {l, filters, data} = view;
  const period = filters.period || 'all';
  const hourly = period === 'today' && (data.hourly || []).length > 0;
  const rows = (hourly ? data.hourly : data.activity || []).filter(row => row.date);
  if (!rows.length) return panel(view.section.dailyActivity,empty(view));
  const mode = hourly ? 'hours' : rows.length <= 7 ? 'week' : rows.length <= 31 ? 'month' : 'calendar';
  const max = rows.reduce((maximum,row) => Math.max(maximum,normalizeMetric(row.total) || 0),1);
  const heatmap = e('div',{class:'an-heatmap '+mode,role:'group','aria-label':view.section.dailyActivity});
  const first = dateStamp(rows[0].date).getDay();
  const stops = mode === 'calendar' ? Math.ceil((rows.length+first)/7) : mode === 'week' ? rows.length : 6;
  heatmap.style.setProperty('--an-weeks',stops);
  const months = e('div',{class:'an-months',style:{gridTemplateColumns:'repeat('+stops+',minmax(0,1fr))'},'aria-hidden':'true'});
  const hourFormat = hourly ? new Intl.DateTimeFormat(view.loc,{hour:'numeric'}) : null;
  let lastMonth, lastColumn = -1;
  rows.forEach((row,index) => {
    const when = dateStamp(row.date);
    const value = normalizeMetric(row.total) || 0;
    const title = bucketTitle(view,row,hourly);
    const tile = button('',() => dayDetails(view,row,hourly),'an-tile',{
      title,'aria-label':title
    });
    tile.style.setProperty('--an-heat',value > 0 ? Math.max(20, 95*Math.sqrt(value/max))+'%' : '0%');
    if (mode === 'calendar') {
      const idx = index + first;
      const column = Math.floor(idx/7);
      tile.style.gridColumn = column + 1;
      tile.style.gridRow = idx%7 + 1;
      const key = when.getMonth();
      if (key !== lastMonth && column > lastColumn) {
        months.append(e('span',{style:{gridColumn:String(column+1)}},view.month.format(when)));
        lastColumn = column;
      }
      lastMonth = key;
    } else {
      const day = hourly ? hourFormat.format(when) : when.getDate();
      tile.append(e('span',{'aria-hidden':'true'},String(day)));
    }
    heatmap.append(tile);
  });
  const scale = e('footer',{class:'an-scale muted'},l('Less','少'),[0,25,50,75,100].map(value =>
    e('i',{'aria-hidden':'true',style:{background:'color-mix(in srgb, var(--accent) '+value+'%, var(--surface-raised))'}})),l('More','多'));
  return panel(view.section.dailyActivity, mode === 'calendar' && months, heatmap, scale);
}

function dayDetails(view,row,hourly) {
  const day = localDay(row.date);
  const dialog = e('dialog',{class:'an-dialog'});
  const {l} = view;
  const close = () => dialog.close();
  dialog.addEventListener('close',() => dialog.remove(),{once:true});
  dialog.append(e('header',{class:'an-panel-heading'}, e('h2',{},view.formatDate(row.date,hourly)),button(l('Done','完成'),close)),
    e('div',{class:'an-mini-metrics'},['total','input','output','cacheHit','cacheWrite','reasoning'].map(key =>
      e('div',{},e('small',{},key === 'total' ? l('Total tokens','Token 总数') : textFor(view.loc,columns[key])),
        e('strong',{},view.value(row[key]))))),
    button(l('View conversations','查看对话'),() => {
      close();
      view.update({filters:{period:'custom',from:day,until:offsetDay(day,1)}});
      view.choosePage('conversations');
    }));
  document.body.append(dialog);
  dialog.showModal();
}

function chartPanel(view) {
  const {data,ui,l,state} = view;
  const hourly = ui.timeGrouping === 'hour' && (data.hourly || []).length > 0;
  const rows = (hourly ? data.hourly : data.daily || []).filter(row => row.date);
  const visible = Array.isArray(ui.series) ? ui.series : Object.keys(chartSeries);
  const grouping = e('div',{class:'segmented an-grouping'},[
    ['day',l('Day','天')],['hour',l('Hour','小时')],
  ].map(([unit,title]) => button(title,() => view.update({ui:{timeGrouping:unit}}),hourly === (unit==='hour') ? 'active' : '', {
    'aria-pressed': String(hourly === (unit==='hour')), disabled:unit==='hour' && !data.hourly?.length,
  })));
  const keys = e('div',{class:'an-legend'},Object.entries(chartSeries).map(([id,[en,zh,color]]) =>
    button([e('i',{style:{background:color}}),l(en,zh)],() => {
      const chosen = visible.includes(id) ? visible.filter(value=>value!==id) : [...visible,id];
      view.update({ui:{series:chosen}});
    },'an-key'+(visible.includes(id)?' active':''),{'aria-pressed':String(visible.includes(id))})));
  const wrapper = panel(null,e('header',{class:'an-panel-heading'},e('h2',{}, hourly ? l('Hourly token usage','每小时 Token 用量') : view.section.dailyUsage),
    (view.filters.period || 'all')==='all' && e('span',{class:'muted an-chart-limit'},l('Last 30 days','最近 30 天')),grouping));
  if (!rows.length || !visible.length) {
    wrapper.append(empty(view,visible.length ? null : l('Select a token series to display.','请选择要显示的 Token 类别。')),keys);
    return wrapper;
  }

  const canvas = e('canvas',{class:'an-chart',tabindex:'0',role:'img','aria-label':view.section.dailyUsage});
  const readout = e('p',{class:'muted an-chart-info','aria-live':'polite'},l('Hover or use arrow keys to inspect usage.','悬停或使用方向键查看用量。'));
  wrapper.append(canvas,readout,keys);
  const amounts = rows.map(bucketValues);
  const heights = amounts.map(row => visible.reduce((sum,id) => sum+(row[id] || 0),0));
  const largest = heights.reduce((max,v)=>Math.max(max,v),1);
  const scale = 10 ** Math.floor(Math.log10(largest));
  const maximum = Math.ceil(largest/scale/4)*scale*4;
  let hovered = -1, barWidth = 0, leftEdge = 0;
  let drawFrame;
  const scheduleDraw = () => {
    if (drawFrame !== undefined) return;
    drawFrame = requestAnimationFrame(() => { drawFrame = undefined; if (canvas.isConnected) draw(); });
  };
  const choose = index => {
    if (index === hovered) return;
    hovered = index;
    readout.textContent = index < 0 ? l('Hover or use arrow keys to inspect usage.','悬停或使用方向键查看用量。')
      : [bucketTitle(view,rows[index],hourly),...visible.map(id=>l(...chartSeries[id].slice(0,2))+' '+view.value(amounts[index][id]))].join('  ·  ');
    scheduleDraw();
  };
  function draw() {
    const {width,height} = canvas.getBoundingClientRect();
    if (!width || !height) return;
    const dpr = window.devicePixelRatio || 1, css = getComputedStyle(canvas);
    if (canvas.width !== Math.round(width*dpr)) canvas.width = Math.round(width*dpr);
    if (canvas.height !== Math.round(height*dpr)) canvas.height = Math.round(height*dpr);
    const c = canvas.getContext('2d');
    if (!c) return;
    c.setTransform(dpr,0,0,dpr,0,0);
    c.clearRect(0,0,width,height);
    const theme = name => css.getPropertyValue(name).trim();
    c.fillStyle=theme('--muted'); c.font='11px system-ui'; c.textAlign='right';c.textBaseline='middle';
    const left = c.measureText(view.value(maximum,true)).width + 12;
    const right = width - 9, top = 12, bottom = height - 23;
    leftEdge=left;barWidth=(right-left)/rows.length;
    for (let y = 0; y <= 4; y++) {
      const pos = bottom - (bottom-top)*y/4;
      c.strokeStyle=theme('--border');c.beginPath();c.moveTo(left,pos+.5);c.lineTo(right,pos+.5);c.stroke();
      c.fillText(view.value(maximum*y/4,true),left-7,pos);
    }
    if(hovered>=0){c.fillStyle=theme('--hover');c.fillRect(left+hovered*barWidth,top,barWidth,bottom-top);}
    const gap = Math.min(4,barWidth*.22);
    amounts.forEach((row,index) => {
      let y = bottom;
      for(const id of visible){
        if(!row[id] || !chartSeries[id]) continue;
        const h=(bottom-top)*row[id]/maximum;
        y-=h;c.fillStyle=chartSeries[id][2];c.fillRect(left+index*barWidth+gap/2,y,Math.max(1,barWidth-gap),h);
      }
    });
    c.fillStyle=theme('--muted');c.textAlign='center';
    const step=Math.max(1,Math.ceil(rows.length/Math.max(2,Math.floor((right-left)/90))));
    rows.forEach((row,index)=>{
      if(index%step!==0 && index!==rows.length-1) return;
      if(index===rows.length-1 && index%step!==0 && index%step < step/2) return;
      const stamp=view.formatDate(row.date,hourly);
      const half=c.measureText(stamp).width/2;
      c.fillText(stamp,Math.max(left+half,Math.min(right-half,left+(index+.5)*barWidth)),height-10);
    });
  }
  canvas.addEventListener('mousemove', event => choose(Math.min(rows.length-1,Math.max(0,Math.floor((event.offsetX-leftEdge)/barWidth)))));
  canvas.addEventListener('mouseleave', () => choose(-1));
  canvas.addEventListener('keydown', event => {
    if (!['ArrowRight','ArrowLeft'].includes(event.key)) return;
    event.preventDefault();
    choose(Math.max(0,Math.min(rows.length-1,hovered+(event.key==='ArrowRight'?1:-1))));
  });
  const observer = new ResizeObserver(scheduleDraw);
  observer.observe(canvas);
  state.disposers.push(()=>{ observer.disconnect(); cancelAnimationFrame(drawFrame); });
  return wrapper;
}

function distributionPanel(view) {
  const values = bucketValues(view.data.summary || {});
  const sum = Object.values(values).reduce((v, n) => v+(n || 0),0);
  if (!sum) return panel(view.section.tokenDistribution,empty(view));
  const entries = Object.entries(chartSeries).filter(([id]) => values[id] != null);
  return panel(view.section.tokenDistribution,e('div',{class:'an-distribution',role:'img','aria-label':view.section.tokenDistribution},
    entries.map(([id,[en,zh,color]]) => e('i',{title:view.l(en,zh)+' · '+view.value(values[id]),style:{background:color,flex:String(values[id])}}))),
    e('div',{class:'an-legend an-distribution-legend'},entries.map(([id,[en,zh,color]])=>
      e('span',{class:'an-key'},e('i',{style:{background:color}}),view.l(en,zh)+' '+view.value(values[id],true)))));
}

async function saveSettings(view, patch) {
  const previous = view.state.settingsPatch;
  view.state.inlineError = null;
  view.state.settingsPatch = {...previous,...patch};
  view.state.draw?.();
  try {
    await view.request('settings',{patch});
    if (view.reload) await view.reload();
    else await view.update({reload:true});
  } catch (error) {
    view.state.settingsPatch = previous;
    view.state.inlineError = String(error.message || error);
    view.state.draw?.();
  }
}

function providerCards(view) {
  const {data,settings,l} = view;
  const eligible = new Set((data.sources || []).filter(row=>row.preference?.mode !== 'removed' &&
    (row.detected || row.events || row.preference?.mode==='added')).map(row=>row.provider));
  const providers = (data.providers || []).filter(row=>eligible.has(row.id || row.provider)||row.usage?.eventCount);
  const order = unique([...(settings.providerOrder || []), ...(data.providers || []).map(row=>row.id || row.provider)]);
  providers.sort((a,b)=>order.indexOf(a.id||a.provider)-order.indexOf(b.id||b.provider));
  if (!providers.length) return panel(view.section.providers,empty(view,l('No providers have been detected.','尚未检测到用量来源。')));
  const grid = e('div',{class:'an-provider-grid'});
  const highest = Math.max(1,...providers.map(row=>normalizeMetric(row.usage?.total) || 0));
  const cards = new Map();
  const shown = providers.map(row=>row.id||row.provider);
  const persist = next => {
    const ids = new Set(shown), selected = [...next];
    saveSettings(view,{providerOrder:order.map(id=>ids.has(id)?selected.shift():id)});
  };
  for (const row of providers) {
    const id = row.id || row.provider;
    const title = row.name || view.providerName(id);
    const mark = providerMark(id,{monochrome:settings.logoStyle==='monochrome'});
    const handle = button('≡',()=>{},'an-reorder',{
      title:l('Drag to reorder. Use arrow keys to move.','拖动可排序，也可使用方向键移动。'),
      'aria-label':l('Move','移动')+' '+title
    });
    handle.addEventListener('pointerdown',event=>startDrag(event,id,grid,shown,cards,persist,view.state));
    handle.addEventListener('keydown', event=>{
      if(!['ArrowLeft','ArrowRight','ArrowUp','ArrowDown'].includes(event.key))return;
      event.preventDefault();
      const next=[...shown], from=next.indexOf(id);
      const to=from+(['ArrowLeft','ArrowUp'].includes(event.key)?-1:1);
      if(to<0||to>=next.length)return;
      [next[from],next[to]]=[next[to],next[from]];
      persist(next);
    });
    const card = e('article',{class:'an-provider','data-provider':id},
      e('header',{},mark,button(title,()=>view.update({filters:{provider:id}}),'an-provider-name'),
        handle,button('›',()=>view.update({filters:{provider:id}}),'an-open-provider',{'aria-label':l('Open overview for ','查看概览 ') + title})),
      e('p',{class:'an-provider-status muted'},e('i',{'data-active':String(Boolean(row.usage?.eventCount))}),
        row.usage?.eventCount ? l('Usage detected','有用量数据') : l('No usage yet','暂无用量')),
      e('dl',{},e('div',{},e('dt',{},l('Tokens','Token 数')),e('dd',{},view.value(row.usage?.total,true))),
        e('div',{},e('dt',{},l('Est. API cost','预估 API 成本')),e('dd',{},view.cost(row.usage?.cost)))),
      e('div',{class:'an-provider-bar', 'aria-hidden':'true'},e('i',{style:{width:Math.max(0,Math.min(100,100*(normalizeMetric(row.usage?.total)||0)/highest))+'%'}})));
    cards.set(id,card);
    grid.append(card);
  }
  return panel(view.section.providers,grid);
}

function startDrag(event,id,grid,shown,cards,persist,state) {
  if (event.button!==0 || shown.length<2) return;
  event.preventDefault();
  const start = [event.clientX,event.clientY], source=cards.get(id);
  const original = source.getBoundingClientRect(), draft=[...shown];
  const bound = new AbortController(), options={signal:bound.signal};
  let ghost=null;
  const layout = (order, animate) => {
    const before=new Map(order.map(key=>[key,cards.get(key).getBoundingClientRect()]));
    grid.replaceChildren(...order.map(key=>cards.get(key)));
    if(!animate||matchMedia('(prefers-reduced-motion: reduce)').matches)return;
    order.forEach(key=>{
      if(key===id)return;
      const previous=before.get(key), next=cards.get(key).getBoundingClientRect();
      if(previous.left!==next.left||previous.top!==next.top)
        cards.get(key).animate([{transform:'translate('+(previous.left-next.left)+'px,'+(previous.top-next.top)+'px)'},{transform:'none'}],
          {duration:155,easing:'ease-out'});
    });
  };
  const move = (ev) => {
    if(ev.pointerId!==event.pointerId)return;
    if (!ghost) {
      if (Math.hypot(ev.clientX-start[0],ev.clientY-start[1])<5) return;
      ghost=source.cloneNode(true);
      ghost.classList.add('an-drag-ghost'); ghost.setAttribute('aria-hidden','true');
      ghost.inert = true;
      Object.assign(ghost.style,{left:original.left+'px',top:original.top+'px',width:original.width+'px',height:original.height+'px'});
      document.body.append(ghost); source.classList.add('an-drag-source');
    }
    ghost.style.transform='translate('+(ev.clientX-start[0])+'px,'+(ev.clientY-start[1])+'px)';
    const other=document.elementFromPoint(ev.clientX,ev.clientY)?.closest('[data-provider]');
    if (!other || !grid.contains(other) || other===source) return;
    const from=draft.indexOf(id), to=draft.indexOf(other.dataset.provider);
    if (to<0 || (from < to && ev.clientX < other.getBoundingClientRect().left+other.offsetWidth*.25)
      || (from > to && ev.clientX > other.getBoundingClientRect().right-other.offsetWidth*.25)) return;
    draft.splice(from,1);draft.splice(to,0,id);layout(draft,true);
  };
  function cleanup(commit=false) {
    if (bound.signal.aborted) return;
    bound.abort();
    if (!ghost) return;
    ghost.remove();source.classList.remove('an-drag-source');
    if (commit && !draft.every((key,index)=>key=== shown[index])) persist(draft);
    else layout(shown,true);
  }
  window.addEventListener('pointermove',move,options);
  window.addEventListener('pointerup', ev=>{
    if(ev.pointerId!==event.pointerId)return;
    const box=grid.getBoundingClientRect();
    cleanup(ev.clientX>=box.left&&ev.clientX<=box.right&&ev.clientY>=box.top&&ev.clientY<=box.bottom);
  },options);
  window.addEventListener('pointercancel',ev=>{ if(ev.pointerId===event.pointerId)cleanup(); },options);
  window.addEventListener('keydown',ev=>{ if(ev.key==='Escape')cleanup(); },options);
  window.addEventListener('blur',()=>cleanup(),options);
  state.disposers.push(()=>cleanup());
}

function quotaPanel(view) {
  const {data,ui,filters,l} = view;
  if (filters.origin?.startsWith('remote:') && !data.dashboardAccounts) return null;
  const order = view.settings.providerOrder || [];
  const tracked = (data.quotas || []).filter(row => row.windows?.length &&
    view.settings.polling?.[row.provider]?.quotaSeconds !== null);
  const codex = (data.codexAccounts || []).filter(row => row.status?.windows?.length &&
    view.settings.polling?.codex?.quotaSeconds !== null && view.settings.hostCLISwitches?.['local/codex']?.quotaVisible !== false);
  const activeProfiles = data.profiles?.profiles || [];
  const names = new Map();
  for (const provider of new Set(activeProfiles.map(row => row.provider))) {
    const signed = activeProfiles.filter(row => row.provider === provider && row.isSignedIn);
    const selected = signed.find(row => row.isActive);
    if (signed.length > 1 && selected) names.set(provider, selected.label || selected.name);
  }
  const accounts = data.dashboardAccounts ? data.dashboardAccounts.map(row => ({...row.status, provider:row.provider,
    accountName: data.dashboardAccounts.filter(other => other.provider === row.provider && other.identityKey).length > 1 ? row.label : null,
    host: row.origin === 'local' ? l('This computer', '本机') : row.origin.replace(/^remote:/, '')})) : [
    ...tracked.filter(row => row.provider !== 'codex' || !codex.length).map(row => ({...row, accountName: names.get(row.provider)})),
    ...codex.map(row => ({...row.status, provider: 'codex', accountName: codex.length > 1 ? row.label : null})),
  ];
  const rows = accounts.filter(row => !filters.provider || row.provider === filters.provider)
    .sort((a,b)=>(order.indexOf(a.provider)+1||Number.MAX_VALUE)-(order.indexOf(b.provider)+1||Number.MAX_VALUE));
  if (!rows.length) return null;
  const remaining = ui.quotaMeasure==='remaining';
  const grid = e('div',{class:'an-quota-grid'},rows.map(row=>
      e('article',{class:'an-quota'},e('header',{},providerMark(row.provider,{monochrome:view.settings.logoStyle==='monochrome'}),
        e('strong',{},view.providerName(row.provider)),row.planName && e('span',{class:'muted'},row.planName)),
        row.accountName && e('p',{class:'muted an-account-label'},row.accountName),
        row.host && e('p',{class:'muted an-account-label'},row.host),
        row.windows.map(limit=>{
          const used=Math.min(100,Math.max(0,Number(limit.usedPercent)||0));
          const value=remaining?100-used:used;
          return e('div',{class:'an-quota-limit'},e('div',{},e('label',{},limit.name),e('strong',{},view.percent(value/100))),
            e('div',{class:'an-quota-bar',role:'meter','aria-valuemin':'0','aria-valuemax':'100','aria-valuenow':String(value),'aria-label':limit.name},
              e('i',{style:{width:value+'%'}})),limit.resetsAt && e('small',{class:'muted'},l('Resets ','重置于 ')+view.formatDate(limit.resetsAt,true)));
        }))));
  const observer = new ResizeObserver(entries => {
    for (const {target} of entries) {
      const span = 'span '+Math.ceil(target.getBoundingClientRect().height + 9);
      if (target.style.gridRowEnd !== span) target.style.gridRowEnd = span;
    }
  });
  for (const card of grid.children) observer.observe(card);
  view.state.disposers.push(()=>observer.disconnect());
  return panel(null,e('header',{class:'an-panel-heading'},e('h2',{},view.section.subscriptionQuota),
    e('div',{class:'segmented an-grouping'},[[false,l('Used','已用')],[true,l('Remaining','剩余')]].map(([mode,title]) =>
      button(title,()=>view.update({ui:{quotaMeasure:mode?'remaining':'used'}}),mode===remaining?'active':'',{'aria-pressed':String(mode===remaining)})))), grid);
}

function sortValue(row, field) {
  const usage = row.usage || {};
  if(field==='name')return row.name||null;
  if(field==='cost')return usage.cost?.pricedEvents ? usage.cost.estimatedUSD : null;
  if(field==='cacheHitRate')return usage.cacheHitRate ?? null;
  if(field==='recent')return row.latest ? dateStamp(row.latest).getTime() : null;
  if(field==='events')return usage.eventCount ?? null;
  return normalizeMetric(usage[field==='tokens'?'total':field]);
}
function sortedModels(rows, sort, locale) {
  if(!sort || !columns[sort.field]) return rows;
  return [...rows].sort((a,b)=>{
    const x=sortValue(a,sort.field),y=sortValue(b,sort.field);
    if(x==null || Number.isNaN(x))return y==null || Number.isNaN(y)?0:1;
    if(y==null || Number.isNaN(y))return -1;
    return (typeof x==='string' ? x.localeCompare(y,locale,{numeric:true}) : x-y) * (sort.ascending?1:-1);
  });
}
function formatColumn(view,row,key) {
  const {usage={}}=row;
  if(key==='name')return row.name==='Unknown model'?view.l('Unknown model','未知模型'):row.name || view.l('Unknown model','未知模型');
  if(key==='cost') return view.cost(usage.cost);
  if(key==='cacheHitRate')return view.percent(usage.cacheHitRate)+(usage.cacheHitRate != null && usage.cacheHitRateEvents < usage.eventCount?' +':'');
  if(key==='recent')return view.formatDate(row.latest,true);
  return view.value(key==='events'?usage.eventCount:usage[key==='tokens'?'total':key]);
}
function modelDetails(view,usage) {
  if(!usage) return empty(view);
  const row={usage};
  return e('dl',{class:'an-mini-metrics'},['tokens','input','output','cacheHit','cacheMiss','cacheWrite','cacheTokens','reasoning','cacheHitRate','cost','events'].map(key=>
    e('div',{},e('dt',{},textFor(view.loc,columns[key])),e('dd',{},formatColumn(view,row,key)))));
}

function modelTable(view, rows, {customizable=true}={}) {
  const selected = customizable
    ? unique((view.settings.modelUsageColumns || defaultColumns).filter(key=>columns[key]))
    : ['name','tokens','cacheHitRate','cost'];
  const visible=selected.length?selected:defaultColumns;
  const sort=customizable?view.ui.modelSort:null;
  const list=sortedModels(rows,sort,view.loc);
  const order = visible.includes('name') ? ['name',...visible.filter(key=>key!=='name')] : visible;
  const table=e('table',{class:'an-table'});
  const head=e('thead',{},e('tr',{},order.map((key,index)=>{
    const direction=sort?.field===key?(sort.ascending?'ascending':'descending'):'none';
    const display=textFor(view.loc,columns[key]);
    const next=()=>view.update({ui:{modelSort:direction==='ascending'?null:{field:key,ascending:direction==='descending'}}});
    return e('th',{class:(index===0?'first ':'')+(key==='name'?'name':''),scope:'col','aria-sort':direction},
      customizable?button(display+(direction==='none'?'':direction==='ascending'?' ↑':' ↓'),next,'an-sort'+(direction==='none'?'':' active')):display);
  })));
  const body=e('tbody');
  table.append(head,body);
  if(!list.length)body.append(e('tr',{},e('td',{colspan:order.length},empty(view,view.l('No model usage for this period.','此时段暂无模型用量。')))));
  for(const row of list){
    const id=rowKey(row), canExpand = Boolean(row.usage);
    const open=customizable ? (view.ui.expandedModels || []).includes(id) : false;
    const detail=e('tr',{class:'an-table-detail',hidden:!open},e('td',{colspan:order.length},modelDetails(view,row.usage)));
    const line=e('tr',{},order.map((key,index)=>{
      const amount=formatColumn(view,row,key);
      const name=formatColumn(view,row,'name');
      if(key==='name'||index===0 && canExpand){
        const caret=button(open?'▾':'›',()=>{
          if (customizable) {
            const current=new Set(view.ui.expandedModels || []);
            if(current.has(id))current.delete(id);else current.add(id);
            view.update({ui:{expandedModels:[...current]}});
          } else {detail.hidden=!detail.hidden;caret.setAttribute('aria-expanded',String(!detail.hidden));caret.textContent=detail.hidden?'›':'▾';}
        },'an-model-disclosure',{'aria-expanded':String(open),'aria-label':view.l('Token details for ','查看 Token 详情 ')+name});
        const title = key==='name'?e('div',{}, e('strong',{title:name},name),
          e('small',{class:'muted'},[view.providerName(row.provider),row.modelVendor].filter(Boolean).join(' · '))):e('span',{},amount);
        return e('td',{class:'an-model-name'},e('div',{},canExpand?caret:null,title));
      }
      return e('td',{class:'an-number',title:amount},amount);
    }));
    body.append(line,detail);
  }
  return e('div',{class:'an-table-scroll'},table);
}

function modelPage(view) {
  const {l} = view;
  const selected = (view.settings.modelUsageColumns || defaultColumns).filter(key=>columns[key]);
  const options=e('details',{class:'an-column-popover',open:Boolean(view.state.columnsOpen),
    ontoggle:event=>{if(event.target.isConnected)view.state.columnsOpen=event.target.open;}},
    e('summary',{class:'button'},l('Filter','筛选')),
    e('div',{class:'panel an-column-options'},e('strong',{},l('Visible model columns','显示的模型列')),
      Object.keys(columns).map(key=>e('label',{},e('input',{type:'checkbox',checked:selected.includes(key),disabled:selected.includes(key)&&selected.length===1,
        onchange:event=>{
          view.state.columnsOpen = true;
          const chosen=new Set(selected);
          if(event.target.checked)chosen.add(key);else chosen.delete(key);
          saveSettings(view,{modelUsageColumns:Object.keys(columns).filter(item=>chosen.has(item))});
        }}),textFor(view.loc,columns[key]))),
      button(l('Restore default columns','恢复默认列'),()=>saveSettings(view,{modelUsageColumns:null}))));
  return [
    toolbar(view,l('Model usage','模型用量'),l('Compare token counts, cache hit rate and estimated API cost.','按模型比较 Token 用量、缓存命中率和预估 API 成本。')),
    panel(null,e('header',{class:'an-panel-heading'},e('h2',{},l('Models','模型')),options),modelTable(view,view.data.models || [])),
  ];
}

function costsPanel(view) {
  const {ui,l} = view;
  const key = view.filters.provider||'all';
  const expanded=(ui.expandedCosts||[]).includes(key);
  const modelRows=sortedModels(view.data.models || [],{field:'recent',ascending:false},view.loc);
  if(!modelRows.length)return null;
  const total=view.cost(view.data.summary?.cost);
  return panel(view.section.modelCosts,
    e('header',{class:'an-cost-header'},e('strong',{},total),e('span',{class:'muted'},l('Estimated cost of measured usage','已测用量的预估成本'))),
    modelTable(view,modelRows.slice(0,expanded?modelRows.length:3),{customizable:false}),
    modelRows.length>3 && button(expanded?l('Show fewer','收起'):l('Show all models','展开全部模型'),()=>{
      const set=new Set(ui.expandedCosts || []);
      if(expanded)set.delete(key);else set.add(key);
      view.update({ui:{expandedCosts:[...set]}});
    },'button an-show-more',{'aria-expanded':String(expanded)}));
}

function breakdownPanel(view, id, rows) {
  const {l} = view;
  if(!rows.length)return null;
  const expanded=(view.ui.breakdownOpen||[]).includes(id);
  const list=[...rows].sort((a,b)=>(normalizeMetric(b.usage?.total)||0)-(normalizeMetric(a.usage?.total)||0));
  return panel(view.section[id],
    list.slice(0,expanded?list.length:5).map(row=>{
      const title=row.name || row.project || l('Unknown','未知');
      const contents=[e('span',{},e('strong',{},title),e('small',{class:'muted'},view.value(row.conversationCount ?? row.usage?.eventCount)+' '+l(row.conversationCount == null?'requests':'conversations',row.conversationCount == null?'个请求':'个对话'))),
        e('strong',{class:'an-number'},view.value(row.usage?.total,true))];
      if(id==='byProject' && row.project) return button(contents,()=>{
        view.update({ui:{selectedProject:row.project,selectedConversation:null,conversationOffset:0,projectOffset:0}});
        view.choosePage('conversations');
      },'an-breakdown');
      return e('div',{class:'an-breakdown'},contents);
    }),
    rows.length>5 && button(expanded?l('Show fewer','收起'):l('Show all','展开全部'),()=>{
      const next=new Set(view.ui.breakdownOpen||[]);
      if(expanded)next.delete(id);else next.add(id);
      view.update({ui:{breakdownOpen:[...next]}});
    },'button an-show-more'));
}

function cursorPanel(view) {
  if(view.filters.provider!=='cursor' || view.filters.origin?.startsWith('remote:') || view.filters.project!=null)return null;
  const info=view.data.cursorUsage || view.data.cursorImportedUsage;
  const entries=info?.buckets || info?.report?.buckets || info?.activityRows || info?.rows || info?.models || [];
  const {l}=view;
  const expanded=view.ui.cursorDetailsExpanded===true;
  return panel(view.section.cursorAccount,
    e('div',{class:'form-actions'},
      button(l('Refresh account usage','刷新账户用量'),()=>view.perform(()=>view.request('cursor',{action:'refresh'})),'button'),
      button(l('Manage Grok Build account','管理 Grok Build 账户'),()=>{
        view.update({ui:{accountsSearch:'Grok Build'}});
        view.choosePage('accounts');
      },'button quiet')),
    !entries.length && e('p',{class:'muted'},view.data.cursorMessage?.replaceAll('Cursor', 'Grok Build') || l('No Grok Build account activity is available.','暂无 Grok Build 账户用量。')),
    entries.slice(0,expanded?entries.length:12).map(row=>e('div',{class:'an-breakdown'},
    e('span',{},e('strong',{},row.model||row.name||l('Unknown model','未知模型')),
      e('small',{class:'muted'},[view.formatDate(row.day || row.date), row.source?.toUpperCase()].filter(Boolean).join(' · '))),
    e('strong',{class:'an-number'},view.value(row.tokens?.total ?? row.total ?? (row.tokens?.input != null && row.tokens?.output != null ? row.tokens.input+row.tokens.output : null),true)))),
    entries.length>12 && button(expanded?l('Show fewer','收起'):l('Show all','展开全部'),
      ()=>view.update({ui:{cursorDetailsExpanded:!expanded}}),'button an-show-more'));
}

function queryPage(view, extra={}) {
  const {filters,state} = view;
  const params = {origin:filters.origin||'all',period:filters.period||'all',...extra};
  if(filters.provider)params.provider=filters.provider;
  if(params.project == null && filters.project != null)params.project=filters.project;
  if(params.project === filters.project && filters.projectOrigin)params.projectOrigin=filters.projectOrigin;
  if(params.period==='custom'){params.from=filters.from;params.until=filters.until;}
  const key=JSON.stringify([params,view.data.revision||view.data.scannedAt||null,view.data.summary?.eventCount]);
  if(!state.conversations.has(key)){
    state.conversations.set(key,{pending:true});
    Promise.resolve().then(()=>view.request('conversations',params)).then(response=>{
      state.conversations.set(key,{response});
      state.draw?.();
    },error=>{
      state.conversations.set(key,{error:String(error.message||error)});
      state.draw?.();
    });
    if(state.conversations.size>16){
      const old=[...state.conversations.keys()].find(k=>k!==key&&!state.conversations.get(k).pending);
      if(old)state.conversations.delete(old);
    }
  }
  return state.conversations.get(key);
}

function liveOutputPanel(view) {
  const {l, filters, state} = view;
  const interval = (view.settings.liveSpeedSeconds || 15) * 1000;
  const query = {origin: filters.origin || 'all', provider: filters.provider || undefined,
    project: filters.project, projectOrigin: filters.projectOrigin};
  const key = JSON.stringify([query, interval]);
  if (state.liveOutput?.key !== key) state.liveOutput = {key, due: 0};
  const reading = state.liveOutput;
  const target = e('div',{class:'stack'});
  const value = new Intl.NumberFormat(view.loc, {maximumFractionDigits:2});
  const rate = count => value.format(count) + l(' tokens/s',' Token/秒');
  const draw = () => {
    if (!reading.result?.sessions.length) {
      target.replaceChildren(e('p', {class:'muted'}, reading.error
        ? l('Could not read recent CLI usage.','无法读取近期 CLI 用量。')
        : l('Waiting for a CLI to report output…','等待 CLI 报告输出…')));
      return;
    }
    const {windowSeconds: seconds, sessions} = reading.result;
    const total = sessions.reduce((sum, row) => sum + row.output, 0);
    target.replaceChildren(
      e('div',{class:'row'},e('strong',{class:'mono'},rate(total / seconds)),
        e('small',{class:'muted'},l(`Average over the last ${seconds} s`,`近 ${seconds} 秒平均`))),
      ...sessions.slice(0,12).map(row => e('div',{class:'row'},
        providerMark(row.provider, {monochrome: view.settings.logoStyle === 'monochrome'}),
        e('div',{class:'stack'},
          e('strong',{},[view.providerName(row.provider),row.model].filter(Boolean).join(' · ')),
          e('small',{class:'muted'},[row.title || row.conversationID,row.origin].filter(Boolean).join(' · '))),
        e('span',{class:'mono'},rate(row.output / seconds)))));
  };
  let timer, running = true;
  async function sample() {
    if (!running) return;
    if (!document.hidden) {
      if (!reading.pending && Date.now() >= reading.due) {
        reading.pending = view.request('liveSpeed', query).then(result => {
          reading.result = result;
          reading.error = false;
        }).catch(() => {
          reading.result = null;
          reading.error = true;
        }).finally(() => {
          reading.pending = null;
          reading.due = Date.now() + interval;
        });
      }
      await reading.pending;
      if (running) draw();
    }
    if (running) timer = setTimeout(sample, Math.max(1000, reading.due - Date.now(), document.hidden ? interval : 0));
  }
  draw();
  timer = setTimeout(sample, Math.max(0, reading.due - Date.now()));
  state.disposers.push(() => { running = false; clearTimeout(timer); });
  return panel(l('Live CLI output','CLI 实时输出'), e('p',{class:'muted'},
    l('Some CLIs report tokens at the end of a turn. SSH sessions update with their usage sync.',
      '部分 CLI 会在一轮结束时报告 Token。SSH 会话随远程用量同步更新。')), target);
}

function outputSpeedPage(view) {
  const { data, l } = view;
  const speed = data.outputSpeed;
  const heading = toolbar(view, l('Output token speed', '输出 Token 速度'),
    l('Recorded output tokens per minute, measured when usage is logged.', '按用量记录时间统计每分钟的输出 Token。'));
  const live = liveOutputPanel(view);
  if (!speed?.peak) {
    const message = speed ? l('No timed output usage in this view.', '当前视图没有带时间的输出用量。') : l('Loading…', '加载中…');
    return [heading, live, panel(null, empty(view, message))];
  }
  const unit = l('tokens/min', 'Token/分钟');
  const metric = (label, value) => e('div', {},
    e('strong', { class: 'mono' }, view.value(value, true) + ' ' + unit),
    e('div', { class: 'muted' }, label));
  const largest = Math.max(1, ...speed.latestHour.map(minute => minute.tokens));
  const caption = l('Latest recorded hour', '最近有记录的一小时');
  return [heading, live, panel(null,
    e('div', { class: 'an-speed-summary' },
      metric(l('Average per active minute', '活跃分钟平均'), speed.average),
      metric(l('Peak minute', '峰值分钟'), speed.peak.tokens)),
    e('small', { class: 'muted' }, caption),
    e('div', { class: 'an-speed-chart', role: 'img', 'aria-label': caption },
      speed.latestHour.map(minute => e('span',
        { title: view.formatDate(minute.start, true) + ' · ' + view.value(minute.tokens) + ' ' + unit },
        e('i', { style: { height: (minute.tokens / largest * 100) + '%' } })))),
    speed.missingEvents > 0 && e('p', { class: 'muted' },
      l('Some records have no timestamp or output count.', '部分记录缺少时间或输出数量。')))];
}

function recentConversations(view) {
  const {l} = view;
  const found=queryPage(view,{limit:8,offset:0});
  if(found.pending)return panel(view.section.recentConversations,e('p',{class:'muted'},l('Loading…','加载中…')));
  if(found.error)return panel(view.section.recentConversations,e('p',{class:'an-empty muted'},found.error));
  const rows=found.response?.rows || [];
  if(!rows.length)return panel(view.section.recentConversations,empty(view));
  return panel(view.section.recentConversations,
    e('div',{class:'an-table-scroll'},e('table',{class:'an-table an-recent'},
      e('thead',{},e('tr',{},[l('Last activity','最后活跃'),l('Project','项目'),l('Conversation','对话'),
        l('Model','模型'),l('Events','事件'),l('Input','输入'),l('Output','输出'),l('Total','总计')].map(column=>e('th',{scope:'col'},column)))),
      e('tbody',{},rows.map(row=>e('tr',{},
        e('td',{},view.formatDate(row.latest,true)),
        e('td',{title:row.project},row.project?.split(/[\\/]/).filter(Boolean).at(-1)||'—'),
        e('td',{},button(row.name||row.conversationID,()=>openConversation(view,row),'an-inline-link',{title:row.name})),
        e('td',{},sessionModelName(view,row) || '—'),
        e('td',{class:'an-number'},view.value(row.usage?.eventCount)),
        ...['input','output','total'].map(key=>e('td',{class:'an-number'},view.value(row.usage?.[key],true)))))))));
}
function sessionModelName(view,row) {
  const models = row.modelNames || row.models?.map(model=>model.name) || [];
  return models.length > 1 ? view.l('Mixed models','多个模型') : models[0] || null;
}
function openConversation(view,row) {
  view.update({ui:{selectedConversation:{id:row.conversationID,provider:row.provider,origin:row.origin||null},selectedProject:null,conversationSearch:'',conversationOffset:0}});
  view.choosePage('conversations');
}

function overview(view) {
  const {data,l,settings,filters} = view;
  const scope=filters.provider?'provider':'overall';
  const defaults=layouts[scope];
  const stored = settings.dashboardOptions?.[scope] || {};
  const layout = settings.dashboardOptions?.enabled ? stored : {};
  const sectionOrder = unique([...(stored.sectionOrder || []),...defaults]).filter(key => defaults.includes(key));
  const sections = sectionOrder.filter(key => !(layout.hiddenSections || []).includes(key));
  const summary=data.summary;
  const title=filters.provider ? l(view.providerName(filters.provider)+' overview',view.providerName(filters.provider)+' 概览') : l('Usage overview','用量概览');
  const elements={
    activitySummary:()=>settings.dashboardOptions?.enabled ? panel(view.section.activitySummary,
      e('div',{class:'an-activity-totals'},
        [[l('Conversations','对话'),data.conversationCount],[l('Models','模型'),data.models?.length],[l('Requests','请求'),summary?.eventCount]].map(([name, count])=>
          e('div',{},e('strong',{},view.value(count)),e('span',{class:'muted'},name))))) : null,
    usageSummary:()=>panel(view.section.usageSummary,data.scannedAt && e('p',{class:'muted an-updated'},l('Updated ','更新于 ')+view.formatDate(data.scannedAt,true)),metricCards(view,summary,scope==='provider')),
    subscriptionQuota:()=>quotaPanel(view), dailyActivity:()=>activityPanel(view), tokenDistribution:()=>distributionPanel(view),
    providers:()=>providerCards(view), dailyUsage:()=>chartPanel(view), byModel:()=>breakdownPanel(view,'byModel',data.models||[]),
    byProject:()=>breakdownPanel(view,'byProject',data.projects||[]), modelCosts:()=>costsPanel(view),
    cursorAccount:()=>cursorPanel(view), recentConversations:()=>recentConversations(view),
  };
  const grid=e('div',{class:'an-overview an-grid-'+(layout.columns||'automatic')+(layout.density==='compact'?' an-compact':'')});
  const displayed = new Set();
  for (const key of sections) {
    const module=elements[key]();
    if(!module)continue;
    if(fullWidth.has(key))module.classList.add('an-wide');
    module.setAttribute('data-sort-id', key);
    module.prepend(e('button', {type:'button', class:'an-module-grip', draggable:'true', 'data-drag':'true',
      title:l('Drag to reorder', '拖动以排序'), 'aria-label':l('Drag to reorder', '拖动以排序')}, '≡'));
    grid.append(module);
    displayed.add(key);
  }
  reorderList(grid, order => {
    let index = 0;
    const next = sectionOrder.map(key => displayed.has(key) ? order[index++] : key);
    view.perform(() => view.patch({ dashboardOptions: { [scope]: { sectionOrder: next } } }));
  });
  return [toolbar(view,title),grid];
}

function conversationPage(view) {
  const {l,ui,data}=view;
  const search=ui.conversationSearch || '', offset=ui.conversationOffset||0;
  const pageSize=60;
  const selected=ui.selectedConversation;
  const selectedProject=ui.selectedProject;
  const result=queryPage(view,{offset,limit:pageSize,...(search?{search}:{})});
  const left=e('aside',{class:'an-history-left'});
  const input=e('input',{type:'search',id:'an-history-search',placeholder:l('Search conversations','搜索对话'),
    value:search,'aria-label':l('Search conversations','搜索对话')});
  input.addEventListener('input',()=>{
    clearTimeout(view.state.searchTask);
    const value=input.value;
    view.state.searchTask=setTimeout(()=>view.update({ui:{conversationSearch:value,conversationOffset:0}}),190);
  });
  left.append(input);
  const list=e('div',{class:'an-history-list'});
  left.append(list);
  const right=e('article',{class:'an-history-right'});
  const heading=toolbar(view,l('Agent conversations','代理对话历史'),
    l('Browse projects and inspect measured tokens for each conversation and child thread.','按项目浏览并查看每个对话和子 Agent 的实测 Token 用量。'));

  if(result.pending)list.append(e('p',{class:'muted an-empty'},l('Loading…','加载中…')));
  else if(result.error)list.append(e('p',{class:'an-empty'},result.error));
  else {
    const values=result.response?.rows||[], total=result.response?.total||0;
    const grouped=new Map();
    values.forEach(row=>{
      const project=row.project || '';
      if(!grouped.has(project))grouped.set(project,[]);
      grouped.get(project).push(row);
    });
    list.append(e('div',{class:'an-history-count muted'},view.value(total)+' '+l('conversations','个对话')));
    for(const [project, rows] of grouped) {
      const closed=(ui.collapsedProjects||[]).includes(project);
      const label=project ? project.split(/[\\/]/).filter(Boolean).at(-1)||project : l('No project','无项目');
      const toggle=button(closed?'›':'⌄',()=>{
        const set=new Set(ui.collapsedProjects||[]);
        if(closed)set.delete(project);else set.add(project);
        view.update({ui:{collapsedProjects:[...set]}});
      },'an-project-toggle',{'aria-expanded':String(!closed),'aria-label':l(closed?'Expand ':'Collapse ',closed?'展开 ':'折叠 ')+label});
      const title=button(label,()=>view.update({ui:{selectedConversation:null,selectedProject:selectedProject===project?null:project,projectOffset:0}}),
        'an-project-select'+(selectedProject===project?' selected':''),{title:project,'aria-pressed':String(selectedProject===project)});
      list.append(e('div',{class:'an-project-header'},toggle,title,e('span',{class:'an-count-pill'},String(rows.length))));
      if(closed)continue;
      rows.forEach(row=>{
        const choose={id:row.conversationID,provider:row.provider,origin:row.origin||null};
        const active=selected?.id===choose.id&&selected?.provider===choose.provider&&selected?.origin===choose.origin;
        const models=sessionModelName(view,row);
        list.append(button([providerMark(row.provider,{monochrome:view.settings.logoStyle==='monochrome'}),
          e('span',{},e('strong',{title:row.name},row.name||row.conversationID),
            e('small',{class:'muted'},[view.providerName(row.provider),models,view.formatDate(row.latest,true)].filter(Boolean).join(' · ')))],
          ()=>view.update({ui:{selectedConversation:active?null:choose,selectedProject:null}}),'an-history-row'+(active?' selected':''),{'aria-pressed':String(active)}));
      });
    }
    if (!values.length) list.append(empty(view,l('No measured conversations match.','没有符合条件的对话用量。')));
    if(total>pageSize)left.append(e('footer',{class:'an-pagination'},
      button(l('Previous','上一页'),()=>view.update({ui:{conversationOffset:Math.max(0,offset-pageSize)}}),'button',{disabled:offset===0}),
      e('small',{class:'muted'},String(1+Math.floor(offset/pageSize))+' / '+String(Math.ceil(total/pageSize))),
      button(l('Next','下一页'),()=>view.update({ui:{conversationOffset:offset+pageSize}}),'button',{disabled:offset+pageSize>=total})));
  }
  if (selected) {
    const detailView={...view,filters:{...view.filters,provider:selected.provider,origin:selected.origin?'remote:'+selected.origin:'local'}};
    const detail=queryPage(detailView,{session:selected.id,offset:0,limit:1});
    const row=detail.response?.rows?.[0];
    if(detail.pending)right.append(empty(view,l('Loading conversation…','正在加载对话…')));
    else if(detail.error)right.append(empty(view,detail.error));
    else if(row){
      right.append(e('header',{class:'an-conversation-title'},providerMark(row.provider,{monochrome:view.settings.logoStyle==='monochrome'}),
        e('div',{},e('h2',{},row.name||row.conversationID),e('p',{class:'muted'},[view.providerName(row.provider),row.origin,view.formatDate(row.latest,true)].filter(Boolean).join(' · ')))),
        e('p',{class:'an-session-id muted'},row.conversationID),panel(l('Token usage','Token 用量'),modelDetails(view,row.usage)),
        panel(l('Model breakdown','按模型统计'),modelTable(view,row.models||[],{customizable:false})));
      if((row.members||[]).length>1 || (row.memberDetails||detail.response?.memberDetails||[]).length>1){
        const known=row.memberDetails || detail.response?.memberDetails || [];
        const index=new Map(known.map(thread=>[thread.id||thread.agentID||thread.conversationID,thread]));
        right.append(panel(l('Parent and child threads','主会话和子 Agent'),
          (row.members||known.map(thread=>thread.id||thread.agentID||thread.conversationID)).map(id=>{
            const thread=index.get(id);
            return e('details',{class:'an-thread'},e('summary',{},e('strong',{},thread?.name||thread?.title||(id===row.conversationID?l('Parent conversation','主会话'):l('Child thread','子 Agent')))),e('p',{class:'an-session-id muted'},id),
              thread?.usage ? modelDetails(view,thread.usage) : null,
              thread?.models?.length ? modelTable(view,thread.models,{customizable:false}) : null);
          })));
      }
    } else right.append(empty(view,l('This conversation has no measured usage in the selected scope.','当前范围内没有此对话的用量。')));
  } else if(selectedProject!=null) {
    const project=(data.projects||[]).find(item=>item.project===selectedProject);
    const projectOffset=ui.projectOffset||0;
    const details=queryPage(view,{project:selectedProject,offset:projectOffset,limit:pageSize});
    right.append(e('h2',{},selectedProject || l('No project','无项目')),
      project && panel(l('Project token usage','项目 Token 用量'),modelDetails(view,project.usage)));
    if(details.pending)right.append(empty(view,l('Loading project conversations…','正在加载项目对话…')));
    else if(details.error)right.append(empty(view,details.error));
    else {
      const rows=details.response?.rows||[];
      const total=details.response?.total||0;
      right.append(panel(l('Project conversations','项目对话'),
        rows.length ? rows.map(row=>button([e('span',{},row.name||row.conversationID),e('strong',{},view.value(row.usage?.total,true))],
          ()=>view.update({ui:{selectedProject:null,selectedConversation:{id:row.conversationID,provider:row.provider,origin:row.origin||null}}}),'an-breakdown')) : empty(view),
        total>pageSize && e('footer',{class:'an-pagination'},
          button(l('Previous','上一页'),()=>view.update({ui:{projectOffset:Math.max(0,projectOffset-pageSize)}}),'button',{disabled:projectOffset===0}),
          e('small',{class:'muted'},String(1+Math.floor(projectOffset/pageSize))+' / '+String(Math.ceil(total/pageSize))),
          button(l('Next','下一页'),()=>view.update({ui:{projectOffset:projectOffset+pageSize}}),'button',{disabled:projectOffset+pageSize>=total}))));
    }
  } else right.append(e('div',{class:'an-selection-placeholder muted'},l('Select a conversation or project to view token usage.','选择对话或项目即可查看 Token 用量。')));
  return [heading,e('section',{class:'panel an-history'},left,right)];
}

export function renderAnalytics(root, ctx) {
  let state=mounted.get(root);
  if(!state){state={disposers:[],conversations:new Map(),settingsPatch:{}};mounted.set(root,state);}
  const run=()=>{
    const old=document.activeElement;
    const restore=old?.id && root.contains(old)?{id:old.id,start:old.selectionStart,end:old.selectionEnd}:null;
    state.disposers.splice(0).forEach(dispose=>dispose());
    const view=createContext(ctx,state);
    const page=ctx.page;
    let content;
    switch (page) {
      case 'models': content = modelPage(view); break;
      case 'conversations':
      case 'history':
      case 'conversation': content = conversationPage(view); break;
      case 'outputSpeed': content = outputSpeedPage(view); break;
      default: content = overview(view);
    }
    root.replaceChildren(e('div',{class:'an-page'},state.inlineError && e('p',{class:'an-inline-error',role:'alert'},state.inlineError),content));
    if(restore){
      const focused=document.getElementById(restore.id);
      if(focused){
        focused.focus({preventScroll:true});
        if(typeof restore.start==='number')focused.setSelectionRange(restore.start,restore.end);
      }
    }
  };
  state.draw=run;
  const saved=ctx.data?.settings;
  if (saved) {
    for (const key of Object.keys(state.settingsPatch)) {
      if (JSON.stringify(saved[key] ?? null) === JSON.stringify(state.settingsPatch[key] ?? null)) delete state.settingsPatch[key];
    }
  }
  run();
  return ()=>{
    state.draw=null;
    clearTimeout(state.searchTask);
    state.disposers.splice(0).forEach(dispose=>dispose());
  };
}
