<#
.SYNOPSIS
    Convierte videos a H.265 (HEVC) usando la GPU NVIDIA (NVENC + decodificación CUDA).

.DESCRIPTION
    - Video: hevc_nvenc, VBR. Por defecto copia el bitrate del original.
    - Audio: Opus estéreo. Por defecto copia el bitrate del original (máx. 510 kbps).
    - Con -VideoKbps / -AudioKbps se fija un bitrate para todos los archivos.
    - Conserva metadatos (fecha de grabación, GPS, etc.) y las fechas del archivo original.
    - Por defecto BORRA el original, pero solo si la conversión terminó bien y la duración coincide.

.EXAMPLE
    .\super_compress_to_H265.ps1                                  # copia bitrates del original
    .\super_compress_to_H265.ps1 -VideoKbps 1300 -AudioKbps 96
    .\super_compress_to_H265.ps1 -KeepOriginal
    .\super_compress_to_H265.ps1 -Path "D:\Videos" -Preset p7
#>
[CmdletBinding()]
param(
    # Si no se indica, se usa el bitrate de video del original
    [ValidateRange(100, 100000)]
    [int]$VideoKbps,

    # Si no se indica, se usa el bitrate de audio del original
    [ValidateRange(6, 510)]
    [int]$AudioKbps,

    # Si se indica, NO se borran los originales
    [switch]$KeepOriginal,

    # p1 = más rápido / peor calidad ... p7 = más lento / mejor calidad
    [ValidateSet('p1', 'p2', 'p3', 'p4', 'p5', 'p6', 'p7')]
    [string]$Preset = 'p5',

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

$vTxt = if ($fixedVideo) { "$VideoKbps kbps" } else { "igual al original" }
$aTxt = if ($fixedAudio) { "$AudioKbps kbps" } else { "igual al original" }
Write-Host "Video: HEVC NVENC $vTxt | Audio: Opus $aTxt | Preset: $Preset" -ForegroundColor Yellow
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

function Get-ProbeNumber([string]$File, [string[]]$ProbeArgs) {
    $out = & ffprobe -v error @ProbeArgs -of default=noprint_wrappers=1:nokey=1 $File 2>$null |
        Select-Object -First 1
    $n = 0.0
    if ([double]::TryParse("$out", [Globalization.NumberStyles]::Float,
            [Globalization.CultureInfo]::InvariantCulture, [ref]$n) -and $n -gt 0) { return $n }
    return $null
}

# Devuelve el bitrate (kbps) de video y audio del original
function Get-SourceBitrates([System.IO.FileInfo]$File) {
    $p = $File.FullName
    $v = Get-ProbeNumber $p @('-select_streams', 'v:0', '-show_entries', 'stream=bit_rate')
    $a = Get-ProbeNumber $p @('-select_streams', 'a:0', '-show_entries', 'stream=bit_rate')

    # MKV/MTS a veces no guardan el bitrate por pista: se calcula desde el total
    if (-not $v) {
        $total = Get-ProbeNumber $p @('-show_entries', 'format=bit_rate')
        if (-not $total) {
            $dur = Get-VideoDuration $p
            if ($dur) { $total = $File.Length * 8 / $dur }
        }
        if ($total) {
            $audioGuess = if ($a) { $a } else { 128000 }
            $v = [Math]::Max($total - $audioGuess, 100000)
        }
    }

    [pscustomobject]@{
        VideoKbps = if ($v) { [int][Math]::Round($v / 1000) } else { $null }
        AudioKbps = if ($a) { [int][Math]::Round($a / 1000) } else { $null }
    }
}

function Invoke-Encode([string]$InFile, [string]$OutFile, [bool]$FullGpu, [int]$VKbps, [int]$AKbps) {
    $maxRate = [int]($VKbps * 1.5)
    $bufSize = $VKbps * 2

    $a = @('-hide_banner', '-loglevel', 'error', '-stats', '-y')

    if ($FullGpu) {
        # Decodificación en la GPU y los cuadros se quedan en la VRAM (más rápido)
        $a += '-hwaccel', 'cuda', '-hwaccel_output_format', 'cuda'
    }

    $a += '-i', $InFile,
          '-map', '0:v:0', '-map', '0:a?',
          '-map_metadata', '0',
          '-movflags', '+use_metadata_tags+faststart'

    # La GTX 950 (Maxwell) solo codifica HEVC de 8 bits: se fuerza 4:2:0 de 8 bits
    if ($FullGpu) { $a += '-vf', 'scale_cuda=format=nv12' }
    else          { $a += '-pix_fmt', 'yuv420p' }

    $a += '-c:v', 'hevc_nvenc', '-preset', $Preset, '-tune', 'hq', '-rc', 'vbr',
          '-b:v', "${VKbps}k", '-maxrate', "${maxRate}k", '-bufsize', "${bufSize}k",
          '-tag:v', 'hvc1',
          '-c:a', 'libopus', '-b:a', "${AKbps}k", '-ac', '2',
          $OutFile

    & ffmpeg @a
    return ($LASTEXITCODE -eq 0)
}

# --- Proceso principal --------------------------------------------------------
# Se toma la lista completa antes de empezar, para no procesar los archivos recién creados
$files = @(Get-ChildItem -LiteralPath $Path -Recurse -File |
    Where-Object {
        $Extensions -contains $_.Extension.ToLower() -and
        $_.BaseName -notmatch '_h265(\.partial)?$'
    })

$ok = 0; $skipped = 0; $failed = 0
$bytesBefore = 0L; $bytesAfter = 0L

foreach ($f in $files) {
    $finalName   = Join-Path $f.DirectoryName "$($f.BaseName)_h265.mp4"
    $partialName = Join-Path $f.DirectoryName "$($f.BaseName)_h265.partial.mp4"

    if (Test-Path -LiteralPath $finalName) {
        Write-Host "Saltando $($f.Name) - ya fue convertido previamente." -ForegroundColor DarkGray
        $skipped++
        continue
    }

    Write-Host "`nProcesando: $($f.FullName)" -ForegroundColor Cyan

    # Bitrates para este archivo: el fijado por consola o el del original
    $src = $null
    if (-not ($fixedVideo -and $fixedAudio)) { $src = Get-SourceBitrates $f }

    $vk = if ($fixedVideo) { $VideoKbps } elseif ($src.VideoKbps) { $src.VideoKbps } else { 1300 }
    $ak = if ($fixedAudio) { $AudioKbps } elseif ($src.AudioKbps) { $src.AudioKbps } else { 96 }
    $vk = [Math]::Min([Math]::Max($vk, 100), 100000)
    $ak = [Math]::Min([Math]::Max($ak, 6), 510)   # límite de Opus estéreo

    Write-Host "  Video: $vk kbps | Audio: $ak kbps" -ForegroundColor DarkCyan

    # 1) Todo en la GPU; 2) si falla, decodificación por CPU + codificación NVENC
    $success = Invoke-Encode $f.FullName $partialName $true $vk $ak
    if (-not $success) {
        Write-Host "  Falló la decodificación por GPU, reintentando con decodificación por CPU..." -ForegroundColor DarkYellow
        $success = Invoke-Encode $f.FullName $partialName $false $vk $ak
    }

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

    Rename-Item -LiteralPath $partialName -NewName (Split-Path $finalName -Leaf)

    $out = Get-Item -LiteralPath $finalName
    $out.CreationTime  = $f.CreationTime
    $out.LastWriteTime = $f.LastWriteTime

    $bytesBefore += $f.Length
    $bytesAfter  += $out.Length
    $pct = if ($f.Length -gt 0) { 100 - ($out.Length / $f.Length * 100) } else { 0 }
    Write-Host ("  OK: {0:N1} MB -> {1:N1} MB ({2:N0}% menos)" -f ($f.Length / 1MB), ($out.Length / 1MB), $pct) -ForegroundColor Green

    if (-not $KeepOriginal) {
        Remove-Item -LiteralPath $f.FullName -Force
        Write-Host "  Original eliminado." -ForegroundColor DarkGray
    }
    $ok++
}

Write-Host "`n¡Conversión masiva de videos completada!" -ForegroundColor Green
Write-Host "Convertidos: $ok | Saltados: $skipped | Con error: $failed"
if ($bytesBefore -gt 0) {
    Write-Host ("Espacio: {0:N2} GB -> {1:N2} GB (ahorro {2:N2} GB)" -f ($bytesBefore / 1GB), ($bytesAfter / 1GB), (($bytesBefore - $bytesAfter) / 1GB)) -ForegroundColor Green
}