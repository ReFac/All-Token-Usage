import builder from 'electron-builder'
import { execFileSync } from 'node:child_process'
import { copyFileSync, existsSync, mkdirSync, readFileSync, rmSync } from 'node:fs'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'

if (!['linux', 'win32'].includes(process.platform) || !['x64', 'arm64'].includes(process.arch)) {
  throw new Error('Build the installer natively on Windows or Ubuntu, on x64 or arm64.')
}

const terminal = fileURLToPath(new URL('../../terminal/', import.meta.url))
const collector = fileURLToPath(new URL('../build/collector/', import.meta.url))
const name = process.platform === 'win32' ? 'token-usage.exe' : 'token-usage'
const target = join(terminal, 'target')
execFileSync(process.env.CARGO || 'cargo', [
  'build', '--release', '--locked', '--manifest-path', join(terminal, 'Cargo.toml'), '--target-dir', target
], { stdio: 'inherit' })
// This directory contains only packaging output. Rebuild it to exclude old bridge
// executables or workers left by a previous platform build.
rmSync(collector, { recursive: true, force: true })
mkdirSync(collector, { recursive: true })
copyFileSync(join(target, 'release', name), join(collector, name))
if (process.env.TERMINAL_SERVER_BIN_DIR) {
  for (const platform of ['macos-arm64', 'linux-arm64', 'linux-x64', 'windows-arm64', 'windows-x64']) {
    const worker = platform.startsWith('windows-') ? 'token-usage.exe' : 'token-usage'
    const source = join(process.env.TERMINAL_SERVER_BIN_DIR, platform, worker)
    if (!existsSync(source)) continue
    const folder = join(collector, 'bin', platform)
    mkdirSync(folder, { recursive: true })
    copyFileSync(source, join(folder, worker))
  }
}
const version = execFileSync(join(collector, name), ['--version'], { encoding: 'utf8' }).trim()
const packageVersion = JSON.parse(readFileSync(new URL('../package.json', import.meta.url), 'utf8')).version
if (version !== 'token-usage ' + packageVersion) {
  throw new Error('The Terminal and desktop build versions differ.')
}

// Electron Builder uses different x64 aliases for DEB and AppImage. Keep one
// architecture suffix for the signed download names across all platforms.
process.env.DESKTOP_ARCH = process.arch
const platform = process.platform === 'linux' ? builder.Platform.LINUX : builder.Platform.WINDOWS
await builder.build({
  targets: platform.createTarget(process.argv.includes('--dir') ? 'dir' : null, builder.Arch[process.arch]),
  publish: 'never'
})
