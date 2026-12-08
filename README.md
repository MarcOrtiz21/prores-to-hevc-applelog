# prores-to-hevc-applelog

Pipeline multiplataforma (**Windows PowerShell 5.1+ sin Python** y **macOS con Bash/Python 3 stdlib**) junto con **FFmpeg** para archivar y editar vídeo **Apple ProRes 4:2:2 10-bit (Apple Log)** —como el grabado en iPhone con **Blackmagic Camera**— en **HEVC 4:2:2 10-bit visualmente sin pérdida (~150 Mbps)**, reduciendo el tamaño en disco en torno a **10× en 4K60** sin perder colorimetría, audio PCM 192 kHz, timecode, ubicación GPS para Fotos de iPhone/iPad ni el perfil Apple Log.

Probado en producción sobre **+1.300 clips reales (>3 TB de ProRes 422 HQ)**.

---

## Qué conserva exactamente

* **Submuestreo y profundidad de color**: `HEVC Main 4:2:2 10` (`-profile:v main422-10`, `-pix_fmt +yuv422p10le`, etiqueta `hvc1`).
* **Colorimetría y perfil Log**:
  * Etiquetas `colr` (`bt2020nc / unspecified / bt2020`, `9-2-9`) y VUI del bitstream.
  * Átomo QuickTime **`logs`** (`com.apple.rec2020.apple-log`) inyectado en `stsd` para reconocimiento nativo en DaVinci Resolve, Final Cut Pro, QuickTime y Fotos de iOS/iPadOS.
* **Metadatos QuickTime / cámara (`moov/meta`)**:
  * **Ubicación GPS** (`com.apple.quicktime.location.ISO6709`) para que aparezca en el mapa de **Fotos en iPhone/iPad**.
  * Fecha de creación con zona horaria (`com.apple.quicktime.creationdate`), modelo (`Apple iPhone ...`), versión de Blackmagic Camera y nombre de LUT.
* **Audio, timecode y orientación**:
  * Audio copiado bit a bit (`-c:a copy`, incluido **PCM 192 kHz** sin remuestrear).
  * Pista de timecode (`-c:d copy`) y matriz de rotación vertical (`-noautorotate`, sin re-muestrear crominancia 4:2:2).
* **Contenedor optimizado (`faststart`)**: mueve el átomo `moov` al inicio del `.mov` recalculando los offsets `stco`/`co64` en PowerShell puro (sin Python).
* **Verificación automática**: cada archivo pasa **6 comprobaciones con `ffprobe`** (códec, `yuv422p10le`, color, audio, timecode y duración) antes de publicarse o eliminar ningún ProRes original.

---

## Estructura del repositorio

```text
prores-to-hevc-applelog/
├── README.md
├── LICENSE
├── docs/
│   ├── encoding-y-gop.md          # 4:2:2 10-bit, 150 Mbps, GOP 60 vs B-frames, -noautorotate y benchmarks
│   └── atomos-quicktime.md        # Cómo funciona el parcheador binario ("atomizador") y el fix BM Cam 1.5
├── mpv/
│   ├── README.md                  # Spec y porqué técnico: 4K60 4:2:2 10-bit en Windows, OLED DCI-P3 e interfaz IINA
│   ├── mpv.conf                   # Configuración optimizada (CPU 16 hilos + vd-queue + D3D11 + DCI-P3)
│   ├── input.conf                 # Atajos de teclado
│   └── scripts/
│       └── iina_osc.lua           # Interfaz flotante estilo IINA 1.4 (píldora + Lista + Vídeo/Audio/Subtítulos)
└── scripts/
    ├── Convertir.cmd              # Lanzador doble clic (modo carpeta Masters/ -> HEVC/)
    ├── Convertir.ps1              # Conversor simple (Masters/ -> HEVC/) con parcheo QuickTime
    ├── Convertir-Lote.ps1         # Motor por lotes recursivo (ConservarProRes / SoloHEVC), reanudable y anti-suspensión
    ├── Ejecutar-Lote.example.ps1  # Plantilla de configuración de lotes
    ├── Patch-QuickTimeMetadata.ps1# Herramienta sin re-codificar: restaurar GPS/meta o corregir Rec.709 -> Rec.2020 Apple Log
    └── macos/
        ├── convert_prores_to_hevc.command # Conversor autocontenido doble clic (VideoToolbox / --x265 + parcheo QuickTime)
        ├── convert_lote.py                # Motor por lotes recursivo (ConservarProRes / SoloHEVC), reanudable y anti-suspensión
        ├── ejecutar_lote.example.sh       # Plantilla de configuración de lotes para macOS
        ├── patch_quicktime_metadata.py    # Parcheador sin re-codificar: restaurar GPS/meta o corregir Rec.709 -> Rec.2020 Apple Log
        └── qt_atoms.py                    # Módulo compartido de parcheo binario QuickTime y validación ffprobe (Python 3 stdlib)
```

---

## Requisitos

### Windows
1. **Windows 10/11** (Windows PowerShell 5.1 o PowerShell 7+) — no requiere Python ni librerías externas.
2. **FFmpeg con `libx265` de 10 bits** (`ffmpeg.exe` y `ffprobe.exe` en el `PATH` o en una carpeta `bin\` junto a los scripts).
   * Instalación rápida recomendada en Windows:
     ```powershell
     winget install --id Gyan.FFmpeg -e
     ```

### macOS
1. **macOS** (Apple Silicon recomendado para `hevc_videotoolbox` 4:2:2 10-bit; también soporta `--encoder x265` por CPU) y **Python 3** (solo biblioteca estándar, sin paquetes `pip`).
2. **FFmpeg / ffprobe**:
   ```bash
   brew install ffmpeg
   ```

---

## Uso rápido

### 1. Modo simple (carpeta única)
* **Windows**:
  1. Haz doble clic en `scripts\Convertir.cmd` para crear `Masters\` y `HEVC\`.
  2. Copia tus `.mov` ProRes en `Masters\` y vuelve a ejecutar `Convertir.cmd`.
* **macOS**:
  1. Haz doble clic en `scripts/macos/convert_prores_to_hevc.command` (o ejecútalo desde Terminal) para crear `Masters/` y `HEVC/`.
  2. Copia tus `.mov` ProRes en `Masters/` y vuelve a ejecutarlo. También acepta rutas y encoder opcionales:
     ```bash
     ./scripts/macos/convert_prores_to_hevc.command --encoder videotoolbox /ruta/Masters /ruta/HEVC
     ```
* Los resultados aparecerán como `<Nombre>_HEVC.mov` en `HEVC/` conservando los originales.

### 2. Modo por lotes sobre discos externos (recomendado para bibliotecas grandes)
* **Windows**: copia `scripts\Ejecutar-Lote.example.ps1` como `scripts\Ejecutar-Lote.ps1`, define tus carpetas y modo (`ConservarProRes` o `SoloHEVC`), y ejecuta:
  ```powershell
  .\scripts\Ejecutar-Lote.ps1 -Lote Lote_01_Mensuales_2025 -Simulacion
  .\scripts\Ejecutar-Lote.ps1 -Lote Lote_01_Mensuales_2025
  ```
* **macOS**: copia `scripts/macos/ejecutar_lote.example.sh` como `scripts/macos/ejecutar_lote.sh`, adapta las rutas `/Volumes/...` y ejecuta (acepta `--simulacion` y `--encoder videotoolbox|x265`):
  ```bash
  ./scripts/macos/ejecutar_lote.sh Lote_01_Mensuales_2025 --simulacion
  ./scripts/macos/ejecutar_lote.sh Lote_01_Mensuales_2025
  ```

### 3. Parcheo de metadatos / color sin re-codificar (`Patch-QuickTimeMetadata.ps1` / `patch_quicktime_metadata.py`)

* **Restaurar GPS, `creationdate` y `logs`** desde ProRes originales a HEVC creados sin parcheo QuickTime:
  ```powershell
  # Windows
  .\scripts\Patch-QuickTimeMetadata.ps1 -Modo RestaurarDesdeProRes -CarpetaHEVC "D:\Viaje\HEVC" -CarpetaProRes "D:\Viaje\ProRes"
  ```
  ```bash
  # macOS
  python3 scripts/macos/patch_quicktime_metadata.py --modo RestaurarDesdeProRes --carpeta-hevc "/Volumes/Disco/Viaje/HEVC" --carpeta-prores "/Volumes/Disco/Viaje/ProRes"
  ```
* **Corregir clips grabados en Apple Log con Blackmagic Camera 1.x** que quedaron mal etiquetados como `Rec.709 (1-1-1)` y sin átomo `logs` (actualiza VUI + `colr` a `9-2-9` e inyecta `logs` sin tocar ni un píxel):
  ```powershell
  # Windows
  .\scripts\Patch-QuickTimeMetadata.ps1 -Modo FixBlackmagicRec709 -CarpetaHEVC "D:\Viaje\HEVC" -SoloConCustomGammaAppleLog
  ```
  ```bash
  # macOS
  python3 scripts/macos/patch_quicktime_metadata.py --modo FixBlackmagicRec709 --carpeta-hevc "/Volumes/Disco/Viaje/HEVC" --solo-con-customgamma-applelog
  ```

---

## Ratios de compresión y rendimiento reales

Datos medidos sobre metraje real de iPhone 15 Pro Max (ProRes 422 HQ 10-bit, audio PCM 192 kHz) en un portátil con **Intel Core i7-12800HX (24 hilos)** y **RTX 3070 Ti Laptop**:

| Origen (ProRes 422 HQ) | Bitrate origen | Salida HEVC 4:2:2 10-bit | Reducción de tamaño |
|---|---:|---:|---:|
| **4K 60p** | ~1.550 – 1.750 Mbps | ~152 – 160 Mbps | **~9 – 10 %** (~1/10 – 1/11) |
| **4K 24p / 30p** | ~750 – 850 Mbps | ~152 – 160 Mbps | **~18 – 20 %** (~1/5) |

| Encoder (4K60 `yuv422p10le`, 150M) | Velocidad real | Notas |
|---|---:|---|
| **`libx265` (`-preset fast`, CPU)** | **~0,13× – 0,18×** tiempo real | Mejor calidad y compatibilidad 4:2:2 10-bit en cualquier PC |
| `hevc_qsv` (Intel UHD iGPU Gen 12) | ~0,06× tiempo real | 2,5× más lento que CPU en 4:2:2 10-bit |
| `hevc_nvenc` (RTX 30xx / 40xx) | *No soportado* | NVENC solo añade 4:2:2 10-bit por hardware a partir de RTX 50 (Blackwell) |
| `hevc_videotoolbox` (Apple Silicon) | ~1× – 2× tiempo real | Rápido en Mac; la suite `scripts/macos/` ya integra el parcheo de `moov/meta`, `logs` y `faststart` |

---

## Documentación técnica

* [Arquitectura de codificación, GOP de 60, B-frames y clips verticales](docs/encoding-y-gop.md)
* [El "atomizador": parcheo binario de átomos QuickTime (`colr`, `logs`, `moov/meta`, `faststart`) y fix Blackmagic Cam 1.5](docs/atomos-quicktime.md)
* [Reproducción fluida 4K60 4:2:2 10-bit en Windows con `mpv` e interfaz estilo IINA](mpv/README.md)

## Licencia

[MIT](LICENSE)
