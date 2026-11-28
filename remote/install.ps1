param(
    [string]$InstallDirectory = (Join-Path $env:LOCALAPPDATA "CLI Token Usage\bin")
)

$ErrorActionPreference = "Stop"
$python = Get-Command python.exe -ErrorAction SilentlyContinue
$arguments = @()
if (-not $python) {
    $python = Get-Command py.exe -ErrorAction SilentlyContinue
    $arguments = @("-3")
}
if (-not $python) {
    throw "Python 3.9 or later is required."
}
& $python.Source @arguments -c "import sys; sys.exit(sys.version_info < (3, 9))"
if ($LASTEXITCODE -ne 0) {
    throw "Python 3.9 or later is required."
}

$InstallDirectory = [IO.Path]::GetFullPath($InstallDirectory)
New-Item -ItemType Directory -Path $InstallDirectory -Force | Out-Null
foreach ($name in @("token_usage.py", "token_usage_agent.py", "portable_accounts.py", "portable_profiles.py", "extended_scan.py", "extended_logs.py", "extended_sqlite.py", "extended_hooks.py", "lmstudio_reader.py")) {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $InstallDirectory -Force
}

if ($arguments.Count) {
    $pythonCommand = '@py.exe -3'
} else {
    $pythonCommand = '@python.exe'
}
Set-Content -LiteralPath (Join-Path $InstallDirectory "token-usage-agent.cmd") -Value ($pythonCommand + ' "%~dp0token_usage_agent.py" %*') -Encoding ASCII
Set-Content -LiteralPath (Join-Path $InstallDirectory "token-usage.cmd") -Value ($pythonCommand + ' "%~dp0token_usage.py" %*') -Encoding ASCII

$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
if (($userPath -split ';') -notcontains $InstallDirectory) {
    $updatedPath = (@($userPath, $InstallDirectory) | Where-Object { $_ }) -join ';'
    [Environment]::SetEnvironmentVariable("Path", $updatedPath, "User")
}
if (($env:Path -split ';') -notcontains $InstallDirectory) {
    $env:Path += ";$InstallDirectory"
}

Write-Output "Installed token-usage.cmd and token-usage-agent.cmd in $InstallDirectory"
