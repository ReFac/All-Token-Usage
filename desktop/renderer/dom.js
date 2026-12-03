export function element(tag, attributes = {}, ...children) {
  const node = document.createElement(tag)
  for (const [key, value] of Object.entries(attributes)) {
    if (value === undefined || value === null || value === false) continue
    if (key === 'class') node.className = value
    else if (key === 'text') node.textContent = value
    else if (key.startsWith('on')) node.addEventListener(key.slice(2), value)
    else if (key === 'checked' || key === 'disabled' || key === 'draggable' || key === 'value') node[key] = value
    else node.setAttribute(key, value === true ? '' : value)
  }
  for (const child of children.flat(Infinity)) {
    if (child != null && child !== false) node.append(child instanceof Node ? child : document.createTextNode(String(child)))
  }
  return node
}

export function button(label, action, style = '', extra = {}) {
  return element('button', { type: 'button', class: 'button ' + style, onclick: action, ...extra }, label)
}

export function heading(title, subtitle, ...actions) {
  return element('header', { class: 'page-head' },
    element('div', {}, element('h1', {}, title), subtitle && element('p', { class: 'muted' }, subtitle)),
    actions.length && element('div', { class: 'form-actions' }, actions))
}

export function panel(title, ...content) {
  return element('section', { class: 'panel' }, title && element('h2', {}, title), content)
}

export function formRow(label, control) {
  return element('label', { class: 'form-row' }, element('span', {}, label), control)
}

export function picker(label, value, options, change) {
  const field = element('select', { 'aria-label': label, onchange: event => change?.(event.target.value) },
    options.map(([id, name]) => element('option', { value: id }, name)))
  field.value = value
  return field
}

export function checkbox(value, change) {
  return element('input', { type: 'checkbox', checked: value === true, onchange: event => change(event.target.checked) })
}

export function input(label, value = '', type = 'text') {
  return element('input', { type, value, 'aria-label': label })
}

export function empty(text) { return element('p', { class: 'empty' }, text) }

const numberFormats = new Map()
const usdFormats = new Map()
const compactTokenFormats = new Map()
const dateFormats = new Map()

export function timeLabel(value, language) {
  const date = new Date(value)
  if (!value || Number.isNaN(date.getTime())) return '—'
  if (!dateFormats.has(language)) dateFormats.set(language, new Intl.DateTimeFormat(language, { dateStyle: 'medium', timeStyle: 'short' }))
  return dateFormats.get(language).format(date)
}

export function number(value, language) {
  if (!Number.isFinite(value)) return '—'
  if (!numberFormats.has(language)) numberFormats.set(language, new Intl.NumberFormat(language, { maximumFractionDigits: 1 }))
  return numberFormats.get(language).format(value)
}

export function usd(value, language) {
  if (!Number.isFinite(value)) return '—'
  if (!usdFormats.has(language)) {
    usdFormats.set(language, new Intl.NumberFormat(language, {
      style: 'currency', currency: 'USD', currencyDisplay: 'narrowSymbol',
      minimumFractionDigits: 2, maximumFractionDigits: 2
    }))
  }
  return usdFormats.get(language).format(value)
}

export function compactTokens(value, maximumFractionDigits = 1) {
  if (!Number.isFinite(value)) return '—'
  if (!compactTokenFormats.has(maximumFractionDigits)) {
    compactTokenFormats.set(maximumFractionDigits, new Intl.NumberFormat('en-US', { notation: 'compact', maximumFractionDigits }))
  }
  return compactTokenFormats.get(maximumFractionDigits).format(value)
}

export function quotaWindows(row, t, language, measure = 'used') {
  const remaining = measure === 'remaining'
  return element('div', { class: 'stack' }, (row?.windows || []).map(window => {
    const used = Number.isFinite(window.usedPercent) ? Math.min(100, Math.max(0, window.usedPercent)) : null
    const percentage = used === null ? null : remaining ? 100 - used : used
    const secondary = used === null ? '—' : number(remaining ? used : 100 - used, language) + '%'
    const fill = element('div', { class: 'progress-value' })
    fill.style.width = (percentage || 0) + '%'
    const windowName = window.name?.replace('Cursor Models', t('Grok Build Models', 'Grok Build 模型'))
    return element('div', { class: 'quota-window' },
      element('div', { class: 'quota-value' },
        element('strong', {}, windowName), element('strong', { class: 'mono' }, percentage === null ? '—' : number(percentage, language) + '%')),
      element('div', { class: 'progress-track', role: 'progressbar', 'aria-label': windowName, 'aria-valuenow': percentage, 'aria-valuemax': 100 }, fill),
      element('div', { class: 'quota-value muted' },
        element('small', {}, (remaining ? t('Used', '已用') : t('Remaining', '剩余')) + ' ' + secondary),
        window.resetsAt && element('small', {}, timeLabel(window.resetsAt, language))))
  }))
}

export function reorderList(container, save) {
  let origin
  let initial = []
  container.addEventListener('dragstart', event => {
    const grip = event.target.closest('[data-drag]')
    const item = grip?.closest('[data-sort-id]')
    if (item?.parentElement !== container) return
    origin = item
    initial = [...container.children]
    event.dataTransfer.effectAllowed = 'move'
    event.dataTransfer.setData('text/plain', origin.dataset.sortId)
    event.dataTransfer.setDragImage(origin, Math.min(140, origin.offsetWidth / 2), 24)
    origin.classList.add('dragging')
  })
  container.addEventListener('dragover', event => {
    if (!origin) return
    event.preventDefault()
    let target = event.target.closest('[data-sort-id]')
    while (target && target.parentElement !== container) target = target.parentElement?.closest('[data-sort-id]')
    if (!target || target === origin || target.parentElement !== container) return
    const children = [...container.children]
    if (children.indexOf(origin) < children.indexOf(target)) target.after(origin)
    else target.before(origin)
  })
  container.addEventListener('drop', event => {
    if (!origin) return
    event.preventDefault()
    origin.classList.remove('dragging')
    origin = undefined
    const order = [...container.children].map(child => child.dataset.sortId)
    if (order.some((value, index) => value !== initial[index]?.dataset.sortId)) save(order)
  })
  container.addEventListener('dragend', () => {
    if (!origin) return
    origin.classList.remove('dragging')
    origin = undefined
    container.replaceChildren(...initial)
  })
}
