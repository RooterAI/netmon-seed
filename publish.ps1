# netmon seed — публикация пакета
# Копирует свежий клиент в public\, считает SHA-256, пишет manifest.json,
# коммитит изменения и (с -Push) отправляет в GitHub.
#
#   .\publish.ps1 -Version 2.3.1
#   .\publish.ps1 -Version 2.3.1 -Push
param(
    [string]$Version = '',
    [string]$Source = '..\tools\netmon_cpp\netmon.exe',
    [string]$Remote = 'origin',
    [string]$Branch = 'main',
    [switch]$Push,
    # Публикация файла, чьё дерево не совпадает с текущим, — только осознанно.
    [switch]$AllowTreeMismatch,
    # M-237: публикация файла, чей встроенный номер версии не совпадает с -Version,
    # — только осознанно (иначе манифест 3.20.53, а --cli status 3.20.52).
    [switch]$AllowVersionMismatch
)

# Вывод утилиты на русском: без явной кодировки кириллица декодируется как CP866,
# и разбор «дерево сборки» из --cli self ложно падает (наблюдали 17.11).
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$public = Join-Path $root 'public'
$srcExe = if ([System.IO.Path]::IsPathRooted($Source)) { Resolve-Path $Source }
           else { Resolve-Path (Join-Path $root $Source) }

# Идемпотентность: повторная публикация того же образа — не ошибка.
# 16.11 в 01:24 и 01:26 фаза publish падала на проверке провенанса («дерево файла
# d122ce26 не совпадает с деревом на диске 24738c56»), хотя в public\ уже лежал
# тот же байт-в-байт образ: система и пакет были 3.20.24. Проверка провенанса
# остаётся, но только для случая, когда публикуемый образ отличается от того,
# что уже опубликован.
$dstExe0 = Join-Path $public 'netmon.exe'
$manifest0 = Join-Path $public 'manifest.json'
if ((Test-Path -LiteralPath $dstExe0) -and (Test-Path -LiteralPath $manifest0)) {
    $srcHash0 = (Get-FileHash -LiteralPath $srcExe -Algorithm SHA256).Hash.ToLower()
    $dstHash0 = (Get-FileHash -LiteralPath $dstExe0 -Algorithm SHA256).Hash.ToLower()
    $m0 = $null
    try { $m0 = (Get-Content -LiteralPath $manifest0 -Raw) | ConvertFrom-Json } catch { $m0 = $null }
    if ($srcHash0 -eq $dstHash0 -and $m0 -and "$($m0.sha256)" -eq $srcHash0) {
        Write-Host ("уже опубликовано: версия {0}, sha256 {1}, публиковать нечего" -f $m0.version, $srcHash0.Substring(0, 8))
        exit 0
    }
}

# Провенанс (B-1, этап 13). 00:23:52 и 23:57 в public лежали два разных образа
# с одной версией 3.20.21: у одного дерево менялось во время компиляции, у другого
# метки не было вовсе. Публикуем только файл, чья метка совпадает с деревом на диске.
$dirtyPath = "$srcExe.dirty"
if (Test-Path -LiteralPath $dirtyPath) {
    $why = Get-Content -LiteralPath $dirtyPath -Raw -ErrorAction SilentlyContinue
    if (-not $AllowTreeMismatch) {
        throw "файл помечен dirty, публикация запрещена ($dirtyPath): $why"
    }
    Write-Host "внимание: файл помечен dirty, публикация по -AllowTreeMismatch: $why"
}

function Get-TreeHashNow {
    param([string]$Dir)
    $files = @(Get-ChildItem -LiteralPath $Dir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -in '.cpp', '.h', '.rc' -and $_.Name -ne 'build_info.h' })
    if (-not $files) { return $null }
    # Тот же побайтовый порядок, что в build.ps1: иначе сборка (pwsh 7) и эта
    # публикация (powershell.exe 5.1) видят разные хеши одного дерева (B-1j).
    $names = [string[]]@($files.Name)
    [Array]::Sort($names, [StringComparer]::Ordinal)
    $parts = foreach ($n in $names) {
        $f = Join-Path $Dir $n
        "${n}:$((Get-Item -LiteralPath $f).Length):$((Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash)"
    }
    $text = [Text.Encoding]::UTF8.GetBytes(($parts -join "`n"))
    (Get-FileHash -InputStream ([IO.MemoryStream]::new($text)) -Algorithm SHA256).Hash.ToLower().Substring(0, 8)
}

$repoRoot = Split-Path -Parent $root
$srcDir = Join-Path $repoRoot 'tools\netmon_cpp\src'
$treeNow = Get-TreeHashNow $srcDir

# --local обязателен: без него команда уходит работающему окну, и версия берётся
# у живого процесса, а не у публикуемого файла (так манифест однажды разошёлся
# с бинарником). Тем же вызовом берём метку сборки и дерево.
$selfOut = & $srcExe --cli self --local 2>&1 | Out-String
$buildStamp = $null
$treeInExe = $null
if ($selfOut -match 'сборка\s*:\s*(\S+?),\s*дерево\s*(\S+)') {
    $buildStamp = $Matches[1]
    $treeInExe = $Matches[2]
}
if (-not $treeInExe -or $treeInExe -eq 'unknown') {
    if (-not $AllowTreeMismatch) { throw "публикуемый файл не сообщает дерево сборки (--cli self): $($srcExe)" }
    Write-Host 'внимание: файл без метки дерева, публикация по -AllowTreeMismatch'
} elseif ($treeNow -and $treeInExe -ne $treeNow) {
    if (-not $AllowTreeMismatch) {
        throw "дерево файла $treeInExe не совпадает с деревом на диске $treeNow — публикация запрещена"
    }
    Write-Host "внимание: дерево файла $treeInExe, на диске $treeNow — публикация по -AllowTreeMismatch"
}

if (-not $Version) {
    # версию берём из того же вызова, что и метку сборки
    if ($selfOut -match 'версия\s*:\s*([0-9]+\.[0-9]+\.[0-9]+)') { $Version = $Matches[1] }
    if (-not $Version) { throw 'укажите -Version x.y.z' }
}

# M-237: номер версии живёт в tools\netmon_cpp\src\version.h и попадает в файл при
# сборке, а манифест пишется из -Version. Расхождение уже случалось: манифест
# 3.20.53/54, а verify и владелец видели 3.20.52 — «выпущено» было неправдой.
if ($selfOut -match 'версия\s*:\s*([0-9]+\.[0-9]+\.[0-9]+)') {
    $exeVersion = $Matches[1]
    if ($exeVersion -ne $Version) {
        if (-not $AllowVersionMismatch) {
            throw ("встроенная версия файла {0} не совпадает с -Version {1} — " -f $exeVersion, $Version) +
                  'поправьте src\version.h и пересоберите (или -AllowVersionMismatch)'
        }
        Write-Host "внимание: файл сообщает версию $exeVersion, публикуем как $Version (-AllowVersionMismatch)"
    }
}

New-Item -ItemType Directory -Path $public -Force | Out-Null
$dstExe = Join-Path $public 'netmon.exe'
Copy-Item -LiteralPath $srcExe -Destination $dstExe -Force

# Карта символов едет вместе с образом (M-193): без неё релизный гейт видит
# «map 12:45:59 при exe 14:13:01» и валит выпуск, а разбор падений по адресам
# (то, чем нашли M-187) становится невозможен — карта описывает другой код.
$mapSrc = "$srcExe.map"
$dstMap = Join-Path $public 'netmon.exe.map'
if (Test-Path -LiteralPath $mapSrc) {
    Copy-Item -LiteralPath $mapSrc -Destination $dstMap -Force
} else {
    Write-Host "предупреждение: карты символов нет рядом с образом ($mapSrc) — гейт попросит её отдельно"
}

$hash = (Get-FileHash -LiteralPath $dstExe -Algorithm SHA256).Hash.ToLower()
$size = (Get-Item -LiteralPath $dstExe).Length


# P0-5: подпись манифеста. Закрытый ключ — у владельца (config\netmon\update-private.key,
# в git не идёт); открытый вшит в бинарник (src\update_pubkey.h). Без подписи
# обновление не принимается, если не задано [netmon] allow_unsigned_update=1.
$signature = $null
$repoRoot = Split-Path -Parent $root   # publish.ps1 лежит в dist\, ключ и подписант — в корне репозитория
$privKey = Join-Path $repoRoot "config\netmon\update-private.key"
$signer = $srcExe   # подписывает сам публикуемый образ (он уже умеет update sign)
if ((Test-Path -LiteralPath $privKey) -and (Test-Path -LiteralPath $signer)) {
    $signature = (& $signer --cli update sign $dstExe $privKey 2>&1 | Select-Object -First 1)
    if ($signature -and ($signature -notmatch "^[A-Za-z0-9+/=]+$")) {
        Write-Host ("подпись не создана: " + $signature)
        $signature = $null
    }
}
if (-not $signature) { Write-Host "ВНИМАНИЕ: манифест без подписи (нет ключа или подписанта)" }
$manifest = [ordered]@{
    version = $Version
    file    = 'netmon.exe'
    sha256  = $hash
    size    = $size
    notes   = 'netmon seed: мониторинг сети, VPN, хотспот, самодиагностика'
    updated = (Get-Date).ToString('yyyy-MM-dd')
    signature = $signature
}
# Провенанс в манифесте: по нему видно, из какого дерева собран образ, не запуская его.
if ($treeInExe) { $manifest.tree = $treeInExe }
if ($buildStamp) { $manifest.build = $buildStamp }
$manifestPath = Join-Path $public 'manifest.json'
($manifest | ConvertTo-Json -Depth 4) | Set-Content -LiteralPath $manifestPath -Encoding UTF8

Write-Host ("version:  " + $Version)
Write-Host ("sha256:   " + $hash)
Write-Host ("size:     " + $size + " bytes")
Write-Host ("manifest: " + $manifestPath)

if (-not (Test-Path (Join-Path $root '.git'))) {
    git -C $root init | Out-Null
    git -C $root branch -M $Branch
}
git -C $root add -A
$stamp = Get-Date -Format 'yyyy-MM-dd HH:mm'
git -C $root commit -m ("seed " + $Version + " (" + $stamp + ")") | Out-Null
Write-Host 'committed'

if ($Push) {
    Write-Host ("pushing to " + $Remote + " " + $Branch)
    git -C $root push -u $Remote $Branch
} else {
    Write-Host 'push skipped (use -Push); remote must point to your GitHub repository'
}
