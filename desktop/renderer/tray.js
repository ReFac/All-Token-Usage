import { providerMark } from './analytics.js'
import { button, checkbox, compactTokens, element as e, empty, number, panel, picker, quotaWindows, reorderList } from './dom.js'
import { hostAccountPicker, hostLabel, hostOrigin, hostPicker, refreshHostView, selectedHostViews } from './host-ui.js'

function widthFor(window) {
  return Math.min(100, Math.max(0, window?.usedPercent || 0))
}

function span(row, ctx) {
  const window = row.primaryWindow
  const percent = widthFor(window)
  const bar = e('div', { class: 'progress-value' })
  bar.style.width = percent + '%'
  return e('div', { class: 'quota-value' },
    e('span', { class: 'muted' }, window?.name || ''),
    e('div', { class: 'progress-track', style: 'width: 48px' }, bar),
    e('span', { class: 'mono' }, number(percent, ctx.language) + '%'))
}

function renderPlans(ctx) {
  const t = ctx.t
  const menu = ctx.settings.menuBarOptions || {}
  const enabled = id => (menu.visibleProviders == null || menu.visibleProviders.includes(id)) &&
    ctx.settings.polling?.[id]?.quotaSeconds !== null &&
    ctx.settings.hostCLISwitches?.['local/' + id]?.quotaVisible !== false &&
    ctx.settings.sourceOptions?.[id]?.mode !== 'removed'
  const codex = enabled('codex') ? (ctx.data.codexAccounts || []).filter(row => row.status?.windows?.length) : []
  const providers = new Map((ctx.data.providers || []).map(item => [item.id, item.name]))
  const name = id => providers.get(id) || id
  const quotas = ctx.data.quotas || []
  const origin = hostOrigin(ctx, 'menuPlans')
  const scoped = ctx.data.menuAccounts
  const known = scoped?.filter(row => row.status?.windows?.length && row.quotaEnabled &&
    (menu.visibleProviders == null || menu.visibleProviders.includes(row.provider))) || []
  const grouped = new Map()
  for (const row of known) {
    if (!grouped.has(row.provider)) grouped.set(row.provider, [])
    grouped.get(row.provider).push(row)
  }
  let rows = scoped ? Array.from(grouped.values(), accounts => {
    const account = accounts.find(item => item.isSelected) || accounts[0]
    return { ...account.status, origin: account.origin }
  }) : quotas.filter(row => row.windows?.length && enabled(row.provider))
  if (!scoped && codex.length) {
    const account = codex.find(item => item.isSelected) || codex[0]
    const status = { ...account.status, provider: 'codex' }
    if (rows.some(row => row.provider === 'codex')) rows = rows.map(row => row.provider === 'codex' ? status : row)
    else rows.push(status)
  }
  if (menu.order === 'name') rows.sort((a, b) => name(a.provider).localeCompare(name(b.provider), ctx.language))
  if (menu.order === 'mostUsed') rows = [...rows].sort((a, b) => widthFor(b.primaryWindow) - widthFor(a.primaryWindow))
  if (menu.order === 'nearestReset') rows = [...rows].sort((a, b) =>
    (a.nextReset ? Date.parse(a.nextReset) : Infinity) - (b.nextReset ? Date.parse(b.nextReset) : Infinity))
  const order = menu.customOrder || []
  if ((menu.order || 'configured') === 'configured' && order.length) {
    const priority = id => order.includes(id) ? order.indexOf(id) : order.length
    rows = [...rows].sort((a, b) => priority(a.provider) - priority(b.provider))
  }
  const detail = rows.find(row => row.provider === ctx.ui.trayDetail)
  const entries = e('div', { class: 'tray-cards stack' }, rows.map(row => {
    const title = name(row.provider)
    const open = detail?.provider === row.provider
    return e('div', { 'data-sort-id': row.provider, class: 'control-row', style: 'flex-wrap:nowrap' },
      e('button', { class: 'tray-row', 'aria-expanded': open ? 'true' : 'false', onclick: () => {
        ctx.update({ ui: { trayDetail: open ? null : row.provider } }, true)
        ctx.command('trayWidth', open ? 'compact' : 'details').catch(ctx.error)
      } },
      e('div', { class: 'quota-value' },
        e('div', { class: 'provider-head' }, providerMark(row.provider, { monochrome: ctx.settings.logoStyle === 'monochrome' }), e('strong', {}, title),
          row.planName && e('span', { class: 'muted' }, row.planName)),
        e('span', { class: 'muted' }, open ? '‹' : '›')),
      origin !== 'local' && row.origin && e('small', { class: 'muted' }, hostLabel(row.origin, t)),
      menu.density === 'detailed' ? quotaWindows(row, t, ctx.language) : span(row, ctx)),
      (menu.order || 'configured') === 'configured' && e('button', {
        class: 'button quiet icon-only', draggable: true, 'data-drag': 'true', 'aria-label': t('Drag to reorder', '拖动以排序')
      }, '≡'))
  }))
  if (!rows.length) {
    entries.append(empty(t('No tracked plan quotas yet.', '暂无已追踪的套餐配额。')))
    for (const view of selectedHostViews(ctx, 'menuPlans')) {
      if (view.origin !== 'local' && !view.reading) entries.append(e('small', { class: 'muted' },
        hostLabel(view.origin, t) + ' · ' + t('Host readings unavailable', '主机数据不可用')))
    }
  }
  if ((menu.order || 'configured') === 'configured') {
    reorderList(entries, ids => ctx.perform(() => ctx.patch({ menuBarOptions: { customOrder: ids } })))
  }
  if (!detail) return entries
  const details = panel(name(detail.provider),
    scoped ? grouped.get(detail.provider).map(account => e('section', { class: 'stack' },
      origin !== 'local' && e('small', { class: 'muted' }, hostLabel(account.origin, t)),
      grouped.get(detail.provider).length > 1 && e('strong', {}, account.label || name(account.provider)),
      quotaWindows(account.status, t, ctx.language), hostAccountPicker(ctx, account))) :
    detail.provider === 'codex' && codex.length > 1 ? codex.map(account => e('section', { class: 'stack' },
      e('strong', {}, account.label), quotaWindows(account.status, t, ctx.language)))
      : quotaWindows(detail, t, ctx.language),
    button(t('Manage accounts', '管理账户'), () => ctx.command('show', 'accounts'), 'quiet'))
  details.classList.add('tray-side')
  return e('div', { class: 'tray-split' }, entries, details)
}

function activityGrid(ctx) {
  const days = ctx.trayData?.activity || []
  if (!days.length) return empty(ctx.t('No calendar data.', '暂无日历数据。'))
  const max = Math.max(1, ...days.map(day => day.total || 0))
  const detail = e('small', { class: 'muted' })
  const grid = e('div', { class: 'tray-activity' })
  const start = new Date(days[0].date + 'T12:00:00').getDay()
  for (let index = 0; index < start; index++) grid.append(e('span', { 'aria-hidden': 'true' }))
  const show = day => {
    detail.textContent = day.date + ' · ' + number(day.total ?? 0, ctx.language) + ' Token'
  }
  let selected = ctx.ui.trayActivityDay
  show(days.find(day => day.date === selected) || days.at(-1))
  for (const day of days) {
    const label = day.date + ' · ' + number(day.total ?? 0, ctx.language) + ' Token'
    const level = day.total > 0 ? Math.ceil(Math.sqrt(day.total / max) * 4) : 0
    grid.append(e('button', { class: 'tray-tile', 'data-level': level, type: 'button', title: label, 'aria-label': label,
      onmouseenter: () => show(day), onfocus: () => show(day),
      onclick: () => { selected = day.date; ctx.update({ ui: { trayActivityDay: selected } }); show(day) } }))
  }
  grid.addEventListener('mouseleave', () => show(days.find(day => day.date === selected) || days.at(-1)))
  return e('div', { class: 'tray-section' }, grid, detail)
}

function smoothTrend(points, ctx) {
  const values = points.map(p => p.total ?? 0)
  if (!values.some(Boolean)) return empty(ctx.t('No token data in this range.', '此范围内暂无 Token 数据。'))
  const width = 340
  const height = 75
  const max = Math.max(1, ...values)
  const positions = values.map((value, index) => [values.length === 1 ? width / 2 : index * width / (values.length - 1),
    height - 6 - value / max * (height - 13)])
  let line = 'M' + positions[0].join(',')
  for (let index = 1; index < positions.length; index++) {
    const [firstX, firstY] = positions[index - 1]
    const [nextX, nextY] = positions[index]
    const center = (firstX + nextX) / 2
    line += ' C' + center + ',' + firstY + ' ' + center + ',' + nextY + ' ' + nextX + ',' + nextY
  }
  const ns = 'http://www.w3.org/2000/svg'
  const svg = document.createElementNS(ns, 'svg')
  svg.setAttribute('viewBox', '0 0 ' + width + ' ' + height)
  svg.setAttribute('role', 'img')
  svg.setAttribute('aria-label', ctx.t('Token trend', 'Token 使用趋势'))
  const region = document.createElementNS(ns, 'path')
  region.setAttribute('d', line + ' L' + positions.at(-1)[0] + ',' + height + ' L' + positions[0][0] + ',' + height + ' Z')
  region.setAttribute('fill', 'var(--accent-wash)')
  const stroke = document.createElementNS(ns, 'path')
  stroke.setAttribute('d', line)
  stroke.setAttribute('fill', 'none')
  stroke.setAttribute('stroke', 'var(--accent)')
  stroke.setAttribute('stroke-width', '2.2')
  svg.append(region, stroke)
  const label = ({ date }) => date?.includes('T') ? new Date(date).toLocaleTimeString(ctx.language, { hour: '2-digit', minute: '2-digit' }) : date
  return e('div', { class: 'tray-section' }, svg, e('div', { class: 'quota-value muted' },
    e('small', {}, label(points[0])), e('small', {}, compactTokens(max)), e('small', {}, label(points.at(-1)))))
}

function tokenPanels(ctx) {
  const t = ctx.t
  const prefs = ctx.settings.menuBarOptions || {}
  const sections = prefs.tokenDisplay || {}
  const trend = prefs.tokenTrend || 'week'
  const rows = ctx.trayData?.trend || []
  const host = prefs.tokenHost || 'all'
  const elements = []
  if (sections.cards !== false) {
    elements.push(e('div', { class: 'tray-summary' },
      [['day', t('Today', '今天'), 1], ['last24h', t('24 hours', '24 小时'), 0], ['week', t('7 days', '7 天'), 7], ['month', t('30 days', '30 天'), 30]].map(([id, title, length]) => {
        const summary = ctx.trayData?.cards?.[id]
        const history = (ctx.trayData?.activity || []).slice(-length)
        const total = summary?.total?.knownEvents && !summary.total.overflowed ? summary.total.sum : null
        const cost = summary?.cost
        return panel(null, e('small', { class: 'muted' }, title), e('strong', { class: 'mono' }, compactTokens(total)),
          e('small', { class: 'muted' }, cost?.pricedEvents
            ? new Intl.NumberFormat(ctx.language, { style: 'currency', currency: 'USD' }).format(cost.estimatedUSD)
            : id === 'last24h' ? '' : history.filter(day => day.total > 0).length + ' ' + t('active days', '个活跃日')))
      })))
  }
  if (sections.heatmap !== false) elements.push(panel(t('Activity calendar', '活动日历'), activityGrid(ctx)))
  if (sections.trend !== false) {
    elements.push(panel(null,
      e('div', { class: 'panel-header' }, e('h2', {}, t('Trend', '趋势')),
        picker(t('Trend period', '趋势周期'), trend, [
          ['day', t('Today', '今天')], ['last24h', t('24 hours','24 小时')], ['week', t('Week', '一周')], ['month', t('Month', '一月')], ['total', t('Total', '全部')]
        ], value => ctx.perform(() => ctx.patch({ menuBarOptions: { tokenTrend: value } })))),
      smoothTrend(rows, ctx)))
  }
  if (sections.models !== false) {
    const items = (ctx.trayData?.models || []).slice(0, 5)
    elements.push(panel(t('Models', '模型'), items.length ? items.map(item => e('div', { class: 'row' },
      e('span', {}, item.model || item.name || t('Unknown model', '未知模型')),
      e('strong', { class: 'mono' }, compactTokens(item.usage?.total?.sum ?? item.tokens)))) : empty(t('No model data.', '暂无模型数据。'))))
  }
  const hosts = [...new Set(['all', 'local', ...(ctx.data.hosts || []).map(row => 'remote:' + row.destination), host])].map(id =>
    [id, { all: t('All hosts', '所有主机'), local: t('This computer', '本机') }[id] || id.replace(/^remote:/, '')])
  return [
    e('div', { class: 'quota-value' }, e('span', { class: 'muted' }, t('Host', '主机')),
      picker(t('Host', '主机'), host, hosts, value => ctx.perform(() => ctx.patch({ menuBarOptions: { tokenHost: value } })))),
    e('label', { class: 'quota-value' }, t('Show live CLI output speed', '显示 CLI 实时输出速度'),
      checkbox(prefs.showLiveSpeed === true, value => ctx.perform(() => ctx.patch({ menuBarOptions: { showLiveSpeed: value } })))),
    elements
  ]
}

export function renderTray(root, ctx) {
  const t = ctx.t
  const prefs = ctx.settings.menuBarOptions || {}
  const tab = prefs.showPlanQuota === false ? 'tokens' : prefs.menuTab || 'plans'
  const planOrigin = hostOrigin(ctx, 'menuPlans')
  const setTab = value => {
    if (value === 'tokens') ctx.command('trayWidth', 'compact').catch(ctx.error)
    ctx.perform(() => ctx.patch({ menuBarOptions: { menuTab: value } }))
  }
  root.replaceChildren(e('div', { class: 'tray-content' },
    e('header', { class: 'tray-header' }, e('h1', {}, tab === 'plans' ? t('Account quotas', '账户配额') : t('Token usage', 'Token 用量')),
      e('div', { class: 'form-actions' },
        button('↻', () => ctx.perform(() => tab === 'plans' && planOrigin !== 'local' ? refreshHostView(ctx, 'menuPlans')
          : ctx.request('refresh', { kind: 'all' })), 'quiet icon-only',
          { 'aria-label': t('Refresh', '刷新'), disabled: ctx.syncing }),
        button('⚙', () => ctx.command('show', 'settings'), 'quiet icon-only', { 'aria-label': t('Settings', '设置') }))),
    prefs.showPlanQuota !== false && e('div', { class: 'segmented' }, [['plans', t('Plans', '套餐')], ['tokens', t('Tokens', '用量')]].map(([id, label]) =>
      button(label, () => setTab(id), '', { 'aria-pressed': tab === id ? 'true' : 'false' }))),
    tab === 'plans' ? [
      e('div', { class: 'control-row' },
        hostPicker(ctx, 'menuPlans'),
        picker(t('Quota sort', '配额排序'), prefs.order || 'configured', [['configured', t('Custom', '自定义')], ['mostUsed', t('Most used', '已用最多')],
          ['nearestReset', t('Next reset', '最早重置')], ['name', t('Name', '名称')]],
        value => ctx.perform(() => ctx.patch({ menuBarOptions: { order: value } }))),
        picker(t('Quota layout', '配额布局'), prefs.density || 'compact', [['compact', t('Compact', '精简')], ['detailed', t('Detailed', '详细')]],
          value => ctx.perform(() => ctx.patch({ menuBarOptions: { density: value } })))),
      renderPlans(ctx)
    ] : tokenPanels(ctx),
    e('footer', { class: 'tray-footer' },
      button(t('Open dashboard', '打开仪表盘'), () => ctx.command('show', 'overview'), 'quiet'),
      button(t('Quit', '退出'), () => ctx.command('quit'), 'quiet'))))
}
