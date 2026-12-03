import { providerMark, sectionLabels, sectionWidthChoices } from './analytics.js'
import { button, checkbox, element as e, empty, formRow, heading, input, number, panel, picker, quotaWindows, reorderList, timeLabel } from './dom.js'

const layouts = {
  overall: ['activitySummary', 'usageSummary', 'subscriptionQuota', 'dailyActivity', 'tokenDistribution', 'providers', 'dailyUsage', 'byProject', 'modelCosts', 'recentConversations'],
  provider: ['usageSummary', 'subscriptionQuota', 'dailyUsage', 'byModel', 'byProject', 'cursorAccount', 'modelCosts', 'recentConversations']
}

function selectRow(label, value, choices, setter) {
  return formRow(label, picker(label, value, choices, setter))
}

function toggleRow(label, value, setter) {
  return formRow(label, checkbox(value, setter))
}

function providerTitle(provider, name, settings, badge) {
  return e('div', { class: 'provider-head' },
    providerMark(provider, { monochrome: settings.logoStyle === 'monochrome' }), e('strong', {}, name), badge)
}

function action(ctx, title, work, style, reload = true) {
  return button(title, async event => {
    const target = event.currentTarget
    target.disabled = true
    try { await ctx.perform(work, reload) } finally { target.disabled = false }
  }, style)
}

function preference(ctx, field) {
  return value => ctx.perform(() => ctx.patch({ [field]: value }))
}

function menuPreference(ctx, field) {
  return value => ctx.perform(() => ctx.patch({ menuBarOptions: { [field]: value } }))
}

function sourceStatus(source, t) {
  if (source.preference?.mode === 'removed') return t('Removed', '已移除')
  if (!source.detected) return t('Not detected', '未检测到')
  if (source.failures) return t('Some sources could not be read', '部分来源无法读取')
  return source.events ? t('Usage available', '有用量数据') : t('Detected', '已检测到')
}

async function selectSource(ctx, source) {
  const t = ctx.t
  const field = input(t('Absolute source path', '来源的绝对路径'), source.preference?.path || '')
  field.placeholder = t('Automatic detection', '自动检测')
  const selected = await ctx.form(t('Source location', '来源位置'), [
    formRow(t('Path', '路径'), field),
    e('div', { class: 'form-actions' },
      button(t('Choose file…', '选择文件…'), async () => { const path = await ctx.pick('source'); if (path) field.value = path }),
      button(t('Choose folder…', '选择文件夹…'), async () => { const path = await ctx.pick('folder'); if (path) field.value = path }))
  ], () => field.value.trim())
  if (selected === null) return
  await ctx.request('sources', { action: source.preference?.mode === 'removed' || !source.detected ? 'add' : 'path',
    provider: source.provider, path: selected || '-' })
}

function sourceCard(ctx, source, view) {
  const t = ctx.t
  const origin = view?.origin || 'local'
  const remote = origin !== 'local'
  const removed = source.preference?.mode === 'removed'
  const displayed = ctx.data.hostedAccounts?.filter(row => row.provider === source.provider && row.origin === origin)
  const quota = displayed?.find(row => row.isSelected)?.status || displayed?.[0]?.status ||
    (!remote && hostOrigin(ctx) === 'local' ? ctx.data.quotas?.find(row => row.provider === source.provider) : null)
  const controls = e('div', { class: 'form-actions' })
  if (!remote && removed) {
    controls.append(action(ctx, t('Restore', '恢复'), () =>
      ctx.request('sources', { action: 'restore', provider: source.provider })))
  } else if (!remote) {
    controls.append(
      action(ctx, source.detected ? t('Source path', '来源路径') : t('Add manually', '手动添加'), () => selectSource(ctx, source)),
      action(ctx, t('Refresh', '刷新'), () => ctx.request('refresh', { provider: source.provider, kind: 'all' })),
      action(ctx, t('Remove', '移除'), () => ctx.request('sources', { action: 'remove', provider: source.provider }), 'quiet'))
  }
  const grip = !remote && e('button', {
    class: 'button quiet icon-only', draggable: true, 'data-drag': 'true',
    title: t('Drag to reorder', '拖动以排序'), 'aria-label': t('Drag to reorder', '拖动以排序')
  }, '≡')
  return e('article', { class: 'panel source-card', 'data-sort-id': source.provider },
    e('header', { class: 'panel-header' }, providerTitle(source.provider, source.name, ctx.settings), grip),
    remote && e('small', { class: 'muted' }, hostLabel(origin, t)),
    e('div', { class: 'quota-value' },
      e('span', { class: source.failures ? 'warning' : 'muted' }, sourceStatus(source, t)),
      e('span', { class: 'mono muted' }, number(source.events, ctx.language) + ' ' + t('events', '个事件'))),
    (source.preference?.path || source.executablePath || quota?.executablePath) &&
      e('div', { class: 'source-path mono' }, source.preference?.path || source.executablePath || quota.executablePath),
    source.note && e('p', { class: 'muted' }, source.note.replaceAll('Cursor', 'Grok Build')),
    !remote && controls,
    !remote && !removed && (source.supportsHooks || source.provider === 'cursor') && e('details', {},
      e('summary', {}, t('Usage capture', '用量采集')),
      e('div', { class: 'form-actions' }, ['status', 'enable', 'disable'].map((value, index) =>
        action(ctx, [t('Status', '状态'), t('Enable', '启用'), t('Disable', '关闭')][index], async () => {
          const result = await ctx.request('sources', {
            action: source.provider === 'cursor' ? 'cursorHook' : 'hook', provider: source.provider, value
          })
          ctx.notify(result.message || result.status || (result.enabled ? t('Enabled', '已启用') : t('Disabled', '未启用')))
        })))),
    !remote && source.provider === 'cursor' && !removed && e('div', { class: 'form-actions' },
      action(ctx, t('Import Grok Build usage CSV…', '导入 Grok Build 用量 CSV…'), () => ctx.transfer('import', 'cursor')),
      action(ctx, t('Refresh Grok Build account usage', '刷新 Grok Build 账户用量'), () => ctx.request('cursor', { action: 'refresh' }))),
    quota?.windows?.length ? quotaWindows(quota, t, ctx.language, ctx.settings.menuBarOptions?.measure)
      : remote ? e('p', { class: 'muted' }, t('Account details unavailable on', '此主机无法显示账户') + ' · ' + hostLabel(origin, t))
        : quota?.message && e('p', { class: 'muted' }, quota.message),
    (displayed || []).map(row => hostAccountPicker(ctx, row)))
}

function sourcesPage(ctx) {
  const t = ctx.t
  const rows = ctx.data.sources || []
  const views = selectedHostViews(ctx)
  const origin = hostOrigin(ctx)
  const list = e('div', { class: 'stack' })
  const search = input(t('Search data sources', '搜索数据源'), ctx.ui.sourceSearch || '')
  search.classList.add('search')
  search.placeholder = t('Search sources', '搜索数据源')
  const showAll = checkbox(ctx.ui.showAllSources, value => { ctx.update({ ui: { showAllSources: value } }); render() })
  search.addEventListener('input', () => { ctx.update({ ui: { sourceSearch: search.value } }); render() })
  function render() {
    const query = search.value.trim().toLowerCase()
    const scopes = views.length ? views : origin === 'local' ? [{ origin }] : []
    list.replaceChildren(...scopes.map(view => {
      const local = view.origin === 'local'
      const providers = new Map((ctx.data.providers || []).map(row => [row.id, row.name]))
      const available = local ? rows : Object.values(view.sources || {}).map(row => ({
        ...row, name: providers.get(row.provider) || row.provider
      }))
      const shown = available.filter(item => ((local && showAll.checked) ||
        (item.preference?.mode !== 'removed' && (item.detected || item.preference?.mode === 'added'))) &&
        (!query || (item.name + ' ' + item.provider).toLowerCase().includes(query)))
      const grid = e('div', { class: 'source-grid' }, shown.map(row => sourceCard(ctx, row, view)))
      if (!shown.length && (local || view.reading)) grid.append(empty(t('No matching sources.', '没有符合条件的数据源。')))
      if (local) reorderList(grid, visible => {
        const set = new Set(visible)
        let index = 0
        ctx.perform(() => ctx.patch({ providerOrder: rows.map(row => set.has(row.provider) ? visible[index++] : row.provider) }))
      })
      return e('section', { class: 'stack' },
        origin === 'all' && e('h2', {}, hostLabel(view.origin, t)),
        !local && hostNotice(ctx, view), grid)
    }))
  }
  render()
  return [
    heading(t('Data sources', '数据源'), t('CLI detection, provider quotas and capture settings.', '管理 CLI 检测、账户配额和采集设置。'),
      action(ctx, t('Refresh all', '全部刷新'), () => origin === 'local' ? ctx.request('refresh', { kind: 'all' }) : refreshHostView(ctx))),
    e('div', { class: 'control-row' }, hostPicker(ctx), search,
      !origin.startsWith('remote:') && e('label', { class: 'control-row' }, showAll, t('Show full catalog', '显示完整目录'))),
    list
  ]
}

const plans = [
  { kind: 'glm', provider: 'zcode', title: 'GLM Coding Plan', key: true, region: true },
  { kind: 'kimi', provider: 'kimi', title: 'Kimi Membership', key: true, region: true, url: 'https://www.kimi.ai/membership/pricing' },
  { kind: 'opencode', provider: 'opencode', title: 'OpenCode Go / Black', key: true, cookie: true, fields: ['workspace'] },
  { kind: 'minimax', provider: 'minimax', title: 'MiniMax', key: true, cookie: true, region: true, fields: ['group', 'model'] },
  { kind: 'cursor', provider: 'cursor', title: 'Grok Build', cookie: true, url: 'https://grok.com/dashboard' }
]

async function configurePlan(ctx, plan) {
  const t = ctx.t
  const current = await ctx.request('accounts', { action: 'planStatus', kind: plan.kind })
  const options = current.options || {}
  const values = {}
  const fields = []
  if (plan.key) {
    values.authentication = picker(t('Quota authentication', '配额认证方式'), options.authentication || 'automatic',
      [['automatic', t('Automatic', '自动')], ['account', t('Account', '账户')], ['apiKey', t('API key', 'API 密钥')]])
    fields.push(formRow(t('Quota authentication', '配额认证方式'), values.authentication))
  }
  if (plan.region) {
    values.region = picker(t('Plan region', '套餐站点'), options.region || 'global', [['global', t('Global', '国际')], ['cn', t('China', '中国')]])
    fields.push(formRow(t('Plan region', '套餐站点'), values.region))
  }
  for (const name of plan.fields || []) {
    const title = { workspace: t('Workspace ID', '工作区 ID'), group: t('Group ID', '组 ID'), model: t('Model', '模型') }[name]
    values[name] = input(title, options[name] || '')
    fields.push(formRow(title, values[name]))
  }
  const credentialFields = {}
  for (const [id, has, label] of [['apiKey', current.hasAPIKey, t('API key', 'API 密钥')], ['cookie', current.hasCookie, t('Session cookie', '会话 Cookie')]]) {
    if (!(id === 'apiKey' ? plan.key : plan.cookie)) continue
    const literal = input(label, '', 'password')
    literal.placeholder = has ? t('Saved', '已保存') : t('Enter value', '输入凭据')
    const forget = checkbox(false, () => {})
    credentialFields[id] = [literal, forget]
    fields.push(formRow(label, literal))
    if (has) fields.push(formRow(label + ' · ' + t('Forget saved value', '清除已保存的凭据'), forget))
  }
  const result = await ctx.form(t('Configure plan', '配置套餐') + ' · ' + plan.title, fields, () => {
    const answers = { options: Object.fromEntries(Object.entries(values).map(([key, field]) => [key, field.value.trim()])) }
    for (const [key, [field, forget]] of Object.entries(credentialFields)) {
      if (field.value.trim()) answers[key] = field.value.trim()
      else if (forget.checked) answers['clear' + key[0].toUpperCase() + key.slice(1)] = true
    }
    return answers
  })
  if (result) await ctx.request('accounts', { action: 'planConfigure', kind: plan.kind, ...result })
}

async function resetCodex(ctx, profile) {
  const t = ctx.t
  const reading = await ctx.request('reset', { action: 'prepare', profile })
  const reviewID = reading.reviewID
  let consumed = false
  try {
    const confirm = await ctx.confirm(t('Use a Codex reset card?', '使用 Codex 重置卡？'),
      reading.label + ' · ' + t('Available cards', '可用重置卡') + ' ' + reading.availableCredits, t('Continue', '继续'))
    if (!confirm) return
    await ctx.request('reset', { action: 'confirm', reviewID })
    if (!await ctx.confirm(t('Confirm reset', '再次确认重置'),
      t('This will use one reset card for the selected account.', '这将消耗所选账户的一张重置卡。'), t('Use one reset card', '使用一张重置卡'))) return
    const result = await ctx.request('reset', { action: 'redeem', reviewID })
    consumed = true
    ctx.notify(result.message || result.outcome)
  } finally {
    if (!consumed) await ctx.request('reset', { action: 'cancel', reviewID }).catch(() => {})
  }
}

async function profileLogin(ctx, provider, profile) {
  const t = ctx.t
  const descriptor = ctx.data.providers.find(row => row.id === provider)
  if (descriptor.inlineMethods?.includes(profile.loginMethod)) {
    const value = input(t('API key', 'API 密钥'), '', 'password')
    const secret = await ctx.form(t('Sign in with API key', '使用 API 密钥登录'), [formRow(t('API key', 'API 密钥'), value)], () => value.value.trim())
    if (!secret) return
    await ctx.request('accounts', { action: 'login', provider, profile: profile.id, secret })
  } else {
    await ctx.request('accounts', { action: 'login', provider, profile: profile.id })
    ctx.notify(t('Complete sign-in in Terminal, then refresh this account.', '请在终端完成登录，然后刷新该账户。'))
  }
}

async function profileAdd(ctx, provider) {
  const t = ctx.t
  const name = input(t('Account label', '账户名称'))
  name.required = true
  const methods = { native: t('Account login', '账户登录'), apiKey: t('API key', 'API 密钥'), google: t('Google account', 'Google 账户'),
    geminiKey: t('Gemini API key', 'Gemini API 密钥'), gcloud: 'gcloud' }
  const selector = picker(t('Sign-in method', '登录方式'), provider.methods[0], provider.methods.map(key => [key, methods[key] || key]))
  const result = await ctx.form(t('Add account', '添加账户') + ' · ' + provider.name, [
    formRow(t('Account label', '账户名称'), name), formRow(t('Sign-in method', '登录方式'), selector)
  ], () => ({ name: name.value.trim(), loginMethod: selector.value }))
  if (!result) return
  const { profile } = await ctx.request('accounts', { action: 'add', provider: provider.id, ...result })
  if (profile) await profileLogin(ctx, provider.id, profile)
}

function accountCard(ctx, provider, profiles) {
  const t = ctx.t
  const quota = provider.quota
  const active = ctx.data.profiles?.active?.[provider.id]
  const codex = ctx.data.codexAccounts || []
  const multi = provider.id === 'codex' ? codex.filter(row => row.status?.windows?.length).length > 1 || profiles.filter(profile => profile.isSignedIn).length > 1
    : profiles.filter(profile => profile.isSignedIn).length + (!active && quota?.windows?.length ? 1 : 0) > 1
  const defaultLabel = provider.id === 'codex' ? codex.find(row => row.id === 'default')?.label
    : ctx.settings.quotaAccountAliases?.[provider.id]?.default
  const manage = (name, profile) => action(ctx, name, async () => {
    const field = input(t('Display name', '显示名称'), profile?.label || profile?.name || '')
    const renamed = await ctx.form(t('Rename account', '重命名账户'), [formRow(t('Display name', '显示名称'), field)], () => field.value.trim())
    if (renamed !== null) await ctx.request('accounts', { action: 'alias', provider: provider.id, profile: profile?.id || 'default', name: renamed || '-' })
  })
  const controls = [
    provider.accountURL && button(t('Account website', '账户网站'), () => ctx.open(provider.accountURL), 'quiet'),
    provider.managed && action(ctx, t('Add account', '添加账户'), () => profileAdd(ctx, provider)),
    provider.supportsQuota && action(ctx, t('Refresh quota', '刷新配额'), () => ctx.request('refresh', { provider: provider.id, kind: 'quota' }))
  ]
  const rows = [
    e('div', { class: 'row' }, e('div', {},
      e('strong', {}, multi ? (defaultLabel || t('System default', '系统默认')) : provider.name),
      !active && e('span', { class: 'pill' }, t('Current', '当前'))),
    e('div', { class: 'form-actions' },
      provider.managed && active && action(ctx, t('Use', '使用'), () => ctx.request('accounts', { action: 'use', provider: provider.id, profile: 'default' })),
      multi && provider.supportsQuota && manage(t('Rename', '重命名')))),
    ...profiles.map(profile => e('div', { class: 'row' },
      e('div', { class: 'stack' },
        e('strong', {}, multi ? (profile.label || profile.name) : provider.name),
        e('small', { class: 'muted' }, profile.isSignedIn ? t('Signed in', '已登录') : t('Sign-in required', '需要登录'))),
      e('div', { class: 'form-actions' },
        profile.isActive ? e('span', { class: 'pill' }, t('Current', '当前')) :
          action(ctx, t('Use', '使用'), () => ctx.request('accounts', { action: 'use', provider: provider.id, profile: profile.id })),
        action(ctx, t('Sign in', '登录'), () => profileLogin(ctx, provider.id, profile)),
        multi && provider.supportsQuota && manage(t('Rename', '重命名'), profile),
        action(ctx, t('Remove', '移除'), async () => {
          if (await ctx.confirm(t('Remove this account?', '移除此账户？'), profile.label || profile.name, t('Remove', '移除'))) {
            await ctx.request('accounts', { action: 'remove', provider: provider.id, profile: profile.id })
          }
        }, 'quiet'))))
  ]
  return e('section', { class: 'panel stack' },
    e('div', { class: 'panel-header' }, providerTitle(provider.id, provider.name, ctx.settings), e('div', { class: 'form-actions' }, controls)),
    provider.managed && e('div', {}, rows),
    quota?.windows?.length ? quotaWindows(quota, t, ctx.language, ctx.settings.menuBarOptions?.measure)
      : quota?.message && e('p', { class: 'muted' }, quota.message),
    quota?.checkedAt && e('small', { class: 'muted' }, timeLabel(quota.checkedAt, ctx.language)),
    provider.id === 'codex' && e('div', { class: 'stack' }, codex.filter(row => row.availableCredits > 0).map(row =>
      e('div', { class: 'quota-value' },
        e('span', { class: 'muted' }, (multi ? row.label + ' · ' : '') + row.availableCredits + ' ' + t('reset cards', '张重置卡')),
        action(ctx, t('Reset with card…', '使用重置卡…'), () => resetCodex(ctx, row.id))))))
}

function trackingSwitches(ctx, providers, needle) {
  const t = ctx.t
  const hosts = selectedHostViews(ctx)
  const changes = ctx.settings.hostCLISwitches || {}
  const rows = hosts.flatMap(view => {
    const statuses = Object.values(view.sources || view.reading?.sources || {})
    const detected = new Set(statuses.filter(row => row.detected || row.events > 0 || row.executablePath ||
      row.preference?.mode === 'added').map(row => row.provider))
    for (const row of view.reading?.accounts || []) detected.add(row.provider)
    return (ctx.data.providers || []).flatMap(provider => {
      const key = view.origin + '/' + provider.id
      const label = providers.get(provider.id)
      const host = hostLabel(view.origin, t)
      if (!detected.has(provider.id) && !changes[key]) return []
      if (needle && ![label, provider.id, host].some(value => value?.toLowerCase().includes(needle))) return []
      const toggle = (field, title) => e('label', { class: 'quota-value' }, title,
        checkbox(changes[key]?.[field] !== false, value => ctx.perform(() => ctx.patch({ hostCLISwitches: { [key]: { [field]: value } } }))))
      return [e('div', { class: 'row' },
        e('div', { class: 'stack' }, e('strong', {}, label), e('small', { class: 'muted' }, host)),
        e('div', { class: 'form-actions' },
          provider.supportsUsage && toggle('usageEnabled', t('Track tokens', '统计 Token')),
          provider.supportsQuota && toggle('quotaVisible', t('Show quota', '显示配额'))))]
    })
  })
  return rows.length ? panel(t('Usage and quota switches', '用量与配额开关'),
    e('p', { class: 'muted' }, t('Hide a duplicate reading with the quota switch.', '配额重复时，可用开关隐藏其中一条。')), rows) : null
}

function accountsPage(ctx) {
  const t = ctx.t
  const origin = hostOrigin(ctx)
  const search = input(t('Search accounts', '搜索账户'), ctx.ui.accountsSearch || '')
  search.classList.add('search')
  search.placeholder = t('Search accounts and providers', '搜索账户及服务商')
  const grid = e('div', { class: 'stack' })
  const providers = new Map((ctx.data.providers || []).map(row => [row.id, row.name]))
  const remoteViews = selectedHostViews(ctx).filter(row => row.origin !== 'local')
  const hosted = ctx.data.hostedAccounts || []
  function render() {
    const needle = search.value.trim().toLowerCase()
    const switches = trackingSwitches(ctx, providers, needle)
    if (origin !== 'local') {
      const allRows = hosted.concat(remoteViews.flatMap(view => {
        const reading = view.reading
        const defined = new Set((reading?.accounts || []).map(row => row.provider))
        return Object.values(view.sources || {}).filter(row =>
          row.detected && row.preference?.mode !== 'removed' && !defined.has(row.provider)).map(row =>
          ({ provider: row.provider, origin: view.origin, status: { windows: [] } }))
      }))
      const matches = allRows.filter(row => !needle ||
        [providers.get(row.provider), row.provider, row.label, hostLabel(row.origin, t)].some(name => name?.toLowerCase().includes(needle)))
      const counts = new Map()
      for (const row of allRows.filter(row => row.identityKey || row.status.windows?.length)) {
        counts.set(row.provider, (counts.get(row.provider) || 0) + 1)
      }
      const hostHeadings = remoteViews.map(view => {
        const notice = hostNotice(ctx, view)
        return notice && panel(hostLabel(view.origin, t), notice)
      })
      grid.replaceChildren(...[switches, ...hostHeadings].filter(Boolean), ...matches.map(row => {
        const name = providers.get(row.provider) || row.provider
        const host = hostLabel(row.origin, t)
        return e('section', { class: 'panel stack' },
          providerTitle(row.provider, name, ctx.settings),
          e('small', { class: 'muted' }, host + (row.label && counts.get(row.provider) > 1 ? ' · ' + row.label : '')),
          row.quotaVisible === false ? e('p', { class: 'muted' }, t('Quota hidden for this host', '已隐藏此主机的配额'))
            : row.status.windows?.length ? quotaWindows(row.status, t, ctx.language, ctx.settings.menuBarOptions?.measure)
            : e('p', { class: 'muted' }, row.status.message || t('Account details unavailable on this host.', '此主机无法显示账户详情。')),
          hostAccountPicker(ctx, row))
      }))
      if (!switches && !matches.length && !hostHeadings.some(Boolean)) grid.append(empty(t('No matching accounts.', '没有符合条件的账户。')))
      return
    }
    const sections = []
    for (const provider of ctx.data.providers || []) {
      const profiles = (ctx.data.profiles?.profiles || []).filter(profile => profile.provider === provider.id)
      if (!(provider.managed || provider.supportsQuota)) continue
      if (needle && ![provider.name, provider.id, ...profiles.map(profile => profile.label || profile.name)].some(name => name.toLowerCase().includes(needle))) continue
      sections.push(accountCard(ctx, provider, profiles))
      for (const plan of plans.filter(item => item.provider === provider.id)) {
        sections.push(panel(plan.title, e('div', { class: 'form-actions' },
          plan.url && button(t('Membership pricing', '会员套餐'), () => ctx.open(plan.url), 'quiet'),
          action(ctx, t('Configure plan…', '配置套餐…'), () => configurePlan(ctx, plan)),
          action(ctx, t('Refresh quota', '刷新配额'), () => ctx.request('refresh', { provider: plan.provider, kind: 'quota' })))))
      }
    }
    grid.replaceChildren(...[switches, ...sections].filter(Boolean))
    if (!switches && !sections.length) grid.append(empty(t('No matching accounts.', '没有符合条件的账户。')))
  }
  render()
  search.addEventListener('input', () => { ctx.update({ ui: { accountsSearch: search.value } }); render() })
  return [heading(t('Manage accounts', '管理账户'), t('Switch providers and configure plan quotas.', '切换账户并配置套餐配额。'),
    origin !== 'local' && action(ctx, t('Refresh host readings', '刷新主机数据'), () => refreshHostView(ctx))),
    e('div', { class: 'control-row' }, hostPicker(ctx), search), grid]
}

function pollingPanel(ctx) {
  const t = ctx.t
  const available = ctx.data.providers || []
  const origin = hostOrigin(ctx)
  const choice = picker(t('CLI', 'CLI'), ctx.ui.pollingProvider || 'all',
    [['all', t('All CLIs', '所有 CLI')], ...available.map(row => [row.id, row.name])])
  if (origin !== 'local') {
    choice.addEventListener('change', () => ctx.update({ ui: { pollingProvider: choice.value } }, true))
    const details = selectedHostViews(ctx).map(view => {
      const selected = view.reading?.polling?.[choice.value] || {}
      const recommended = view.reading?.defaultPollingSeconds ?? (view.origin === 'local' ? ctx.settings.defaultPollingSeconds : undefined) ?? 900
      const minutes = seconds => seconds === null ? 'off' : String((seconds ?? recommended) / 60)
      const usageField = input(t('Usage interval in minutes', '用量间隔（分钟）'))
      const quotaField = input(t('Quota interval in minutes', '配额间隔（分钟）'))
      usageField.value = minutes(selected.usageSeconds)
      quotaField.value = minutes(selected.quotaSeconds)
      return panel(hostLabel(view.origin, t), hostNotice(ctx, view),
        liveSpeedPreferences(ctx, view.origin, view.reading),
        formRow(t('Token usage · minutes', 'Token 用量 · 分钟'), usageField),
        formRow(t('Account quotas · minutes', '账户配额 · 分钟'), quotaField),
        action(ctx, t('Save intervals', '保存频率'), () => view.origin === 'local'
          ? ctx.patch({ polling: { [choice.value]: { usageSeconds: usageField.value.trim(), quotaSeconds: quotaField.value.trim() } } })
          : ctx.request('remotePolling', { origin: view.origin, provider: choice.value,
            usageMinutes: usageField.value.trim(), quotaMinutes: quotaField.value.trim() }), 'primary'),
        e('div', {class:'form-actions'}, ...[['usage', t('Refresh usage', '刷新用量')], ['quota', t('Refresh quotas', '刷新配额')]].map(([kind, label]) =>
          action(ctx, label, () => ctx.request('refresh', {kind, origin: view.origin, provider: choice.value === 'all' ? undefined : choice.value})))))
    })
    return panel(t('Polling intervals', '检测频率'), formRow(t('Host', '主机'), hostPicker(ctx)), formRow(t('CLI', 'CLI'), choice),
      e('p', { class: 'muted' }, t('Enter minutes or off. Changes are saved on the selected host.', '请输入分钟数或 off。更改会保存到所选主机。')),
      action(ctx, t('Refresh host readings', '刷新主机数据'), () => refreshHostView(ctx)), details)
  }
  const usageField = input(t('Usage interval in minutes', '用量间隔（分钟）'))
  const quotaField = input(t('Quota interval in minutes', '配额间隔（分钟）'))
  const defaultMinutes = (ctx.settings.defaultPollingSeconds ?? 900) / 60
  const value = id => ctx.settings.polling?.[id] || {}
  function reset() {
    const selected = value(choice.value)
    const minutes = seconds => seconds === null ? 'off' : String(seconds === undefined ? defaultMinutes : seconds / 60)
    usageField.value = minutes(selected.usageSeconds)
    quotaField.value = minutes(selected.quotaSeconds)
  }
  choice.addEventListener('change', () => { ctx.update({ ui: { pollingProvider: choice.value } }); reset() })
  reset()
  return panel(t('Polling intervals', '检测频率'),
    formRow(t('Host', '主机'), hostPicker(ctx)),
    formRow(t('CLI', 'CLI'), choice),
    formRow(t('Token usage · minutes', 'Token 用量 · 分钟'), usageField),
    formRow(t('Account quotas · minutes', '账户配额 · 分钟'), quotaField),
    e('p', { class: 'muted' }, t(`Default ${defaultMinutes} minutes. Enter 4.5 or 4"30 for 4 minutes 30 seconds, or off.`,
      `默认 ${defaultMinutes} 分钟。输入 4.5 或 4"30 表示 4 分 30 秒，输入 off 可停用。`)),
    e('div', { class: 'form-actions' },
      action(ctx, t('Save intervals', '保存频率'), () => ctx.patch({ polling: { [choice.value]: {
        usageSeconds: usageField.value.trim(), quotaSeconds: quotaField.value.trim()
      } } }), 'primary'),
      ...[['all', t('Refresh both now', '全部立即刷新')], ['usage', t('Refresh usage', '刷新用量')], ['quota', t('Refresh quotas', '刷新配额')]].map(([kind, label]) =>
        action(ctx, label, () => ctx.request('refresh', { kind, provider: choice.value === 'all' ? undefined : choice.value })))))
}

function appearancePanel(ctx) {
  const t = ctx.t
  const theme = [['system', t('Follow system', '跟随系统')], ['light', t('Light', '浅色')], ['dark', t('Dark', '深色')]]
  const material = [['standard', t('Standard', '标准')], ['glass', t('Glass', '毛玻璃')], ['clearGlass', t('Clear Glass', '更透明的玻璃')]]
  const p = ctx.settings
  return panel(t('Appearance', '外观'),
    selectRow(t('Language', '语言'), p.language || 'english', [['english', 'English'], ['simplifiedChinese', '简体中文'], ['system', t('Follow system', '跟随系统')]], preference(ctx, 'language')),
    selectRow(t('Window theme', '主窗口主题'), p.theme === 'glass' ? 'system' : p.theme || 'system', theme, preference(ctx, 'theme')),
    selectRow(t('Window material', '主窗口材质'), p.surfaceAppearance?.app || 'standard', material, value => ctx.perform(() => ctx.patch({ surfaceAppearance: { app: value } }))),
    selectRow(t('Tray theme', '托盘主题'), p.menuTheme || 'system', theme, preference(ctx, 'menuTheme')),
    selectRow(t('Tray material', '托盘材质'), p.surfaceAppearance?.menu || 'standard', material, value => ctx.perform(() => ctx.patch({ surfaceAppearance: { menu: value } }))),
    selectRow(t('Provider icons', '服务商图标'), p.logoStyle || 'official',
      [['official', t('Official', '官方色调')], ['monochrome', t('Monochrome', '单色')]], preference(ctx, 'logoStyle')),
    selectRow(t('App icon', '应用图标'), p.appIcon || 'light',
      [['light', t('Ceramic (Light)', '陶瓷玻璃（浅色）')], ['dark', t('Liquid Glass (Dark)', '液态玻璃（深色）')]], preference(ctx, 'appIcon')),
    toggleRow(t('Show system tray icon', '显示系统托盘图标'), p.showMenuBar !== false, preference(ctx, 'showMenuBar')),
    toggleRow(t('Show in the taskbar', '在任务栏显示'), p.showDock !== false, preference(ctx, 'showDock')),
    selectRow(t('Overview calendar span', '概览活动日历范围'), p.calendarMonths || 5,
      Array.from({ length: 10 }, (_, index) => [String(index + 3), t((index + 3) + ' months', (index + 3) + ' 个月')]),
      value => ctx.perform(() => ctx.patch({ calendarMonths: Number(value) }))))
}

function liveSpeedPreferences(ctx, origin = 'local', reading) {
  const t = ctx.t
  const settings = origin === 'local' ? ctx.settings : reading
  const recommended = settings?.defaultLiveSpeedSeconds ?? 15
  const format = seconds => seconds % 3 ? Math.floor(seconds / 60) + '"' + String(seconds % 60).padStart(2, '0') : String(seconds / 60)
  const interval = input(t('Update interval in minutes', '更新间隔（分钟）'), format(settings?.liveSpeedSeconds ?? recommended))
  const save = liveMinutes => origin === 'local' ? ctx.patch({liveSpeedSeconds: liveMinutes})
    : ctx.request('remotePolling', {origin, liveMinutes})
  return panel(t('Live CLI output updates', 'CLI 实时输出更新'),
    formRow(t('Update interval · minutes', '更新间隔 · 分钟'), interval),
    e('p', {class:'muted'}, t(`Enter 0.25–10 minutes. This host defaults to ${format(recommended)} min.`,
      `可设为 0.25–10 分钟。本主机默认 ${format(recommended)} 分钟。`)),
    e('div', {class:'form-actions'},
      action(ctx, t('Save interval', '保存频率'), () => save(interval.value.trim())),
      action(ctx, t('Use default', '恢复默认'), () => save(null))))
}

function layoutPanel(ctx) {
  const t = ctx.t
  const options = ctx.settings.dashboardOptions || {}
  const scope = ctx.ui.layoutScope || 'overall'
  const layout = options[scope] || {}
  const order = [...new Set([...(layout.sectionOrder || []), ...layouts[scope]])].filter(key => layouts[scope].includes(key))
  const hidden = new Set(layout.hiddenSections || [])
  const labels = sectionLabels(ctx.language)
  const edit = fields => ctx.perform(() => ctx.patch({ dashboardOptions: { [scope]: fields } }))
  const rows = e('div', {}, order.map(id => e('div', { class: 'row', 'data-sort-id': id },
    e('label', { class: 'control-row' }, checkbox(!hidden.has(id), visible => {
      if (visible) hidden.delete(id); else hidden.add(id)
      edit({ hiddenSections: [...hidden] })
    }), labels[id] || id),
    picker(t('Width of ' + labels[id], labels[id] + '宽度'), layout.sectionWidths?.[id] || 'automatic',
      sectionWidthChoices(t), width => edit({ sectionWidths: { [id]: width === 'automatic' ? null : width } })),
    e('button', { class: 'button quiet icon-only', draggable: true, 'data-drag': 'true', 'aria-label': t('Drag to reorder', '拖动以排序') }, '≡'))))
  reorderList(rows, sectionOrder => edit({ sectionOrder }))
  return panel(t('Dashboard layout', '仪表盘布局'),
    toggleRow(t('Use custom dashboard layout', '使用自定义布局'), options.enabled === true,
      value => ctx.perform(() => ctx.patch({ dashboardOptions: { enabled: value } }))),
    toggleRow(t('Fit activity calendar to window', '活动日历随窗口调整'), ctx.ui.adaptiveActivity !== false, value => {
      ctx.update({ ui: { adaptiveActivity: value } }, true)
      ctx.reload().catch(ctx.error)
    }),
    selectRow(t('Dashboard', '仪表盘'), scope, [['overall', t('All CLIs', '全部 CLI')], ['provider', t('Individual CLI', '单个 CLI')]],
      value => ctx.update({ ui: { layoutScope: value } }, true)),
    selectRow(t('Density', '密度'), layout.density || 'comfortable',
      [['comfortable', t('Comfortable', '宽松')], ['compact', t('Compact', '紧凑')]], value => edit({ density: value })),
    selectRow(t('Columns', '栏数'), layout.columns || 'automatic',
      [['automatic', t('Automatic', '自动')], ['single', t('One', '单栏')], ['double', t('Two', '双栏')]], value => edit({ columns: value })),
    rows)
}

function trayPanel(ctx) {
  const t = ctx.t
  const menu = ctx.settings.menuBarOptions || {}
  const sections = menu.tokenDisplay || {}
  const providers = ctx.data.providers || []
  const ids = providers.map(provider => provider.id)
  const visible = new Set(menu.visibleProviders || ids)
  const statusEnabled = (menu.showStatusQuota ?? menu.showPlanQuota) !== false
  const label = menu.label === 'quota' && !statusEnabled ? 'iconOnly' : menu.label || 'quota'
  const checked = new Set(menu.statusQuotaProviders ?? ctx.data.statusQuotaProviderIDs ?? [])
  return panel(t('System tray', '系统托盘'),
    toggleRow(t('Show plan quotas', '显示套餐配额'), menu.showPlanQuota !== false, menuPreference(ctx, 'showPlanQuota')),
    toggleRow(t('Show live CLI output speed', '显示 CLI 实时输出速度'), menu.showLiveSpeed === true, menuPreference(ctx, 'showLiveSpeed')),
    selectRow(t('Preferred quota window', '优先显示的配额周期'), menu.quotaWindowPreference || 'fiveHour',
      [['fiveHour', t('5 hours', '5 小时')], ['other', t('Other periods', '其他周期')]], menuPreference(ctx, 'quotaWindowPreference')),
    selectRow(t('Tray tooltip', '托盘提示'), label, [
      ['iconOnly', t('Icon only', '仅图标')], ['spendTotal', t('All-time cost', '累计费用')], ['quota', t('Account quota', '账户配额')]
    ], value => ctx.perform(() => ctx.patch({ menuBarOptions: value === 'quota' ? { label: value, showStatusQuota: true } : { label: value } }))),
    selectRow(t('Tooltip text layout', '托盘提示文字布局'), menu.textLayout || 'single',
      [['single', t('Single line', '单行')], ['double', t('Two lines', '双行')]], menuPreference(ctx, 'textLayout')),
    label === 'quota' ? e('div', {},
      heading(t('Quotas in the tray tooltip', '托盘提示中显示的配额')),
      providers.filter(p => p.supportsQuota).map(p => toggleRow(p.statusQuotaName || p.id, checked.has(p.id), included => {
        if (included) checked.add(p.id); else checked.delete(p.id)
        menuPreference(ctx, 'statusQuotaProviders')([...checked])
      }))) : null,
    selectRow(t('Quota layout', '配额布局'), menu.density || 'compact', [['compact', t('Compact', '精简')], ['detailed', t('Detailed', '详细')]], menuPreference(ctx, 'density')),
    selectRow(t('Quota sort', '配额排序'), menu.order || 'configured', [['configured', t('Custom', '自定义')], ['mostUsed', t('Most used', '已用最多')],
      ['nearestReset', t('Next reset', '最早重置')], ['name', t('Name', '名称')]], menuPreference(ctx, 'order')),
    ...[['cards', t('Summary cards', '用量卡片')], ['heatmap', t('Activity calendar', '活动日历')], ['trend', t('Token trend', '用量趋势')],
      ['models', t('Top models', '模型排行')]].map(([id, label]) =>
      toggleRow(label, sections[id] !== false, value => menuPreference(ctx, 'tokenDisplay')({ [id]: value }))),
    selectRow(t('Tray calendar span', '托盘活动日历范围'), ctx.settings.menuCalendarMonths ?? ctx.settings.calendarMonths ?? 5,
      Array.from({ length: 10 }, (_, i) => [i + 3, t(`${i + 3} months`, `${i + 3} 个月`)]),
      value => ctx.perform(() => ctx.patch({ menuCalendarMonths: Number(value) }))),
    e('details', {}, e('summary', {}, t('Tracked providers', '托盘显示的服务商')),
      providers.filter(p => p.supportsQuota).map(p => toggleRow(p.name, visible.has(p.id), included => {
        if (included) visible.add(p.id); else visible.delete(p.id)
        menuPreference(ctx, 'visibleProviders')([...visible])
      }))))

}

function maintenance(ctx) {
  const t = ctx.t
  const p = ctx.settings
  const feed = input(t('HTTPS update URL', 'HTTPS 更新网址'), p.updateManifestURL || '')
  feed.placeholder = 'https://'
  const children = [
    panel(t('Terminal and data', '终端和数据'),
      e('div', { class: 'form-actions' },
        action(ctx, t('Install Terminal command', '安装终端命令'), async () => ctx.notify((await ctx.command('installTerminal')).path)),
        action(ctx, t('Import…', '导入…'), () => ctx.transfer('import')),
        action(ctx, t('Export…', '导出…'), () => ctx.transfer('export')))),
    panel(t('App updates', '应用更新'),
      e('div', { class: 'quota-value' }, e('span', { class: 'mono muted' }, 'v' + ctx.system.version),
        button(t('GitHub Releases', 'GitHub 发行页'), () => ctx.open('https://github.com/ReFac/All-Token-Usage/releases'), 'quiet')),
      toggleRow(t('Automatically install supported updates', '自动安装支持的更新'), p.installUpdatesAutomatically === true, preference(ctx, 'installUpdatesAutomatically')),
      e('div', { class: 'form-actions' },
        action(ctx, t('Check for updates', '检查更新'), async () => {
          const update = await ctx.command('update', 'check')
          if (!update) ctx.notify(t('You’re using the latest version.', '当前已是最新版本。'))
          else if (update.missingInstallerFor) {
            ctx.notify(t(`Release v${update.version} has no verified desktop installer for ${update.missingInstallerFor}.`,
              `v${update.version} 没有适用于 ${update.missingInstallerFor} 的已验证桌面安装包。`))
          } else if (update.signed && ctx.system.packaged) {
            if (await ctx.confirm(t('Install update?', '安装更新？'), 'v' + update.version, t('Install and restart', '安装并重启'))) {
              const result = await ctx.command('update', 'install')
              if (result.manual) ctx.notify(t('The verified installer is ready in the opened folder.', '安装包已验签，可在打开的目录中安装。'))
            }
          } else ctx.open(update.url)
        })),
      e('details', {}, e('summary', {}, t('Custom release notice', '自定义版本通知')),
        formRow(t('HTTPS update URL', 'HTTPS 更新网址'), feed),
        action(ctx, t('Save URL', '保存网址'), () => ctx.patch({ updateManifestURL: feed.value.trim() || null })))),
    panel(t('Account controls', '账户设置'),
      selectRow(t('Claude account switching', 'Claude 账户切换'), p.claudeSwitchPreference || 'ask',
        [['ask', t('Ask', '询问')], ['nextLaunch', t('Next launch', '下次启动')]], preference(ctx, 'claudeSwitchPreference')))]
  return children
}

function settingsPage(ctx) {
  const t = ctx.t
  const current = ctx.ui.settingsSection || 'general'
  const sections = [
    ['general', t('General', '通用'), () => [appearancePanel(ctx), ...maintenance(ctx)]],
    ['layout', t('Layout', '布局'), () => [layoutPanel(ctx)]],
    ['polling', t('Polling', '检测频率'), () => [hostOrigin(ctx) === 'local' && liveSpeedPreferences(ctx), pollingPanel(ctx)]],
    ['tray', t('Tray', '托盘'), () => [trayPanel(ctx)]]
  ]
  const search = input(t('Search settings', '搜索设置'), '', 'search')
  search.placeholder = t('Search settings', '搜索设置')
  const results = e('div', { class: 'stack settings-search-results' })
  const grid = e('div', { class: 'settings-grid' }, (sections.find(([id]) => id === current) || sections[0])[2]())
  const indexed = [
    ['general', t('Appearance', '外观'), t('language theme material glass icon calendar months', '语言 主题 材质 玻璃 图标 活动日历 月份')],
    ['general', t('Terminal and data', '终端和数据'), t('import export installation files', '导入 导出 安装 文件')],
    ['general', t('App updates', '应用更新'), t('GitHub release automatic download', '发布 版本 自动 下载')],
    ['general', t('Account controls', '账户设置'), t('login Claude account switching', '登录 账号 切换')],
    ['layout', t('Dashboard layout', '仪表盘布局'), t('overview sections columns activity calendar fit', '概览 排版 模块 栏数 活动日历')],
    ['polling', t('Live CLI output updates', 'CLI 实时输出更新'), t('output token speed interval', 'Token 输出速度 测速 检测频率')],
    ['polling', t('Polling intervals', '检测频率'), t('usage quota refresh SSH remote host', '用量 配额 刷新 远程 主机')],
    ['tray', t('System tray', '系统托盘'), t('menu bar plans tokens quota speed sorting calendar', '菜单栏 套餐 配额 Token 速度 排序 日历')],
  ]
  const jump = (id, label) => {
    ctx.update({ ui: { settingsSection: id } }, true)
    requestAnimationFrame(() => {
      const target = [...document.querySelectorAll('.settings-grid h2')].find(node => node.textContent === label)
      if (!target) return
      target.tabIndex = -1
      target.focus({ preventScroll: true })
      target.scrollIntoView({ block: 'start' })
    })
  }
  search.addEventListener('input', () => {
    const query = search.value.trim().toLocaleLowerCase(ctx.language)
    const matched = query ? indexed.filter(([, label, terms]) =>
      query.split(/\s+/).every(word => (label + ' ' + terms).toLocaleLowerCase(ctx.language).includes(word))) : []
    results.replaceChildren(...matched.map(([id, label]) => button(label, () => jump(id, label), 'quiet')))
    if (query && !matched.length) results.append(empty(t('No settings match.', '没有匹配的设置。')))
  })
  return [
    heading(t('Settings', '设置'), t('Configure collection, layout and appearance.', '管理数据采集、布局和外观。')),
    search, results,
    e('div', { class: 'segmented' }, sections.map(([id, name]) => button(name,
      () => ctx.update({ ui: { settingsSection: id } }, true), '', { 'aria-pressed': id === current ? 'true' : 'false' }))),
    grid
  ]
}

function remotePage(ctx) {
  const t = ctx.t
  const hostField = input(t('SSH alias or user@host', 'SSH 别名或 user@host'))
  hostField.placeholder = 'user@host'
  const discovered = e('div', { class: 'stack' })
  const choose = value => { hostField.value = value; hostField.focus() }
  const card = panel(t('Connect a host', '添加主机'),
    formRow(t('SSH alias or user@host', 'SSH 别名或 user@host'), hostField),
    e('div', { class: 'form-actions' },
      action(ctx, t('Discover aliases', '读取 SSH 别名'), async () => {
        const aliases = await ctx.request('ssh', { action: 'discover' })
        discovered.replaceChildren(...(Array.isArray(aliases) ? aliases : []).map(name =>
          button(typeof name === 'string' ? name : name.destination, () => choose(typeof name === 'string' ? name : name.destination))))
        if (!discovered.children.length) discovered.append(empty(t('No saved SSH aliases.', '没有已保存的 SSH 别名。')))
      }, '', false),
      action(ctx, t('Open SSH terminal', '打开 SSH 终端'), () => ctx.command('sshTerminal', hostField.value.trim())),
      action(ctx, t('Connect and deploy', '连接并部署'), () => ctx.request('ssh', { action: 'add', host: hostField.value.trim() }), 'primary')),
    discovered)
  return [
    heading(t('Remote hosts', '远程主机'), t('Connect using your OpenSSH configuration and deploy the collector.', '使用本机 OpenSSH 配置连接并部署采集器。')),
    card,
    panel(t('Saved hosts', '已保存的主机'),
      (ctx.data.hosts || []).map(row => e('div', { class: 'row' },
        e('div', { class: 'stack' }, e('strong', { class: 'mono' }, row.destination), e('small', { class: 'muted' }, row.status || '—')),
        e('div', { class: 'form-actions' },
          action(ctx, t('Refresh', '刷新'), () => ctx.request('ssh', { action: 'scan', host: row.destination })),
          action(ctx, t('Redeploy', '重新部署'), () => ctx.request('ssh', { action: 'deploy', host: row.destination })),
          action(ctx, t('Remove', '移除'), () => ctx.request('ssh', { action: 'remove', host: row.destination }), 'quiet')))),
      !ctx.data.hosts?.length && empty(t('No saved hosts.', '尚无远程主机。')))
  ]
}

function pricingPage(ctx) {
  const t = ctx.t
  const list = e('div', { class: 'stack' })
  const render = result => {
    if (!list.isConnected) return
    const sources = result.sources || []
    const rows = Array.isArray(sources) ? sources : Object.entries(sources).map(([name, url]) => ({ name, url }))
    list.replaceChildren(...rows.map(source => e('div', { class: 'row' },
      e('div', { class: 'stack' }, e('strong', {}, source.id === 'cursor' ? 'Grok Build' : source.name || source.provider),
        source.updatedAt && e('small', { class: 'muted' }, timeLabel(source.updatedAt, ctx.language))),
      source.url && button(t('Official rates', '官方价格'), () => ctx.open(source.url), 'quiet'))))
    if (!list.children.length) list.append(empty(t('No pricing sources have been loaded.', '尚未加载价格来源。')))
  }
  ctx.request('pricing', { action: 'list' }).then(render).catch(ctx.error)
  return [
    heading(t('Official pricing', '官方价格'), t('API-equivalent estimates use published model prices.', '按公开 API 售价估算模型费用。'),
      button(t('Refresh prices', '刷新价格'), () => ctx.perform(async () => render(await ctx.request('pricing', { action: 'refresh' })), false))),
    panel(t('Pricing sources', '价格来源'),
      e('p', {class:'muted'}, t('DeepSeek estimates use the published peak tariff. MiMo uses international real-time USD rates.',
        'DeepSeek 按官网峰时价格估算。MiMo 使用国际站实时 API 美元价格。')),
      toggleRow(t('Refresh prices automatically', '自动刷新价格'), ctx.settings.refreshPricesAutomatically !== false, preference(ctx, 'refreshPricesAutomatically')),
      list)
  ]
}

export function renderManagement(root, page, ctx) {
  const render = { sources: sourcesPage, accounts: accountsPage, settings: settingsPage, remote: remotePage, pricing: pricingPage }[page]
  root.replaceChildren(e('div', { class: 'page', 'data-page': page }, render(ctx)))
}
import { hostAccountPicker, hostLabel, hostNotice, hostOrigin, hostPicker, refreshHostView, selectedHostViews } from './host-ui.js'
