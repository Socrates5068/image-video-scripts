<#
.SYNOPSIS
    Convierte videos a H.265 (HEVC) con el codificador por software x265 (CPU).

.DESCRIPTION
    - Video: libx265. Por defecto usa calidad constante (CRF 24): el codificador gasta
      solo los bits que necesita cada escena, así que el tamaño final depende del contenido.
    - Con -VideoKbps se usa un bitrate fijo, codificado en 2 pasadas (más preciso que una).
    - Audio: Opus estéreo. Por defecto copia el bitrate del original (máx. 510 kbps).
    - Conserva metadatos (fecha de grabación, GPS, etc.) y las fechas del archivo original.
    - Por defecto BORRA el original, pero solo si la conversión terminó bien, la duración
      coincide y el archivo nuevo es más chico que el original.

.EXAMPLE
    .\super_compress_to_H265.ps1                                  # CRF 24, preset slow
    .\super_compress_to_H265.ps1 -Crf 26                          # más compresión, algo menos de calidad
    .\super_compress_to_H265.ps1 -VideoKbps 1300 -AudioKbps 96    # bitrate fijo en 2 pasadas
    .\super_compress_to_H265.ps1 -Preset veryslow -TenBit
    .\super_compress_to_H265.ps1 -KeepOriginal -Path "D:\Videos"
#>
[CmdletBinding()]
param(
    # Calidad constante: menor = mejor calidad y más peso. Para 1080p, 22-26 es lo habitual.
    [ValidateRange(0, 51)]
    [int]$Crf = 24,

    # Si se indica, se ignora -Crf y se codifica a este bitrate en 2 pasadas
    [ValidateRange(100, 100000)]
    [int]$VideoKbps,

    # Si no se indica, se usa el bitrate de audio del original
    [ValidateRange(6, 510)]
    [int]$AudioKbps,

    # Si se indica, NO se borran los originales
    [switch]$KeepOriginal,

    # ultrafast = más rápido / archivo más grande ... veryslow = más lento / archivo más chico
    [ValidateSet('ultrafast', 'superfast', 'veryfast', 'faster', 'fast', 'medium', 'slow', 'slower', 'veryslow')]
    [string]$Preset = 'slow',

    # Codifica en 10 bits (Main10): algo más de compresión y menos bandas en degradados.
    # Algunos televisores o teléfonos viejos no lo reproducen.
    [switch]$TenBit,

    [string]$Path = '.',

    [string[]]$Extensions = @('.mp4', '.mts', '.mkv', '.3gp')
)

# --- Comprobaciones previas ---------------------------------------------------
foreach ($tool in 'ffmpeg', 'ffprobe') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        Write-Host "No se encontró '$tool' en el PATH." -ForegroundColor Red
        exit 1
    }
}

$fixedVideo = $PSBoundParameters.ContainsKey('VideoKbps')
$fixedAudio = $PSBoundParameters.ContainsKey('AudioKbps')

$vTxt = if ($fixedVideo) { "$VideoKbps kbps (2 pasadas)" } else { "CRF $Crf" }
$aTxt = if ($fixedAudio) { "$AudioKbps kbps" } else { "igual al original" }
$bTxt = if ($TenBit) { '10 bits' } else { '8 bits' }
Write-Host "Video: x265 (CPU) $vTxt, $bTxt | Audio: Opus $aTxt | Preset: $Preset" -ForegroundColor Yellow
if ($KeepOriginal) {
    Write-Host "Los originales se CONSERVARÁN." -ForegroundColor Yellow
} else {
    Write-Host "Los originales se BORRARÁN tras una conversión verificada (usa -KeepOriginal para conservarlos)." -ForegroundColor Yellow
}

# --- Funciones ----------------------------------------------------------------
function Get-VideoDuration([string]$File) {
    $out = & ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 $File 2>$null |
        Select-Object -First 1
    $d = 0.0
    if ([double]::TryParse("$out", [Globalization.NumberStyles]::Float,
            [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { return $d }
    return $null
}

# Devuelve el bitrate de audio (kbps) de la primera pista del original, o $null
function Get-SourceAudioKbps([string]$File) {
    $out = & ffprobe -v error -select_streams a:0 -show_entries stream=bit_rate `
        -of default=noprint_wrappers=1:nokey=1 $File 2>$null | Select-Object -First 1
    $n = 0.0
    if ([double]::TryParse("$out", [Globalization.NumberStyles]::Float,
            [Globalization.CultureInfo]::InvariantCulture, [ref]$n) -and $n -gt 0) {
        return [int][Math]::Round($n / 1000)
    }
    return $null
}

# Si VKbps es 0 se codifica con CRF; si no, a ese bitrate en 2 pasadas
function Invoke-Encode([string]$InFile, [string]$OutFile, [int]$VKbps, [int]$AKbps) {
    $pixFmt = if ($TenBit) { 'yuv420p10le' } else { 'yuv420p' }

    $inArgs    = @('-hide_banner', '-loglevel', 'error', '-stats', '-y', '-i', $InFile)
    $videoArgs = @('-c:v', 'libx265', '-preset', $Preset, '-pix_fmt', $pixFmt)
    $outArgs   = @('-map', '0:v:0', '-map', '0:a?',
                   '-map_metadata', '0',
                   '-movflags', '+use_metadata_tags+faststart')
    $tailArgs  = @('-tag:v', 'hvc1',
                   '-c:a', 'libopus', '-b:a', "${AKbps}k", '-ac', '2',
                   $OutFile)

    if ($VKbps -le 0) {
        $a = $inArgs + $outArgs + $videoArgs +
             @('-crf', "$Crf", '-x265-params', 'log-level=error') + $tailArgs
        & ffmpeg @a
        return ($LASTEXITCODE -eq 0)
    }

    # 2 pasadas. El archivo de estadísticas va en TEMP con un nombre sin rutas,
    # porque x265-params usa ':' como separador y rompería con "C:\..."
    $stats = "x265_$([guid]::NewGuid().ToString('N')).log"
    Push-Location -LiteralPath $env:TEMP
    try {
        Write-Host "  Pasada 1 de 2 (análisis)..." -ForegroundColor DarkCyan
        $p1 = $inArgs + @('-map', '0:v:0') + $videoArgs +
              @('-b:v', "${VKbps}k", '-x265-params', "pass=1:stats=${stats}:log-level=error",
                '-an', '-f', 'null', '-')
        & ffmpeg @p1
        if ($LASTEXITCODE -ne 0) { return $false }

        Write-Host "  Pasada 2 de 2 (codificación)..." -ForegroundColor DarkCyan
        $p2 = $inArgs + $outArgs + $videoArgs +
              @('-b:v', "${VKbps}k", '-x265-params', "pass=2:stats=${stats}:log-level=error") + $tailArgs
        & ffmpeg @p2
        return ($LASTEXITCODE -eq 0)
    }
    finally {
        Remove-Item -Path (Join-Path $env:TEMP "$stats*") -ErrorAction SilentlyContinue
        Pop-Location
    }
}

# --- Proceso principal --------------------------------------------------------
# Se toma la lista completa antes de empezar, para no procesar los archivos recién creados
$files = @(Get-ChildItem -LiteralPath $Path -Recurse -File |
    Where-Object {
        $Extensions -contains $_.Extension.ToLower() -and
        $_.BaseName -notmatch '_h265(\.partial)?$'
    })

$ok = 0; $skipped = 0; $failed = 0; $noGain = 0
$bytesBefore = 0L; $bytesAfter = 0L
$totalTimer = [Diagnostics.Stopwatch]::StartNew()

foreach ($f in $files) {
    $finalName   = Join-Path $f.DirectoryName "$($f.BaseName)_h265.mp4"
    $partialName = Join-Path $f.DirectoryName "$($f.BaseName)_h265.partial.mp4"

    if (Test-Path -LiteralPath $finalName) {
        Write-Host "Saltando $($f.Name) - ya fue convertido previamente." -ForegroundColor DarkGray
        $skipped++
        continue
    }

    Write-Host "`nProcesando: $($f.FullName)" -ForegroundColor Cyan

    $vk = if ($fixedVideo) { $VideoKbps } else { 0 }
    $ak = if ($fixedAudio) { $AudioKbps } else { Get-SourceAudioKbps $f.FullName }
    if (-not $ak) { $ak = 96 }
    $ak = [Math]::Min([Math]::Max($ak, 6), 510)   # límite de Opus estéreo

    $vInfo = if ($vk -gt 0) { "$vk kbps" } else { "CRF $Crf" }
    Write-Host "  Video: $vInfo | Audio: $ak kbps" -ForegroundColor DarkCyan

    $timer = [Diagnostics.Stopwatch]::StartNew()
    $success = Invoke-Encode $f.FullName $partialName $vk $ak
    $timer.Stop()

    if (-not $success -or -not (Test-Path -LiteralPath $partialName)) {
        Write-Host "  ERROR al convertir $($f.Name). Se conserva el original." -ForegroundColor Red
        Remove-Item -LiteralPath $partialName -ErrorAction SilentlyContinue
        $failed++
        continue
    }

    # Verificar que la duración coincida (tolerancia de 2 s o 1 %)
    $dIn  = Get-VideoDuration $f.FullName
    $dOut = Get-VideoDuration $partialName
    if ($dIn -and $dOut) {
        $tol = [Math]::Max(2.0, $dIn * 0.01)
        if ([Math]::Abs($dIn - $dOut) -gt $tol) {
            Write-Host ("  ERROR: duración distinta (original {0:N1}s, nuevo {1:N1}s). Se conserva el original." -f $dIn, $dOut) -ForegroundColor Red
            Remove-Item -LiteralPath $partialName -ErrorAction SilentlyContinue
            $failed++
            continue
        }
    }

    # Al terminar ffmpeg, el antivirus, el indexador o el Explorador (miniaturas) pueden
    # tener el archivo abierto unos segundos: se reintenta el renombrado antes de rendirse.
    $renamed = $false
    for ($i = 1; $i -le 10 -and -not $renamed; $i++) {
        try {
            Rename-Item -LiteralPath $partialName -NewName (Split-Path $finalName -Leaf) -ErrorAction Stop
            $renamed = $true
        } catch {
            if ($i -eq 10) { Write-Host "  $($_.Exception.Message)" -ForegroundColor Red }
            else { Start-Sleep -Seconds 2 }
        }
    }

    if (-not $renamed -or -not (Test-Path -LiteralPath $finalName)) {
        Write-Host "  ERROR: no se pudo renombrar '$(Split-Path $partialName -Leaf)'. Se conservan ambos archivos; renómbralo a mano." -ForegroundColor Red
        $failed++
        continue
    }

    $out = Get-Item -LiteralPath $finalName
    $out.CreationTime  = $f.CreationTime
    $out.LastWriteTime = $f.LastWriteTime

    $elapsed = '{0:hh\:mm\:ss}' -f $timer.Elapsed

    # Si no hubo ahorro, se conservan los dos archivos para que decidas tú
    if ($out.Length -ge $f.Length) {
        Write-Host ("  AVISO: el nuevo no es más chico ({0:N1} MB -> {1:N1} MB, {2}). Se conservan ambos; prueba un -Crf más alto." -f ($f.Length / 1MB), ($out.Length / 1MB), $elapsed) -ForegroundColor Yellow
        $noGain++
        continue
    }

    $bytesBefore += $f.Length
    $bytesAfter  += $out.Length
    $pct = 100 - ($out.Length / $f.Length * 100)
    Write-Host ("  OK: {0:N1} MB -> {1:N1} MB ({2:N0}% menos) en {3}" -f ($f.Length / 1MB), ($out.Length / 1MB), $pct, $elapsed) -ForegroundColor Green

    if (-not $KeepOriginal) {
        Remove-Item -LiteralPath $f.FullName -Force
        Write-Host "  Original eliminado." -ForegroundColor DarkGray
    }
    $ok++
}

$totalTimer.Stop()
Write-Host "`n¡Conversión masiva de videos completada!" -ForegroundColor Green
Write-Host ("Convertidos: $ok | Sin ahorro: $noGain | Saltados: $skipped | Con error: $failed | Tiempo total: {0:hh\:mm\:ss}" -f $totalTimer.Elapsed)
if ($bytesBefore -gt 0) {
    Write-Host ("Espacio: {0:N2} GB -> {1:N2} GB (ahorro {2:N2} GB)" -f ($bytesBefore / 1GB), ($bytesAfter / 1GB), (($bytesBefore - $bytesAfter) / 1GB)) -ForegroundColor Green
}