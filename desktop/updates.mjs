import { execFile, spawn } from 'node:child_process'
import { randomUUID } from 'node:crypto'
import { chmod, copyFile, lstat, mkdir, mkdtemp, rename, rm } from 'node:fs/promises'
import { basename, dirname, isAbsolute, join } from 'node:path'
import { terminalCommand } from './worker.mjs'

export function desktopAsset() {
  if (!['x64', 'arm64'].includes(process.arch)) return null
  if (process.platform === 'win32') return 'All-Token-Usage-windows-' + process.arch + '.exe'
  if (process.platform === 'linux') {
    return 'All-Token-Usage-ubuntu-' + process.arch + (process.env.APPIMAGE ? '.AppImage' : '.deb')
  }
  return null
}

function runRelease(packaged, args, input) {
  const command = terminalCommand(packaged, ['__release', ...args])
  return new Promise((resolve, reject) => {
    const child = execFile(command.entry, command.args, {
      env: command.env, windowsHide: true, timeout: 360_000, maxBuffer: 2_000_000
    }, (error, stdout, stderr) => {
      if (error) return reject(new Error(stderr.trim() || 'The release verifier is unavailable.'))
      try { resolve(stdout.trim() ? JSON.parse(stdout) : null) } catch {
        reject(new Error('The release verifier returned an invalid response.'))
      }
    })
    child.stdin.on('error', () => {})
    child.stdin.end(JSON.stringify(input ?? null))
  })
}

export function releaseClient(packaged, run = (args, input) => runRelease(packaged, args, input), assetName = desktopAsset()) {
  return {
    checkRelease(current) {
      return run(['desktop', current, assetName || 'none'])
    },
    async checkNotice(address, current) {
      const result = await run(['check', current], address)
      return result && { version: result.version, url: result.url, signed: false }
    },
    async stageRelease(release, directory) {
      if (!assetName || release?.asset?.name !== assetName || !release.signature) {
        throw new Error('A signed installer for this platform is unavailable.')
      }
      const parent = join(directory, 'Updates')
      await mkdir(parent, { recursive: true, mode: 0o700 })
      const staging = await mkdtemp(join(parent, 'verified-'))
      const output = join(staging, assetName)
      try {
        await run(['archive', release.version, assetName, output])
        return output
      } catch (error) {
        await rm(staging, { recursive: true, force: true })
        throw error
      }
    }
  }
}

export async function launchDetached(executable, args, environment, windowsHide = false) {
  await new Promise((resolve, reject) => {
    const process = spawn(executable, args, {
      detached: true, stdio: 'ignore', env: environment, shell: false, windowsHide
    })
    process.once('error', reject)
    process.once('spawn', () => {
      process.unref()
      resolve()
    })
  })
}

export async function installRelease(file) {
  if (process.platform === 'win32') {
    await launchDetached(file, ['/S', '--force-run'])
    return true
  }
  if (process.platform !== 'linux') return false
  if (!process.env.APPIMAGE) {
    await new Promise((resolve, reject) => {
      const installer = spawn('/usr/bin/pkexec', ['/usr/bin/dpkg', '--install', file], { stdio: 'ignore', shell: false })
      installer.once('error', reject)
      installer.once('exit', code => code === 0 ? resolve() : reject(new Error('The system did not install the update.')))
    })
    return true
  }
  const destination = process.env.APPIMAGE
  if (!isAbsolute(destination) || !basename(destination).endsWith('.AppImage')) {
    throw new Error('The current AppImage path is invalid.')
  }
  const current = await lstat(destination)
  if (!current.isFile() || current.isSymbolicLink()) throw new Error('The current AppImage is not a regular file.')
  const pending = join(dirname(destination), '.all-token-update-' + randomUUID())
  try {
    await copyFile(file, pending, 1)
    await chmod(pending, current.mode & 0o777)
    const actual = await lstat(destination)
    if (actual.ino !== current.ino || actual.dev !== current.dev) throw new Error('The AppImage changed during the update.')
    await rename(pending, destination)
    return true
  } finally {
    await rm(pending, { force: true }).catch(() => {})
  }
}
