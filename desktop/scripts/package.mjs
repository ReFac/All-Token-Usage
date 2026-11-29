import builder from 'electron-builder'

if (!['linux', 'win32'].includes(process.platform) || !['x64', 'arm64'].includes(process.arch)) {
  throw new Error('Build the installer natively on Windows or Ubuntu, on x64 or arm64.')
}

// Electron Builder uses different x64 aliases for DEB and AppImage. Keep one
// architecture suffix for the signed download names across all platforms.
process.env.DESKTOP_ARCH = process.arch
const platform = process.platform === 'linux' ? builder.Platform.LINUX : builder.Platform.WINDOWS
await builder.build({
  targets: platform.createTarget(null, builder.Arch[process.arch]),
  publish: 'never'
})
