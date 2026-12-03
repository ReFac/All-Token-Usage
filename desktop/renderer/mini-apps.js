import { providerMark } from './analytics.js'
import { button, checkbox, element as e, empty, heading, input, number, picker, timeLabel } from './dom.js'

const states = new WeakMap()
const pageSize = 10

export function renderSkillsManager(container, view) {
  if (!states.has(container)) states.set(container, {
    tab: 'installed', queries: { installed: '', discover: '' }, page: 0, installed: null, entries: null,
    targets: [], hiddenTargets: new Set(), selected: new Map(), history: [], retentionHours: 24,
    host: localStorage.getItem('skills.selectedHost') || ''
  })
  const state = states.get(container)
  state.view = view
  const { t } = view
  const redraw = () => {
    if (container.dataset.page === 'miniApps') renderSkillsManager(container, state.view)
  }
  const request = async (action, params = {}) => {
    if (state.busy) return
    const host = state.host
    const ticket = Symbol()
    state.ticket = ticket
    state.busy = action
    state.error = null
    state.syncReport = null
    redraw()
    try {
      const result = await view.request('skills', { action, host: host || undefined, ...params })
      if (ticket !== state.ticket) return
      if (result.installed) state.installed = result.installed
      if (result.entries) {
        state.entries = result.entries
        state.page = 0
      }
      if (result.targets) state.targets = result.targets
      if (result.hiddenTargets) state.hiddenTargets = new Set(result.hiddenTargets)
      if (result.syncReport) state.syncReport = { ...result.syncReport, removed: action === 'bulkUninstall' }
      if (result.history) state.history = result.history
      if (result.retentionHours) state.retentionHours = result.retentionHours
      if (['bulkInstall', 'bulkUninstall'].includes(action) && !result.syncReport?.errors?.length) state.selected.clear()
      if (typeof result.canUndo === 'boolean') state.canUndo = result.canUndo
      if (action === 'install') {
        state.tab = 'installed'
        state.queries.installed = ''
      }
      return result
    } catch (error) {
      if (ticket !== state.ticket) return
      state.error = (error.message || String(error)).replace(/^Error invoking remote method '[^']+': Error: /, '')
    } finally {
      if (ticket === state.ticket) {
        state.busy = false
        redraw()
      }
    }
  }
  const availableTargets = state.targets.filter(target => target.available !== false)
  const visible = target => target.available !== false && !state.hiddenTargets.has(target.id)
  const visibleTargets = state.targets.filter(visible)
  const configure = async () => {
    const hidden = new Set(state.hiddenTargets)
    const controls = availableTargets.map(target => {
      const control = checkbox(!hidden.has(target.id), on => on ? hidden.delete(target.id) : hidden.add(target.id))
      return { target, control }
    })
    const retention = picker(t('Keep history', '记录保留时间'), String(state.retentionHours),
      [['24', t('24 hours', '24 小时')], ['168', t('7 days', '7 天')], ['720', t('30 days', '30 天')]])
    const selection = await view.form(t('Skill CLI settings', 'Skill 栏设置'), [
      e('p', { class: 'muted' }, t('Choose the CLI tools available in the installation and uninstall lists.', '选择安装和卸载面板中显示的 CLI。')),
      controls.length ? e('fieldset', { class: 'skill-target-options' }, e('legend', {}, 'CLI'),
        controls.map(({target, control}) => e('label', {}, control, target.name)))
        : e('p', { class: 'muted' }, t('No supported CLI tools detected on this host.', '此主机未检测到支持的 CLI。')),
      e('label', { class: 'form-row' }, t('Keep history', '记录保留时间'), retention),
      button(t('Select all', '全选'), () => {
        for (const {target, control} of controls) {
          hidden.delete(target.id)
          control.checked = true
        }
      }, 'quiet')
    ], () => ({ targets: [...hidden], retentionHours: Number(retention.value) }), t('Save', '保存'))
    if (selection) await request('configure', selection)
  }

  const discover = (refresh = false) => request('discover', { query: state.queries.discover.trim(), refresh })
  const entryParams = ({ slug, repository, path, revision }) => ({ slug, repository: repository ?? undefined, path, revision })
  const review = async (entry, localSource, targetId) => {
    const result = await request('inspect', { ...entryParams(entry), localSource })
    if (!result?.preview || container.dataset.page !== 'miniApps') return
    const reviewTargets = state.targets.filter(visible)
    const skill = result.preview.entry
    const previous = installedForEntry(skill)
    const selected = new Set(previous?.enabled || [])
    const fixed = new Set([...(previous?.locked ?? []), ...(previous?.external ?? [])])
    for (const id of targetId ? [targetId] : reviewTargets.map(target => target.id)) {
      if (!fixed.has(id)) selected.add(id)
    }
    const chosen = await view.form(skill.name, [
      skill.description && e('p', { class: 'muted' }, skill.description),
      e('pre', { class: 'skill-manifest', tabindex: 0 }, result.preview.manifest),
      reviewTargets.length ? e('fieldset', { class: 'skill-target-options' }, e('legend', {}, t('Sync to', '同步到')),
        reviewTargets.map(target => {
          const existing = fixed.has(target.id)
          const control = checkbox(selected.has(target.id) || existing, on => on ? selected.add(target.id) : selected.delete(target.id))
          control.disabled = existing
          control.setAttribute('aria-label', target.name)
          return e('label', { class: 'skill-review-target' }, control, mark(target, previous), target.name)
        })) : e('p', { class: 'muted' }, t('No CLI targets available.', '没有可用的 CLI 目标。'))
    ], () => [...selected], t('Install and sync', '安装并同步'))
    if (!chosen) return
    if (reviewTargets.some(target => chosen.includes(target.id))) {
      if (localSource && previous?.managed) await request('set', { slug: skill.slug, targets: chosen })
      else await request('install', { ...entryParams(skill), localSource, targets: chosen })
    }
    else {
      state.error = t('Choose at least one tool.', '请至少选择一个工具。')
      redraw()
    }
  }
  function installedForEntry(entry) {
    return state.installed?.find(row => row.entry.slug === entry.slug &&
      (!row.entry.repository || !entry.repository || row.entry.repository === entry.repository))
  }
  function catalogMarks(entry) {
    const row = installedForEntry(entry)
    if (!row) return null
    return e('span', { class: 'skill-catalog-marks' }, visibleTargets
      .filter(t => isInstalled(row, t.id))
      .map(t => e('span', { title: t.name, 'aria-label': t.name }, mark(t, row))))
  }
  const skillDetails = (entry, showRepository = false) => e('div', { class: 'skill-details' },
    e('strong', { title: entry.name }, entry.name),
    showRepository && entry.repository && e('small', { class: 'muted skill-repository' }, entry.repository),
    entry.description && e('small', { class: 'muted skill-description', title: entry.description }, entry.description))

  function isInstalled(row, target) {
    return !!row && (row.enabled.includes(target) || row.external.includes(target))
  }
  function isLocked(row, target) {
    return !!row && (row.locked ?? row.external).includes(target)
  }
  function mark(target, row) {
    const on = isInstalled(row, target.id)
    return e('span', { class: 'skill-mark' + (on ? ' installed' : ''), 'aria-hidden': 'true' },
      providerMark(target.id, { monochrome: view.settings.logoStyle === 'monochrome' }),
      on && e('span', { class: 'skill-check' }, '✓'),
      isLocked(row, target.id) && e('span', { class: 'skill-lock' }, e('i')))
  }
  function targetButton(row, target) {
    const active = row.enabled.includes(target.id)
    const external = !active && row.external.includes(target.id)
    const locked = isLocked(row, target.id)
    const status = locked ? t('Installed · protected', '已安装 · 受保护')
      : active || external ? t('Installed · click to uninstall', '已安装 · 点击卸载') : t('Install', '安装')
    return button(mark(target, row), () => {
      if (locked && external) review(row.entry, target.id)
      else if (locked) {
        state.error = t('This installed copy is in use or protected from removal.', '此安装副本正在使用或受卸载保护。')
        redraw()
      } else if (active || external) {
        request('bulkUninstall', { slugs: [row.entry.slug], targets: [target.id] })
      } else if (row.managed) {
        request('bulkInstall', { slugs: [row.entry.slug], targets: [target.id] })
      } else if (row.external.length) {
        review(row.entry, row.external[0], target.id)
      }
    }, 'quiet skill-target', {
      'aria-label': target.name + ' · ' + status, title: target.name + ' · ' + status,
      'aria-pressed': String(active || external), 'data-status': external ? 'local' : active ? 'synced' : 'off',
      disabled: state.busy
    })
  }

  function targetRail(row) {
    if (!visibleTargets.length) return null
    const rail = e('div', { class: 'skill-targets' }, visibleTargets.map(target => targetButton(row, target)))
    rail.style.setProperty('--skill-columns', visibleTargets.length)
    rail.style.setProperty('--skill-compact-columns', Math.min(4, visibleTargets.length))
    return rail
  }

  const search = input(state.tab === 'installed' ? t('Search skills', '搜索 Skill')
    : t('Search or paste a GitHub / skills.sh link', '搜索或粘贴 GitHub / skills.sh 链接'), state.queries[state.tab], 'search')
  search.placeholder = search.getAttribute('aria-label')
  search.className = 'skill-search'
  search.addEventListener('input', () => {
    state.queries[state.tab] = search.value
    if (state.tab === 'installed') showResults()
  })
  search.addEventListener('keydown', event => {
    if (event.key === 'Enter' && state.tab === 'discover') discover()
  })
  const results = e('div', { class: 'skill-results' })
  const count = total => e('p', { class: 'skill-count muted' },
    t(total === 1 ? '1 skill' : number(total, view.language) + ' skills', number(total, view.language) + ' 项 Skill'))

  function rowChoice(entry) {
    const select = checkbox(state.selected.has(entry.id), on => {
      if (on) state.selected.set(entry.id, entry)
      else state.selected.delete(entry.id)
      showResults()
      // Restore keyboard focus to the same row after its selection controls update.
      for (const control of results.querySelectorAll('input[data-entry]')) {
        if (control.dataset.entry === entry.id) { control.focus({ preventScroll: true }); break }
      }
    })
    select.disabled = Boolean(state.busy)
    select.dataset.entry = entry.id
    select.setAttribute('aria-label', t('Select ', '选择 ') + entry.name)
    return select
  }

  function eligible(action) {
    const installed = new Map((state.installed ?? []).map(row => [row.entry.slug, row]))
    const rows = [...state.selected.values()].map(entry => state.tab === 'discover' ? installedForEntry(entry) : installed.get(entry.slug))
    return visibleTargets.filter(target => rows.some(row => action === 'bulkUninstall'
      ? isInstalled(row, target.id) && !isLocked(row, target.id)
      : !isInstalled(row, target.id)))
  }
  async function batch(action) {
    const tools = eligible(action)
    const checked = new Set(tools.map(target => target.id))
    const selected = [...state.selected.values()]
    const title = action === 'bulkInstall' ? t('Install selected', '安装所选') : t('Uninstall selected', '卸载所选')
    const targets = await view.form(title, [
      e('p', {}, t(`${selected.length} skills`, `${selected.length} 项 Skill`) + ' · ' + (state.host || t('This device', '本机'))),
      e('fieldset', { class: 'skill-target-options' }, e('legend', {}, 'CLI'),
        tools.map(target => e('label', {}, checkbox(true, on => on ? checked.add(target.id) : checked.delete(target.id)), target.name)))
    ], () => [...checked], title)
    if (!targets) return
    if (!targets.length) {
      state.error = t('Choose at least one CLI.', '请至少选择一个 CLI。')
      redraw()
      return
    }
    await request(action, state.tab === 'discover'
      ? { entries: selected.map(entryParams), targets } : { slugs: selected.map(entry => entry.slug), targets })
  }
  function selectionBar(total) {
    const selected = state.selected.size
    return e('div', { class: 'skill-list-head' }, selected
      ? e('span', { class: 'skill-count muted' }, t(`${selected} selected`, `已选 ${selected} 项`),
        button(t('Clear', '清除选择'), () => { state.selected.clear(); showResults() }, 'quiet'))
      : count(total), e('div', { class: 'form-actions' },
        !selected && state.tab === 'installed' && button(t('Sync all skills', '一键同步全部'), () => request('syncAll'), 'quiet',
          { disabled: state.busy || !state.installed?.length || !visibleTargets.length,
            title: t('Sync every skill on this host to the configured CLI tools', '将此主机的全部 Skill 同步到已勾选的 CLI') }),
        button(t('Install selected', '安装所选'), () => batch('bulkInstall'), '', {
          disabled: state.busy || !selected || !eligible('bulkInstall').length }),
        state.tab === 'installed' && button(t('Uninstall selected', '卸载所选'), () => batch('bulkUninstall'), '', {
          disabled: state.busy || !selected || !eligible('bulkUninstall').length })))
  }
  const opTitles = {
    install: t('Installed', '安装'), uninstall: t('Uninstalled', '卸载'), change: t('Updated CLI targets', '更新 CLI 目标'),
    rollback: t('Rollback', '回滚')
  }
  function historyRows() {
    if (!state.history.length) return state.busy ? [] : [empty(t('No recent operations.', '暂无操作记录。'))]
    return state.history.map(op => e('article', { class: 'skill-row' },
      e('div', { class: 'skill-details' }, e('strong', {}, opTitles[op.kind] || opTitles.change),
        e('small', { class: 'muted' }, timeLabel(op.timestamp, view.language)),
        e('details', { class: 'skill-history-detail' }, e('summary', {}, t(`${op.changes.length} changes`, `${op.changes.length} 项更改`)),
          op.changes.map(change => e('div', {}, (change.installed ? opTitles.install : opTitles.uninstall) + ' · ' +
            change.slug + ' · ' + (state.targets.find(t => t.id === change.target)?.name ?? change.target))))),
      button(t('Roll back', '回滚'), () => request('undo', { operationID: op.id }), 'quiet', { disabled: state.busy || !op.canUndo })))
  }
  function showResults() {
    if (state.tab === 'history') {
      results.replaceChildren(...historyRows())
    } else if (state.tab === 'installed') {
      const term = state.queries.installed.trim().toLocaleLowerCase(view.language)
      const rows = (state.installed || []).filter(({ entry }) =>
        !term || [entry.name, entry.repository, entry.description].some(text => text?.toLocaleLowerCase(view.language).includes(term)))
      results.replaceChildren()
      if (!state.installed) return
      results.append(selectionBar(rows.length))
      if (rows.length) {
        results.append(...rows.map(row => {
          const removable = visibleTargets.filter(t => isInstalled(row, t.id) && !isLocked(row, t.id)).map(t => t.id)
          return e('article', { class: 'skill-row' }, rowChoice(row.entry), skillDetails(row.entry), targetRail(row),
            button(t('Uninstall', '卸载'), () => request('bulkUninstall', { slugs: [row.entry.slug], targets: removable }),
              'quiet skill-quick-remove', { disabled: state.busy || !removable.length,
                title: t('Uninstall from removable CLI targets', '从可卸载的 CLI 中快速卸载') }))
        }))
      } else {
        results.append(empty(term ? t('No matching skills.', '暂无匹配的 Skill。') : t('No skills on this host.', '此主机暂无 Skill。')))
      }
    } else {
      results.replaceChildren()
      if (!state.entries) return
      const rows = state.entries
      const pages = Math.max(1, Math.ceil(rows.length / pageSize))
      const page = Math.min(state.page, pages - 1)
      results.append(selectionBar(rows.length),
        ...rows.slice(page * pageSize, (page + 1) * pageSize).map(entry =>
          e('article', { class: 'skill-row' }, rowChoice(entry), skillDetails(entry, true), catalogMarks(entry),
            e('div', { class: 'form-actions' },
              entry.url && button(t('Source', '来源'), () => view.open(entry.url), 'quiet'),
              button(t('Review', '预览'), () => review(entry), '', { disabled: state.busy })))))
      if (!rows.length) results.append(empty(t('No matching skills.', '暂无匹配的 Skill。')))
      if (pages > 1) {
        results.append(e('div', { class: 'skill-pages' },
          button(t('Previous', '上一页'), () => { state.page = page - 1; showResults() }, 'quiet', { disabled: page === 0 }),
          e('small', { class: 'muted' }, (page + 1) + ' / ' + pages),
          button(t('Next', '下一页'), () => { state.page = page + 1; showResults() }, 'quiet', { disabled: page + 1 === pages })))
      }
    }
  }
  const hosts = view.settings.remoteHosts || []
  const changeHost = host => {
    state.busy = false
    state.host = host
    localStorage.setItem('skills.selectedHost', host)
    state.installed = state.entries = null
    state.history = []
    state.targets = []
    state.canUndo = false
    state.selected.clear()
    state.requestedInventory = true
    request('list').then(reply => {
      if (reply && state.tab === 'discover') discover()
    })
  }
  if (state.host && !hosts.some(h => h.destination === state.host) && !state.busy) {
    changeHost('')
    return
  }
  const hostPicker = picker(t('Skill host', 'Skill 主机'), state.host,
    [['', t('This device', '本机')], ...hosts.map(h => [h.destination, h.destination])], changeHost)
  hostPicker.disabled = Boolean(state.busy && !['list', 'discover'].includes(state.busy))
  showResults()
  const report = state.syncReport
  const searchWasFocused = container.contains(document.activeElement) && document.activeElement.classList.contains('skill-search')
  container.replaceChildren(e('div', { class: 'page skill-page' },
    heading(t('Skills Manager', 'Skill 管理'), null,
      button(t('CLI settings', 'Skill 栏设置'), configure, '', { disabled: state.busy || !state.targets.length }),
      state.canUndo && button(t('Undo', '撤销'), () => request('undo'), 'quiet', { disabled: state.busy }),
      button([e('span', { class: 'skill-refresh', 'aria-hidden': 'true' }, '↻'), t('Refresh', '刷新')],
        () => state.tab === 'discover' ? discover(true) : request('list'), '', { disabled: state.busy })),
    e('div', { class: 'skill-controls' },
      e('div', { class: 'skill-tabs', role: 'group', 'aria-label': t('Skills', 'Skill') },
        [['installed', t('My Skills', '我的')], ['discover', t('Discover', '发现')], ['history', t('History', '操作记录')]].map(([tab, label]) =>
          button(label, () => {
            if (state.tab === tab) return
            state.tab = tab
            state.selected.clear()
            state.error = null
            state.syncReport = null
            if (tab === 'discover' && !state.entries) discover()
            else redraw()
          }, 'quiet skill-tab', { disabled: state.busy, 'aria-pressed': String(state.tab === tab) }))),
      hostPicker, state.tab !== 'history' && e('div', { class: 'skill-search-group' }, search,
        state.tab === 'discover' && button(t('Search', '搜索'), () => discover(), '', { disabled: state.busy }))),
    state.busy && e('p', { class: 'skill-feedback muted', role: 'status' }, state.busy === 'syncAll'
      ? t('Syncing skills…', '正在同步 Skill…') : t('Loading skills…', '正在加载 Skill…')),
    state.error && e('p', { class: 'skill-feedback warning', role: 'alert' }, state.error),
    report && e('div', { class: 'skill-feedback muted', role: 'status' },
      e('p', {}, report.skills === 0 && !report.errors.length
        ? t('All selected CLI tools are up to date.', '所选 CLI 的 Skill 已是最新。')
        : report.removed ? t(`Uninstalled ${report.installations} CLI copies`, `已卸载 ${report.installations} 处 CLI 安装`)
        : t(`Synced ${report.skills} skills · ${report.installations} new installations`,
            `已同步 ${report.skills} 项 Skill · 新增 ${report.installations} 处安装`)),
      report.errors.length > 0 && e('details', { class: 'warning' },
        e('summary', {}, t(`${report.errors.length} sync issues`, `${report.errors.length} 项同步问题`)),
        e('ul', {}, report.errors.map(error => e('li', {}, error))))),
    results))
  if (searchWasFocused) search.focus({ preventScroll: true })
  if (!state.requestedInventory) {
    state.requestedInventory = true
    request('list')
  }
}
