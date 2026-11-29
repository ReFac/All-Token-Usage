import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { mkdtemp, readdir, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import test from 'node:test'
import { checkRelease, stageRelease } from '../desktop/updates.mjs'

test('desktop updates verify the released manifest and support detached signatures', async t => {
  const platform = Object.getOwnPropertyDescriptor(process, 'platform')
  const architecture = Object.getOwnPropertyDescriptor(process, 'arch')
  Object.defineProperty(process, 'platform', { value: 'win32', configurable: true })
  Object.defineProperty(process, 'arch', { value: 'x64', configurable: true })
  t.after(() => {
    Object.defineProperty(process, 'platform', platform)
    Object.defineProperty(process, 'arch', architecture)
  })
  const directory = await mkdtemp(join(tmpdir(), 'desktop-update-'))
  t.after(() => rm(directory, { recursive: true, force: true }))

  const name = 'All-Token-Usage-windows-x64.exe'
  const signature = Buffer.alloc(64, 1)
  const encoded = signature.toString('base64')
  const manifest = { version: '2.0.0', signatures: { [name]: encoded } }
  const base = 'https://github.com/ReFac/All-Token-Usage/releases/download/v2.0.0/'
  const files = new Map([[name, Buffer.from('sample installer')]])
  let badManifestHash = false
  t.mock.method(globalThis, 'fetch', async url => {
    if (url.href === 'https://api.github.com/repos/ReFac/All-Token-Usage/releases/latest') {
      const assets = Array.from(files, ([name, data]) => ({
        name, state: 'uploaded', size: data.length,
        digest: 'sha256:' + (badManifestHash && name === 'update.json' ? '0'.repeat(64)
          : createHash('sha256').update(data).digest('hex'))
      }))
      return Response.json({ tag_name: 'v2.0.0', assets })
    }
    assert.ok(url.href.startsWith(base))
    assert.ok(files.has(url.href.slice(base.length)))
    return new Response(files.get(url.href.slice(base.length)))
  })

  files.set('update.json', Buffer.from(JSON.stringify(manifest)))
  const embedded = await checkRelease('1.0.0')
  assert.deepEqual(embedded.signature, signature)
  await assert.rejects(stageRelease(embedded, directory), /signature could not be verified/)
  assert.deepEqual(await readdir(join(directory, 'Updates')), [])

  files.set(name + '.sig', Buffer.from(encoded + '\n'))
  badManifestHash = true
  await assert.rejects(checkRelease('1.0.0'), /checksum/)
  badManifestHash = false
  files.set('update.json', Buffer.from(JSON.stringify({ ...manifest, version: '1.0.0' })))
  await assert.rejects(checkRelease('1.0.0'), /version/)
  files.set('update.json', Buffer.from(JSON.stringify({ ...manifest, signatures: { [name]: 'invalid' } })))
  await assert.rejects(checkRelease('1.0.0'), /signature/)
  files.set('update.json', Buffer.from(JSON.stringify({ version: '2.0.0' })))
  assert.equal((await checkRelease('1.0.0')).signature.name, name + '.sig')
  files.delete('update.json')
  const legacy = await checkRelease('1.0.0')
  assert.equal(legacy.signature.name, name + '.sig')
  await assert.rejects(stageRelease(legacy, directory), /signature could not be verified/)
})
