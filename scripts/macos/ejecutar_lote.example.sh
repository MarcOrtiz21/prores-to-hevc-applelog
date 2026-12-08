#!/bin/bash
# Plantilla de definicion de lotes para convert_lote.py en macOS
# Copia este archivo como ejecutar_lote.sh y adapta tus rutas.
#
# Modos disponibles:
#   - ConservarProRes : crea subcarpeta HEVC/ junto a ProRes/ y mantiene los originales intactos.
#   - SoloHEVC        : convierte, pasa 6 validaciones ffprobe y elimina el ProRes original.
#
# Uso:
#   ./ejecutar_lote.sh Lote_01_Mensuales_2025 [--simulacion] [--encoder videotoolbox|x265]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LOTE="${1:-}"
shift || true

EXTRA_ARGS=("$@")

run_step() {
  local nombre="$1"
  local modo="$2"
  shift 2
  local carpetas=("$@")

  echo "============================================================"
  echo " Lote: $nombre"
  echo " Modo: $modo"
  echo " Carpetas:"
  for c in "${carpetas[@]}"; do echo "   - $c"; done
  echo "============================================================"

  python3 "$SCRIPT_DIR/convert_lote.py" \
    --nombre-lote "$nombre" \
    --modo "$modo" \
    --carpetas "${carpetas[@]}" \
    "${EXTRA_ARGS[@]}"
}

case "$LOTE" in
  Lote_01_Mensuales_2025)
    run_step "Lote_01_Mensuales_2025" "SoloHEVC" \
      "/Volumes/DiscoExterno/Videos/2025/Enero" \
      "/Volumes/DiscoExterno/Videos/2025/Febrero" \
      "/Volumes/DiscoExterno/Videos/2025/Marzo"
    ;;

  Lote_02_Viaje_Ejemplo)
    run_step "Lote_02_Viaje_Ejemplo" "ConservarProRes" \
      "/Volumes/DiscoExterno/Videos/2025/Viajes/Islandia"
    ;;

  Lote_03_Mixto)
    overall=0
    run_step "Lote_03_Viaje_Conservar" "ConservarProRes" \
      "/Volumes/DiscoExterno/Videos/2025/Viajes/Alpes" || overall=$?
    run_step "Lote_03_Evento_SoloHEVC" "SoloHEVC" \
      "/Volumes/DiscoExterno/Videos/2025/Evento_Ejemplo" || overall=$?
    exit "$overall"
    ;;

  *)
    echo "Lote desconocido: '$LOTE'. Lotes disponibles:"
    echo "  - Lote_01_Mensuales_2025"
    echo "  - Lote_02_Viaje_Ejemplo"
    echo "  - Lote_03_Mixto"
    exit 1
    ;;
esac
