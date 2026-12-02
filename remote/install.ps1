param(
    [string]$InstallDirectory = (Join-Path $env:LOCALAPPDATA "CLI Token Usage\bin")
)

$ErrorActionPreference = "Stop"
$interpreter = $null
$pythonCommand = $null
foreach ($candidate in @('py.exe', 'python.exe')) {
    $python = Get-Command $candidate -ErrorAction SilentlyContinue
    if (-not $python) { continue }
    $arguments = @()
    if ($candidate -eq 'py.exe') { $arguments = @('-3') }
    $resolved = & $python.Source @arguments -c "import os, sys; sys.exit(1) if sys.version_info < (3, 9) else print(os.fsencode(sys.executable).hex())"
    if ($LASTEXITCODE -eq 0) {
        $bytes = for ($i = 0; $i -lt $resolved.Length; $i += 2) {
            [Convert]::ToByte($resolved.Substring($i, 2), 16)
        }
        $interpreter = [Text.Encoding]::UTF8.GetString([byte[]]$bytes)
        $pythonCommand = if ($candidate -eq 'py.exe') { '@py.exe -3' } else { '@python.exe' }
        break
    }
}
if (-not $interpreter) { throw "Python 3.9 or later is required." }

$arch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
$binary = Join-Path $PSScriptRoot "bin/windows-$arch/token-usage.exe"
$hasBinary = Test-Path -LiteralPath $binary -PathType Leaf
if ((Test-Path -LiteralPath (Join-Path $PSScriptRoot "bin")) -and -not $hasBinary) {
    throw "Download the Terminal archive for Windows $arch."
}

$InstallDirectory = [IO.Path]::GetFullPath($InstallDirectory)
New-Item -ItemType Directory -Path $InstallDirectory -Force | Out-Null
$terminal = Join-Path $InstallDirectory "token-usage.exe"
$legacy = Join-Path $InstallDirectory "token-usage.cmd"
$marker = Join-Path $InstallDirectory "terminal.sha256"
if (Test-Path -LiteralPath $terminal) {
    if (-not $hasBinary -or -not (Test-Path -LiteralPath $marker) -or
        (Get-FileHash -LiteralPath $terminal).Hash -ne (Get-Content -LiteralPath $marker -Raw).Trim()) {
        throw "Another token-usage installation already exists in $InstallDirectory. Choose another directory."
    }
}
if ((Test-Path -LiteralPath $legacy) -and (Get-Content -LiteralPath $legacy -Raw) -notmatch '"%~dp0token_usage\.py" %\*') {
    throw "Another token-usage launcher already exists in $InstallDirectory. Choose another directory."
}
foreach ($name in @("token_usage.py", "token_usage_agent.py", "portable_accounts.py", "portable_profiles.py", "extended_scan.py", "extended_logs.py", "extended_sqlite.py", "extended_hooks.py", "lmstudio_reader.py")) {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $InstallDirectory -Force
}
[IO.File]::WriteAllText((Join-Path $InstallDirectory "python.path"), $interpreter)
Set-Content -LiteralPath (Join-Path $InstallDirectory "token-usage-agent.cmd") -Value ($pythonCommand + ' "%~dp0token_usage_agent.py" %*') -Encoding ASCII
if ($hasBinary) {
    Copy-Item -LiteralPath $binary -Destination $terminal -Force
    Set-Content -LiteralPath $marker -Value (Get-FileHash -LiteralPath $terminal).Hash -Encoding ASCII
    if (Test-Path -LiteralPath $legacy) { Remove-Item -LiteralPath $legacy }
} else {
    Set-Content -LiteralPath $legacy -Value ($pythonCommand + ' "%~dp0token_usage.py" %*') -Encoding ASCII
}

$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
if (($userPath -split ';') -notcontains $InstallDirectory) {
    $updatedPath = (@($userPath, $InstallDirectory) | Where-Object { $_ }) -join ';'
    [Environment]::SetEnvironmentVariable("Path", $updatedPath, "User")
}
if (($env:Path -split ';') -notcontains $InstallDirectory) {
    $env:Path += ";$InstallDirectory"
}

Write-Output "Installed token-usage and token-usage-agent in $InstallDirectory"
