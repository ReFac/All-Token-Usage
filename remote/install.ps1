param(
    [string]$InstallDirectory = (Join-Path $env:LOCALAPPDATA "CLI Token Usage\bin")
)

$ErrorActionPreference = "Stop"
$python = Get-Command py.exe -ErrorAction SilentlyContinue
$arguments = @("-3")
if (-not $python) {
    $python = Get-Command python.exe -ErrorAction SilentlyContinue
    $arguments = @()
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
Copy-Item -LiteralPath (Join-Path $PSScriptRoot "token_usage_agent.py") -Destination $InstallDirectory -Force

if ($arguments.Count) {
    $launcher = '@py.exe -3 "%~dp0token_usage_agent.py" %*'
} else {
    $launcher = '@python.exe "%~dp0token_usage_agent.py" %*'
}
Set-Content -LiteralPath (Join-Path $InstallDirectory "token-usage-agent.cmd") -Value $launcher -Encoding ASCII

$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
if (($userPath -split ';') -notcontains $InstallDirectory) {
    $updatedPath = (@($userPath, $InstallDirectory) | Where-Object { $_ }) -join ';'
    [Environment]::SetEnvironmentVariable("Path", $updatedPath, "User")
}
if (($env:Path -split ';') -notcontains $InstallDirectory) {
    $env:Path += ";$InstallDirectory"
}

Write-Output "Installed $InstallDirectory\token-usage-agent.cmd"
