# Arquitectura de codificación, GOP de 60, B-frames y clips verticales

Esta guía explica **cada parámetro de FFmpeg / `libx265`** usado en el pipeline y el porqué técnico detrás de cada decisión.

---

## Comando de referencia

```bash
ffmpeg -hide_banner -loglevel warning -stats -nostdin -n -noautorotate -i entrada.mov \
  -map 0:v:0 -map 0:a? -map 0:d? \
  -map_metadata 0 -map_chapters 0 \
  -fps_mode passthrough \
  -c:v libx265 -profile:v main422-10 -pix_fmt +yuv422p10le \
  -preset fast -b:v 150M -g 60 -x265-params log-level=error \
  -tag:v hvc1 \
  -c:a copy -c:d copy \
  -movflags +write_colr \
  salida_raw.mov
```

---

## 1. ¿Por qué HEVC 4:2:2 de 10 bits (`main422-10` / `+yuv422p10le`)?

* **ProRes 422 HQ** almacena la señal en **`yuv422p10le`** (10 bits por canal y submuestreo cromático 4:2:2).
* La mayoría de conversores genéricos bajan el vídeo a **4:2:0** (`yuv420p` o `yuv420p10le`), descartando la mitad de la resolución vertical de color y empeorando el margen de etalonaje en **Apple Log** (gradientes de cielo, pieles, *keys* y LUTs).
* Usar `-profile:v main422-10` con **`-pix_fmt +yuv422p10le`**:
  * El prefijo **`+`** obliga a FFmpeg a **abortar antes que convertir silenciosamente** el formato de píxel. Si la entrada no es `yuv422p10le` o si el filtro intenta degradarla, nunca se produce una conversión oculta.
  * **`-tag:v hvc1`** garantiza compatibilidad nativa con el ecosistema Apple (**QuickTime, Finder, Fotos de iPhone/iPad, Final Cut Pro y DaVinci Resolve**), ya que `hev1` es rechazado por QuickTime.

---

## 2. Bitrate objetivo: 150 Mbps (`-b:v 150M`)

* **ProRes 422 HQ** es *intra-frame* (cada fotograma se comprime de forma independiente, sin aprovechar redundancia temporal):
  * En **4K 60p** consume ~1.550 – 1.750 Mbps (~12 GB/min).
  * En **4K 24p/30p** consume ~750 – 850 Mbps (~5,5 GB/min).
* **HEVC (`libx265`) a 150 Mbps** (~1,07 GB/min con audio PCM incluido) proporciona una compresión **visualmente sin pérdida** (*visually lossless*) incluso tras aplicar LUTs de conversión Apple Log → Rec.709 y ajustes agresivos de contraste/saturación:
  * Reduce el peso a **~9–10 %** en 4K60 (**~10× menos espacio**).
  * Reduce el peso a **~18–20 %** en 4K24/30 (**~5× menos espacio**).
* *Nota sobre "lossless"*: el modo matemáticamente sin pérdida real de x265 (`--lossless`) no utiliza cuantización y genera archivos **más grandes que el propio ProRes**. A 150 Mbps en 4:2:2 10-bit se consigue transparencia visual práctica con ~90 % de ahorro en 4K60.

---

## 3. GOP de 60 (`-g 60`) vs B-frames (`bframes=4`)

Es habitual confundir el **tamaño del GOP** con la **cantidad de B-frames**. En el bitstream real generado por este pipeline (`x265` con `-preset fast -g 60`), la cabecera SEI y la secuencia de frames reales verificadas con `ffprobe` son:

```text
x265 SEI: keyint=60 min-keyint=6 open-gop bframes=4 b-adapt=0 b-pyramid ref=3
Frames  : I B B B B P B B B B P B B B B P ... (frame 60: I) ... (frame 120: I)
          ^                                    ^                 ^
       frame 0                             frame 60          frame 120
```

### ¿Qué significa cada uno?
* **GOP / `keyint = 60` (`-g 60`)**:
  * Inserta un **I-frame** (fotograma clave completo e independiente) cada **60 frames** (= **1 segundo exacto** en 60p, o 2 segundos en 30p).
  * El valor por defecto de `x265` es `keyint=250` (~4,2 segundos en 60p), que ahorra muy poco a 150 Mbps pero vuelve lento el *scrubbing* (mover el cabezal en la línea de tiempo de DaVinci Resolve o Final Cut) porque el decodificador tiene que reconstruir hasta 250 fotogramas hacia atrás.
  * Bajar el GOP a **60** es el punto dulce para archivo + edición: búsqueda instantánea en la línea de tiempo sin disparar el bitrate.
* **B-frames (`bframes=4` + `b-pyramid`)**:
  * Son fotogramas **bidireccionales** que predicen información usando tanto el fotograma anterior como el posterior (secuencia `IBBBBPBBBBP...`).
  * `bframes=4` (máximo 4 B-frames seguidos entre cada `I` o `P`) con `b-pyramid` es el ajuste estándar de `-preset fast`: mejora mucho la eficiencia de compresión frente a solo I/P manteniendo baja latencia de decodificación.

---

## 4. Audio sin remuestrear y Timecode

* **`-map 0:v:0 -map 0:a? -map 0:d?`**: selecciona la pista de vídeo principal, todas las pistas de audio si existen (`?`) y las pistas de datos como el **timecode** (`tmcd`).
* **`-c:a copy`**: copia el audio bit a bit sin recodificar ni remuestrear. Si Blackmagic Camera grabó **PCM lineal a 192 kHz (`pcm_s16le/192000/2`)**, sale exactamente a 192 kHz.
* **`-c:d copy`**: conserva intacta la pista de código de tiempo QuickTime (`tmcd`).
* **`-fps_mode passthrough`**: evita que FFmpeg duplique o elimine frames ante pequeñas variaciones de cadencia (VFR/CFR).

---

## 5. El problema de los clips verticales en 4:2:2 (`-noautorotate`)

Cuando grabas en **vertical** con iPhone + Blackmagic Camera, el sensor sigue grabando un frame físico **`3840×2160`** y añade una matriz de rotación QuickTime (`Display Matrix: rotation=-90` o `-180`) en la cabecera de la pista (`tkhd`).

### ¿Qué ocurre si NO pasas `-noautorotate`?
1. Por defecto, FFmpeg intenta rotar físicamente los píxeles insertando el filtro `transpose` (`3840×2160` → `2160×3840`).
2. El filtro `transpose` de FFmpeg **no soporta `yuv422p10le`** (porque el submuestreo 4:2:2 es asimétrico: horizontal 2:1, vertical 1:1).
3. Si el formato de píxel está protegido con `-pix_fmt +yuv422p10le`, FFmpeg falla con `Invalid argument (-22)`:
   ```text
   The filters 'graph -1 input from stream 0:0' and 'transpose' do not have a common format and automatic conversion is disabled.
   ```
4. Y si quitas el `+`, FFmpeg convierte silenciosamente `yuv422p10le → yuv444p10le → transpose → yuv422p10le`, remuestreando la crominancia dos veces sin necesidad.

### La solución limpia: `-noautorotate` antes de `-i`
Al pasar **`-noautorotate`** como parámetro de entrada:
* FFmpeg **no toca los píxeles** (mantiene el 4:2:2 10-bit puro sin filtro `transpose`).
* **Conserva la matriz `Display Matrix` (`rotation=-90` / `-180`)** intacta en el `.mov` resultante.
* QuickTime, Fotos de iPhone/iPad, DaVinci Resolve, Final Cut Pro, Premiere y VLC leen esa matriz y reproducen el clip en vertical exactamente igual que el ProRes original.

---

## 6. Por qué `libx265` (CPU) en Windows frente a GPU

En pruebas reales sobre el mismo clip 4K60 ProRes 422 HQ (`yuv422p10le`, 6,21 s, 1,14 GB) en un **Intel Core i7-12800HX + NVIDIA RTX 3070 Ti Laptop**:

* **`libx265` (`-preset fast`)**: **42,3 s** (`0,15×` tiempo real), salida 118,6 MB (10,4 %).
* **`hevc_qsv` (Intel QuickSync 4:2:2 10-bit `y210le`)**: **104,4 s** (`0,06×` tiempo real) — 2,5× más lento y menor eficiencia psicovisual que `libx265`.
* **`hevc_nvenc` (RTX 30xx / 40xx)**: las GPU NVIDIA anteriores a la serie RTX 50 (Blackwell) **no tienen soporte hardware para HEVC 4:2:2 10-bit** (solo 4:2:0 y 4:4:4).
* **`hevc_videotoolbox` (Apple Silicon en macOS)**: sí acelera 4:2:2 10-bit por hardware (`-profile:v main42210 -pix_fmt p210le -spatial_aq 1`), con menor eficiencia a igual bitrate que `libx265`, pero muy rápido en lotes grandes; la suite `scripts/macos/` ya aplica automáticamente el parcheo de `moov/meta`, `logs`, `colr` y `faststart` tras codificar (y permite usar `--encoder x265` cuando se prioriza eficiencia de compresión).
