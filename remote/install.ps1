param(
    [string]$InstallDirectory = (Join-Path $env:LOCALAPPDATA "CLI Token Usage\bin")
)

$ErrorActionPreference = "Stop"
$arch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
$binary = Join-Path $PSScriptRoot "bin/windows-$arch/token-usage.exe"
if (-not (Test-Path -LiteralPath $binary -PathType Leaf)) {
    $manifest = Join-Path $PSScriptRoot "../terminal/Cargo.toml"
    if ((Test-Path -LiteralPath $manifest -PathType Leaf) -and -not (Test-Path -LiteralPath (Join-Path $PSScriptRoot "bin"))) {
        $buildDirectory = Join-Path $PSScriptRoot "../terminal/target"
        $cargo = if ($env:CARGO) { $env:CARGO } else { 'cargo' }
        & $cargo build --locked --release --manifest-path $manifest --target-dir $buildDirectory
        if ($LASTEXITCODE -ne 0) { throw "Could not build the native Terminal." }
        $binary = Join-Path $buildDirectory "release/token-usage.exe"
    } else { throw "Download the Terminal archive for Windows $arch." }
}
$InstallDirectory = [IO.Path]::GetFullPath($InstallDirectory)
New-Item -ItemType Directory -Path $InstallDirectory -Force | Out-Null
$terminal = Join-Path $InstallDirectory "token-usage.exe"
$legacy = Join-Path $InstallDirectory "token-usage.cmd"
$agentLauncher = Join-Path $InstallDirectory "token-usage-agent.cmd"
$agentCommand = '@"%~dp0token-usage.exe" agent %*'
$marker = Join-Path $InstallDirectory "terminal.sha256"
if (Test-Path -LiteralPath $terminal) {
    $existing = (Get-FileHash -LiteralPath $terminal).Hash
    if ($existing -ne (Get-FileHash -LiteralPath $binary).Hash -and
        (-not (Test-Path -LiteralPath $marker) -or $existing -ne (Get-Content -LiteralPath $marker -Raw).Trim())) {
        throw "Another token-usage installation already exists in $InstallDirectory. Choose another directory."
    }
}
if (Test-Path -LiteralPath $agentLauncher) {
    $previous = (Get-Content -LiteralPath $agentLauncher -Raw).Trim()
    if ($previous -ne $agentCommand -and $previous -notmatch '"%~dp0token_usage_agent\.py" %\*$') {
        throw "Another token-usage-agent already exists in $InstallDirectory. Choose another directory."
    }
}
if ((Test-Path -LiteralPath $legacy) -and (Get-Content -LiteralPath $legacy -Raw) -notmatch '"%~dp0token_usage\.py" %\*') {
    throw "Another token-usage launcher already exists in $InstallDirectory. Choose another directory."
}
foreach ($peer in @("macos-arm64","linux-x64","linux-arm64","windows-x64","windows-arm64")) {
    if ($peer -eq "windows-$arch") { continue }
    $file = if ($peer.StartsWith("windows-")) { "token-usage.exe" } else { "token-usage" }
    $sourceBinary = Join-Path $PSScriptRoot "bin/$peer/$file"
    if (Test-Path -LiteralPath $sourceBinary -PathType Leaf) {
        $peerDirectory = Join-Path $InstallDirectory "bin/$peer"
        New-Item -ItemType Directory -Path $peerDirectory -Force | Out-Null
        $staged = Join-Path $peerDirectory ([Guid]::NewGuid().ToString())
        try {
            Copy-Item -LiteralPath $sourceBinary -Destination $staged
            $destination = Join-Path $peerDirectory $file
            if ([IO.File]::Exists($destination)) { [IO.File]::Replace($staged, $destination, $null) }
            else { [IO.File]::Move($staged, $destination) }
        } finally {
            if (Test-Path -LiteralPath $staged) { Remove-Item -LiteralPath $staged }
        }
    }
}
$staged = Join-Path $InstallDirectory ([Guid]::NewGuid().ToString())
try {
    Copy-Item -LiteralPath $binary -Destination $staged
    if ([IO.File]::Exists($terminal)) { [IO.File]::Replace($staged, $terminal, $null) }
    else { [IO.File]::Move($staged, $terminal) }
} finally {
    if (Test-Path -LiteralPath $staged) { Remove-Item -LiteralPath $staged }
}
Set-Content -LiteralPath $marker -Value (Get-FileHash -LiteralPath $terminal).Hash -Encoding ASCII
Set-Content -LiteralPath $agentLauncher -Value $agentCommand -Encoding ASCII
if (Test-Path -LiteralPath $legacy) { Remove-Item -LiteralPath $legacy }

$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
if (($userPath -split ';') -notcontains $InstallDirectory) {
    $updatedPath = (@($userPath, $InstallDirectory) | Where-Object { $_ }) -join ';'
    [Environment]::SetEnvironmentVariable("Path", $updatedPath, "User")
}
if (($env:Path -split ';') -notcontains $InstallDirectory) {
    $env:Path += ";$InstallDirectory"
}

Write-Output "Installed token-usage and token-usage-agent in $InstallDirectory"
