$ErrorActionPreference = 'Stop'
# Runs only on a disposable GitHub-hosted Windows runner, using a private install directory.
if ($env:GITHUB_ACTIONS -ne 'true') { throw 'This test must run on GitHub Actions' }
$root = Join-Path $env:RUNNER_TEMP 'downdone-upgrade-test'
New-Item -ItemType Directory -Force -Path $root | Out-Null
$oldInstaller = Join-Path $root 'DownDone-1.0.4.exe'
Invoke-WebRequest 'https://github.com/nedkovsky/downdone/releases/download/v1.0.4/DownDone-Windows-x64-setup.exe' -OutFile $oldInstaller
if ((Get-FileHash $oldInstaller -Algorithm SHA256).Hash.ToLowerInvariant() -ne 'ea64ed547ed8ef32e39a07794f064d3b9e8d7a98f2e7bcdf73813663aa494fe2') { throw 'Bootstrap installer checksum mismatch' }
$installDirectory = Join-Path $root 'application'
function Install-App($installer) {
    $process = Start-Process -FilePath $installer -ArgumentList "/S /D=$installDirectory" -Wait -PassThru
    if ($process.ExitCode -ne 0) { throw "Installer failed: $($process.ExitCode)" }
}
Install-App $oldInstaller
$executable = Join-Path $installDirectory 'downdone-win.exe'
if (!(Test-Path $executable)) { throw 'Bootstrap installation is missing the executable' }
if (![Diagnostics.FileVersionInfo]::GetVersionInfo($executable).ProductVersion.StartsWith('1.0.4')) { throw 'Wrong bootstrap version' }
# These are test preferences on the disposable runner, never user credentials.
$dataDirectory = Join-Path $env:LOCALAPPDATA 'DownDone'
New-Item -ItemType Directory -Force -Path $dataDirectory | Out-Null
$settingsFile = Join-Path $dataDirectory 'settings.json'
$downloadDirectory = Join-Path $root 'user-downloads'
New-Item -ItemType Directory -Force -Path $downloadDirectory | Out-Null
$downloadFile = Join-Path $downloadDirectory 'keep-me.txt'
Set-Content -LiteralPath $downloadFile -Value 'DownDone upgrade preservation test' -Encoding utf8
@{ themePreference = 'dark'; language = 'en'; defaultDownloadDir = $downloadDirectory; maxConcurrentDownloads = 2; automaticallyCheckForUpdates = $false; lanReceivingEnabled = $false; lanDeviceId = '2730add6-7b81-4c88-9f57-d74ea5c7c6ef' } | ConvertTo-Json | Set-Content -LiteralPath $settingsFile -Encoding utf8NoBOM
$settingsHash = (Get-FileHash $settingsFile).Hash
$downloadHash = (Get-FileHash $downloadFile).Hash
Install-App (Resolve-Path 'release-assets/DownDone-Windows-x64-setup.exe')
$config = Get-Content windows/apps/downdone-win/src-tauri/tauri.conf.json | ConvertFrom-Json
if (![Diagnostics.FileVersionInfo]::GetVersionInfo($executable).ProductVersion.StartsWith($config.version)) { throw 'The installed executable was not upgraded' }
if ((Get-FileHash $settingsFile).Hash -ne $settingsHash -or (Get-FileHash $downloadFile).Hash -ne $downloadHash) { throw 'Upgrade changed preferences or downloaded files' }
$app = Start-Process $executable -PassThru
try {
    Start-Sleep -Seconds 5
    if ($app.HasExited) { throw "Upgraded app failed to start: $($app.ExitCode)" }
    $settings = Get-Content $settingsFile | ConvertFrom-Json
    if ($settings.defaultDownloadDir -ne $downloadDirectory -or $settings.automaticallyCheckForUpdates -ne $false) { throw 'Preferences were not retained on startup' }
} finally {
    if (!$app.HasExited) { Stop-Process -Id $app.Id -Force }
}
Write-Host "Verified upgrade from 1.0.4 to $($config.version), app startup and preservation of preferences/downloaded files."
