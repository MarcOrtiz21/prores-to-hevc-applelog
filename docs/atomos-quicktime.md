# El "atomizador": parcheo binario de átomos QuickTime (`moov`) sin Python

Cuando FFmpeg re-codifica un `.mov` ProRes grabado con iPhone / Blackmagic Camera a HEVC, **descarta o reestructura metadatos críticos** del contenedor QuickTime (ISOBMFF), aunque se pase `-map_metadata 0`.

Este documento explica qué átomos se pierden, cómo los restaura `Patch-QuickTimeAtoms` en **PowerShell puro** sin re-codificar vídeo y cómo se corrige también el bug de etiquetado `Rec.709` de Blackmagic Camera 1.x.

---

## 1. Anatomía de un archivo `.mov` QuickTime

Un contenedor `.mov` es una secuencia de **cajas (átomos)** con cabecera `[4 bytes tamaño big-endian][4 bytes tipo ASCII][payload]` (o cabecera extendida de 16 bytes cuando `tamaño == 1` para cajas > 4 GB como `mdat`):

```text
archivo.mov
├── ftyp                      # Identificador de formato ('qt  ')
├── moov                      # Índice y metadatos (¡debe ir antes de mdat para faststart!)
│   ├── mvhd                  # Cabecera global (duración, timescale)
│   ├── trak (vide)           # Pista de vídeo
│   │   ├── tkhd              # Dimensiones y matriz de rotación (Display Matrix)
│   │   └── mdia
│   │       ├── hdlr ('vide') # Identifica esta pista como vídeo
│   │       └── minf / stbl
│   │           ├── stsd      # Descripción de muestra ('hvc1' / 'apch')
│   │           │   └── [78 bytes fijos + cajas de extensión]
│   │           │       ├── hvcC   # Configuración del decoder HEVC
│   │           │       ├── colr   # Espacio de color QuickTime ('nclc': 9-2-9)
│   │           │       └── logs   # Perfil Log Apple ('com.apple.rec2020.apple-log')
│   │           └── stco/co64 # Tabla de offsets absolutos hacia cada chunk en mdat
│   ├── trak (soun)           # Pista de audio (PCM 48/192 kHz)
│   ├── trak (tmcd)           # Pista de código de tiempo (Timecode)
│   └── meta                  # Metadatos Apple / Blackmagic (claves reverse-DNS)
│       ├── com.apple.quicktime.location.ISO6709   # GPS (+40.41678-003.70379/)
│       ├── com.apple.quicktime.creationdate       # Fecha + zona horaria (+0100/+0200)
│       ├── com.apple.quicktime.model              # Apple iPhone 15 Pro Max 24mm
│       ├── com.apple.quicktime.software           # Blackmagic Cam X.Y
│       ├── com.apple.proapps.customgamma          # com.apple.rec2020.apple-log
│       └── com.blackmagic-design.camera.look.LUTName
└── mdat                      # Datos binarios de vídeo y audio (el grueso del archivo)
```

---

## 2. ¿Qué rompe o pierde FFmpeg por defecto?

1. **Pérdida del átomo `moov/meta` (GPS y metadatos de Fotos de iOS/iPadOS)**:
   * Apple **Fotos** en iPhone, iPad y macOS lee la ubicación desde `com.apple.quicktime.location.ISO6709` y la fecha local exacta desde `com.apple.quicktime.creationdate` dentro de `moov/meta`.
   * FFmpeg suele mover o descartar metadatos reverse-DNS (`com.apple.*`, `com.blackmagic-design.*`) o meterlos en `udta/meta` con formato incompatible, haciendo que el vídeo aparezca **sin ubicación en el mapa** o con la hora desplazada (UTC en lugar de hora local).
2. **Pérdida del átomo `logs` en `stsd`**:
   * Apple identifica los archivos **Apple Log** mediante la caja **`logs`** dentro de la entrada `stsd` de la pista de vídeo (`com.apple.rec2020.apple-log`, 35 bytes: 8 de cabecera + 27 ASCII).
   * FFmpeg **no sabe generar ni copiar la caja `logs`**, por lo que DaVinci Resolve, Final Cut Pro y QuickTime dejan de reconocer automáticamente la curva Apple Log.
3. **Posición de `moov` (`faststart`)**:
   * Al codificar en una sola pasada, FFmpeg escribe `moov` al final del archivo (después de `mdat`). Colocar `moov` justo tras `ftyp` acelera la apertura instantánea en discos externos, red y reproductores móviles.

---

## 3. Cómo funciona `Patch-QuickTimeAtoms` paso a paso

En lugar de depender de herramientas externas (`exiftool`, `atomicparsley`, etc.), el parcheador manipula el contenedor directamente sobre bytes —en **PowerShell/.NET puro** en Windows (`Convertir.ps1` / `Convertir-Lote.ps1`) y con el **mismo algoritmo exacto en Python 3 stdlib** en macOS (`scripts/macos/qt_atoms.py` y embebido en `convert_prores_to_hevc.command`):

1. **Extracción desde el origen (`Get-SourceQtAtoms`)**:
   * Lee las cajas top-level del `.mov` ProRes original sin cargar `mdat` en memoria (solo lee el `moov`, que ocupa unos pocos KB–MB).
   * Extrae verbatim tres bloques binarios exactos:
     * `moov/meta` (GPS, `creationdate`, modelo, cámara, LUT, `customgamma`).
     * `stsd/.../colr` (18 bytes `nclc`).
     * `stsd/.../logs` (`com.apple.rec2020.apple-log`).
2. **Reconstrucción de `moov` (`Update-QtMoovStructure`)**:
   * En la pista de vídeo (`hdlr == 'vide'`), entra en `stsd` y añade `colr` (si faltaba) y `logs` al final de las cajas de extensión de la entrada `hvc1` (a partir del byte 78 del payload).
   * Elimina cualquier `moov/meta` o `udta/meta` generado por FFmpeg e inserta el bloque binario `moov/meta` original intacto.
3. **Recálculo convergente de offsets `stco` / `co64` (`Update-QtChunkOffsets`)**:
   * Al mover `moov` delante de `mdat` (y cambiar su tamaño al añadir `meta` y `logs`), **todos los punteros de `mdat` se desplazan** en `shift = newMdatPos - oldMdatPos`.
   * Recorre recursivamente todas las pistas (`vide`, `soun`, `tmcd`) sumando `shift` a cada entrada de `stco` (offsets de 32 bits) o `co64` (offsets de 64 bits).
   * **Promoción automática `stco` → `co64`**: si el desplazamiento hace que algún offset supere `4.294.967.295` bytes (4 GiB), convierte esa caja `stco` en `co64` (8 bytes por entrada). Como eso agranda el propio `moov`, el bucle converge en hasta 3 iteraciones hasta que `shiftedMoov.Length == curMoov.Length`.
4. **Escritura en streaming (`faststart`)**:
   * Escribe `ftyp` + `moov` parcheado y copia `mdat` (y cualquier otra caja top-level) en bloques de **8 MB** sin cargar el vídeo en RAM.
5. **Validación final**:
   * `ffprobe` verifica el archivo resultante antes de renombrarlo atómicamente al nombre final `<Nombre>_HEVC.mov`.

---

## 4. Corrección del bug de Blackmagic Camera 1.x (`Rec.709` → `Rec.2020 Apple Log`) sin re-codificar

Las versiones **Blackmagic Camera 1.x** (p. ej. 1.5) grababan los píxeles reales en **Apple Log (Rec.2020)** —y escribían `com.apple.proapps.customgamma = com.apple.rec2020.apple-log` en `moov/meta`—, pero etiquetaban erróneamente el vídeo como **Rec.709**:

| Campo | Blackmagic Cam 1.5 (erróneo) | Blackmagic Cam 2.0+ (correcto) |
|---|---|---|
| **HEVC VUI** (SPS bitstream) | `1-1-1` (`bt709 / bt709 / bt709`) | `9-2-9` (`bt2020nc / unspecified / bt2020`) |
| **Átomo `colr`** (`stsd`) | `00-01-00-01-00-01` (`1-1-1`) | `00-09-00-02-00-09` (`9-2-9`) |
| **Átomo `logs`** (`stsd`) | *(ausente)* | `com.apple.rec2020.apple-log` |

### Cómo lo corrige `Patch-QuickTimeMetadata.ps1 -Modo FixBlackmagicRec709` con **0 pérdida de calidad**
1. **Nivel bitstream (VUI)** sin re-codificar ni un frame:
   ```bash
   ffmpeg -i entrada_HEVC.mov -map 0:v:0 -map 0:a? -map 0:d? -map_metadata 0 -map_chapters 0 \
     -c copy -bsf:v hevc_metadata=colour_primaries=9:transfer_characteristics=2:matrix_coefficients=9 \
     -tag:v hvc1 -movflags +write_colr temp_remux.mov
   ```
   El *bitstream filter* `hevc_metadata` modifica únicamente los 3 campos VUI de las cabeceras SPS/VPS del stream HEVC a velocidad de lectura/escritura de disco.
2. **Nivel contenedor (`moov`)**:
   * Reemplaza `colr` por `nclc 9-2-9` (`00-00-00-12-63-6F-6C-72-6E-63-6C-63-00-09-00-02-00-09`).
   * Inyecta el átomo `logs` (`com.apple.rec2020.apple-log`, 35 bytes).
   * Preserva `moov/meta`, matriz de rotación (`Display Matrix`), audio, timecode, `faststart` y fechas de archivo.

> **Precaución importante**: aplica este modo **únicamente** a clips realmente grabados en Apple Log (usa el flag `-SoloConCustomGammaAppleLog`). No lo apliques a clips grabados en Rec.709 nativo o con una LUT quemada en cámara (`Record LUT to Clip`), ya que los reproductores aplicarían una segunda conversión Log → Rec.709 encima.
