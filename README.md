# Image and Video Scripts

Scripts de PowerShell para convertir imágenes a WebP y videos a H.265/HEVC con audio Opus. Ambos recorren recursivamente la **carpeta actual** y guardan las conversiones junto a cada archivo de origen.

> **Importante:** los dos scripts eliminan el archivo original después de completar y validar la conversión. Haz una copia de seguridad y prueba primero con copias de tus archivos. Para conservar los originales, cambia `$DeleteOriginalAfterSuccess` a `$false` en el script correspondiente antes de ejecutarlo.

## Requisitos

- Windows con PowerShell 5.1 o PowerShell 7.
- [FFmpeg](https://ffmpeg.org/) y FFprobe disponibles en `PATH`.
- [ExifTool](https://exiftool.org/) disponible en `PATH`.
- Para convertir videos, FFmpeg debe incluir el codificador `hevc_nvenc` y se necesita una GPU NVIDIA compatible con NVENC.
- Para la salida de video, FFmpeg debe incluir también el codificador de audio `libopus`.

Los scripts detienen la ejecución si no encuentran alguna de sus dependencias necesarias. El conversor de video comprueba además que `hevc_nvenc` esté disponible.

## Uso

Ejecuta el script desde la carpeta que contiene los archivos que quieres procesar (puede ser una carpeta de trabajo independiente). La búsqueda incluye sus subcarpetas. Por ejemplo:

```powershell
Set-Location "D:\Media\Fotos"
```

Para videos:

```powershell
Set-Location "D:\Media\Videos"
```

Si la política de ejecución de PowerShell impide ejecutar el script, puedes invocarlo para esta sesión sin cambiar la configuración permanente:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
```

Después, vuelve a ejecutar el comando del script. Ajusta las rutas de los ejemplos a tu equipo.

## Conversor de imágenes

Script: [`image/convert_to_webp.ps1`](image/convert_to_webp.ps1)

- Formatos de entrada: `.jpg`, `.jpeg` y `.png` (configurable con `-Extensions`).
- Salida: un archivo `.webp` en la misma carpeta. Los PNG conservan la transparencia.
- Copia metadatos EXIF, XMP, IPTC y el perfil ICC con ExifTool. Funciona con rutas Unicode (`★`, `½`, japonés…).
- Conserva las fechas de creación, modificación y acceso del archivo en el sistema de archivos.
- Escribe primero a un archivo temporal; el `.webp` definitivo solo aparece si la conversión, los metadatos y la validación salieron bien.
- Muestra una barra de progreso con tiempo restante, y al final el espacio ahorrado. Los errores se guardan en un `.log`.

```powershell
.\convert_to_webp.ps1 [-Path <carpeta>] [-Quality 0-100] [-Lossless]
                      [-OriginalAction Keep|Recycle|Delete] [-Overwrite]
                      [-SkipIfLarger] [-NoRecurse] [-Extensions .jpg,.png] [-WhatIf]
```

| Parámetro | Descripción |
| --- | --- |
| `-Path` | Carpeta a procesar (por defecto, la actual). |
| `-Quality` | Calidad WebP, por defecto `90`. |
| `-Lossless` | WebP sin pérdida (capturas, gráficos). |
| `-OriginalAction` | `Keep` (por defecto) conserva el original, `Recycle` lo envía a la Papelera, `Delete` lo borra definitivamente. |
| `-Overwrite` | Rehace los `.webp` que ya existen. |
| `-SkipIfLarger` | Descarta el WebP si no es más pequeño que el original. |
| `-NoRecurse` | No entra en subcarpetas. |
| `-WhatIf` | Simula sin modificar nada. |

La orientación EXIF se conserva como metadato cuando es compatible; FFmpeg no rota los píxeles automáticamente durante la conversión.

### Qué calidad usar

- **Con pérdida (`-Quality`)**: descarta detalles que el ojo casi no nota para reducir mucho el tamaño, como JPEG.
- **Sin pérdida (`-Lossless`)**: guarda cada píxel exactamente igual, como PNG. Por eso `-Quality` se ignora. Es ideal para capturas de pantalla, logos y gráficos. En fotos suele dar archivos más grandes que el JPEG original.

| Calidad | Resultado típico |
| --- | --- |
| 95-100 | Casi idéntico al original, pero el archivo crece mucho y ahorra poco |
| **85-90** | Sin diferencia visible en uso normal: el mejor equilibrio |
| 75-80 | Bien para web o redes; en ampliaciones se notan pequeños defectos |
| < 70 | Se ven bloques, bordes borrosos y colores manchados |

| Tipo de imagen | Recomendación |
| --- | --- |
| Fotografías | `-Quality 85` a `90` (90 para archivar). No usar `-Lossless`. |
| Covers/escaneos en JPG | `-Quality 90` a `92` con `-SkipIfLarger`. No usar `-Lossless`: conservaría los defectos del JPG y el archivo crecería. |
| Covers/escaneos en PNG o TIFF | `-Quality 92` a `95`, o `-Lossless` solo para preservación exacta. |
| Capturas de pantalla, gráficos | `-Lossless`. |

En modo con pérdida, WebP guarda el color a la mitad de resolución que el brillo. En escaneos con texto pequeño de color (por ejemplo, créditos en rojo) conviene subir a 92-95 para que los bordes no queden borrosos.

```powershell
.\convert_to_webp.ps1 -Path "D:\Fotos" -Quality 85
```

```powershell
.\convert_to_webp.ps1 -Path "D:\Música\Covers" -Quality 92 -SkipIfLarger
```

Si tienes dudas, convierte unas pocas imágenes de prueba con 85, 90 y 95 y compáralas con zoom al 200 %. El número más bajo en el que no veas diferencia es el que te conviene.

## Conversor de video

Script: [`video/convert_to_H265.ps1`](video/convert_to_H265.ps1)

- Formatos de entrada: `.mp4`, `.mts`, `.mkv` y `.3gp`.
- Salida: `nombre_h265.mp4` junto al video original. Omite nombres que ya terminen en `_h265` y salidas que ya existan.
- Codifica video con NVENC HEVC (`hevc_nvenc`, preset `p5`) y audio con Opus, estéreo, a 128 kb/s y 48 kHz.
- Usa tasas de bits distintas según la frecuencia de cuadros: menos de 45 FPS, 5.000 kb/s (máximo 7.000 kb/s); 45 FPS o más, 10.000 kb/s (máximo 12.000 kb/s).
- Desentrelaza fuentes que FFprobe identifica como entrelazadas.
- Intenta conservar capítulos y metadatos compatibles. También intenta recuperar la fecha de grabación de ciertos metadatos Sony o QuickTime y la escribe en la salida cuando está disponible.
- Valida que la salida contenga video HEVC, audio Opus y duración válida; antes de borrar el origen, también intenta decodificar el archivo completo.

La salida MP4 necesita al menos una pista de audio para superar la validación de este script. Si no se puede identificar la fecha de grabación o copiar alguna etiqueta, el script informa una advertencia; algunas etiquetas no son compatibles con MP4.

## Configuración

Los valores se ajustan editando las variables al principio del script correspondiente. En particular:

- `$DeleteOriginalAfterSuccess`: establece `$false` para conservar los originales.
- El conversor de imágenes no se edita: se configura con parámetros (ver arriba).
- En videos, `$Extensions`, `$Preset`, las tasas de bits y `$HighFPSThreshold` controlan qué archivos procesa y los parámetros de codificación.

No se sobrescriben las salidas existentes. Si la conversión falla, revisa el resumen de errores y advertencias que imprime el script y conserva el original para investigar.
