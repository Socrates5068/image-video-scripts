<#
.SYNOPSIS
    Conversion masiva de imagenes a WebP conservando metadatos (EXIF, XMP, IPTC, ICC).

.DESCRIPTION
    Busca imagenes en la carpeta indicada (por defecto, recursivamente), las convierte
    a WebP con FFmpeg, copia los metadatos con ExifTool, restaura las fechas del sistema
    de archivos y, opcionalmente, elimina o envia a la papelera los originales.

    Muestra una barra de progreso con tiempo restante estimado y, al final, el espacio
    ahorrado con la conversion.

    Soporta rutas con caracteres Unicode (★, ½, emojis, japones, etc.): los argumentos
    se pasan a ExifTool mediante un archivo de argumentos UTF-8, evitando el error
    "Wildcards don't work in the directory specification".

.PARAMETER Path
    Carpeta donde buscar imagenes. Por defecto, la carpeta actual.

.PARAMETER Quality
    Calidad WebP (0-100). Por defecto 90. Se ignora con -Lossless.

.PARAMETER Lossless
    Codifica en WebP sin perdida (recomendado para capturas de pantalla o graficos).

.PARAMETER Extensions
    Extensiones a convertir. Por defecto: .jpg .jpeg .png

.PARAMETER OriginalAction
    Que hacer con el original tras una conversion validada:
      Keep    -> conservarlo (por defecto)
      Recycle -> enviarlo a la Papelera de reciclaje (recuperable)
      Delete  -> eliminarlo definitivamente

.PARAMETER NoRecurse
    Procesar solo la carpeta indicada, sin subcarpetas.

.PARAMETER Overwrite
    Volver a convertir aunque ya exista el .webp (util para rehacer archivos que
    quedaron sin metadatos en una ejecucion anterior).

.PARAMETER SkipIfLarger
    Si el WebP resultante pesa igual o mas que el original, se descarta el WebP y
    se conserva el original.

.PARAMETER LogFile
    Ruta del registro de errores. Por defecto: convert_to_webp_<fecha>.log en -Path
    (solo se crea si hay errores o advertencias).

.EXAMPLE
    .\convert_to_webp.ps1
    Convierte todo en la carpeta actual y conserva los originales.

.EXAMPLE
    .\convert_to_webp.ps1 -Path "D:\Fotos" -OriginalAction Recycle -SkipIfLarger

.EXAMPLE
    .\convert_to_webp.ps1 -Overwrite -OriginalAction Delete -WhatIf
    Muestra lo que haria sin tocar ningun archivo.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Path = ".",

    [ValidateRange(0, 100)]
    [int]$Quality = 90,

    [switch]$Lossless,

    [string[]]$Extensions = @(".jpg", ".jpeg", ".png"),

    [ValidateSet("Keep", "Recycle", "Delete")]
    [string]$OriginalAction = "Keep",

    [switch]$NoRecurse,

    [switch]$Overwrite,

    [switch]$SkipIfLarger,

    [string]$LogFile
)

$ErrorActionPreference = "Continue"
Set-StrictMode -Version Latest

# ------------------------------------------------------------
# DEPENDENCIAS
# ------------------------------------------------------------

$FFmpeg = (Get-Command ffmpeg -ErrorAction SilentlyContinue).Source
if (-not $FFmpeg) { throw "ERROR: FFmpeg no esta instalado o no esta en el PATH." }

$ExifTool = (Get-Command exiftool -ErrorAction SilentlyContinue).Source
if (-not $ExifTool) { throw "ERROR: ExifTool no esta instalado o no esta en el PATH." }

if ($OriginalAction -eq "Recycle") {
    Add-Type -AssemblyName Microsoft.VisualBasic
}

$Root = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath
if (-not $LogFile) {
    $LogFile = Join-Path $Root ("convert_to_webp_{0:yyyyMMdd_HHmmss}.log" -f (Get-Date))
}

# Normalizar extensiones (".JPG", "jpg" -> ".jpg")
$Extensions = $Extensions | ForEach-Object {
    $e = $_.Trim().ToLowerInvariant()
    if (-not $e.StartsWith(".")) { ".$e" } else { $e }
}

# ------------------------------------------------------------
# FUNCIONES AUXILIARES
# ------------------------------------------------------------

function Format-Size([double]$Bytes) {
    $sign = if ($Bytes -lt 0) { "-" } else { "" }
    $b = [math]::Abs($Bytes)
    if ($b -ge 1GB) { return "{0}{1:N2} GB" -f $sign, ($b / 1GB) }
    if ($b -ge 1MB) { return "{0}{1:N2} MB" -f $sign, ($b / 1MB) }
    if ($b -ge 1KB) { return "{0}{1:N1} KB" -f $sign, ($b / 1KB) }
    return "{0}{1} B" -f $sign, $b
}

function Write-Log([string]$Level, [string]$Message) {
    $line = "{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}" -f (Get-Date), $Level, $Message
    Add-Content -LiteralPath $script:LogFile -Value $line -Encoding utf8
}

# ExifTool (Perl) recibe la linea de comandos en la pagina de codigos ANSI de
# Windows; caracteres como ★ se convierten en "?" y ExifTool los trata como
# comodines. Pasando los argumentos en un archivo UTF-8 con -charset
# filename=utf8 se evita el problema por completo.
function Invoke-ExifTool([string[]]$Arguments) {
    $argFile = [IO.Path]::GetTempFileName()
    try {
        $lines = @("-charset", "filename=utf8") + $Arguments
        [IO.File]::WriteAllLines($argFile, $lines, [Text.UTF8Encoding]::new($false))
        $output = & $script:ExifTool -charset utf8 -@ $argFile 2>&1
        [pscustomobject]@{
            ExitCode = $LASTEXITCODE
            StdOut   = @($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n"
            StdErr   = @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }) -join "`n"
        }
    }
    finally {
        Remove-Item -LiteralPath $argFile -Force -ErrorAction SilentlyContinue
    }
}

function Remove-Original([IO.FileInfo]$File) {
    switch ($OriginalAction) {
        "Recycle" {
            [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile(
                $File.FullName,
                [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs,
                [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin)
        }
        "Delete" {
            Remove-Item -LiteralPath $File.FullName -Force -ErrorAction Stop
        }
    }
}

# ------------------------------------------------------------
# BUSCAR IMAGENES
# ------------------------------------------------------------

$TempSuffix = ".__webptmp__.webp"

# Limpiar temporales de ejecuciones interrumpidas (Ctrl+C)
Get-ChildItem -LiteralPath $Root -File -Recurse:(-not $NoRecurse) -Filter "*$TempSuffix" -ErrorAction SilentlyContinue |
    Remove-Item -Force -ErrorAction SilentlyContinue

$Files = @(
    Get-ChildItem -LiteralPath $Root -File -Recurse:(-not $NoRecurse) -ErrorAction SilentlyContinue |
    Where-Object { $Extensions -contains $_.Extension.ToLowerInvariant() } |
    Sort-Object FullName
)

$Total = $Files.Count
$Converted = 0
$Skipped = 0
$NotSmaller = 0
$Errors = 0
$Warnings = 0
$OriginalBytes = [long]0
$WebpBytes = [long]0
$StartTime = Get-Date

Write-Host ""
Write-Host "============================================================" -ForegroundColor White
Write-Host " CONVERSION DE IMAGENES A WEBP" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor White
Write-Host "Carpeta:              $Root"
Write-Host "Imagenes encontradas: $Total"
Write-Host ("Modo:                 {0}" -f $(if ($Lossless) { "Sin perdida" } else { "Calidad $Quality" }))
Write-Host "Originales:           $OriginalAction"
if ($Overwrite)    { Write-Host "Sobrescribir WebP existentes: Si" -ForegroundColor Yellow }
if ($SkipIfLarger) { Write-Host "Descartar WebP mas grandes que el original: Si" }
if ($WhatIfPreference) { Write-Host "MODO SIMULACION (-WhatIf): no se modificara nada" -ForegroundColor Magenta }
Write-Host ""

if ($Total -eq 0) {
    Write-Host "No hay imagenes para convertir." -ForegroundColor Yellow
    return
}

# ------------------------------------------------------------
# PROCESAR IMAGENES
# ------------------------------------------------------------

$Index = 0

foreach ($File in $Files) {

    $Index++

    # ---------- Barra de progreso ----------
    $Elapsed = (Get-Date) - $StartTime
    $Status = "{0}/{1}  |  Ahorrado: {2}" -f $Index, $Total, (Format-Size ($OriginalBytes - $WebpBytes))
    $ProgressParams = @{
        Activity         = "Convirtiendo a WebP"
        Status           = $Status
        CurrentOperation = $File.FullName.Substring($Root.Length).TrimStart("\")
        PercentComplete  = [int](($Index - 1) / $Total * 100)
    }
    if ($Index -gt 1) {
        $ProgressParams.SecondsRemaining = [int]($Elapsed.TotalSeconds / ($Index - 1) * ($Total - $Index + 1))
    }
    Write-Progress @ProgressParams

    $Prefix = "[{0,$($Total.ToString().Length)}/{1}]" -f $Index, $Total
    $OutputName = Join-Path $File.DirectoryName "$($File.BaseName).webp"
    $TempName = Join-Path $File.DirectoryName "$($File.BaseName)$TempSuffix"

    # ---------- Evitar sobrescribir ----------
    if ((Test-Path -LiteralPath $OutputName) -and -not $Overwrite) {
        Write-Host "$Prefix OMITIDO (ya existe .webp): $($File.Name)" -ForegroundColor DarkGray
        $Skipped++
        continue
    }

    if (-not $PSCmdlet.ShouldProcess($File.FullName, "Convertir a WebP ($OriginalAction original)")) {
        continue
    }

    Write-Host "$Prefix $($File.FullName)" -ForegroundColor Cyan

    # --------------------------------------------------------
    # 1. CONVERTIR A WEBP (a un archivo temporal)
    # --------------------------------------------------------
    # -noautorotate : no gira los pixeles; se conserva el tag Orientation.
    # -map_metadata -1: los metadatos se copian despues con ExifTool.
    # PNG: no se fuerza pix_fmt para conservar la transparencia (yuva420p).

    $FFArgs = @(
        "-hide_banner", "-loglevel", "error", "-nostdin", "-y",
        "-noautorotate",
        "-i", $File.FullName,
        "-map", "0:v:0", "-frames:v", "1",
        "-map_metadata", "-1",
        "-c:v", "libwebp"
    )

    if ($Lossless) {
        $FFArgs += @("-lossless", "1", "-compression_level", "6", "-q:v", "100")
    }
    else {
        $FFArgs += @("-q:v", "$Quality", "-compression_level", "6")
        if ($File.Extension -match '^\.(jpe?g)$') {
            $FFArgs += @("-pix_fmt", "yuv420p", "-color_range", "pc")
        }
    }

    $FFArgs += @("-f", "webp", $TempName)

    $FFOut = & $FFmpeg @FFArgs 2>&1

    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $TempName) -or (Get-Item -LiteralPath $TempName).Length -eq 0) {
        Write-Host "  ERROR: fallo la conversion" -ForegroundColor Red
        Write-Log "ERROR" "Conversion fallida: $($File.FullName) :: $($FFOut -join ' ')"
        Remove-Item -LiteralPath $TempName -Force -ErrorAction SilentlyContinue
        $Errors++
        continue
    }

    # --------------------------------------------------------
    # 2. COPIAR METADATOS CON EXIFTOOL
    # --------------------------------------------------------
    # EXIF (fecha, GPS, camara...), XMP, IPTC y perfil de color ICC.
    # -m ignora errores menores (tags no representables en WebP).

    $Exif = Invoke-ExifTool @(
        "-TagsFromFile", $File.FullName,
        "-EXIF:All", "-XMP:All", "-IPTC:All", "-ICC_Profile",
        "-overwrite_original", "-m", "-q",
        $TempName
    )

    if ($Exif.ExitCode -ne 0) {
        Write-Host "  ERROR: no se pudieron copiar los metadatos; se conserva el original" -ForegroundColor Red
        Write-Log "ERROR" "Metadatos: $($File.FullName) :: $($Exif.StdErr) $($Exif.StdOut)"
        Remove-Item -LiteralPath $TempName -Force -ErrorAction SilentlyContinue
        $Errors++
        continue
    }

    # --------------------------------------------------------
    # 3. VALIDAR QUE EL WEBP SE PUEDE DECODIFICAR
    # --------------------------------------------------------

    $null = & $FFmpeg -hide_banner -loglevel error -nostdin -i $TempName -frames:v 1 -f null NUL 2>&1

    if ($LASTEXITCODE -ne 0) {
        Write-Host "  ERROR: el WebP no supero la validacion; se conserva el original" -ForegroundColor Red
        Write-Log "ERROR" "Validacion fallida: $($File.FullName)"
        Remove-Item -LiteralPath $TempName -Force -ErrorAction SilentlyContinue
        $Errors++
        continue
    }

    $NewSize = (Get-Item -LiteralPath $TempName).Length

    # --------------------------------------------------------
    # 4. DESCARTAR SI NO REDUCE EL TAMANO
    # --------------------------------------------------------

    if ($SkipIfLarger -and $NewSize -ge $File.Length) {
        Write-Host ("  SIN BENEFICIO: {0} -> {1}; se conserva el original" -f (Format-Size $File.Length), (Format-Size $NewSize)) -ForegroundColor DarkYellow
        Remove-Item -LiteralPath $TempName -Force -ErrorAction SilentlyContinue
        $NotSmaller++
        continue
    }

    # --------------------------------------------------------
    # 5. COLOCAR EL WEBP DEFINITIVO Y RESTAURAR FECHAS
    # --------------------------------------------------------

    try {
        Move-Item -LiteralPath $TempName -Destination $OutputName -Force -ErrorAction Stop
    }
    catch {
        Write-Host "  ERROR: no se pudo renombrar el WebP temporal" -ForegroundColor Red
        Write-Log "ERROR" "Renombrar: $($File.FullName) :: $($_.Exception.Message)"
        Remove-Item -LiteralPath $TempName -Force -ErrorAction SilentlyContinue
        $Errors++
        continue
    }

    try {
        $OutputFile = Get-Item -LiteralPath $OutputName
        $OutputFile.CreationTime = $File.CreationTime
        $OutputFile.LastWriteTime = $File.LastWriteTime
        $OutputFile.LastAccessTime = $File.LastAccessTime
    }
    catch {
        Write-Host "  ADVERTENCIA: no se pudieron restaurar las fechas" -ForegroundColor Yellow
        Write-Log "WARN" "Fechas: $OutputName :: $($_.Exception.Message)"
        $Warnings++
    }

    # --------------------------------------------------------
    # 6. MOSTRAR METADATOS CLAVE
    # --------------------------------------------------------

    $Read = Invoke-ExifTool @("-json", "-DateTimeOriginal", "-GPSLatitude", "-GPSLongitude", "-Model", $OutputName)
    if ($Read.ExitCode -eq 0 -and $Read.StdOut) {
        try {
            $Info = @($Read.StdOut | ConvertFrom-Json)[0]
            $Details = @()
            if ($Info.PSObject.Properties["DateTimeOriginal"]) { $Details += "Fecha: $($Info.DateTimeOriginal)" }
            if ($Info.PSObject.Properties["GPSLatitude"])      { $Details += "GPS" }
            if ($Info.PSObject.Properties["Model"])            { $Details += "Equipo: $($Info.Model)" }
            if ($Details) { Write-Host "  $($Details -join ' | ')" -ForegroundColor Gray }
        }
        catch { }
    }

    # --------------------------------------------------------
    # 7. ORIGINAL: CONSERVAR / PAPELERA / ELIMINAR
    # --------------------------------------------------------

    if ($OriginalAction -ne "Keep") {
        try {
            Remove-Original $File
        }
        catch {
            Write-Host "  ADVERTENCIA: no se pudo eliminar el original" -ForegroundColor Yellow
            Write-Log "WARN" "Eliminar original: $($File.FullName) :: $($_.Exception.Message)"
            $Warnings++
        }
    }

    $OriginalBytes += $File.Length
    $WebpBytes += $NewSize
    $Converted++

    $Pct = if ($File.Length -gt 0) { (1 - $NewSize / $File.Length) * 100 } else { 0 }
    $Color = if ($NewSize -lt $File.Length) { "Green" } else { "DarkYellow" }
    Write-Host ("  OK: {0} -> {1} ({2:N1}% {3})" -f (Format-Size $File.Length), (Format-Size $NewSize), [math]::Abs($Pct), $(if ($Pct -ge 0) { "menos" } else { "mas" })) -ForegroundColor $Color
}

Write-Progress -Activity "Convirtiendo a WebP" -Completed

# ------------------------------------------------------------
# RESUMEN FINAL
# ------------------------------------------------------------

$Elapsed = (Get-Date) - $StartTime
$Saved = $OriginalBytes - $WebpBytes
$SavedPct = if ($OriginalBytes -gt 0) { $Saved / $OriginalBytes * 100 } else { 0 }

Write-Host ""
Write-Host "============================================================" -ForegroundColor White
Write-Host " PROCESO FINALIZADO" -ForegroundColor Green
Write-Host "============================================================" -ForegroundColor White
Write-Host "Total de imagenes:       $Total"
Write-Host "Convertidas:             $Converted" -ForegroundColor Green
Write-Host "Omitidas (ya existian):  $Skipped"
if ($SkipIfLarger) { Write-Host "Sin beneficio:           $NotSmaller" }
Write-Host "Errores:                 $Errors" -ForegroundColor $(if ($Errors) { "Red" } else { "Gray" })
Write-Host "Advertencias:            $Warnings" -ForegroundColor $(if ($Warnings) { "Yellow" } else { "Gray" })
Write-Host ""
Write-Host "Tamano original:         $(Format-Size $OriginalBytes)"
Write-Host "Tamano WebP:             $(Format-Size $WebpBytes)"
Write-Host ("Espacio ahorrado:        {0} ({1:N1}%)" -f (Format-Size $Saved), $SavedPct) -ForegroundColor Cyan
if ($OriginalAction -eq "Keep" -and $Converted -gt 0) {
    Write-Host "  (los originales se conservaron: el ahorro sera efectivo al eliminarlos)" -ForegroundColor DarkGray
}
Write-Host ("Tiempo total:            {0:hh\:mm\:ss}" -f $Elapsed)

if (($Errors + $Warnings) -gt 0 -and (Test-Path -LiteralPath $LogFile)) {
    Write-Host ""
    Write-Host "Detalle de errores en: $LogFile" -ForegroundColor Yellow
}

Write-Host ""

exit $(if ($Errors -gt 0) { 1 } else { 0 })
