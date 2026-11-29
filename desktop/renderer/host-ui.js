import { element as e, formRow, picker } from './dom.js'

export function hostLabel(origin, t) {
  if (origin === 'local') return t('This computer', '本机')
  if (origin === 'all') return t('All hosts', '所有主机')
  return origin.replace(/^remote:/, '')
}

export function hostOrigin(ctx, surface = 'settings') {
  const origin = ctx.settings.hostViewOrigins?.[surface]
  return origin === 'all' || ctx.data.hosts?.some(host => origin === 'remote:' + host.destination)
    ? origin : 'local'
}

export function hostPicker(ctx, surface = 'settings') {
  const origins = ['local', 'all', ...(ctx.data.hosts || []).map(host => 'remote:' + host.destination)]
  return picker(ctx.t('Host', '主机'), hostOrigin(ctx, surface), origins.map(origin => [origin, hostLabel(origin, ctx.t)]),
    value => ctx.perform(() => ctx.patch({ hostViewOrigins: { [surface]: value } })))
}

export function selectedHostViews(ctx, surface = 'settings') {
  const origin = hostOrigin(ctx, surface)
  return (ctx.data.hostViews || []).filter(view => origin === 'all' || origin === view.origin)
}

export function refreshHostView(ctx, surface = 'settings') {
  const origin = hostOrigin(ctx, surface)
  const remote = ctx.request('hostSettings', { origin, refresh: true })
  return origin === 'all' ? Promise.all([remote, ctx.request('refresh', { kind: 'quota' })]) : remote
}

export function hostAccountPicker(ctx, row) {
  if (!(row.availableHosts?.length >= 2)) return null
  const label = ctx.t('Use data from', '使用此主机的数据')
  const hostChoices = row.availableHosts.map(origin => [origin, hostLabel(origin, ctx.t)])
  return formRow(label, picker(label, row.origin, hostChoices, value => ctx.perform(() =>
    ctx.patch({ quotaAccountHostPreferences: { [row.id]: value } }))))
}

export function hostNotice(ctx, view) {
  const t = ctx.t
  if (view.error && view.error !== 'Connected') return e('p', { class: 'muted' },
    t('Could not refresh this host.', '无法刷新此主机。') +
      (view.reading ? t(' Showing its last reading.', '正在显示上次读取的数据。') : ''))
  if (!view.reading) return e('p', { class: 'muted' }, t('Host settings have not been read yet.', '尚未读取此主机的设置。'))
  return null
}
