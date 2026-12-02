import { providerMark } from './analytics.js'
import { button, checkbox, element as e, empty, heading, input, number } from './dom.js'

const states = new WeakMap()
const pageSize = 10

export function renderSkillsManager(container, view) {
  if (!states.has(container)) states.set(container, {
    tab: 'installed', queries: { installed: '', discover: '' }, page: 0, installed: null, entries: null,
    targets: [], hiddenTargets: new Set()
  })
  const state = states.get(container)
  const { t } = view
  const redraw = () => {
    if (container.dataset.page === 'miniApps') renderSkillsManager(container, view)
  }
  const request = async (action, params = {}) => {
    if (state.busy) return
    state.busy = action
    state.error = null
    state.syncReport = null
    redraw()
    try {
      const result = await view.request('skills', { action, ...params })
      if (result.installed) state.installed = result.installed
      if (result.entries) {
        state.entries = result.entries
        state.page = 0
      }
      if (result.targets) state.targets = result.targets
      if (result.hiddenTargets) state.hiddenTargets = new Set(result.hiddenTargets)
      if (result.syncReport) state.syncReport = result.syncReport
      if (typeof result.canUndo === 'boolean') state.canUndo = result.canUndo
      if (action === 'install') {
        state.tab = 'installed'
        state.queries.installed = ''
      }
      return result
    } catch (error) {
      state.error = (error.message || String(error)).replace(/^Error invoking remote method '[^']+': Error: /, '')
    } finally {
      state.busy = false
      redraw()
    }
  }
  const visibleTargets = state.targets.filter(target => !state.hiddenTargets.has(target.id))
  const configure = async () => {
    const hidden = new Set(state.hiddenTargets)
    const controls = state.targets.map(target => {
      const control = checkbox(!hidden.has(target.id), on => on ? hidden.delete(target.id) : hidden.add(target.id))
      return { target, control }
    })
    const selection = await view.form(t('Skill CLI settings', 'Skill 栏设置'), [
      e('p', { class: 'muted' }, t('Choose which tools appear and receive skills when you sync all.', '选择要显示并参与一键同步的 CLI。')),
      e('fieldset', { class: 'skill-target-options' }, e('legend', {}, 'CLI'),
        controls.map(({target, control}) => e('label', {}, control, target.name))),
      button(t('Select all', '全选'), () => {
        hidden.clear()
        for (const {control} of controls) control.checked = true
      }, 'quiet')
    ], () => [...hidden], t('Save', '保存'))
    if (selection) await request('configure', { targets: selection })
  }

  const discover = (refresh = false) => request('discover', { query: state.queries.discover.trim(), refresh })
  const entryParams = ({ slug, repository, path, revision }) => ({ slug, repository: repository ?? undefined, path, revision })
  const review = async (entry, localSource, targetId) => {
    const result = await request('inspect', { ...entryParams(entry), localSource })
    if (!result?.preview || container.dataset.page !== 'miniApps') return
    const skill = result.preview.entry
    const previous = state.installed?.find(row => row.entry.slug === skill.slug)
    const selected = new Set(previous?.enabled || [])
    const external = new Set((previous?.external || []).filter(id => !selected.has(id)))
    for (const id of targetId ? [targetId] : visibleTargets.map(target => target.id)) {
      if (!external.has(id)) selected.add(id)
    }
    const chosen = await view.form(skill.name, [
      skill.description && e('p', { class: 'muted' }, skill.description),
      e('pre', { class: 'skill-manifest', tabindex: 0 }, result.preview.manifest),
      e('fieldset', { class: 'skill-target-options' }, e('legend', {}, t('Sync to', '同步到')),
        visibleTargets.map(target => {
          const existing = external.has(target.id)
          const control = checkbox(selected.has(target.id) || existing, on => on ? selected.add(target.id) : selected.delete(target.id))
          control.disabled = existing
          return e('label', {}, control, target.name + (existing ? t(' · Installed locally', ' · 本机已安装') : ''))
        }))
    ], () => [...selected], t('Install and sync', '安装并同步'))
    if (!chosen) return
    if (visibleTargets.some(target => chosen.includes(target.id))) {
      if (localSource && previous?.managed) await request('set', { slug: skill.slug, targets: chosen })
      else await request('install', { ...entryParams(skill), localSource, targets: chosen })
    }
    else {
      state.error = t('Choose at least one tool.', '请至少选择一个工具。')
      redraw()
    }
  }
  const skillDetails = (entry, showRepository = false) => e('div', { class: 'skill-details' },
    e('strong', { title: entry.name }, entry.name),
    showRepository && entry.repository && e('small', { class: 'muted skill-repository' }, entry.repository),
    entry.description && e('small', { class: 'muted skill-description', title: entry.description }, entry.description))

  function targetButton(row, target) {
    const active = row.enabled.includes(target.id)
    const external = !active && row.external.includes(target.id)
    const status = external ? t('Installed locally', '本机已安装') : active ? t('Synced', '已同步') : t('Off', '关闭')
    return button([
      providerMark(target.id, { monochrome: view.settings.logoStyle === 'monochrome' }),
      (active || external) && e('span', {
        class: 'skill-target-badge' + (external ? ' external' : ''), 'aria-hidden': 'true'
      }, external ? '•' : '✓')
    ], () => {
      if (external) {
        review(row.entry, target.id)
      } else if (row.managed) {
        const targets = active ? row.enabled.filter(id => id !== target.id) : [...row.enabled, target.id]
        request('set', { slug: row.entry.slug, targets })
      } else if (row.external.length) {
        review(row.entry, row.external[0], target.id)
      }
    }, 'quiet skill-target', {
      'aria-label': target.name + ' · ' + status, title: target.name + ' · ' + status,
      'aria-pressed': String(active), 'data-status': external ? 'local' : active ? 'synced' : 'off',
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

  const search = input(state.tab === 'installed' ? t('Search local skills', '搜索本机 Skill')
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

  function showResults() {
    if (state.tab === 'installed') {
      const term = state.queries.installed.trim().toLocaleLowerCase(view.language)
      const rows = (state.installed || []).filter(({ entry }) =>
        !term || [entry.name, entry.repository, entry.description].some(text => text?.toLocaleLowerCase(view.language).includes(term)))
      results.replaceChildren()
      if (!state.installed) return
      results.append(e('div', { class: 'skill-list-head' }, count(rows.length),
        button(t('Sync all skills', '一键同步全部'), () => request('syncAll'), '', {
          disabled: state.busy || !state.installed.length || !visibleTargets.length,
          title: t('Sync all local skills to the selected CLI tools', '将全部本机 Skill 同步到所选 CLI')
        })))
      if (rows.length) {
        results.append(...rows.map(row => e('article', { class: 'skill-row' },
          skillDetails(row.entry), targetRail(row))))
      } else {
        results.append(empty(term ? t('No matching skills.', '暂无匹配的 Skill。') : t('No local skills.', '暂无本机 Skill。')))
      }
    } else {
      results.replaceChildren()
      if (!state.entries) return
      const rows = state.entries
      const pages = Math.max(1, Math.ceil(rows.length / pageSize))
      const page = Math.min(state.page, pages - 1)
      results.append(count(rows.length),
        ...rows.slice(page * pageSize, (page + 1) * pageSize).map(entry =>
          e('article', { class: 'skill-row' }, skillDetails(entry, true),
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
        [['installed', t('My Skills', '我的')], ['discover', t('Discover', '发现')]].map(([tab, label]) =>
          button(label, () => {
            if (state.tab === tab) return
            state.tab = tab
            state.error = null
            state.syncReport = null
            if (tab === 'discover' && !state.entries) discover()
            else redraw()
          }, 'quiet skill-tab', { disabled: state.busy, 'aria-pressed': String(state.tab === tab) }))),
      e('div', { class: 'skill-search-group' }, search,
        state.tab === 'discover' && button(t('Search', '搜索'), () => discover(), '', { disabled: state.busy }))),
    state.busy && e('p', { class: 'skill-feedback muted', role: 'status' }, state.busy === 'syncAll'
      ? t('Syncing skills…', '正在同步 Skill…') : t('Loading skills…', '正在加载 Skill…')),
    state.error && e('p', { class: 'skill-feedback warning', role: 'alert' }, state.error),
    report && e('div', { class: 'skill-feedback muted', role: 'status' },
      e('p', {}, report.skills === 0 && !report.errors.length
        ? t('All selected CLI tools are up to date.', '所选 CLI 的 Skill 已是最新。')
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
