import { renderAnalytics } from './analytics.js'
import { renderManagement } from './management.js'
import { renderSkillsManager } from './mini-apps.js'
import { renderTray } from './tray.js'
import { button, element as e, empty, picker, timeLabel } from './dom.js'

const desktop = window.desktop
const main = document.querySelector('#content')
const sidebar = document.querySelector('#sidebar')
const modal = document.querySelector('#modal')
const toast = document.querySelector('#toast')
const tray = new URLSearchParams(location.search).get('surface') === 'tray'
const analytics = new Set(['overview', 'conversations', 'models', 'outputSpeed'])
const management = new Set(['sources', 'accounts', 'settings', 'remote', 'pricing'])
const validPages = new Set([...analytics, ...management, 'miniApps'])
const storageKey = 'all-token-usage-desktop-ui' + (tray ? '-tray' : '')
const status = document.documentElement.dataset
const state = {
  page: 'overview', filters: { origin: 'all', period: 'all' }, ui: {}, system: { version: '1.8.0' },
  settings: {}, data: null, trayData: null, syncing: false, dark: false,
  workspaces: [], activeWorkspace: null
}

let localFiltersRestored = false
function saved() {
  try {
    const value = JSON.parse(localStorage.getItem(storageKey)) || {}
    if (validPages.has(value.page)) state.page = value.page
    if (value.ui && typeof value.ui === 'object') state.ui = value.ui
    if (Array.isArray(value.workspaces)) {
      state.workspaces = value.workspaces.filter(item => item?.id && typeof item.name === 'string' && item.filters)
      if (state.workspaces.some(item => item.id === value.activeWorkspace)) state.activeWorkspace = value.activeWorkspace
    }
    if (value.filters && typeof value.filters === 'object' &&
        ['all', 'today', 'last24h', 'week', 'month', 'custom'].includes(value.filters.period) &&
        (value.filters.period !== 'custom' ||
          (Number.isFinite(Date.parse(value.filters.from)) && Number.isFinite(Date.parse(value.filters.until))))) {
      state.filters = { ...state.filters, ...value.filters }
      localFiltersRestored = true
    }
  } catch { /* An incomplete local preference can be reset. */ }
}
saved()

const sourceIcons = {
  overview: 'M4 18V6m0 12h16M8 15v-4m4 4V8m4 7v-6',
  conversations: 'M20 4H4v12h5l4 4v-4h7zM8 8h8m-8 4h5',
  models: 'M7 7h10v10H7zM9 2v5m6-5v5m-6 10v5m6-5v5M2 9h5m-5 6h5m10-6h5m-5 6h5',
  sources: 'M4 5h16v5H4zM4 14h16v5H4zM7 7.5h1m-1 9h1',
  outputSpeed: 'M3 16a9 9 0 0 1 18 0M12 16l4-6M6 16h1m10 0h1M12 7v1',
  accounts: 'M12 13a4 4 0 1 0 0-8 4 4 0 0 0 0 8zM4 21c0-3 4-5 8-5s8 2 8 5',
  remote: 'M3 5h18v11H3zM8 20h8m-4-4v4M7 9l2 2-2 2m4 0h5',
  pricing: 'M18 7H9a3 3 0 0 0 0 6h6a3 3 0 0 1 0 6H6m6-16v18',
  miniApps: 'M4 7h5V5a2 2 0 0 1 4 0v2h5v5h2a2 2 0 0 1 0 4h-2v5h-5v-2a2 2 0 0 0-4 0v2H4v-5h2a2 2 0 0 0 0-4H4z',
  settings: 'M5 4v15m7-15v15m7-15v15M2 9h6m1 6h6m1-7h6'
}
function icon(name) {
  const ns = 'http://www.w3.org/2000/svg'
  const svg = document.createElementNS(ns, 'svg')
  const path = document.createElementNS(ns, 'path')
  for (const [key, value] of Object.entries({ width: 17, height: 17, viewBox: '0 0 24 24', 'aria-hidden': 'true' })) svg.setAttribute(key, value)
  for (const [key, value] of Object.entries({ d: sourceIcons[name], fill: 'none', stroke: 'currentColor', 'stroke-width': 1.65, 'stroke-linecap': 'round', 'stroke-linejoin': 'round' })) {
    path.setAttribute(key, value)
  }
  svg.append(path)
  return svg
}

function language() {
  const selected = state.settings.language || 'english'
  return selected === 'simplifiedChinese' || selected === 'system' && /^zh(?:-Hans|-CN|-SG)?(?:-|$)/i.test(navigator.language) && !/-Hant|-TW|-HK|-MO/i.test(navigator.language) ? 'zh-CN' : 'en-US'
}
const t = (english, chinese) => language() === 'zh-CN' ? chinese : english

function prefsEffect() {
  const theme = tray ? state.settings.menuTheme || 'system' : state.settings.theme || 'system'
  const material = state.settings.surfaceAppearance?.[tray ? 'menu' : 'app'] || (state.settings.theme === 'glass' ? 'glass' : 'standard')
  status.surface = tray ? 'tray' : 'app'
  status.theme = theme === 'dark' || !['dark', 'light'].includes(theme) && state.dark ? 'dark' : 'light'
  status.material = material
  status.logoStyle = state.settings.logoStyle || 'official'
  document.documentElement.lang = language()
}

function save() {
  localStorage.setItem(storageKey, JSON.stringify({ page: state.page, filters: state.filters, ui: state.ui,
    workspaces: state.workspaces, activeWorkspace: state.activeWorkspace }))
}

let toastTimer
function notify(message) {
  toast.textContent = message
  toast.hidden = false
  clearTimeout(toastTimer)
  toastTimer = setTimeout(() => { toast.hidden = true }, 4400)
}
function error(issue) { notify(issue?.message?.replace(/^Error invoking remote method '[^']+': Error: /, '') || t('Operation failed.', '操作失败。')) }

function showForm(title, fields, read, confirmLabel = t('Save', '保存')) {
  return new Promise(resolve => {
    const form = e('form', { method: 'dialog', class: 'stack' },
      e('h2', {}, title), fields,
      e('div', { class: 'form-actions' },
        button(t('Cancel', '取消'), () => modal.close('cancel')),
        e('button', { type: 'submit', class: 'button primary', value: 'confirm' }, confirmLabel)))
    modal.replaceChildren(form)
    modal.addEventListener('close', () => {
      const result = modal.returnValue === 'confirm' ? read() : null
      modal.replaceChildren()
      resolve(result)
    }, { once: true })
    modal.returnValue = ''
    modal.showModal()
  })
}
const confirm = (title, subtitle, label) => showForm(title, [e('p', { class: 'muted' }, subtitle)], () => true, label)

let disposeAnalytics
let fetchRevision = 0
let reloadTimer
const hostReadAt = new Map()
let rollingTimer
let hostReadTimer
let dialogWaiting = false
function needsHostViews() { return tray || ['sources', 'accounts', 'settings'].includes(state.page) }
function snapshotContent() {
  if (tray || !analytics.has(state.page)) return 'management'
  return state.page === 'outputSpeed' ? 'speed' : 'analytics'
}
function scheduleReload(delay = 220) {
  clearTimeout(reloadTimer)
  reloadTimer = setTimeout(() => {
    if (document.hidden) return
    if (!modal.open) reload().catch(error)
    else if (!dialogWaiting) {
      dialogWaiting = true
      modal.addEventListener('close', () => { dialogWaiting = false; scheduleReload(0) }, { once: true })
    }
  }, delay)
}

function choosePage(page, filters) {
  if (!validPages.has(page)) return
  const previousContent = snapshotContent()
  const hadHostViews = needsHostViews()
  state.page = page
  if (filters && typeof filters === 'object') state.filters = { ...state.filters, ...filters }
  save()
  main.scrollTop = 0
  render()
  if (filters || snapshotContent() !== previousContent || needsHostViews() && !hadHostViews) scheduleReload(0)
  else readVisibleHosts()
}

function update(changes, draw) {
  if (changes.ui) state.ui = { ...state.ui, ...changes.ui }
  if (changes.filters) {
    state.filters = { ...state.filters, ...changes.filters }
    const { period, origin, from, until } = state.filters
    const shared = { window: period, origin }
    if (period === 'custom' && from && until) Object.assign(shared, { from, until })
    scheduleReload(30)
    if (period !== 'custom' || from && until) patch({ dashboardFilters: shared }).catch(error)
  }
  save()
  if (draw) render()
}

async function patch(fields) {
  const updated = await desktop.request('settings', { patch: fields })
  state.settings = updated.settings || updated
  prefsEffect()
  return state.settings
}

async function perform(work, sync = true) {
  try {
    const value = await work()
    if (sync) await reload()
    return value
  } catch (issue) { error(issue) }
}

async function transfer(action, provider) {
  const path = await desktop.pick(action)
  if (!path) return null
  const result = await desktop.request('transfer', { ...(action === 'export' ? state.filters : {}),
    action, path, provider: provider || (action === 'export' ? state.filters.provider : undefined) })
  notify(t('Events', '事件') + ' · ' + result.count)
  return result
}

function useWorkspace(workspace) {
  state.activeWorkspace = workspace.id
  state.filters = { ...workspace.filters }
  if (!analytics.has(state.page)) state.page = 'overview'
  main.scrollTop = 0
  update({ filters: state.filters, ui: { selectedProject: null, selectedConversation: null,
    conversationSearch: '', conversationOffset: 0 } }, false)
}

async function editWorkspace(existing) {
  const filters = { ...state.filters }
  const projects = (state.data?.workspaceProjects || []).slice()
  if (filters.project != null) {
    const origin = (filters.projectOrigin || '').replace(/^remote:/, '')
    const host = origin === 'local' ? '' : origin
    if (!projects.some(item => item.path === filters.project && item.origin === host)) {
      projects.push({ path: filters.project, origin: host })
    }
  }
  const activeProject = filters.project == null
    ? projects.findIndex(item => item.path === state.ui.selectedProject)
    : projects.findIndex(item => item.path === filters.project &&
      (item.origin ? 'remote:' + item.origin : 'local') === filters.projectOrigin)
  const nameLabel = t('Workspace name', '工作区名称')
  const projectLabel = t('Project', '项目')
  const name = e('input', { value: existing?.name || '', required: true, maxlength: 80, 'aria-label': nameLabel })
  const project = picker(projectLabel, String(activeProject), [[ '-1', t('All projects', '所有项目') ],
    ...projects.map((row, index) => [String(index), row.path + ' · ' + (row.origin || t('This computer', '本机'))])])
  name.addEventListener('input', () => name.setCustomValidity(name.value.trim() ? '' : t('Enter a workspace name.', '请输入工作区名称。')))
  const values = await showForm(t('Save workspace', '保存工作区'),
    [e('label', { class: 'stack' }, nameLabel, name), e('label', { class: 'stack' }, projectLabel, project)], () => {
      const selected = projects[Number(project.value)]
      return { id: existing?.id || crypto.randomUUID(), name: name.value.trim(),
        filters: { ...filters, project: selected?.path ?? null,
          projectOrigin: selected ? selected.origin ? 'remote:' + selected.origin : 'local' : null } }
    })
  if (!values?.name) return
  state.workspaces = [...state.workspaces.filter(item => item.id !== values.id), values]
  useWorkspace(values)
}

function workspaceControl() {
  const active = state.workspaces.find(item => item.id === state.activeWorkspace)
  return e('details', { class: 'workspace-control' },
    e('summary', {}, active?.name || t('Workspaces', '工作区')),
    e('div', { class: 'workspace-actions' },
      ...state.workspaces.map(item => button(item.name, () => useWorkspace(item), 'nav-button',
        { 'aria-current': item.id === state.activeWorkspace ? 'true' : undefined })),
      button(t('Save current view…', '保存当前视图…'), () => editWorkspace().catch(error), 'nav-button',
        { disabled: !analytics.has(state.page) }),
      active && button(t('Update workspace…', '更新工作区…'), () => editWorkspace(active).catch(error), 'nav-button',
        { disabled: !analytics.has(state.page) }),
      active && button(t('Delete workspace…', '删除工作区…'), async () => {
        if (!await confirm(t('Delete this workspace?', '删除此工作区？'), active.name, t('Delete', '删除'))) return
        state.workspaces = state.workspaces.filter(item => item.id !== active.id)
        state.activeWorkspace = null
        save()
        render()
      }, 'nav-button'),
      state.filters.project != null && button(t('Clear project filter', '清除项目筛选'), () =>
        update({ filters: { project: null, projectOrigin: null }, ui: { selectedProject: null, selectedConversation: null } }, true),
      'nav-button')))
}

function renderSidebar() {
  if (tray) return
  const groups = [
    [t('Usage', '用量'), [['overview', t('Overview', '概览')], ['conversations', t('Conversations', '对话')],
      ['models', t('Models', '模型')], ['outputSpeed', t('Output token speed', '输出 Token 速度')]]],
    [t('Manage', '管理'), [['sources', t('Data sources', '数据源')], ['accounts', t('Accounts', '账户')], ['remote', t('Remote hosts', '远程主机')],
      ['pricing', t('Pricing', '价格')], ['settings', t('Settings', '设置')]]],
    [t('Mini Apps', '小应用'), [['miniApps', t('Skills Manager', 'Skill 管理')]]]
  ]
  sidebar.replaceChildren(
    e('div', { class: 'brand' }, e('img', { src: state.settings.appIcon === 'dark' ? './assets/icon.png' : './assets/icon-light.png', alt: '' }),
      e('div', {}, e('strong', {}, 'All Token Usage'), e('small', {}, t('CLI activity', 'CLI 活动')))),
    workspaceControl(),
    ...groups.map(([label, entries]) => e('nav', { class: 'nav', 'aria-label': label },
      e('div', { class: 'nav-group' }, label), entries.map(([name, title]) => e('button', {
        type: 'button', class: 'nav-button', 'data-navigation': name, 'aria-current': state.page === name ? 'page' : undefined,
        onclick: () => choosePage(name)
      }, icon(name), title)))),
    e('div', { class: 'sidebar-foot' },
      e('span', { class: 'dot' + (state.data?.scannedAt ? ' live' : ''), 'aria-hidden': 'true' }),
      state.data?.scannedAt ? t('Last scan', '上次扫描') + ' · ' + timeLabel(state.data.scannedAt, language())
        : t('Waiting for first scan', '等待首次扫描')))
}

function render() {
  renderSidebar()
  prefsEffect()
  main.dataset.page = tray ? 'tray' : state.page
  if (!state.data) {
    main.replaceChildren(empty(t('Reading saved usage…', '正在读取已保存的用量…')))
    return
  }
  disposeAnalytics?.()
  disposeAnalytics = undefined
  const settings = state.settings
  const context = {
    page: state.page, filters: state.filters, ui: state.ui, data: { ...state.data, settings },
    trayData: state.trayData, settings, system: state.system, language: language(), t, syncing: state.syncing,
    request: desktop.request, update, choosePage, reload,
    refresh: options => perform(() => desktop.request('refresh', { ...options, kind: options?.kind === 'both' ? 'all' : options?.kind || 'all' })),
    patch, perform, transfer, pick: desktop.pick, open: desktop.open, command: desktop.command, notify, error,
    form: showForm, confirm
  }
  if (tray) renderTray(main, context)
  else if (analytics.has(state.page)) disposeAnalytics = renderAnalytics(main, {
    ...context, update: (changes, draw = !changes.filters) => update(changes, draw)
  })
  else if (state.page === 'miniApps') renderSkillsManager(main, context)
  else renderManagement(main, state.page, context)
  status.ready = 'true'
}

async function reload() {
  const revision = ++fetchRevision
  const hostViews = needsHostViews()
  const query = { ...(tray ? { period: 'all', origin: 'all' } : state.filters), hostViews, content: snapshotContent(),
    adaptiveActivity: !tray && state.ui.adaptiveActivity !== false }
  const data = await desktop.request('snapshot', query)
  if (fetchRevision !== revision) return
  let trayData = null
  if (tray && (data.settings.menuBarOptions?.showPlanQuota === false || data.settings.menuBarOptions?.menuTab === 'tokens')) {
    const menu = data.settings.menuBarOptions || {}
    try {
      trayData = await desktop.request('tray', { origin: menu.tokenHost || 'all', trend: menu.tokenTrend || 'week' })
    } catch (issue) {
      if (fetchRevision === revision) error(issue)
    }
    if (fetchRevision !== revision) return
  }
  state.data = data
  state.settings = data.settings
  state.trayData = trayData
  render()
  readVisibleHosts()
  clearTimeout(rollingTimer)
  if (!document.hidden && (trayData || (state.filters.period === 'last24h' && analytics.has(state.page)))) {
    rollingTimer = setTimeout(() => scheduleReload(0), 60_000)
  }
}

function readVisibleHosts() {
  clearTimeout(hostReadTimer)
  if (document.hidden) return
  const menu = state.settings.menuBarOptions || {}
  if (tray && (menu.showPlanQuota === false || menu.menuTab === 'tokens')) return
  if (!tray && !['sources', 'accounts', 'settings'].includes(state.page)) return
  const origin = state.settings.hostViewOrigins?.[tray ? 'menuPlans' : 'settings']
  if (!origin || origin === 'local' || !state.data?.hosts?.some(host =>
      origin === 'all' || origin === 'remote:' + host.destination)) return
  const now = Date.now()
  const dueIn = (hostReadAt.get(origin) || 0) + 60_000 - now
  hostReadTimer = setTimeout(readVisibleHosts, dueIn > 0 ? dueIn : 60_000)
  if (dueIn > 0) return
  hostReadAt.set(origin, now)
  desktop.request('hostSettings', { origin, refresh: true }).catch(error)
}

function restoreSharedFilters() {
  const saved = state.settings.dashboardFilters
  if (!saved || tray || localFiltersRestored) return
  state.filters.period = saved.window || state.filters.period
  state.filters.origin = saved.origin || state.filters.origin
  const range = saved.customRange
  const reference = Date.UTC(2001, 0, 1)
  if (range && Number.isFinite(range.start) && Number.isFinite(range.duration)) {
    state.filters.from = new Date(reference + range.start * 1000).toISOString()
    state.filters.until = new Date(reference + (range.start + range.duration) * 1000).toISOString()
  }
}

async function start() {
  if (!desktop) { main.replaceChildren(empty('Open All Token Usage from the desktop application.')); return }
  ;[state.system, state.settings] = await Promise.all([desktop.command('context'), desktop.request('settings')])
  state.dark = state.system.dark
  restoreSharedFilters()
  desktop.onChange(event => {
    if (event.kind === 'theme') { state.dark = event.value; prefsEffect() }
    else if (event.kind === 'data') scheduleReload()
    else if (event.kind === 'sync') { state.syncing = event.value }
    else if (event.kind === 'update' && event.value && !tray) notify(t('Update available', '有可用更新') + ' · v' + event.value.version)
  })
  desktop.onNavigate(page => choosePage(page))
  document.addEventListener('visibilitychange', () => {
    if (document.hidden) {
      clearTimeout(rollingTimer)
      clearTimeout(reloadTimer)
      clearTimeout(hostReadTimer)
    } else if (state.data) scheduleReload(0)
  })
  document.addEventListener('keydown', event => {
    if (event.key === 'Escape' && tray && !modal.open) desktop.command('hide').catch(error)
    if (event.key === ',' && (event.ctrlKey || event.metaKey)) choosePage('settings')
  })
  render()
  await reload()
}

start().catch(issue => {
  main.replaceChildren(empty(t('Could not open the collector.', '无法启动采集器。')),
    button(t('Retry', '重试'), () => start().catch(error)))
  error(issue)
})
