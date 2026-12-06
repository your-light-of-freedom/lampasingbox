<# : LAMPA CLIENT helper installer (batch + PowerShell)
@echo off
chcp 65001 >nul
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -Command "$f='%~f0'; iex ((Get-Content -LiteralPath $f -Encoding UTF8) -join [char]10)"
echo.
pause
goto :EOF
#>

# ============================================================================
#  Устанавливает в %LOCALAPPDATA%\LampaClient:
#    sing-box.exe  — ядро (VLESS + Reality, uTLS), скачивается с GitHub SagerNet/sing-box
#    host.ps1/.cmd — мост между расширением и ядром (Chrome Native Messaging)
#  и регистрирует мост для Chrome / Edge / Yandex / Brave / Chromium (HKCU, без прав администратора).
# ============================================================================

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$HostName = 'com.lampa.client'
$OldHost  = 'com.razdel.client'   # прежнее имя (RAZDEL CLIENT) — убираем после установки
# ID расширения. Если Chrome Web Store выдал другой ID — допишите его в этот список.
$ExtIds   = @('hjagmigldalgnkpndfpckgfdifnojhan')
$Fallback = '1.12.0'
$Dir      = Join-Path $env:LOCALAPPDATA 'LampaClient'
$OldDir   = Join-Path $env:LOCALAPPDATA 'RazdelClient'

function Say($t, $c = 'Gray') { Write-Host $t -ForegroundColor $c }

Say ''
Say '  LAMPA CLIENT — установка помощника Singbox' Magenta
Say '  ------------------------------------------' Magenta
New-Item -ItemType Directory -Force $Dir | Out-Null

# Остановить уже запущенное ядро, иначе exe не перезаписать
Get-Process sing-box -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$Dir*" } | Stop-Process -Force -ErrorAction SilentlyContinue

# ---------- 1. sing-box ----------
$arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } elseif ([Environment]::Is64BitOperatingSystem) { 'amd64' } else { '386' }
$url = $null
try {
  Say '  Ищу последнюю версию sing-box…'
  $rel = Invoke-RestMethod 'https://api.github.com/repos/SagerNet/sing-box/releases/latest' -Headers @{ 'User-Agent' = 'lampa-installer' } -UseBasicParsing
  $asset = $rel.assets | Where-Object { $_.name -match "windows-$arch\.zip$" -and $_.name -notmatch 'legacy' } | Select-Object -First 1
  if ($asset) { $url = $asset.browser_download_url }
} catch { }
if (-not $url) { $url = "https://github.com/SagerNet/sing-box/releases/download/v$Fallback/sing-box-$Fallback-windows-$arch.zip" }

$tmp = Join-Path $env:TEMP ('lampa-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force $tmp | Out-Null
try {
  Say "  Скачиваю $url"
  Invoke-WebRequest $url -OutFile "$tmp\sb.zip" -UseBasicParsing -Headers @{ 'User-Agent' = 'lampa-installer' }
  Expand-Archive "$tmp\sb.zip" "$tmp\x" -Force
  $exe = Get-ChildItem "$tmp\x" -Recurse -Filter 'sing-box.exe' | Select-Object -First 1
  if (-not $exe) { throw 'В архиве нет sing-box.exe' }
  Get-ChildItem $exe.DirectoryName -File | Where-Object { $_.Extension -in '.exe', '.dll' } | Copy-Item -Destination $Dir -Force
} catch {
  Say "  Не удалось скачать sing-box: $($_.Exception.Message)" Red
  Say "  Скачайте архив вручную с https://github.com/SagerNet/sing-box/releases" Yellow
  Say "  и положите sing-box.exe в $Dir, затем запустите установщик ещё раз." Yellow
  if (-not (Test-Path "$Dir\sing-box.exe")) { exit 1 }
} finally {
  Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

$ver = ((& "$Dir\sing-box.exe" version 2>$null) | Select-Object -First 1) -replace '^sing-box version\s*', ''
Say "  sing-box $ver установлен" Green
if ($ver -match '^1\.(\d+)\.' -and [int]$Matches[1] -lt 12) { Say '  Внимание: нужна версия 1.12 или новее' Yellow }

# ---------- 2. мост native messaging ----------
$hostPs1 = @'
# LAMPA CLIENT native messaging host: запускает и останавливает sing-box по команде расширения.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # никакого лишнего вывода в stdout — он занят протоколом
$Dir     = Split-Path -Parent $MyInvocation.MyCommand.Path
$Exe     = Join-Path $Dir 'sing-box.exe'
$Cfg     = Join-Path $Dir 'config.json'
$Log     = Join-Path $Dir 'sing-box.log'
$PidFile = Join-Path $Dir 'sing-box.pid'
$PortFile= Join-Path $Dir 'sing-box.port'
$stdin   = [Console]::OpenStandardInput()
$stdout  = [Console]::OpenStandardOutput()

function Read-Exact([int]$n) {
  $buf = New-Object byte[] $n; $off = 0
  while ($off -lt $n) { $r = $stdin.Read($buf, $off, $n - $off); if ($r -le 0) { return $null }; $off += $r }
  return ,$buf
}
function Send-Msg($obj) {
  $b = [Text.Encoding]::UTF8.GetBytes(($obj | ConvertTo-Json -Compress -Depth 5))
  $stdout.Write([BitConverter]::GetBytes([int]$b.Length), 0, 4); $stdout.Write($b, 0, $b.Length); $stdout.Flush()
}
function Get-Core {
  if (Test-Path $PidFile) {
    $id = 0; [void][int]::TryParse((Get-Content $PidFile -Raw).Trim(), [ref]$id)
    $p = Get-Process -Id $id -ErrorAction SilentlyContinue
    if ($p -and $p.ProcessName -eq 'sing-box') { return $p }
  }
  return $null
}
function Stop-Core {
  $p = Get-Core
  if ($p) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue; [void]$p.WaitForExit(3000) }
  Remove-Item $PidFile, $PortFile -ErrorAction SilentlyContinue
}
function Test-Port([int]$port) {
  $c = New-Object Net.Sockets.TcpClient
  try { return $c.ConnectAsync('127.0.0.1', $port).Wait(300) -and $c.Connected } catch { return $false } finally { $c.Close() }
}
function Get-LogTail { if (Test-Path $Log) { ((Get-Content $Log -Tail 6 -ErrorAction SilentlyContinue) -join "`n") } else { '' } }
function Get-Version { try { (((& $Exe version 2>$null) | Select-Object -First 1) -replace '^sing-box version\s*', '').Trim() } catch { $null } }

function Start-Core($msg) {
  # Ошибки отдаются кодом (code) и подробностями (detail): текст на языке пользователя подставляет расширение.
  if (-not (Test-Path $Exe)) { return @{ ok = $false; code = 'NOEXE'; error = 'sing-box.exe not found' } }
  Stop-Core
  $port = [int]$msg.port
  if (Test-Port $port) { return @{ ok = $false; code = 'PORT'; port = $port; error = "Port $port is busy" } }

  $text = ([string]$msg.config).Replace('"__LOGFILE__"', (ConvertTo-Json $Log))
  [IO.File]::WriteAllText($Cfg, $text, (New-Object Text.UTF8Encoding $false))
  Remove-Item $Log -ErrorAction SilentlyContinue

  $ErrorActionPreference = 'Continue'
  $check = ((& $Exe check -c $Cfg --disable-color 2>&1 | ForEach-Object { "$_" }) -join "`n").Trim() -replace '^FATAL\[\d+\]\s*', ''
  $code = $LASTEXITCODE
  $ErrorActionPreference = 'Stop'
  if ($code -ne 0) { return @{ ok = $false; code = 'CONFIG'; detail = $check; error = "Config error: $check" } }

  # Запуск через WMI: процесс не попадает в job-объект браузера, не наследует его каналы и живёт после выхода моста.
  $cmd = "`"$Exe`" run -c `"$Cfg`" -D `"$Dir`" --disable-color"
  $si = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{ ShowWindow = [uint16]0 }
  $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cmd; CurrentDirectory = $Dir; ProcessStartupInformation = $si }
  if ($r.ReturnValue -ne 0) { return @{ ok = $false; code = 'SPAWN'; detail = "$($r.ReturnValue)"; error = "Could not start sing-box ($($r.ReturnValue))" } }
  Set-Content $PidFile $r.ProcessId; Set-Content $PortFile $port

  for ($i = 0; $i -lt 30; $i++) {
    Start-Sleep -Milliseconds 150
    if (-not (Get-Core)) { $tail = Get-LogTail; return @{ ok = $false; code = 'EXITED'; detail = $tail; error = "sing-box exited: $tail" } }
    if (Test-Port $port) { return @{ ok = $true; pid = $r.ProcessId } }
  }
  Stop-Core
  $tail = Get-LogTail
  return @{ ok = $false; code = 'NOPORT'; detail = $tail; error = "sing-box did not open the port: $tail" }
}

try {
  while ($true) {
    $len = Read-Exact 4
    if ($null -eq $len) { break }
    $body = Read-Exact ([BitConverter]::ToInt32($len, 0))
    if ($null -eq $body) { break }
    $msg = [Text.Encoding]::UTF8.GetString($body) | ConvertFrom-Json
    $res = switch ($msg.cmd) {
      'ping'   { $p = Get-Core; @{ ok = $true; singbox = (Get-Version); running = [bool]$p } }
      'status' { $p = Get-Core; $port = if ($p -and (Test-Path $PortFile)) { [int](Get-Content $PortFile -Raw) } else { 0 }; @{ ok = $true; running = [bool]$p; port = $port } }
      'start'  { Start-Core $msg }
      'stop'   { Stop-Core; @{ ok = $true } }
      default  { @{ ok = $false; error = "Unknown command: $($msg.cmd)" } }
    }
    Send-Msg $res
  }
} catch {
  try { Send-Msg @{ ok = $false; error = $_.Exception.Message } } catch { }
}
'@

$utf8 = New-Object Text.UTF8Encoding $true   # BOM — чтобы PowerShell 5.1 верно прочитал кириллицу
[IO.File]::WriteAllText("$Dir\host.ps1", $hostPs1, $utf8)
[IO.File]::WriteAllText("$Dir\host.cmd", "@echo off`r`npowershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"%~dp0host.ps1`" %*`r`n", (New-Object Text.ASCIIEncoding))

$manifest = [ordered]@{
  name            = $HostName
  description     = 'LAMPA CLIENT helper (sing-box)'
  path            = "$Dir\host.cmd"
  type            = 'stdio'
  allowed_origins = @($ExtIds | ForEach-Object { "chrome-extension://$_/" })
}
$manifestPath = "$Dir\$HostName.json"
[IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))

# ---------- 3. регистрация в браузерах ----------
$roots = @(
  'HKCU:\Software\Google\Chrome\NativeMessagingHosts',
  'HKCU:\Software\Chromium\NativeMessagingHosts',
  'HKCU:\Software\Microsoft\Edge\NativeMessagingHosts',
  'HKCU:\Software\Yandex\YandexBrowser\NativeMessagingHosts',
  'HKCU:\Software\BraveSoftware\Brave-Browser\NativeMessagingHosts'
)
foreach ($r in $roots) {
  $k = Join-Path $r $HostName
  New-Item -Path $k -Force | Out-Null
  Set-ItemProperty -Path $k -Name '(default)' -Value $manifestPath
}

# ---------- 4. убираем установку под прежним названием (RAZDEL CLIENT) ----------
if (Test-Path $OldDir) {
  Get-Process sing-box -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$OldDir*" } | Stop-Process -Force -ErrorAction SilentlyContinue
  Start-Sleep -Milliseconds 300
  Remove-Item $OldDir -Recurse -Force -ErrorAction SilentlyContinue
  Say '  Старая версия помощника (RAZDEL CLIENT) удалена' DarkGray
}
foreach ($r in $roots) { Remove-Item -Path (Join-Path $r $OldHost) -Force -ErrorAction SilentlyContinue }

Say ''
Say '  Готово! Вернитесь в расширение и нажмите «Проверить».' Green
Say "  Папка помощника: $Dir" DarkGray
Say '  Удаление: удалите эту папку и ключи com.lampa.client в HKCU\Software\…\NativeMessagingHosts' DarkGray
