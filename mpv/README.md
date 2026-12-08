# Reproducción fluida en Windows: `mpv` + interfaz estilo IINA

Configuración de **`mpv`** y script OSC propio (**`iina_osc.lua`**) diseñados específicamente para reproducir en Windows los archivos **HEVC 4:2:2 10-bit a 4K 60p y ~150 Mbps** generados por este repositorio con **0 frames perdidos**, colorimetría fiel en pantallas OLED DCI-P3 y una interfaz flotante inspirada en **IINA (macOS)**.

---

## 1. El porqué técnico: por qué VLC / MPC-BE / NVDEC fallan con 4K60 4:2:2 10-bit

Mientras que los dispositivos **Apple Silicon** (iPhone, iPad Pro, MacBook Pro) incluyen un *Media Engine* con decodificación por hardware dedicada para **HEVC 4:2:2 10-bit**, en Windows con GPUs híbridas ocurre una trampa clásica:

1. **NVIDIA RTX 30xx / 40xx (NVDEC)**: **no tienen decodificador hardware para HEVC 4:2:2 10-bit** (solo 4:2:0 y 4:4:4; el soporte hardware 4:2:2 10-bit llegó en RTX 50 Blackwell).
2. **FFmpeg `d3d11va`**: no expone formato `Y210` (4:2:2 10-bit), por lo que reproductores basados en D3D11VA (VLC, MPC-BE con D3D11) fallan silenciosamente en 4:2:2 10-bit y caen a decodificación por software mal paralelizada o a copy-back saturando el bus.
3. **Intel UHD 770 (QuickSync Gen 12 móvil, 1 VDBox)**: sí soporta `hevc_qsv` (`y210le`), pero en 4K 60p a 150 Mbps **hace techo por debajo de 60 fps**.
4. **`vo=gpu-next` (libplacebo)** con texturas `yuv422p10le` sin compresión (~33 MB/frame × 60 fps ≈ 2 GB/s) crea un cuello de botella de subida a GPU que desploma los fps.

### Benchmarks reales medidos

Medidos en un portátil **MSI con Intel Core i7-12800HX (16 núcleos / 24 hilos), Intel UHD Graphics 770, NVIDIA RTX 3070 Ti Laptop y panel Samsung OLED 2560×1440 240 Hz (100 % DCI-P3)** leyendo desde SSD externo USB (Crucial X9 Pro) un clip real `3840×2160 60fps yuv422p10le ~150 Mbps PCM 192 kHz`:

| Pipeline probado | Rendimiento medido | Resultado a 60 fps |
|---|---:|---|
| `mpv` `hwdec=d3d11va` / `d3d11va-copy` | *Falla (sin `Y210`)* | Cae a software sin cola |
| `mpv` `hwdec=qsv-copy` (Intel UHD) | **39,2 fps** | Tirones (`Dropped > 0`) |
| `ffmpeg` `hevc_qsv` zero-copy (Intel UHD) | **45,0 fps** | Techo hardware < 60 fps |
| `mpv` `vo=gpu-next` + CPU 16 hilos | **14,2 fps** | Cuello de botella en subida `yuv422p10` |
| **`mpv` CPU 16 hilos + `vd-queue` + `vo=gpu` (`d3d11`, `profile=fast`) en RTX 3070 Ti** | **82,5 fps decode / 2,95 ms/frame** | **60,0 fps clavados, `A-V: +0,01 ms`, `0` frames perdidos** |

---

## 2. Decisiones clave en `mpv.conf`

| Parámetro | Por qué se eligió |
|---|---|
| `hwdec=no` + `vd-lavc-threads=16` | La CPU de 16 núcleos decodifica `yuv422p10le` a >80 fps, superando tanto a Intel UHD QSV (~45 fps) como a la ausencia de NVDEC 4:2:2 en RTX 30/40. |
| `vd-queue-enable=yes` (`1GiB` / `60` frames) | Desacopla la decodificación en un hilo dedicado con colchón de 1 segundo completo (60 frames) para absorber picos de bitrate sin perder ningún frame. |
| `vo=gpu` + `gpu-api=d3d11` + `profile=fast` | Evita el cuello de botella de `vo=gpu-next` con `yuv422p10le` y entrega cada frame en ~2,95 ms (presupuesto disponible a 60 fps: 16,67 ms). |
| `d3d11-adapter=NVIDIA GeForce RTX 3070 Ti Laptop GPU` | Fija el renderizado en la GPU dedicada *(cambiar o comentar esta línea si usas otra GPU)*. |
| `cache=yes`, `demuxer-max-bytes=256MiB`, `demuxer-readahead-secs=5` | Mantiene ~13 s de lectura adelantada en RAM para que picos de 150 Mbps (~19 MB/s) nunca sufran microcortes en USB/HDD. |
| `target-prim=dci-p3` + `target-trc=gamma2.2` | **Colorimetría fiel en pantallas OLED / DCI-P3**: evita el mapeo `BT.2020 → BT.709` por defecto de Windows SDR (que desatura/empuja rojos hacia rosado) y evita también `target-prim=bt.2020` (que lava los colores en un panel DCI-P3). Al ser estático (sin `profile-cond`), aplica desde el **frame 1** sin parpadeos de color al cambiar de vídeo. |
| `osc=no` + `osd-bar=no` | Desactiva la interfaz nativa de `mpv` para que no se solape con `scripts/iina_osc.lua`. |

---

## 3. Especificación de la interfaz propia (`scripts/iina_osc.lua`)

Script Lua autocontenido (sin dependencias externas ni fuentes especiales; usa iconos vectoriales puros con `mp.assdraw` + `Segoe UI`, nítidos a 1440p y 4K) modelado sobre **IINA 1.4**:

### Paleta y estilo visual
* **Cristal translúcido oscuro**: `#36383D` (`~66 %` opacidad en píldora flotante, `~73 %` en paneles laterales) con borde sutil de 1 px.
* **Azul de acento**: `#397DF9` (muestreado directamente de los controles activos de IINA).
* **Auto-ocultado suave**: fade-out en `0,20 s` tras `2,2 s` de inactividad del ratón; permanece visible mientras el ratón esté sobre los controles o haya un panel abierto.

### Componentes
1. **Píldora flotante inferior** (se centra automáticamente en el área libre de vídeo cuando se abren paneles laterales):
   * **Izquierda**: botón de silencio + barra deslizante de volumen interactiva.
   * **Centro**: clip anterior de la carpeta (`|◀`), retroceso `-5 s` (`◀◀`), **Play / Pausa**, avance `+5 s` (`▶▶`), clip siguiente (`▶|`).
   * **Derecha**: abrir **Lista / Capítulos** (panel izquierdo), abrir **Ajustes** (panel derecho) y **Pantalla completa**.
   * **Barra de progreso**: cabezal vertical estilo IINA (`|`), visualización de caché, tooltip flotante con timestamp al pasar el ratón y tiempo restante clickable (alterna restante ↔ total).
2. **Píldora superior sutil**: muestra el nombre del archivo actual y su posición dentro de la carpeta (`ej. 12 / 38`).
3. **Panel lateral izquierdo (`Lista` / `Capítulos`)**:
   * Escanea y ordena naturalmente los vídeos de la carpeta actual (ignorando archivos `._*` de macOS).
   * Scroll con rueda del ratón, clic directo para saltar de clip, pestaña de **Capítulos** (para MKV), y pie con **Bucle**, **Aleatorio** y contador.
4. **Panel lateral derecho (`Vídeo` / `Audio` / `Subtítulos`, 395 px)**:
   * **Vídeo**: selector de pistas (códec, resolución, fps), **Proporción** (`Predeterminado`, `4:3`, `16:9`, `16:10`, `21:9`), **Rotación** (`0°`, `90°`, `180°`, `270°`), slider de **Velocidad** (`0,25× – 4×`) y ecualizador de imagen (**Brillo, Contraste, Saturación, Gama, Tono**) con reset individual.
   * **Audio**: selector de pistas (códec, canales, kHz), **Retraso (`-5 s` a `+5 s`)** y **Volumen (`0 – 130 %`)**.
   * **Subtítulos**: selector de pistas, **Mostrar / Ocultar**, **Retraso**, **Posición** y **Escala**.

### Atajos de teclado y ratón

| Acción | Atajo |
|---|---|
| Reproducir / Pausar | `Espacio` o clic en el vídeo |
| Pantalla completa | `F` o doble clic en el vídeo |
| Retroceder / Avanzar 5 s | `←` / `→` |
| Clip anterior / siguiente de la carpeta | `RePág` / `AvPág` |
| Abrir / cerrar panel izquierdo (Lista) | `L` |
| Abrir / cerrar panel derecho (Vídeo / Audio / Subs) | `G` o clic derecho en el vídeo |
| Alternar gamut en vivo (`DCI-P3` / `BT.709` / `BT.2020`) | `C` |
| Subir / bajar volumen (o scroll sobre la lista) | Rueda del ratón |
| Silenciar | `M` |
| Estadísticas de rendimiento y colorimetría | `Shift + I` |
| Cerrar paneles / salir de pantalla completa | `Esc` |

---

## 4. Instalación en Windows

1. Descarga la compilación portable de `mpv` (recomendado `mpv-x86_64-v3-*.7z` de [shinchiro/mpv-winbuild-cmake](https://github.com/shinchiro/mpv-winbuild-cmake/releases)) y descomprímela, por ejemplo en `%LOCALAPPDATA%\Programs\mpv\`.
2. Copia el contenido de esta carpeta `mpv/` en `%APPDATA%\mpv\`:
   ```powershell
   $dst = Join-Path $env:APPDATA 'mpv'
   New-Item -ItemType Directory -Path (Join-Path $dst 'scripts') -Force | Out-Null
   Copy-Item .\mpv\mpv.conf, .\mpv\input.conf $dst -Force
   Copy-Item .\mpv\scripts\iina_osc.lua (Join-Path $dst 'scripts') -Force
   ```
3. *(Opcional)* Si tu PC tiene otra GPU distinta a la RTX 3070 Ti o un monitor sRGB en lugar de DCI-P3:
   * Edita `d3d11-adapter` (o coméntalo) en `%APPDATA%\mpv\mpv.conf`.
   * Ajusta `target-prim` entre `dci-p3` (pantallas wide-gamut OLED/P3) y `bt.709` (monitores sRGB estándar); puedes compararlos en vivo pulsando `C`.
4. *(Opcional)* Para abrir siempre los `.mov` con `mpv`: clic derecho en un `.mov` → **Abrir con → Elegir otra aplicación → `mpv.exe` → Siempre**.
