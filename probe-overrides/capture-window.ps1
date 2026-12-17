# Снимок настоящего окна после тихой установки. Пустой кадр роняет сборку.
param([switch]$InstallationOnly)
$ErrorActionPreference = "Stop"
if ($env:RUNNER_ENVIRONMENT -ne "github-hosted") {
  throw "This installation probe requires a disposable GitHub-hosted runner."
}
# Ядро пишет секреты в UCHENIK_HOME, окно читает %APPDATA%\Uchenik.
# Разные папки: второе окно не узнаёт своё ядро и гасит его. Одна папка.
if (Test-Path Env:\UCHENIK_HOME) { Remove-Item Env:\UCHENIK_HOME }
$upgradeMarker = $null
$oldPids = @()
if ($env:OLD_SETUP -and (Test-Path $env:OLD_SETUP)) {
  Write-Output "old setup $($env:OLD_SETUP)"
  $oldInstall = Start-Process -FilePath $env:OLD_SETUP -ArgumentList "/S" -PassThru
  if (-not $oldInstall.WaitForExit(180000)) {
    Write-Output "old install timeout"
    exit 1
  }
  if ($oldInstall.ExitCode -ne 0) { throw "Previous installer failed ($($oldInstall.ExitCode))" }
  Start-Sleep -Seconds 2
  $cyrillic = -join ([char]0x0423,[char]0x0447,[char]0x0435,[char]0x043D,[char]0x0438,[char]0x043A)
  $oldCandidates = @(
    (Join-Path $env:LOCALAPPDATA "Uchenik\uchenik.exe"),
    (Join-Path $env:LOCALAPPDATA "$cyrillic\uchenik.exe")
  )
  $oldExe = $null
  foreach ($candidatePath in $oldCandidates) {
    if (Test-Path -LiteralPath $candidatePath) {
      $item = Get-Item -LiteralPath $candidatePath
      if ($item.Length -gt 1000000) { $oldExe = $item; break }
    }
  }
  if (-not $oldExe) {
    $oldExe = Get-ChildItem -Path $env:LOCALAPPDATA -Filter "uchenik.exe" -Recurse -ErrorAction SilentlyContinue |
      Where-Object { $_.FullName -notmatch '\\WindowsApps\\' -and $_.Length -gt 1000000 } |
      Select-Object -First 1
  }
  if (-not $oldExe) {
    Write-Output "OLD_EXE_MISSING"
    exit 1
  }
  Write-Output "old exe $($oldExe.FullName)"
  $dataHome = if ($env:UCHENIK_HOME) { $env:UCHENIK_HOME } else { Join-Path $env:APPDATA "Uchenik" }
  New-Item -ItemType Directory -Force -Path $dataHome | Out-Null
  $upgradeMarker = Join-Path $dataHome "upgrade-keep.txt"
  Set-Content -LiteralPath $upgradeMarker -Value "keep-uchenik-data" -Encoding ascii
  Start-Process -FilePath $oldExe.FullName | Out-Null
  Start-Sleep -Seconds 8
  $oldDir = $oldExe.DirectoryName
  $oldPids = @(Get-CimInstance Win32_Process | ForEach-Object {
    $exePath = $_.ExecutablePath
    if (-not $exePath) { return }
    if (-not $exePath.StartsWith($oldDir, [System.StringComparison]::OrdinalIgnoreCase)) { return }
    $cmd = $_.CommandLine
    if ($cmd -and ($cmd -match '(?i)(^|\s)mcp(\s|$)')) { return }
    if ($_.Name -match 'mcp') { return }
    $_.ProcessId
  })
  if ($oldPids.Count -lt 1) {
    Write-Output "OLD_NOT_RUNNING"
    exit 1
  }
  Write-Output ("OLD_RUNNING " + ($oldPids -join ","))
}
$setup = Get-ChildItem -Path "src-tauri\target\release\bundle" -Filter "*.exe" -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $setup) {
  Write-Output "no setup"
  exit 1
}
Write-Output "setup $($setup.FullName)"
$install = Start-Process -FilePath $setup.FullName -ArgumentList "/S" -PassThru
if (-not $install.WaitForExit(120000)) {
  Write-Output "install timeout"
  exit 1
}
if ($install.ExitCode -ne 0) { throw "Installer failed ($($install.ExitCode))" }
Start-Sleep -Seconds 2
if ($oldPids.Count -gt 0) {
  $alive = @()
  foreach ($id in $oldPids) {
    if (Get-Process -Id $id -ErrorAction SilentlyContinue) { $alive += $id }
  }
  if ($alive.Count -gt 0) {
    Write-Output ("OLD_PROCESS " + ($alive -join ","))
    exit 1
  }
  Write-Output "OLD_STOPPED"
}
$roots = @($env:LOCALAPPDATA, $env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ }
$exe = $null
foreach ($root in $roots) {
  $exe = Get-ChildItem -Path $root -Filter "*.exe" -Recurse -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match "^(Uchenik|uchenik|Ученик)\.exe$" } |
    Select-Object -First 1
  if ($exe) { break }
}
$preferred = Join-Path $env:LOCALAPPDATA "Uchenik\uchenik.exe"
if (Test-Path $preferred) {
  $exe = Get-Item $preferred
}
if (-not $exe) {
  Write-Output "no installed exe"
  exit 1
}
Write-Output "exe $($exe.FullName)"
$installedWindow = Start-Process -FilePath $exe.FullName -PassThru
function Get-UchenikRuntime {
  $homes = @()
  if ($env:UCHENIK_HOME) { $homes += $env:UCHENIK_HOME }
  if ($env:APPDATA) { $homes += (Join-Path $env:APPDATA "Uchenik") }
  foreach ($candidate in $homes) {
    $metaPath = Join-Path $candidate "runtime\instance.json"
    $tokenPath = Join-Path $candidate "runtime\human.token"
    if ((Test-Path -LiteralPath $metaPath) -and (Test-Path -LiteralPath $tokenPath)) {
      try {
        $meta = Get-Content -LiteralPath $metaPath -Raw | ConvertFrom-Json
        $secret = (Get-Content -LiteralPath $tokenPath -Raw).Trim()
        return @{ port = [string]$meta.port; token = $secret; version = [string]$meta.version }
      } catch { }
    }
  }
  return $null
}
$health = $null
$port = "8765"
$token = ""
$lastError = "NO_TOKEN"
$expected = (Get-Content -Raw "src-tauri\tauri.conf.json" | ConvertFrom-Json).version
$deadline = (Get-Date).AddSeconds(60)
while ((Get-Date) -lt $deadline) {
  $runtime = Get-UchenikRuntime
  if ($runtime) {
    $port = $runtime.port
    $token = $runtime.token
    $savedProxy = [System.Net.WebRequest]::DefaultWebProxy
    [System.Net.WebRequest]::DefaultWebProxy = $null
    try {
      $health = Invoke-RestMethod -Uri "http://127.0.0.1:${port}/health" -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 5
      if ($health.name -eq "uchenik" -and $health.role -eq "human" -and $health.version -eq $expected) { break }
      $lastError = "FOREIGN_CORE"
      $health = $null
    } catch {
      $lastError = $_.Exception.Message
      if ($lastError.Length -gt 160) { $lastError = $lastError.Substring(0, 160) }
      $health = $null
    } finally {
      [System.Net.WebRequest]::DefaultWebProxy = $savedProxy
    }
  }
  Start-Sleep -Seconds 2
}
if (-not $health) {
  Write-Output ("HEALTH_DOWN " + $lastError)
  exit 1
}
if ($health.PSObject.Properties.Name -contains "token") {
  Write-Output "TOKEN_LEAK"
  exit 1
}
if ($health.name -ne "uchenik" -or $health.role -ne "human" -or $health.version -ne $expected) {
  Write-Output "FOREIGN_CORE"
  exit 1
}
Write-Output "OWN_CORE"
if ($upgradeMarker) {
  if (-not (Test-Path -LiteralPath $upgradeMarker)) {
    Write-Output "DATA_LOST"
    exit 1
  }
  $kept = (Get-Content -LiteralPath $upgradeMarker -Raw).Trim()
  if ($kept -ne "keep-uchenik-data") {
    Write-Output "DATA_LOST"
    exit 1
  }
  foreach ($id in $oldPids) {
    $still = Get-Process -Id $id -ErrorAction SilentlyContinue
    if ($still) {
      Write-Output "OLD_PROCESS $id"
      exit 1
    }
  }
  Write-Output ("UPGRADE_OK " + $health.version)
}
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
$bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
$bmp = New-Object System.Drawing.Bitmap $bounds.Width, $bounds.Height
$graphics = [System.Drawing.Graphics]::FromImage($bmp)
$graphics.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
$out = Join-Path (Get-Location) "app-window.png"
$bmp.Save($out, [System.Drawing.Imaging.ImageFormat]::Png)
Write-Output "saved $out $($bounds.Width)x$($bounds.Height)"
if ((Get-Item $out).Length -lt 20000) {
  Write-Output "SCREENSHOT_TOO_SMALL $out"
  exit 1
}
if ($InstallationOnly) {
  Move-Item -LiteralPath $out -Destination (Join-Path (Get-Location) "app-clean-install.png")
  if (-not $installedWindow.CloseMainWindow()) { throw "Could not close installed application window" }
  $runtimeDir = Join-Path $env:APPDATA "Uchenik\runtime"
  $instance = Get-Content -LiteralPath (Join-Path $runtimeDir "instance.json") -Raw | ConvertFrom-Json
  $loopback = "http://127.0.0.1:${port}"
  $headers = @{ Authorization = "Bearer $token" }
  $afterClose = Invoke-RestMethod -Uri "$loopback/health" -Headers $headers -TimeoutSec 8
  if ($afterClose.version -ne $expected) { throw "Closing the window stopped or changed its kernel" }
  $stopBody = @{ confirmation = $true } | ConvertTo-Json -Compress
  $stop = Invoke-RestMethod -Method Post -Uri "$loopback/v1/runtime/stop" -Headers $headers -ContentType application/json -Body $stopBody -TimeoutSec 110
  if ($stop.status -ne "stopping") { throw "Kernel did not acknowledge stop" }
  $receipt = Get-Content -LiteralPath (Join-Path $runtimeDir "stop-receipt.json") -Raw | ConvertFrom-Json
  if (-not $receipt.cleanup_confirmed -or $receipt.instance_id -ne $instance.instance_id -or $receipt.port -ne $instance.port) {
    throw "Kernel stop receipt does not match the installed instance"
  }
  $until = (Get-Date).AddSeconds(30)
  do {
    $listener = @(Get-NetTCPConnection -State Listen -LocalAddress "127.0.0.1" -LocalPort ([int]$port) -ErrorAction SilentlyContinue)
    if ($listener.Count -gt 0) { Start-Sleep -Milliseconds 200 }
  } while ($listener.Count -gt 0 -and (Get-Date) -lt $until)
  if ($listener.Count -ne 0) { throw "Local listener remained after acknowledged kernel stop" }
  # Closing the window hides it in the tray. Only clean up the test window
  # after its independently owned kernel has stopped.
  $installedWindow.Refresh()
  if (-not $installedWindow.HasExited) {
    Stop-Process -Id $installedWindow.Id -Force
    if (-not $installedWindow.WaitForExit(15000)) { throw "Could not clean up the test window" }
  }

  $uninstall = Join-Path $exe.DirectoryName "uninstall.exe"
  if (-not (Test-Path -LiteralPath $uninstall)) { throw "Installed uninstaller missing" }
  $removed = Start-Process -FilePath $uninstall -ArgumentList "/S" -PassThru
  if (-not $removed.WaitForExit(120000) -or $removed.ExitCode -ne 0) { throw "Uninstall failed" }
  if (Test-Path -LiteralPath $exe.FullName) { throw "Installed executable remained after uninstall" }
  $dataHome = Join-Path $env:APPDATA "Uchenik"
  if (Test-Path -LiteralPath $dataHome) {
    # Keep the fresh profile available for diagnostics and start upgrade with a fresh profile.
    Move-Item -LiteralPath $dataHome -Destination (Join-Path $env:RUNNER_TEMP "uchenik-clean-profile")
  }
  Write-Output "CLEAN_INSTALL_AND_KERNEL_STOP_OK"
  exit 0
}
function Stop-UchenikWindow {
  for ($round = 0; $round -lt 8; $round++) {
    $ids = @(Get-CimInstance Win32_Process | Where-Object {
      $cmd = $_.CommandLine
      if ($cmd -and ($cmd -match "(?i)(^|\s)mcp(\s|$)")) { return $false }
      if ($_.Name -match "mcp") { return $false }
      $_.Name -eq "uchenik.exe"
    } | Select-Object -ExpandProperty ProcessId)
    if ($ids.Count -eq 0) { return }
    foreach ($id in $ids) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 1
  }
}
function Wait-Core {
  $found = $false
  $deadline = (Get-Date).AddSeconds(60)
  while ((Get-Date) -lt $deadline) {
    $rt = Get-UchenikRuntime
    if ($rt) {
      $savedProxy = [System.Net.WebRequest]::DefaultWebProxy
      [System.Net.WebRequest]::DefaultWebProxy = $null
      try {
        $ready = Invoke-RestMethod -Uri "http://127.0.0.1:$($rt.port)/health" -Headers @{ Authorization = "Bearer $($rt.token)" } -TimeoutSec 4
        if ($ready.name -eq "uchenik" -and $ready.role -eq "human" -and $ready.version -eq $expected) {
          $script:port = $rt.port
          $script:token = $rt.token
          $found = $true
        }
      } catch {
      } finally {
        [System.Net.WebRequest]::DefaultWebProxy = $savedProxy
      }
    }
    if ($found) { break }
    Start-Sleep -Seconds 2
  }
  return $found
}
function Save-Page([string]$Page, [string]$FileName) {
  $up = $false
  foreach ($attempt in 1, 2) {
    Stop-UchenikWindow
    Start-Sleep -Seconds 1
    $env:UCHENIK_START_PAGE = $Page
    Start-Process -FilePath $exe.FullName | Out-Null
    if ((Wait-Core) -and (@(Get-Process -Name "uchenik" -ErrorAction SilentlyContinue).Count -gt 0)) {
      $up = $true
      break
    }
  }
  if (-not $up) {
    Write-Output "HEALTH_DOWN $Page"
    exit 1
  }
  Start-Sleep -Seconds 5
  $shot = New-Object System.Drawing.Bitmap $bounds.Width, $bounds.Height
  $pen = [System.Drawing.Graphics]::FromImage($shot)
  $pen.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
  $path = Join-Path (Get-Location) $FileName
  $shot.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
  $pen.Dispose()
  $shot.Dispose()
  $length = (Get-Item $path).Length
  Write-Output "saved $path $length"
  if ($length -lt 20000) {
    Write-Output "SCREENSHOT_TOO_SMALL $path"
    exit 1
  }
}
Save-Page "learning" "app-learning.png"
Save-Page "float" "app-float.png"
Save-Page "webinar-light" "app-webinar-light.png"
Save-Page "webinar-dark" "app-webinar-dark.png"
python probes/check-catalog.py
if ($LASTEXITCODE -ne 0) { Write-Output "CATALOG_MISSING"; exit 1 }
Save-Page "chat" "app-chat.png"
Save-Page "knowledge" "app-knowledge.png"
Save-Page "notes" "app-notes.png"
Save-Page "skills" "app-skills.png"
Save-Page "development" "app-development.png"
Save-Page "connect" "app-connect.png"
Save-Page "telegram" "app-telegram.png"
Save-Page "settings" "app-settings.png"
Save-Page "activity" "app-activity.png"
Save-Page "ready" "app-home-ready.png"
Save-Page "wizard" "app-wizard.png"
Save-Page "home-dark" "app-home-dark.png"
Save-Page "home-1024" "app-home-1024.png"
Save-Page "shtirlits" "app-shtirlits.png"
python probes/check-actions.py
if ($LASTEXITCODE -ne 0) { Write-Output "ACTIONS_FAILED"; exit 1 }
function Get-WindowTitles {
  $rows = @()
  Get-Process | Where-Object { $_.MainWindowTitle } | ForEach-Object { $rows += ($_.ProcessName + "=" + $_.MainWindowTitle) }
  return $rows
}
$before = Get-WindowTitles
$start = @{ start = $true } | ConvertTo-Json -Compress
function Send-Local([string]$Path, [string]$Body, [string]$Need) {
  $last = "no reply"
  $payload = [System.Text.Encoding]::UTF8.GetBytes($Body)
  foreach ($attempt in 1, 2, 3) {
    $client = $null
    try {
      $client = New-Object System.Net.Sockets.TcpClient
      $client.ReceiveTimeout = 15000
      $client.SendTimeout = 15000
      $client.Connect("127.0.0.1", [int]$port)
      $stream = $client.GetStream()
      $head = "POST $Path HTTP/1.1`r`nHost: 127.0.0.1:${port}`r`nAuthorization: Bearer $token`r`nContent-Type: application/json`r`nContent-Length: $($payload.Length)`r`nConnection: close`r`n`r`n"
      $hb = [System.Text.Encoding]::ASCII.GetBytes($head)
      $stream.Write($hb, 0, $hb.Length)
      $stream.Write($payload, 0, $payload.Length)
      $stream.Flush()
      $ms = New-Object System.IO.MemoryStream
      $buf = New-Object byte[] 2048
      while ($true) {
        $n = 0
        try { $n = $stream.Read($buf, 0, $buf.Length) } catch { if ($ms.Length -gt 0) { break } else { throw } }
        if ($n -le 0) { break }
        $ms.Write($buf, 0, $n)
      }
      $text = [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
      if ($text -notmatch "HTTP/1\.[01] 200") {
        $last = "not 200"
      } elseif ($Need -and ($text -notmatch [regex]::Escape($Need))) {
        $last = "body"
      } else {
        return
      }
    } catch {
      $last = $_.Exception.Message
      if ($last.Length -gt 160) { $last = $last.Substring(0, 160) }
    } finally {
      if ($client) { $client.Close() }
    }
    Start-Sleep -Seconds 1
  }
  Write-Output ("API_DOWN " + $Path + " " + $last)
  exit 1
}
Send-Local "/v1/webinar" $start
Send-Local "/v1/capture" $start
Start-Sleep -Seconds 60
$after = Get-WindowTitles
$stop = @{ stop = $true } | ConvertTo-Json -Compress
$finish = @{ text = " " } | ConvertTo-Json -Compress
Send-Local "/v1/webinar" $finish ""
Send-Local "/v1/capture" $stop ""
$bad = "powershell","cmd","python","ffmpeg","conhost","WindowsTerminal"
$fresh = @()
foreach ($row in $after) {
  if ($before -notcontains $row) {
    foreach ($name in $bad) {
      if ($row.StartsWith($name)) { $fresh += $row }
    }
  }
}
if ($fresh.Count -gt 0) {
  Write-Output ("CONSOLE_WINDOW " + ($fresh -join ", "))
  exit 1
}
New-Item -ItemType Directory -Force -Path artifacts | Out-Null
$env:UCHENIK_ACCEPT_PORT = "$port"
$env:UCHENIK_ACCEPT_TOKEN = $token
$env:UCHENIK_ACCEPT_VERSION = $expected
if ($upgradeMarker) { $env:UCHENIK_ACCEPT_MARKER = $upgradeMarker }
python probes/accept-installed.py --out artifacts/acceptance.md
Remove-Item Env:\UCHENIK_ACCEPT_TOKEN -ErrorAction SilentlyContinue
if ($LASTEXITCODE -ne 0) { Write-Output "ACCEPTANCE_FAILED"; exit 1 }
$core = Get-ChildItem -Path $exe.DirectoryName -Filter "*uchenik-core*.exe" -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $core) {
  Write-Output "NO_INSTALLED_CORE"
  exit 1
}
$wav = Join-Path (Get-Location) "core\tests\fixtures\ru-short.wav"
python probes/check-frozen.py $core.FullName $env:TEMP $wav
if ($LASTEXITCODE -ne 0) { Write-Output "INSTALLED_CHECK_FAILED"; exit 1 }
$window = Get-Process -Name "uchenik" -ErrorAction SilentlyContinue | Select-Object -First 1
if ($window) {
  $window.CloseMainWindow() | Out-Null
  Start-Sleep -Seconds 3
}
try {
  $still = Invoke-RestMethod -Uri "http://127.0.0.1:${port}/health" -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 8
} catch {
  Write-Output "KERNEL_DIED"
  exit 1
}
if ($still.version -ne $expected) {
  Write-Output "VERSION_LOST"
  exit 1
}
$cores = @(Get-Process | Where-Object { $_.ProcessName -like "uchenik-core*" })
# Одно ядро. Сборка PyInstaller onefile показывает его двумя процессами, не десятком.
if ($cores.Count -lt 1 -or $cores.Count -gt 2) {
  Write-Output ("CORE_COUNT " + $cores.Count)
  exit 1
}
$bye = @{ confirmation = $true } | ConvertTo-Json -Compress
try {
  Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:${port}/v1/runtime/stop" -Headers @{ Authorization = "Bearer $token" } -ContentType application/json -Body $bye | Out-Null
} catch {
  Write-Output "STOP_FAILED"
  exit 1
}
Start-Sleep -Seconds 2
Get-Process | Where-Object { $_.ProcessName -like "uchenik*" } | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 2
$left = @(Get-Process | Where-Object { $_.ProcessName -like "uchenik*" })
if ($left.Count -gt 0) {
  Write-Output ("CORE_LEAK " + (($left | ForEach-Object { $_.ProcessName }) -join ","))
  exit 1
}
Write-Output "NO_LEFTOVER"
exit 0
