import { app, BrowserWindow, dialog, ipcMain, Menu, nativeImage, nativeTheme, net, protocol, screen, session, shell, Tray } from 'electron'
import { spawn } from 'node:child_process'
import { mkdir, mkdtemp, readFile, rename, rm, symlink, writeFile } from 'node:fs/promises'
import { homedir, tmpdir } from 'node:os'
import { isAbsolute, join } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { CollectorWorker, terminalCommand } from './worker.mjs'
import { installRelease, launchDetached, releaseClient } from './updates.mjs'

const title = 'All Token Usage'
const entryPoint = 'all-token://app/index.html'
const directory = fileURLToPath(new URL('.', import.meta.url))
const workspace = fileURLToPath(new URL('..', import.meta.url))
const packaged = app.isPackaged
const { checkNotice, checkRelease, stageRelease } = releaseClient(packaged)
const smoke = process.argv.includes('--desktop-smoke')
const terminalFlag = process.argv.indexOf('--terminal')
const logoDirectory = packaged ? join(process.resourcesPath, 'ProviderLogos') : join(workspace, 'Sources', 'UsageApp', 'ProviderLogos')
const iconDirectory = packaged ? join(process.resourcesPath, 'icons') : join(directory, 'icons')
function resolveIconPath(settings = preferences) {
  return join(iconDirectory, settings?.appIcon === 'dark' ? 'icon.png' : 'icon-light.png')
}
function currentAppIcon(settings = preferences) {
  return nativeImage.createFromPath(resolveIconPath(settings))
}
const collector = new CollectorWorker(packaged)
const monitor = new CollectorWorker(packaged)
const skillsWorker = new CollectorWorker(packaged)
const pages = new Set(['overview', 'conversations', 'models', 'outputSpeed', 'sources', 'accounts', 'miniApps', 'settings', 'remote', 'pricing'])
const operations = new Set(['snapshot', 'refresh', 'settings', 'sources', 'conversations', 'accounts', 'quota', 'ssh', 'pricing', 'transfer', 'reset', 'cursor', 'tray', 'hostSettings', 'remotePolling', 'liveSpeed', 'skills'])
const selectedFiles = new Map()
const hostPattern = /^(?:[A-Za-z0-9_.-]+@)?(?:[A-Za-z0-9][A-Za-z0-9_.-]*|\[[0-9a-fA-F:]+\])$/
let dashboard
let quickView
let trayIdleTimer
let tray
let trayLanguage
let trayLabel = ''
let traySpeed = ''
let traySpeedConfig
let traySpeedTimer
let backgroundRefreshTimer
let preferences
let refreshWork
let lastRefreshRevision
let release
let updating = false
let smokeRoot
let background = []

app.setName(title)
if (process.platform === 'win32') app.setAppUserModelId('io.github.clis-token-usage.desktop')

protocol.registerSchemesAsPrivileged([{
  scheme: 'all-token', privileges: { standard: true, secure: true, supportFetchAPI: true, codeCache: true }
}])

function trusted(event) {
  const permitted = [dashboard, quickView].some(window => window?.webContents === event.sender)
  const frame = event.senderFrame
  return permitted && frame && frame === event.sender.mainFrame &&
    (frame.url === entryPoint || frame.url === entryPoint + '?surface=tray')
}

function handle(channel, callback) {
  ipcMain.handle(channel, async (event, ...args) => {
    if (!trusted(event)) throw new Error('The request came from an unexpected window.')
    return callback(event, ...args)
  })
}

function emit(kind, value) {
  for (const window of [dashboard, quickView]) {
    if (window && !window.isDestroyed()) window.webContents.send('desktop:change', { kind, value })
  }
}

function makeWindow(options) {
  const window = new BrowserWindow({
    show: false, title, backgroundColor: '#1f1f1f',
    icon: currentAppIcon(),
    autoHideMenuBar: true,
    ...options,
    webPreferences: {
      preload: join(directory, 'preload.cjs'), sandbox: true, contextIsolation: true,
      nodeIntegration: false, webSecurity: true, devTools: !packaged,
      ...(smoke ? { partition: 'desktop-smoke' } : {})
    }
  })
  window.webContents.setWindowOpenHandler(() => ({ action: 'deny' }))
  window.webContents.on('will-navigate', event => event.preventDefault())
  window.webContents.on('will-attach-webview', event => event.preventDefault())
  const id = window.webContents.id
  window.on('closed', () => selectedFiles.delete(id))
  return window
}

function showDashboard(page) {
  if (!dashboard || dashboard.isDestroyed()) createDashboard()
  if (dashboard.isMinimized()) dashboard.restore()
  dashboard.show()
  dashboard.focus()
  if (pages.has(page)) {
    if (dashboard.webContents.isLoadingMainFrame()) {
      dashboard.webContents.once('did-finish-load', () => dashboard?.webContents.send('desktop:navigate', page))
    } else dashboard.webContents.send('desktop:navigate', page)
  }
}

function createDashboard() {
  dashboard = makeWindow({ width: 1120, height: 760, minWidth: 735, minHeight: 540, show: false })
  dashboard.on('closed', () => {
    dashboard = undefined
    if (!quickView && !traySpeedConfig) collector.closeWhenIdle()
  })
  dashboard.on('show', () => {
    dashboard.setSkipTaskbar(preferences?.showDock === false)
  })
  dashboard.once('ready-to-show', () => { if (!smoke) dashboard.show() })
  dashboard.loadURL(entryPoint)
}

function positionQuickView() {
  const width = quickView.getBounds().width
  const height = quickView.getBounds().height
  const bounds = tray.getBounds()
  const anchored = bounds.width > 0 && bounds.height > 0
  const point = anchored ? { x: bounds.x + bounds.width / 2, y: bounds.y } : screen.getCursorScreenPoint()
  const work = screen.getDisplayNearestPoint(point).workArea
  const margin = 9
  const x = Math.max(work.x + margin, Math.min(point.x - width + 18, work.x + work.width - width - margin))
  const below = point.y < work.y + work.height / 2
  const y = Math.max(work.y + margin, Math.min(below ? point.y + bounds.height + 7 : point.y - height - 7,
    work.y + work.height - height - margin))
  quickView.setPosition(Math.round(x), Math.round(y), false)
}

function showQuickView() {
  if (!tray) return
  if (quickView?.isVisible()) {
    quickView.hide()
    return
  }
  if (!quickView || quickView.isDestroyed()) {
    quickView = makeWindow({
      width: 364, height: 520, frame: false, resizable: false,
      skipTaskbar: true, alwaysOnTop: true, show: false
    })
    quickView.on('blur', () => { if (!quickView?.webContents.isDevToolsOpened()) quickView?.hide() })
    quickView.on('hide', () => {
      clearTimeout(trayIdleTimer)
      trayIdleTimer = setTimeout(() => {
        if (!quickView?.isVisible()) quickView?.destroy()
      }, 45_000)
    })
    quickView.on('show', () => clearTimeout(trayIdleTimer))
    quickView.on('closed', () => {
      clearTimeout(trayIdleTimer)
      quickView = undefined
      if (!dashboard && !traySpeedConfig) collector.closeWhenIdle()
    })
    quickView.loadURL(entryPoint + '?surface=tray')
  }
  positionQuickView()
  quickView.show()
  quickView.focus()
}

function ensureTray(iconChanged) {
  if (smoke) return
  if (preferences?.showMenuBar === false) {
    if (tray) tray.destroy()
    tray = undefined
    trayLanguage = undefined
    if (!dashboard) showDashboard()
    if (quickView && !quickView.isDestroyed()) quickView.destroy()
    return
  }
  if (!tray) {
    const icon = currentAppIcon()
    if (icon.isEmpty()) return
    tray = new Tray(icon.resize({ width: 24, height: 24 }))
    tray.setToolTip(title)
    tray.on('click', showQuickView)
  } else if (iconChanged) {
    const icon = currentAppIcon()
    if (!icon.isEmpty()) tray.setImage(icon.resize({ width: 24, height: 24 }))
  }
  const language = preferences?.language || 'english'
  const chinese = language === 'simplifiedChinese' ||
    language === 'system' && /^(zh-Hans(?:-|$)|zh(?:-CN|-SG)?$)/i.test(app.getLocale())
  const locale = chinese ? 'zh' : 'en'
  if (locale === trayLanguage) return
  trayLanguage = locale
  tray.setContextMenu(Menu.buildFromTemplate([
    { label: chinese ? '套餐与用量' : 'Plans and tokens', click: showQuickView },
    { label: chinese ? '打开仪表盘' : 'Open dashboard', click: () => showDashboard() },
    { type: 'separator' },
    { label: chinese ? '退出' : 'Quit', click: () => app.quit() }
  ]))
}

function applyPreferences(settings, snapshot) {
  const iconChanged = resolveIconPath(preferences) !== resolveIconPath(settings)
  preferences = settings
  ensureTray(iconChanged)
  if (dashboard && !dashboard.isDestroyed()) dashboard.setSkipTaskbar(settings.showDock === false)
  if (iconChanged && process.platform !== 'darwin') {
    const icon = currentAppIcon(settings)
    if (!icon.isEmpty()) {
      for (const window of [dashboard, quickView]) {
        if (window && !window.isDestroyed()) window.setIcon(icon)
      }
    }
  }
  if (snapshot) {
    trayLabel = settings.menuBarOptions?.label === 'iconOnly' ? '' : (snapshot.trayLabel || '')
  }
  updateTraySpeed(settings)
  renderTrayTooltip()
}

function renderTrayTooltip() {
  if (preferences?.menuBarOptions?.label === 'quota') {
    const quotas = trayLabel.split(' · ').filter(Boolean)
    if (quotas.length > 1) {
      const top = quotas.filter((_, index) => index % 2 === 0)
      const bottom = quotas.filter((_, index) => index % 2 === 1)
      if (traySpeed) top.push(traySpeed)
      tray?.setToolTip([top.join(' · '), bottom.join(' · ')].join('\n'))
      return
    }
  }
  if (preferences?.menuBarOptions?.textLayout === 'double') {
    const items = [...trayLabel.split(' · ').filter(Boolean), traySpeed].filter(Boolean)
    const midpoint = Math.ceil(items.length / 2)
    const labels = [items.slice(0, midpoint), items.slice(midpoint)].filter(row => row.length).map(row => row.join(' · '))
    tray?.setToolTip(labels.join('\n') || title)
    return
  }
  tray?.setToolTip([title, trayLabel, traySpeed].filter(Boolean).join(' · '))
}

function updateTraySpeed(settings) {
  const options = settings.menuBarOptions
  const enabled = tray && options?.showLiveSpeed === true
  const origin = options?.tokenHost || 'all'
  const interval = (settings.liveSpeedSeconds ?? settings.defaultLiveSpeedSeconds ?? 15) * 1000
  const key = enabled ? JSON.stringify([origin, interval]) : null
  if (key === (traySpeedConfig?.key ?? null)) return
  clearTimeout(traySpeedTimer)
  traySpeed = ''
  traySpeedConfig = enabled ? { key } : undefined
  if (!enabled) {
    if (!dashboard && !quickView) collector.closeWhenIdle()
    return
  }
  const config = traySpeedConfig
  const number = new Intl.NumberFormat('en-US', { useGrouping: false, minimumFractionDigits: 1, maximumFractionDigits: 1 })
  async function sample() {
    if (traySpeedConfig !== config) return
    let display = ''
    let delay = interval
    try {
      const reading = await collector.request('liveSpeed', { origin, tray: true, refreshRemote: origin !== 'local' })
      delay = reading.intervalSeconds * 1000 || interval
      const { sessions, tokensPerSecond } = reading
      if (sessions.length) {
        display = number.format(tokensPerSecond) + '/s'
      }
    } catch {
      // Leave the tooltip free of a stale rate when local usage cannot be read.
    }
    if (traySpeedConfig !== config) return
    traySpeed = display
    renderTrayTooltip()
    traySpeedTimer = setTimeout(sample, delay)
  }
  traySpeedTimer = setTimeout(sample, 0)
}

function refresh(params) {
  if (refreshWork) {
    if (params.force === false) return refreshWork
    return refreshWork.catch(() => {}).then(() => refresh(params))
  }
  emit('sync', true)
  refreshWork = monitor.request('refresh', params, 240_000).then(result => {
    const revision = JSON.stringify(result.revision)
    if (params.force !== false || lastRefreshRevision !== revision) {
      const visible = [dashboard, quickView].filter(window => window?.isVisible() && !window.isMinimized())
      for (const window of visible) window.webContents.send('desktop:change', { kind: 'data' })
      if (!visible.length) {
        collector.request('trayStatus', {}).then(status => applyPreferences(status.settings, status))
          .catch(() => {}).finally(() => { if (!dashboard && !quickView && !traySpeedConfig) collector.closeWhenIdle() })
      }
    }
    lastRefreshRevision = revision
    return result
  }).finally(() => {
    refreshWork = undefined
    emit('sync', false)
  })
  return refreshWork
}

async function selectPath(event, kind) {
  const window = BrowserWindow.fromWebContents(event.sender)
  const selected = selectedFiles.get(event.sender.id) || {}
  selectedFiles.set(event.sender.id, selected)
  if (kind === 'export') {
    const result = await dialog.showSaveDialog(window, {
      defaultPath: 'all-token-usage.json', filters: [{ name: 'Usage JSON', extensions: ['json'] }]
    })
    selected.export = result.canceled ? null : result.filePath
    return selected.export
  }
  const settings = { properties: [kind === 'folder' ? 'openDirectory' : 'openFile'] }
  if (kind === 'import') settings.filters = [{ name: 'Usage data', extensions: ['json', 'csv', 'jsonl'] }]
  if (!['folder', 'source', 'import'].includes(kind)) throw new Error('Unknown file selection.')
  const result = await dialog.showOpenDialog(window, settings)
  const path = result.canceled ? null : result.filePaths[0]
  if (kind === 'import') selected.import = path
  return path
}

function posixLiteral(value) { return "'" + value.replaceAll("'", "'\\''") + "'" }
function psLiteral(value) { return "'" + value.replaceAll("'", "''") + "'" }

async function inTerminal(command, args, env = process.env) {
  if (process.platform === 'win32') {
    try {
      return await launchDetached('wt.exe', ['new-tab', command, ...args], env)
    } catch {
      return launchDetached('powershell.exe', ['-NoProfile', '-NoExit', '-Command',
        '& ' + [command, ...args].map(psLiteral).join(' ')], env)
    }
  }
  if (process.platform === 'linux') {
    try {
      return await launchDetached('gnome-terminal', ['--', command, ...args], env)
    } catch {
      return launchDetached('x-terminal-emulator', ['-e', command, ...args], env)
    }
  }
  throw new Error('Open the installed Terminal command on this system.')
}

async function addUserPath(path) {
  if ((process.env.PATH || '').split(';').some(entry => entry.toLowerCase() === path.toLowerCase())) return
  const script = '$entry=' + psLiteral(path) + '; $path=[Environment]::GetEnvironmentVariable("Path","User"); ' +
    'if (($path -split ";") -notcontains $entry) {[Environment]::SetEnvironmentVariable("Path",($path+";"+$entry).Trim(";"),"User")}'
  await new Promise((resolve, reject) => {
    const child = spawn('powershell.exe', ['-NoProfile', '-NonInteractive', '-Command', script], {
      shell: false, windowsHide: true, stdio: 'ignore'
    })
    child.once('close', code => code === 0 ? resolve() : reject(new Error('Could not update your Terminal PATH.')))
    child.once('error', reject)
  })
}

async function installTerminal() {
  if (!packaged || !['win32', 'linux'].includes(process.platform)) {
    throw new Error('Install the desktop application to enable the bundled Terminal command.')
  }
  const windows = process.platform === 'win32'
  const target = windows ? join(process.env.LOCALAPPDATA || homedir(), 'CLI Token Usage', 'bin') : join(homedir(), '.local', 'bin')
  const path = join(target, windows ? 'token-usage.cmd' : 'token-usage')
  const launcher = 'All Token Usage desktop launcher'
  const previous = await readFile(path, 'utf8').catch(error => {
    if (error.code === 'ENOENT') return null
    throw error
  })
  if (previous !== null && !previous.includes(launcher)) return { path, existing: true }
  const command = terminalCommand(true)
  const text = windows
    ? '@echo off\r\nrem ' + launcher + '\r\n"' + command.entry.replaceAll('%', '%%') + '" %*\r\n'
    : '#!/bin/sh\n# ' + launcher + '\n' + (process.env.APPIMAGE
      ? 'exec ' + posixLiteral(process.env.APPIMAGE) + ' --terminal "$@"\n'
      : 'exec ' + posixLiteral(command.entry) + ' "$@"\n')
  if (previous !== text) {
    await mkdir(target, { recursive: true })
    const staging = await mkdtemp(join(target, '.all-token-launcher-'))
    const prepared = join(staging, 'command')
    try {
      await writeFile(prepared, text, { mode: 0o755 })
      await rename(prepared, path)
    } finally {
      await rm(staging, { recursive: true, force: true })
    }
  }
  if (windows) await addUserPath(target)
  return { path, existing: false }
}

async function updates(action, automatic = false) {
  if (action === 'check') {
    if (!automatic && preferences?.updateManifestURL) {
      return checkNotice(preferences.updateManifestURL, app.getVersion())
    }
    release = await checkRelease(app.getVersion())
    if (!release) return null
    const update = {
      version: release.version, url: release.url, signed: Boolean(release.asset && release.signature),
      missingInstallerFor: release.asset ? null : process.arch
    }
    if (automatic && update.signed) emit('update', update)
    return update
  }
  if (action !== 'install' || !packaged || !release || updating) throw new Error('No signed release is ready.')
  updating = true
  try {
    const path = await stageRelease(release, app.getPath('userData'))
    let installed
    try {
      installed = await installRelease(path)
    } catch (error) {
      if (process.platform !== 'linux' || process.env.APPIMAGE) throw error
      shell.showItemInFolder(path)
      return { manual: true, path }
    }
    if (installed) {
      if (process.platform === 'linux') app.relaunch(process.env.APPIMAGE ? { execPath: process.env.APPIMAGE } : {})
      setTimeout(() => app.quit(), 200)
    }
    return { installed }
  } finally {
    updating = false
  }
}

function installHandlers() {
  handle('desktop:request', async (event, method, params) => {
    if (!operations.has(method) || !params || typeof params !== 'object' || Array.isArray(params)) {
      throw new Error('Unknown collector request.')
    }
    if (method === 'refresh') return refresh(params)
    if (method === 'skills') {
      const longOperation = Boolean(params?.host) || ['syncAll', 'undo', 'bulkInstall', 'bulkUninstall'].includes(params?.action)
      try { return await skillsWorker.request(method, params, longOperation ? 300_000 : 115_000) }
      finally { skillsWorker.closeWhenIdle() }
    }
    if (method === 'remotePolling') {
      const result = await monitor.request(method, params, 120_000)
      emit('data')
      return result
    }
    if (method === 'hostSettings') {
      const result = await monitor.request(method, params, 240_000)
      if (Object.keys(result).length) emit('data')
      return result
    }
    if (method === 'transfer') {
      const bucket = selectedFiles.get(event.sender.id)
      if (!['import', 'export'].includes(params.action) || !bucket?.[params.action] || bucket[params.action] !== params.path) {
        throw new Error('Choose the file through the application dialog.')
      }
      delete bucket[params.action]
    }
    if (method === 'accounts' && params.action === 'login') {
      const result = await collector.request(method, params)
      if (result.requiresTerminal) {
        const command = terminalCommand(packaged, result.arguments)
        await inTerminal(command.entry, command.args, command.env)
      } else emit('data')
      return result
    }
    const timeout = ['ssh', 'reset', 'pricing'].includes(method) ? 180_000 : 45_000
    const result = await collector.request(method, params, timeout)
    if (method === 'snapshot') applyPreferences(result.settings, result)
    if (method === 'settings' && params.patch) {
      applyPreferences(result.settings ?? result)
      const menu = params.patch.menuBarOptions || {}
      if (['statusQuotaProviders', 'label', 'quotaWindowPreference'].some(key => Object.hasOwn(menu, key))) {
        const status = await collector.request('trayStatus', {})
        applyPreferences(status.settings, status)
      }
      if (params.patch.hostViewOrigins || params.patch.quotaAccountHostPreferences ||
          menu.quotaWindowPreference || params.patch.menuCalendarMonths) emit('data')
    }
    return result
  })
  handle('desktop:pick', selectPath)
  handle('desktop:open', (_event, target) => {
    const url = new URL(target)
    if (url.protocol !== 'https:' || url.username || url.password) throw new Error('Only HTTPS links are supported.')
    return shell.openExternal(url.href)
  })
  handle('desktop:command', async (_event, command, value) => {
    switch (command) {
    case 'context': return { platform: process.platform, packaged, version: app.getVersion(), dark: nativeTheme.shouldUseDarkColors }
    case 'show': showDashboard(value); quickView?.hide(); return
    case 'quit': app.quit(); return
    case 'hide': quickView?.hide(); return
    case 'trayWidth':
      if (quickView?.isVisible()) {
        quickView.setSize(value === 'details' ? 665 : 364, quickView.getBounds().height)
        positionQuickView()
      }
      return
    case 'update': return updates(value)
    case 'installTerminal': return installTerminal()
    case 'sshTerminal': {
      if (typeof value !== 'string' || !hostPattern.test(value)) throw new Error('Invalid SSH host.')
      const path = process.env.TOKEN_USAGE_SSH_CONFIG
      if (path && !isAbsolute(path)) throw new Error('Use an absolute OpenSSH configuration path.')
      return inTerminal('ssh', [...(path ? ['-F', path] : []), '--', value])
    }
    default: throw new Error('Unknown desktop command.')
    }
  })
}

async function smokeCheck() {
  let passed = false
  try {
    const started = Date.now()
    while (Date.now() - started < 25_000) {
      const ready = await dashboard.webContents.executeJavaScript('document.documentElement.dataset.ready === "true"')
      if (ready) {
        passed = await dashboard.webContents.executeJavaScript(
          'document.querySelector("[data-page=overview]") !== null && document.querySelector("main")?.textContent.includes("Usage overview")'
        )
        break
      }
      await new Promise(resolve => setTimeout(resolve, 180))
    }
    if (passed) {
      passed = await dashboard.webContents.executeJavaScript("(" + function () {
        const section = id => document.querySelector('[data-sort-id="' + id + '"]')
        const within = (id, selector) => section(id)?.querySelector(selector)
        const modelRows = () => section('modelCosts')?.querySelectorAll('tbody tr:not(.an-table-detail)').length
        const projectRows = () => section('byProject')?.querySelectorAll('button.an-breakdown').length
        const cost = within('modelCosts', 'thead th:last-child button')
        if (!cost || modelRows() !== 3 || projectRows() !== 10) return false
        cost.click()
        if (within('modelCosts', 'thead th:last-child')?.getAttribute('aria-sort') !== 'descending') return false
        within('modelCosts', '.an-show-more')?.click()
        if (modelRows() !== 10) return false
        within('modelCosts', 'button[aria-label="Next page"]')?.click()
        within('modelCosts', 'button[aria-label="Next page"]')?.click()
        if (modelRows() !== 1) return false
        within('byProject', 'button[aria-label="Next page"]')?.click()
        return projectRows() === 10 && section('byProject').textContent.includes('Page 2 of 3')
      }.toString() + ")()")
    }
    if (passed) passed = await smokeOverviewWidths()
    if (passed) passed = await smokeChartPeriods()
    if (passed) {
      for (const page of ['models', 'conversations', 'outputSpeed', 'sources', 'accounts', 'remote', 'pricing', 'miniApps', 'settings']) {
        const exists = await dashboard.webContents.executeJavaScript(
          'document.querySelector("[data-navigation=' + page + ']")?.click(); ' +
          'document.querySelector("main")?.dataset.page === "' + page + '" && document.querySelector("main h1") !== null'
        )
        if (!exists) { passed = false; break }
        if (page === 'outputSpeed' && !await smokeLiveOutput()) { passed = false; break }
        if (page === 'miniApps' && !await smokeSkillsManager()) { passed = false; break }
      }
    }
    if (passed) {
      passed = await dashboard.webContents.executeJavaScript(`(async () => {
        const picker = document.querySelector('select[aria-label="App icon"]')
        const icon = document.querySelector('.brand img')
        await icon.decode()
        return picker.value === 'light' && icon.src.endsWith('/assets/icon-light.png')
      })()`) && resolveIconPath().endsWith('icon-light.png')
    }
    if (passed) {
      for (const variant of ['dark', 'light']) {
        const filename = variant === 'light' ? 'icon-light.png' : 'icon.png'
        await dashboard.webContents.executeJavaScript(`(() => {
          const picker = document.querySelector('select[aria-label="App icon"]')
          picker.value = ${JSON.stringify(variant)}
          picker.dispatchEvent(new Event('change'))
        })()`)
        passed = false
        const until = Date.now() + 8000
        while (Date.now() < until) {
          passed = await dashboard.webContents.executeJavaScript(`(() => {
            const icon = document.querySelector('.brand img')
            return icon?.src.endsWith('/assets/${filename}') && icon.complete && icon.naturalWidth === 512
          })()`)
          if (passed) break
          await new Promise(resolve => setTimeout(resolve, 100))
        }
        if (!passed || currentAppIcon().isEmpty()) { passed = false; break }
      }
    }
    if (passed) {
      passed = await dashboard.webContents.executeJavaScript(`(() => {
        const sections = document.querySelectorAll('main .segmented button')
        const tray = [...sections].find(button => button.textContent === 'Tray')
        tray?.click()
        const labels = document.querySelector('select[aria-label="Tray tooltip"]')
        return [...(labels?.options || [])].map(option => option.value).join(',') === 'iconOnly,spendTotal,quota'
      })()`)
    }
    if (passed) {
      await dashboard.webContents.executeJavaScript(
        'window.desktop.request("settings", { patch: { menuBarOptions: { menuTab: "tokens" } } })'
      )
      quickView = makeWindow({ width: 364, height: 520, frame: false, show: false })
      await quickView.loadURL(entryPoint + '?surface=tray')
      const until = Date.now() + 12_000
      passed = false
      while (Date.now() < until) {
        passed = await quickView.webContents.executeJavaScript(`(() => {
          const picker = document.querySelector('select[aria-label="Trend period"]')
          const choices = [...(picker?.options || [])].map(option => option.value).join(',')
          return document.documentElement.dataset.ready === 'true' && choices === 'last24h,week,month' &&
            document.querySelector('main')?.textContent.includes('Activity calendar') &&
            document.querySelector('.tray-summary')?.textContent.includes('Today')
        })()`)
        if (passed) break
        await new Promise(resolve => setTimeout(resolve, 180))
      }
      quickView.destroy()
      quickView = undefined
    }
    if (process.env.ALL_TOKEN_USAGE_SMOKE_REPORT) {
      await writeFile(process.env.ALL_TOKEN_USAGE_SMOKE_REPORT, JSON.stringify({
        success: passed, platform: process.platform, architecture: process.arch
      }))
    }
  } finally {
    collector.close()
    monitor.close()
    if (smokeRoot) {
      dashboard?.destroy()
      await rm(smokeRoot, { recursive: true, force: true }).catch(() => {})
    }
    app.exit(passed ? 0 : 1)
  }
}

async function smokeChartPeriods() {
  return dashboard.webContents.executeJavaScript('(' + async function () {
    const segment = index => document.querySelectorAll('[data-sort-id="dailyUsage"] .an-grouping button')[index]
    const selected = index => segment(index)?.getAttribute('aria-pressed') === 'true'
    const switchTo = async period => {
      const picker = document.querySelector('select[aria-label="Period"]')
      picker.value = period
      picker.dispatchEvent(new Event('change', { bubbles: true }))
      const deadline = Date.now() + 5000
      while (Date.now() < deadline) {
        if (!picker.isConnected && document.querySelector('select[aria-label="Period"]')?.value === period) return true
        await new Promise(resolve => setTimeout(resolve, 25))
      }
      return false
    }
    for (const preferred of [0, 1]) {
      segment(preferred).click()
      for (const period of ['today', 'last24h']) {
        if (!await switchTo(period) || !segment(0)?.disabled || !selected(1)) return false
        segment(0).click()
        if (!selected(1)) return false
        if (!await switchTo('week') || segment(0)?.disabled || !selected(preferred)) return false
      }
    }
    return switchTo('all')
  }.toString() + ')()')
}

async function smokeOverviewWidths() {
  const read = () => dashboard.webContents.executeJavaScript("(" + function () {
    const content = document.querySelector('#content')
    const grid = document.querySelector('.an-overview')
    if (!grid?.classList.contains('an-positioned')) return null
    return {
      width: grid.clientWidth,
      cards: Object.fromEntries([...grid.children].map(card => [card.dataset.sortId, card.offsetWidth])),
      hasOverflow: content.scrollWidth > content.clientWidth + 1 ||
        [...grid.children].some(card => card.scrollWidth > card.clientWidth + 1)
    }
  }.toString() + ")()")
  const waitFor = async predicate => {
    const until = Date.now() + 8000
    while (Date.now() < until) {
      if (await predicate(await read())) return true
      await new Promise(resolve => setTimeout(resolve, 100))
    }
    return false
  }
  const half = view => view && Math.abs(view.cards.modelCosts * 2 + 16 - view.width) <= 2 && !view.hasOverflow
  dashboard.setContentSize(1220, 760)
  await dashboard.webContents.executeJavaScript("(" + function () {
    const width = document.querySelector('[data-sort-id="modelCosts"] .an-module-width')
    width.value = 'half'
    width.dispatchEvent(new Event('change', { bubbles: true }))
  }.toString() + ")()")
  if (!await waitFor(half)) return false
  const settings = await collector.request('settings', {})
  if (settings.dashboardOptions?.overall?.sectionWidths?.modelCosts !== 'half') return false
  dashboard.setContentSize(760, 760)
  if (!await waitFor(view => view && view.width < 690 && !view.hasOverflow &&
      Object.values(view.cards).every(width => width === view.width))) return false
  dashboard.setContentSize(1220, 760)
  return await waitFor(half)
}

async function smokeSkillsManager() {
  const run = check => dashboard.webContents.executeJavaScript('(' + check.toString() + ')()')
  const passed = await run(async function () {
    const waitFor = async condition => {
      const until = Date.now() + 6000
      while (Date.now() < until) {
        if (condition()) return true
        await new Promise(resolve => setTimeout(resolve, 50))
      }
      return false
    }
    const row = (name = 'atu-smoke-skill') => [...document.querySelectorAll('.skill-row')].find(item => item.querySelector('strong')?.textContent === name)
    const target = (name, skill) => row(skill)?.querySelector('[aria-label^="' + name + ' · "]')
    const action = title => [...document.querySelectorAll('.skill-page button')].find(button => button.textContent === title)
    const tool = name => [...document.querySelectorAll('dialog fieldset label')]
      .find(label => label.querySelector('input')?.getAttribute('aria-label') === name ||
        label.textContent.startsWith(name))?.querySelector('input')
    const commit = () => document.querySelector('dialog button[value="confirm"]').click()
    const tab = title => [...document.querySelectorAll('.skill-tab')].find(button => button.textContent === title)
    if (document.querySelector('nav[aria-label="Mini Apps"] [data-navigation="miniApps"]')?.textContent !== 'Skills Manager' ||
        document.querySelector('nav[aria-label="Manage"] [data-navigation="miniApps"]') ||
        document.querySelector('main h1')?.textContent !== 'Skills Manager' ||
        tab('My Skills')?.getAttribute('aria-pressed') !== 'true') return false

    if (!await waitFor(row)) return false
    const { targets } = await window.desktop.request('skills', { action: 'list' })
    const visibleCount = targets.filter(tool => tool.available).length
    if (visibleCount < 5 || row().querySelectorAll('.skill-target').length !== visibleCount ||
        targets.some(tool => !tool.available && target(tool.name)) ||
        row().querySelector('.skill-description')?.textContent !== 'Local example for the desktop Skills Manager.') return false
    if (target('Claude Code')?.dataset.status !== 'local' || target('Claude Code').disabled ||
        !target('Claude Code').querySelector('.skill-check') || target('Claude Code').querySelector('.skill-lock')) return false
    const linked = target('Codex', 'atu-smoke-protected')
    if (!linked?.querySelector('.skill-check') || !linked.querySelector('.skill-lock') ||
        !row('atu-smoke-protected').querySelector('.skill-quick-remove')?.disabled) return false
    const host = document.querySelector('[aria-label="Skill host"]')
    if ([...host.options].map(option => option.value).sort().join(',') !== ',fixture-linux.invalid,fixture-windows.invalid') return false
    target('Claude Code').click()
    if (!await waitFor(() => !tab('History').disabled && target('Claude Code')?.dataset.status !== 'local')) return false
    action('Undo')?.click()
    if (!await waitFor(() => target('Claude Code')?.dataset.status === 'local')) return false
    if (target('Codex')?.dataset.status !== 'off') return false
    target('Codex').click()
    if (!await waitFor(() => document.querySelector('dialog[open]'))) return false
    if (!tool('Codex')?.checked || !tool('Claude Code')?.disabled) return false
    commit()
    if (!await waitFor(() => target('Codex')?.dataset.status === 'synced')) return false
    target('Codex').click()
    if (!await waitFor(() => target('Codex')?.dataset.status === 'off')) return false
    action('Undo')?.click()
    if (!await waitFor(() => target('Codex')?.dataset.status === 'synced')) return false

    action('CLI settings')?.click()
    if (!await waitFor(() => tool('Codex'))) return false
    for (const label of document.querySelectorAll('dialog fieldset label')) {
      if (!['Claude Code', 'Codex'].includes(label.textContent)) label.querySelector('input').click()
    }
    const keep = document.querySelector('dialog [aria-label="Keep history"]')
    if (keep?.value !== '24') return false
    keep.value = '168'
    commit()
    if (!await waitFor(() => row()?.querySelectorAll('.skill-target').length === 2)) return false
    const selected = name => row(name)?.querySelector('input[data-entry]')
    if (!action('Install selected')?.disabled || !action('Uninstall selected')?.disabled) return false
    selected('atu-smoke-extra').click()
    action('Install selected').click()
    if (!await waitFor(() => tool('Codex')?.checked)) return false
    commit()
    if (!await waitFor(() => target('Codex', 'atu-smoke-extra')?.dataset.status === 'synced')) return false
    if (!target('Codex', 'atu-smoke-extra').querySelector('.skill-check') ||
        target('Codex', 'atu-smoke-extra').querySelector('.skill-lock')) return false
    selected('atu-smoke-extra').click()
    action('Uninstall selected').click()
    if (!await waitFor(() => tool('Codex')?.checked && tool('Claude Code')?.checked)) return false
    tool('Claude Code').click()
    commit()
    if (!await waitFor(() => target('Codex', 'atu-smoke-extra')?.dataset.status === 'off')) return false
    if (target('Codex')?.dataset.status !== 'synced' || target('Claude Code', 'atu-smoke-extra')?.dataset.status !== 'local') return false
    tab('History').click()
    if (!await waitFor(() => action('Roll back') && !action('Roll back').disabled)) return false
    action('Roll back').click()
    if (!await waitFor(() => tab('My Skills') && !tab('My Skills').disabled)) return false
    tab('My Skills').click()
    if (!await waitFor(() => target('Codex', 'atu-smoke-extra')?.dataset.status === 'synced')) return false
    row('atu-smoke-extra').querySelector('.skill-quick-remove').click()
    if (!await waitFor(() => target('Codex', 'atu-smoke-extra')?.dataset.status === 'off')) return false
    if (target('Codex')?.dataset.status !== 'synced') return false
    action('CLI settings')?.click()
    if (!await waitFor(() => tool('Codex')?.checked && !tool('Gemini CLI')?.checked) ||
        document.querySelector('dialog [aria-label="Keep history"]')?.value !== '168') return false
    const showAll = [...document.querySelectorAll('dialog button')].find(button => button.textContent === 'Select all')
    showAll?.click()
    commit()
    if (!await waitFor(() => row()?.querySelectorAll('.skill-target').length === visibleCount)) return false

    tab('Discover').click()
    if (!await waitFor(() => document.querySelector('.skill-row strong')?.textContent === 'atu-smoke-catalog')) return false
    tab('My Skills').click()
    const search = document.querySelector('.skill-search')
    search.value = 'atu-smoke-skill'
    search.dispatchEvent(new Event('input'))
    return document.querySelectorAll('.skill-row').length === 1 && !!row()
  })
  if (!passed) return false
  const original = join(smokeRoot, 'claude', 'skills', 'atu-smoke-skill', 'SKILL.md')
  const copied = join(smokeRoot, 'home', '.agents', 'skills', 'atu-smoke-skill', 'SKILL.md')
  const [originalManifest, copiedManifest] = await Promise.all([readFile(original, 'utf8'), readFile(copied, 'utf8')])
  if (originalManifest !== copiedManifest) return false
  try {
    dashboard.setContentSize(760, 760)
    return await run(async function () {
      const until = Date.now() + 6000
      const targets = document.querySelector('.skill-targets')
      while (Date.now() < until) {
        if (getComputedStyle(targets).gridTemplateColumns.split(' ').length === 4) {
          const main = document.querySelector('main')
          return main.scrollWidth <= main.clientWidth + 1
        }
        await new Promise(resolve => setTimeout(resolve, 50))
      }
      return false
    })
  } finally {
    dashboard.setContentSize(1220, 760)
  }
}

async function smokeLiveOutput() {
  // Start the live turn when this test begins. Earlier UI checks can outlast its 30-second window.
  const usagePath = join(process.env.TOKEN_USAGE_DATA_DIR, 'usage.json')
  const records = JSON.parse(await readFile(usagePath, 'utf8'))
  const childTurn = records['test-1']
  childTurn.timestamp = new Date().toISOString()
  childTurn.tokens.output += 1
  await writeFile(usagePath + '.tmp', JSON.stringify(records))
  await rename(usagePath + '.tmp', usagePath)
  return dashboard.webContents.executeJavaScript('(' + (async function () {
    const scope = document.querySelector('select[aria-label="Devices"]')
    const values = [...(scope?.options || [])].map(option => option.value)
    if (values.join(',') !== 'all,local,remote:fixture-linux.invalid,remote:fixture-windows.invalid' || scope.value !== 'all') return false
    // The smoke window runs hidden. Exercise the live observer without making SSH requests.
    Object.defineProperty(document, 'hidden', { configurable: true, value: false })
    try {
      scope.value = 'local'
      scope.dispatchEvent(new Event('change'))
      const until = Date.now() + 8000
      while (Date.now() < until) {
        const metrics = document.querySelector('.an-speed-summary')?.children
        const family = [...document.querySelectorAll('[data-speed-family]')].find(row => row.textContent.includes('Parent conversation title'))
        if (family && metrics) {
          if (metrics.length !== 3 || !/^4[56] tokens\/minLatest hour peak$/.test(metrics[1].textContent)
              || metrics[2].textContent !== '900 tokens/minSelected range peak') return false
          if (family.getAttribute('aria-expanded') !== 'false' || family.parentElement.textContent.includes('Child conversation title')) return false
          family.click()
          const child = family.parentElement.querySelector('.an-speed-member')
          if (family.getAttribute('aria-expanded') !== 'true' || !child?.textContent.includes('Child conversation title')
              || child.querySelector('.mono')?.textContent !== family.querySelector('.mono')?.textContent) return false
          family.click()
          return family.getAttribute('aria-expanded') === 'false' && !family.parentElement.textContent.includes('Child conversation title')
        }
        await new Promise(resolve => setTimeout(resolve, 75))
      }
      return false
    } finally {
      delete document.hidden
    }
  }).toString() + ')()')
}

async function start() {
  if (terminalFlag !== -1) {
    const command = terminalCommand(packaged, process.argv.slice(terminalFlag + 1))
    const child = spawn(command.entry, command.args, { env: command.env, stdio: 'inherit', shell: false })
    child.once('error', () => app.exit(1))
    child.once('close', code => app.exit(code ?? 1))
    return
  }
  if (smoke) {
    smokeRoot = await mkdtemp(join(tmpdir(), 'all-token-desktop-smoke-'))
    process.env.TOKEN_USAGE_DATA_DIR = join(smokeRoot, 'data')
    process.env.CLAUDE_CONFIG_DIR = join(smokeRoot, 'claude')
    process.env.CODEX_HOME = join(smokeRoot, 'codex')
    const homeVariable = process.platform === 'darwin' ? 'CFFIXED_USER_HOME' : process.platform === 'win32' ? 'USERPROFILE' : 'HOME'
    process.env[homeVariable] = join(smokeRoot, 'home')
    const fixtures = join(process.env.CLAUDE_CONFIG_DIR, 'skills', 'atu-smoke-skill')
    const extraSkill = join(process.env.CLAUDE_CONFIG_DIR, 'skills', 'atu-smoke-extra')
    const protectedSkill = join(smokeRoot, 'third-party', 'atu-smoke-protected')
    const codexSkills = join(process.env.CODEX_HOME, 'skills')
    const skillData = join(process.env.TOKEN_USAGE_DATA_DIR, 'mini-apps', 'skills')
    const skillBin = join(smokeRoot, 'home', '.local', 'bin')
    await Promise.all([mkdir(join(smokeRoot, 'electron')), mkdir(fixtures, { recursive: true }),
      mkdir(extraSkill, { recursive: true }), mkdir(protectedSkill, { recursive: true }),
      mkdir(codexSkills, { recursive: true }), mkdir(skillData, { recursive: true }), mkdir(skillBin, { recursive: true })])
    await Promise.all([
      ...['claude', 'codex', 'gemini', 'opencode', 'hermes'].map(name =>
        writeFile(join(skillBin, name + (process.platform === 'win32' ? '.exe' : '')), '', { mode: 0o755 })),
      writeFile(join(fixtures, 'SKILL.md'), '---\nname: atu-smoke-skill\ndescription: >-\n  Local example for the\n  desktop Skills Manager.\n---\n'),
      writeFile(join(protectedSkill, 'SKILL.md'), '---\nname: atu-smoke-protected\n---\n'),
      symlink(protectedSkill, join(codexSkills, 'atu-smoke-protected'), process.platform === 'win32' ? 'junction' : 'dir'),
      writeFile(join(extraSkill, 'SKILL.md'), '---\nname: atu-smoke-extra\ndescription: A second local skill.\n---\n'),
      writeFile(join(skillData, 'public-catalog.json'), JSON.stringify([
        { id: 'atu-smoke-catalog', slug: 'atu-smoke-catalog', name: 'atu-smoke-catalog', description: 'Catalog example.' }
      ]))
    ])
    const sample = Array.from({length: 21}, (_, index) => {
      const number = index + 1
      return ['test-' + number, {
        provider: 'codex', conversationID: 'session-' + number, eventID: 'request-' + number,
        model: 'fixture-model-' + number, project: '/work/project-' + number,
        timestamp: new Date(Date.now() - index * 86_400_000).toISOString(),
        tokens: {input: number * 2000, output: index === 1 ? 900 : 45, cachedInput: number * 1000},
        reportedCostUSD: number / 10,
        ...(index === 0 ? { parentConversationID: 'parent', title: 'Child conversation title' } : {})
      }]
    })
    await Promise.all([
      writeFile(join(process.env.TOKEN_USAGE_DATA_DIR, 'usage.json'), JSON.stringify(Object.fromEntries(sample))),
      writeFile(join(process.env.TOKEN_USAGE_DATA_DIR, 'observations.json'), JSON.stringify({
        inventory: [{ provider: 'codex', conversationID: 'parent', title: 'Parent conversation title' }]
      })),
      writeFile(join(process.env.TOKEN_USAGE_DATA_DIR, 'settings.json'), JSON.stringify({
        remoteHosts: [{ destination: 'fixture-windows.invalid' }, { destination: 'fixture-linux.invalid' }]
      }))
    ])
    app.setPath('userData', join(smokeRoot, 'electron'))
  } else if (!app.requestSingleInstanceLock()) {
    app.quit()
    return
  }
  await app.whenReady()
  Menu.setApplicationMenu(null)
  const browserSession = smoke ? session.fromPartition('desktop-smoke') : session.defaultSession
  browserSession.protocol.handle('all-token', request => {
    const url = new URL(request.url)
    if (url.hostname !== 'app') return new Response(null, { status: 403 })
    const asset = url.pathname
    let path
    if (/^\/assets\/providers\/[a-zA-Z0-9_.-]+\.png$/.test(asset)) {
      path = join(logoDirectory, asset.split('/').at(-1))
    } else if (asset === '/assets/icon.png' || asset === '/assets/icon-light.png') {
      path = join(iconDirectory, asset.slice('/assets/'.length))
    } else if (/^\/[a-zA-Z0-9_-]+\.(?:html|js|css)$/.test(asset)) {
      path = join(directory, 'renderer', asset.slice(1))
    } else return new Response(null, { status: 404 })
    return net.fetch(pathToFileURL(path).href).catch(() => new Response(null, { status: 404 }))
  })
  browserSession.setPermissionRequestHandler((_contents, _permission, callback) => callback(false))
  installHandlers()
  nativeTheme.on('updated', () => emit('theme', nativeTheme.shouldUseDarkColors))
  createDashboard()
  if (smoke) {
    dashboard.webContents.on('console-message', details => {
      if (details.level === 'error') console.error(details.message)
    })
    dashboard.webContents.once('did-finish-load', () => smokeCheck().catch(() => app.exit(1)))
    return
  }
  installTerminal().catch(() => {})
  const backgroundRefresh = async () => {
    await refresh({ kind: 'all', force: false }).catch(() => {})
    if (backgroundRefreshTimer) {
      const multiplier = (preferences?.defaultPollingSeconds ?? 900) / 900
      backgroundRefreshTimer = setTimeout(backgroundRefresh, 15_000 * multiplier)
    }
  }
  backgroundRefreshTimer = setTimeout(backgroundRefresh, 1800)
  const autoCheck = async () => {
    if (!packaged || preferences?.installUpdatesAutomatically === false) return
    const update = await updates('check', true)
    if (update?.signed && preferences?.installUpdatesAutomatically === true && (process.platform === 'win32' || process.env.APPIMAGE)) {
      await updates('install')
    }
  }
  background.push(setTimeout(() => autoCheck().catch(() => {}), 20_000))
  background.push(setInterval(() => autoCheck().catch(() => {}), 12 * 3600_000))
}

app.on('second-instance', () => showDashboard())
app.on('activate', () => { if (!smoke && terminalFlag < 0) showDashboard() })
app.on('window-all-closed', () => { if (!tray && !smoke && terminalFlag < 0) app.quit() })
app.on('before-quit', () => {
  background.forEach(clearTimeout)
  clearTimeout(backgroundRefreshTimer)
  backgroundRefreshTimer = undefined
  clearTimeout(traySpeedTimer)
  traySpeedConfig = undefined
  collector.close()
  monitor.close()
  skillsWorker.close()
})
start().catch(error => {
  if (smoke) console.error(error)
  app.exit(1)
})
