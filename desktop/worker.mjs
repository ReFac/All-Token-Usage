import { spawn } from 'node:child_process'
import { createInterface } from 'node:readline'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'

const sourceRuntime = fileURLToPath(new URL('../remote/', import.meta.url))

export function collectorCommand(packaged, args = []) {
  const runtime = packaged ? join(process.resourcesPath, 'remote') : sourceRuntime
  const entry = packaged
    ? join(process.resourcesPath, 'collector', process.platform === 'win32' ? 'token-usage-bridge.exe' : 'token-usage-bridge')
    : process.env.ALL_TOKEN_USAGE_PYTHON || (process.platform === 'win32' ? 'python' : 'python3')
  return {
    entry,
    args: packaged ? args : [join(runtime, 'desktop_bridge.py'), ...args],
    env: { ...process.env, PYTHONUTF8: '1', TOKEN_USAGE_RUNTIME_DIR: runtime }
  }
}

export function terminalCommand(packaged, args = []) {
  const name = process.platform === 'win32' ? 'token-usage.exe' : 'token-usage'
  const runtime = packaged ? join(process.resourcesPath, 'remote') : sourceRuntime
  const entry = packaged
    ? join(process.resourcesPath, 'collector', name)
    : fileURLToPath(new URL('../terminal/target/release/' + name, import.meta.url))
  const env = { ...process.env, PYTHONUTF8: '1', TOKEN_USAGE_RUNTIME_DIR: runtime }
  if (!packaged) {
    env.TOKEN_USAGE_CLI_BACKEND = join(runtime, 'token_usage.py')
    env.TOKEN_USAGE_PYTHON = process.env.ALL_TOKEN_USAGE_PYTHON || (process.platform === 'win32' ? 'python' : 'python3')
  }
  return { entry, args, env }
}

export class CollectorWorker {
  #packaged
  #pending = new Map()
  #next = 0
  #child
  #releaseWhenIdle = false

  constructor(packaged) {
    this.#packaged = packaged
  }

  request(method, params, timeout = 45_000) {
    this.#releaseWhenIdle = false
    const id = ++this.#next
    const line = JSON.stringify({ id, method, params })
    if (Buffer.byteLength(line, 'utf8') > 256_000) {
      return Promise.reject(new Error('The request is too large.'))
    }
    const child = this.#child ?? this.#start()
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.#pending.delete(id)
        reject(new Error('The collector did not respond in time.'))
        if (this.#pending.size === 0 && child === this.#child) this.close()
      }, timeout)
      this.#pending.set(id, { resolve, reject, timer })
      child.stdin.write(line + '\n', error => {
        if (error) this.#finish(id, { error: 'The collector is unavailable.' })
      })
    })
  }

  #start() {
    const command = collectorCommand(this.#packaged)
    const child = spawn(command.entry, command.args, {
      env: command.env, shell: false, windowsHide: true, stdio: ['pipe', 'pipe', 'ignore']
    })
    this.#child = child
    child.stdin.on('error', () => {})
    child.once('error', () => this.#disconnected(child))
    child.once('exit', () => this.#disconnected(child))
    const lines = createInterface({ input: child.stdout, crlfDelay: Infinity })
    lines.on('line', line => {
      if (this.#child !== child || line.length > 32_000_000) return
      try {
        const message = JSON.parse(line)
        this.#finish(message.id, message)
      } catch {
        this.#disconnected(child)
      }
    })
    return child
  }

  #finish(id, message) {
    const pending = this.#pending.get(id)
    if (!pending) return
    this.#pending.delete(id)
    clearTimeout(pending.timer)
    if (typeof message.error === 'string') pending.reject(new Error(message.error))
    else pending.resolve(message.result)
    if (this.#releaseWhenIdle && !this.#pending.size) this.close()
  }

  #disconnected(child) {
    if (child !== this.#child) return
    this.close()
  }

  closeWhenIdle() {
    if (this.#pending.size) this.#releaseWhenIdle = true
    else this.close()
  }

  close() {
    this.#releaseWhenIdle = false
    const child = this.#child
    this.#child = undefined
    if (child) child.kill()
    for (const id of this.#pending.keys()) this.#finish(id, { error: 'The collector stopped.' })
  }
}
