import assert from 'node:assert/strict'
import { mkdtemp, readdir, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { basename, join } from 'node:path'
import test from 'node:test'
import { releaseClient } from '../desktop/updates.mjs'

test('desktop issues exact-version verification, cleans failed staging and ignores arbitrary asset paths', async t => {
  const directory = await mkdtemp(join(tmpdir(), 'desktop-update-'))
  t.after(() => rm(directory, { recursive: true, force: true }))
  const name = 'All-Token-Usage-windows-x64.exe'
  const trusted = { version: '2.0.0', asset: { name }, signature: 'embedded' }
  const received = []
  let fail = true
  const client = releaseClient(false, async (args, input) => {
    received.push([args, input])
    if (args[0] === 'desktop') return trusted
    if (args[0] === 'check') return { version: '2.0.0', url: 'https://example.org/', signature: 'untrusted' }
    assert.deepEqual(args.slice(0, 3), ['archive', trusted.version, name])
    assert.equal(basename(args[3]), name)
    await writeFile(args[3], 'private staged file')
    if (fail) throw new Error('The signed archive could not be authenticated.')
  }, name)
  const result = await client.checkRelease('1.0.0')
  assert.deepEqual(received.shift()[0], ['desktop', '1.0.0', name])
  await assert.rejects(client.stageRelease(result, directory), /could not be authenticated/)
  assert.deepEqual(await readdir(join(directory, 'Updates')), [])
  await assert.rejects(client.stageRelease({ ...trusted, asset: { name: '../installer.exe' } }, directory), /unavailable/)
  assert.equal(received.length, 1)
  fail = false
  assert.equal(basename(await client.stageRelease(result, directory)), name)
  const feed = 'https://example.org/notice'
  assert.deepEqual(await client.checkNotice(feed, '1.0.0'), { version: '2.0.0', url: 'https://example.org/', signed: false })
  assert.deepEqual(received.at(-1), [['check', '1.0.0'], feed])
})
