import { spawn } from 'node:child_process'
import { createHash, createPublicKey, randomUUID, verify } from 'node:crypto'
import { createWriteStream } from 'node:fs'
import { chmod, copyFile, lstat, mkdir, mkdtemp, readFile, rename, rm } from 'node:fs/promises'
import { basename, dirname, isAbsolute, join } from 'node:path'
import { Readable, Transform } from 'node:stream'
import { pipeline } from 'node:stream/promises'

const repository = 'https://github.com/ReFac/All-Token-Usage'
const metadata = 'https://api.github.com/repos/ReFac/All-Token-Usage/releases/latest'
const githubHosts = new Set(['api.github.com', 'github.com', 'release-assets.githubusercontent.com', 'objects.githubusercontent.com'])
const pin = 'DSSB65hsVNP2FnR26cKjM1pV00EjOKNM0/6hhMoUFzM='
const publicKey = createPublicKey({
  key: Buffer.concat([Buffer.from('302a300506032b6570032100', 'hex'), Buffer.from(pin, 'base64')]),
  format: 'der', type: 'spki'
})

function versionParts(value) {
  if (typeof value !== 'string' || !/^\d{1,6}\.\d{1,6}\.\d{1,6}$/.test(value)) return null
  return value.split('.').map(Number)
}

function newer(version, current) {
  const remote = versionParts(version)
  const local = versionParts(current)
  if (!remote || !local) return false
  for (let index = 0; index < remote.length; index++) {
    if (remote[index] !== local[index]) return remote[index] > local[index]
  }
  return false
}

export function desktopAsset() {
  if (!['x64', 'arm64'].includes(process.arch)) return null
  if (process.platform === 'win32') return 'All-Token-Usage-windows-' + process.arch + '.exe'
  if (process.platform === 'linux') {
    return 'All-Token-Usage-ubuntu-' + process.arch + (process.env.APPIMAGE ? '.AppImage' : '.deb')
  }
  return null
}

async function githubFetch(address, seconds) {
  let url = new URL(address)
  for (let redirects = 0; redirects <= 5; redirects++) {
    if (url.protocol !== 'https:' || !githubHosts.has(url.hostname) || url.username || url.password || url.port) {
      throw new Error('GitHub redirected to an unexpected server.')
    }
    const response = await fetch(url, {
      redirect: 'manual', headers: { 'User-Agent': 'All Token Usage' },
      signal: AbortSignal.timeout(seconds * 1000)
    })
    if (response.status >= 300 && response.status < 400 && response.headers.has('location')) {
      await response.body?.cancel()
      url = new URL(response.headers.get('location'), url)
      continue
    }
    if (!response.ok || !response.body) throw new Error('GitHub could not serve the release.')
    return response.body
  }
  throw new Error('The GitHub release redirected too many times.')
}

async function readSmall(body, limit) {
  let size = 0
  const chunks = []
  for await (const chunk of body) {
    size += chunk.length
    if (size > limit) throw new Error('The release response is too large.')
    chunks.push(chunk)
  }
  return Buffer.concat(chunks)
}

function findAsset(items, name, maximum) {
  const matches = Array.isArray(items) ? items.filter(item => item?.name === name && item.state === 'uploaded') : []
  const asset = matches[0]
  if (matches.length !== 1 || !Number.isSafeInteger(asset.size) || asset.size < 1 || asset.size > maximum
      || !/^sha256:[0-9a-f]{64}$/.test(asset.digest)) return null
  return { name, size: asset.size, hash: asset.digest.slice(7) }
}

async function verifiedSmallAsset(version, asset) {
  const url = repository + '/releases/download/v' + version + '/' + asset.name
  const bytes = await readSmall(await githubFetch(url, 30), asset.size)
  if (bytes.length !== asset.size || createHash('sha256').update(bytes).digest('hex') !== asset.hash) {
    throw new Error('The release asset checksum does not match.')
  }
  return bytes
}

function decodeSignature(encoded) {
  if (typeof encoded !== 'string' || !/^[A-Za-z0-9+/]{86}==$/.test(encoded)) {
    throw new Error('Invalid Ed25519 release signature.')
  }
  const bytes = Buffer.from(encoded, 'base64')
  if (bytes.toString('base64') !== encoded) throw new Error('Invalid Ed25519 release signature.')
  return bytes
}

export async function checkRelease(current) {
  const info = JSON.parse(await readSmall(await githubFetch(metadata, 25), 1_000_000))
  if (info.draft || info.prerelease || typeof info.tag_name !== 'string' || !info.tag_name.startsWith('v')) return null
  const version = info.tag_name.slice(1)
  if (!newer(version, current)) return null
  const name = desktopAsset()
  const asset = name && findAsset(info.assets, name, 350_000_000)
  let signature = name && findAsset(info.assets, name + '.sig', 512)
  if (asset && info.assets.some(item => item?.name === 'update.json' && item.state === 'uploaded')) {
    const manifest = findAsset(info.assets, 'update.json', 64 * 1024)
    if (!manifest) throw new Error('Invalid release manifest metadata.')
    const data = JSON.parse((await verifiedSmallAsset(version, manifest)).toString('utf8'))
    if (data?.version !== version) throw new Error('The update manifest version does not match the release.')
    if ('signatures' in data) {
      if (!data.signatures || typeof data.signatures !== 'object' || Array.isArray(data.signatures)) {
        throw new Error('Invalid update manifest signatures.')
      }
      if (Object.hasOwn(data.signatures, name)) signature = decodeSignature(data.signatures[name])
    }
  }
  return { version, url: repository + '/releases/tag/v' + version, asset, signature }
}

export async function checkNotice(address, current) {
  const url = new URL(address)
  if (url.protocol !== 'https:' || url.username || url.password) throw new Error('Use an HTTPS update URL.')
  const response = await fetch(url, { redirect: 'error', signal: AbortSignal.timeout(15_000) })
  if (!response.ok || !response.body) throw new Error('The update notice could not be read.')
  const notice = JSON.parse(await readSmall(response.body, 64_000))
  if (!newer(notice.version, current)) return null
  const page = new URL(notice.url)
  if (page.protocol !== 'https:' || page.username || page.password) throw new Error('The update notice URL is invalid.')
  return { version: notice.version, url: page.href, signed: false }
}

export async function stageRelease(release, directory) {
  if (!release.asset || !release.signature || !versionParts(release.version)) {
    throw new Error('A signed installer for this platform is unavailable.')
  }
  const parent = join(directory, 'Updates')
  await mkdir(parent, { recursive: true, mode: 0o700 })
  const staging = await mkdtemp(join(parent, 'verified-'))
  const output = join(staging, release.asset.name)
  const base = repository + '/releases/download/v' + release.version + '/'
  try {
    const signed = Buffer.isBuffer(release.signature) ? release.signature
      : decodeSignature((await verifiedSmallAsset(release.version, release.signature)).toString('utf8').trim())
    const hash = createHash('sha256')
    let bytes = 0
    await pipeline(Readable.fromWeb(await githubFetch(base + release.asset.name, 300)), new Transform({
      transform(chunk, _encoding, next) {
        bytes += chunk.length
        if (bytes > release.asset.size) return next(new Error('The installer is larger than expected.'))
        hash.update(chunk)
        next(null, chunk)
      }
    }), createWriteStream(output, { flags: 'wx', mode: 0o600 }))
    if (bytes !== release.asset.size || hash.digest('hex') !== release.asset.hash
        || signed.length !== 64 || !verify(null, await readFile(output), publicKey, signed)) {
      throw new Error('The installer signature could not be verified.')
    }
    return output
  } catch (error) {
    await rm(staging, { recursive: true, force: true }).catch(() => {})
    throw error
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
