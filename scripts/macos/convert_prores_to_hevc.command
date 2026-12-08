#!/bin/bash
# Referencia para macOS (Apple Silicon) usando aceleracion por hardware VideoToolbox
# Convierte ProRes 4:2:2 10-bit -> HEVC 4:2:2 10-bit (main42210, p210le, 150 Mbps, hvc1)
# Nota: FFmpeg en macOS no copia automaticamente los atomos QuickTime moov/meta ni logs;
# para conservar GPS (com.apple.quicktime.location.ISO6709) y el atomo logs de Apple Log,
# combina este paso con Patch-QuickTimeMetadata.ps1 o un parcheador de atomos moov.

set -u
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

if [[ "${PRORES_CAFFEINATED:-}" != 1 ]]; then
  export PRORES_CAFFEINATED=1
  exec /usr/bin/caffeinate -i /bin/bash "$0" "$@"
fi

BASE="$(cd "$(dirname "$0")" && pwd)"
IN_DIR="${1:-$BASE/Masters}"
OUT_DIR="${2:-$BASE/HEVC}"

converted=0; skipped=0; failed=0
current_tmp=""

stop() {
  echo; echo "Interrumpido. Temporal conservado: $current_tmp"
  exit 130
}
trap stop INT TERM

for program in ffmpeg ffprobe; do
  if ! command -v "$program" >/dev/null 2>&1; then
    echo "Error: falta $program. Instalalo con: brew install ffmpeg"
    exit 1
  fi
done

mkdir -p "$IN_DIR" "$OUT_DIR"

shopt -s nullglob nocaseglob
sources=("$IN_DIR"/*.mov)
shopt -u nocaseglob

if [[ ${#sources[@]} -eq 0 ]]; then
  echo "Pon los originales ProRes .mov en: $IN_DIR"
  exit 0
fi

echo "Encontrados ${#sources[@]} archivo(s) en $IN_DIR"

for input in "${sources[@]}"; do
  name="${input##*/}"
  [[ "$name" == ._* ]] && continue

  codec="$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of default=noprint_wrappers=1:nokey=1 "$input" | head -n 1)"
  if [[ "$codec" != prores ]]; then
    echo "OMITIDO (no es ProRes): $name"
    continue
  fi

  output="$OUT_DIR/${name%.*}_HEVC.mov"
  if [[ -e "$output" ]]; then
    echo "EXISTE, se conserva: $output"
    ((skipped+=1)); continue
  fi

  current_tmp="$(mktemp "$OUT_DIR/.conversion-XXXXXXXX.mov")" || { ((failed+=1)); continue; }
  echo; echo "CONVIRTIENDO: $name"

  if ffmpeg -hide_banner -nostdin -y -noautorotate -i "$input" \
      -map '0:v:0' -map '0:a?' -map '0:d?' \
      -map_metadata 0 -map_chapters 0 \
      -c:v hevc_videotoolbox -profile:v main42210 -pix_fmt p210le \
      -b:v 150M -g 60 -tag:v hvc1 \
      -c:a copy -c:d copy \
      -movflags +faststart+write_colr \
      -f mov "$current_tmp" && \
      [[ "$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,pix_fmt -of csv=p=0 "$current_tmp" | head -n 1)" == hevc,yuv422p10le* ]]; then
    if mv -n "$current_tmp" "$output" && [[ ! -e "$current_tmp" ]]; then
      echo "COMPLETADO: $output"
      ((converted+=1))
    else
      echo "ERROR: no se pudo mover la salida; temporal en $current_tmp"
      ((failed+=1))
    fi
  else
    echo "ERROR de conversion o verificacion; temporal en $current_tmp"
    ((failed+=1))
  fi
  current_tmp=""
done

echo; echo "Finalizado: $converted convertido(s), $skipped existente(s), $failed error(es)."
(( failed == 0 ))
