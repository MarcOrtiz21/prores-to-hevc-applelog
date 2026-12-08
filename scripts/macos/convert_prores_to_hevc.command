#!/bin/bash
# Conversor autocontenido ProRes 4:2:2 10-bit -> HEVC 4:2:2 10-bit (Apple Log) para macOS
# - Soporta hevc_videotoolbox (hardware Apple Silicon, por defecto) o libx265 (--x265)
# - Conserva -noautorotate (clips verticales 4:2:2), audio sin remuestrear, timecode,
#   atomos QuickTime (moov/meta con GPS/creationdate, logs Apple Log, colr), faststart y fechas.
# - Ejecuta 6 comprobaciones automaticas con ffprobe antes de publicar cada archivo.
#
# Uso:
#   Doble clic en Finder (usa Masters/ -> HEVC/ junto al script)
#   ./convert_prores_to_hevc.command [--encoder videotoolbox|x265 | --x265] [CARPETA_ENTRADA] [CARPETA_SALIDA]

set -uo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

for arg in "$@"; do
  if [[ "$arg" == "-h" || "$arg" == "--help" ]]; then
    echo "Uso: $(basename "$0") [--encoder videotoolbox|x265 | --x265] [CARPETA_ENTRADA] [CARPETA_SALIDA]"
    exit 0
  fi
done

if [[ "${PRORES_CAFFEINATED:-}" != 1 ]] && [[ -x /usr/bin/caffeinate ]]; then
  export PRORES_CAFFEINATED=1
  exec /usr/bin/caffeinate -i /bin/bash "$0" "$@"
fi

ENCODER="videotoolbox"
POS_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --x265)
      ENCODER="x265"
      shift
      ;;
    --videotoolbox)
      ENCODER="videotoolbox"
      shift
      ;;
    --encoder)
      if [[ $# -lt 2 ]]; then
        echo "Error: --encoder requiere un valor (videotoolbox o x265)." >&2
        exit 1
      fi
      ENCODER="$2"
      shift 2
      ;;
    -h|--help)
      echo "Uso: $(basename "$0") [--encoder videotoolbox|x265 | --x265] [CARPETA_ENTRADA] [CARPETA_SALIDA]"
      exit 0
      ;;
    *)
      POS_ARGS+=("$1")
      shift
      ;;
  esac
done

if [[ "$ENCODER" != "videotoolbox" && "$ENCODER" != "x265" ]]; then
  echo "Error: encoder no valido '$ENCODER'. Usa 'videotoolbox' o 'x265'." >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MASTERS_DIR="${POS_ARGS[0]:-$SCRIPT_DIR/Masters}"
OUTPUT_DIR="${POS_ARGS[1]:-$SCRIPT_DIR/HEVC}"

mkdir -p "$MASTERS_DIR" "$OUTPUT_DIR"

for tool in ffmpeg ffprobe python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "Error: no se encuentra $tool en el PATH." >&2
    [[ "$tool" == "ffmpeg" || "$tool" == "ffprobe" ]] && echo "Instalalo con: brew install ffmpeg" >&2
    exit 1
  fi
done

if [[ "$ENCODER" == "x265" ]]; then
  if ! ffmpeg -hide_banner -h encoder=libx265 2>/dev/null | grep -q '\byuv422p10le\b'; then
    echo "Error: esta compilacion de FFmpeg no tiene libx265 con soporte 4:2:2 de 10 bits." >&2
    exit 1
  fi
fi

CURRENT_RAW_TMP=""
CURRENT_FINAL_TMP=""

cleanup_tmp() {
  [[ -n "$CURRENT_RAW_TMP" ]] && rm -f "$CURRENT_RAW_TMP"
  [[ -n "$CURRENT_FINAL_TMP" ]] && rm -f "$CURRENT_FINAL_TMP"
}
trap cleanup_tmp EXIT INT TERM

patch_and_validate() {
  local src_prores="$1"
  local in_hevc="$2"
  local out_hevc="$3"

  python3 - "$src_prores" "$in_hevc" "$out_hevc" <<'PY'
import json
import struct
import subprocess
import sys

COLOR_FIELDS = ("color_range", "color_space", "color_transfer", "color_primaries")


def iter_top_boxes(f, total):
    pos = 0
    while pos + 8 <= total:
        f.seek(pos)
        hdr = f.read(8)
        sz, typ = struct.unpack(">I4s", hdr)
        hdr_len = 8
        if sz == 1:
            if pos + 16 > total:
                raise ValueError(f"Caja top-level invalida {typ!r} en {pos}")
            sz = struct.unpack(">Q", f.read(8))[0]
            hdr_len = 16
        elif sz == 0:
            sz = total - pos
        if sz < hdr_len or pos + sz > total:
            raise ValueError(f"Caja top-level invalida {typ!r} en {pos} (size={sz})")
        yield typ, pos, sz, hdr_len
        pos += sz


def iter_boxes_mem(buf, start=0, end=None):
    if end is None:
        end = len(buf)
    pos = start
    while pos + 8 <= end:
        sz, typ = struct.unpack_from(">I4s", buf, pos)
        hdr_len = 8
        if sz == 1:
            if pos + 16 > end:
                break
            sz = struct.unpack_from(">Q", buf, pos + 8)[0]
            hdr_len = 16
        elif sz == 0:
            sz = end - pos
        if sz < hdr_len or pos + sz > end:
            raise ValueError(f"Caja invalida {typ!r} en {pos} (size={sz}, end={end})")
        yield typ, pos, pos + hdr_len, pos + sz
        pos += sz


def make_box(typ, payload):
    sz = 8 + len(payload)
    if sz <= 0xFFFFFFFF:
        return struct.pack(">I4s", sz, typ) + payload
    return struct.pack(">I4sQ", 1, typ, 16 + len(payload)) + payload


def find_child(buf, start, end, target_typ):
    for typ, bstart, pstart, bend in iter_boxes_mem(buf, start, end):
        if typ == target_typ:
            return typ, bstart, pstart, bend
    return None


def is_video_trak(buf, pstart, bend):
    mdia = find_child(buf, pstart, bend, b"mdia")
    if not mdia:
        return False
    hdlr = find_child(buf, mdia[2], mdia[3], b"hdlr")
    if not hdlr:
        return False
    if hdlr[3] - hdlr[2] >= 12:
        return buf[hdlr[2] + 8 : hdlr[2] + 12] == b"vide"
    return False


def extract_src_atoms(src_path):
    src_meta = None
    src_logs = None
    src_colr = None
    with open(src_path, "rb") as f:
        f.seek(0, 2)
        total = f.tell()
        moov_info = None
        for typ, pos, sz, hdr_len in iter_top_boxes(f, total):
            if typ == b"moov":
                moov_info = (pos, sz, hdr_len)
                break
        if not moov_info:
            return None, None, None
        f.seek(moov_info[0])
        moov_raw = f.read(moov_info[1])
        m_pstart = moov_info[2]
        m_end = len(moov_raw)
        for typ, bstart, pstart, bend in iter_boxes_mem(moov_raw, m_pstart, m_end):
            if typ == b"meta" and src_meta is None:
                src_meta = moov_raw[bstart:bend]
            elif typ == b"trak" and is_video_trak(moov_raw, pstart, bend):
                mdia = find_child(moov_raw, pstart, bend, b"mdia")
                minf = mdia and find_child(moov_raw, mdia[2], mdia[3], b"minf")
                stbl = minf and find_child(moov_raw, minf[2], minf[3], b"stbl")
                stsd = stbl and find_child(moov_raw, stbl[2], stbl[3], b"stsd")
                if stsd and stsd[3] - stsd[2] >= 8:
                    for _, _, epstart, ebend in iter_boxes_mem(moov_raw, stsd[2] + 8, stsd[3]):
                        ext_start = epstart + 78
                        if ext_start < ebend:
                            for styp, sbstart, _, sbend in iter_boxes_mem(moov_raw, ext_start, ebend):
                                if styp == b"logs" and src_logs is None:
                                    src_logs = moov_raw[sbstart:sbend]
                                elif styp == b"colr" and src_colr is None:
                                    src_colr = moov_raw[sbstart:sbend]
                        break
    return src_meta, src_logs, src_colr


def patch_stsd_video(stsd_payload, src_logs, src_colr):
    if len(stsd_payload) < 8:
        return stsd_payload
    hdr = stsd_payload[:8]
    out_entries = []
    first_done = False
    for etyp, ebstart, epstart, ebend in iter_boxes_mem(stsd_payload, 8, len(stsd_payload)):
        if not first_done and epstart + 78 <= ebend:
            first_done = True
            fixed = stsd_payload[epstart : epstart + 78]
            ext_bytes = bytearray(stsd_payload[epstart + 78 : ebend])
            existing = {styp for styp, _, _, _ in iter_boxes_mem(stsd_payload, epstart + 78, ebend)}
            if src_colr and b"colr" not in existing:
                ext_bytes.extend(src_colr)
            if src_logs and b"logs" not in existing:
                ext_bytes.extend(src_logs)
            out_entries.append(make_box(etyp, fixed + bytes(ext_bytes)))
        else:
            out_entries.append(stsd_payload[ebstart:ebend])
    return hdr + b"".join(out_entries)


def rebuild_container(buf, pstart, bend, transform_fn):
    parts = []
    for typ, bstart, cpstart, cbend in iter_boxes_mem(buf, pstart, bend):
        res = transform_fn(typ, buf, bstart, cpstart, cbend)
        if res is not None:
            parts.append(res)
    return b"".join(parts)


def patch_moov_structure(moov_raw, m_pstart, src_meta, src_logs, src_colr):
    def patch_stbl(typ, buf, bstart, cpstart, cbend):
        if typ == b"stsd":
            return make_box(b"stsd", patch_stsd_video(buf[cpstart:cbend], src_logs, src_colr))
        return buf[bstart:cbend]

    def patch_minf(typ, buf, bstart, cpstart, cbend):
        if typ == b"stbl":
            return make_box(b"stbl", rebuild_container(buf, cpstart, cbend, patch_stbl))
        return buf[bstart:cbend]

    def patch_mdia(typ, buf, bstart, cpstart, cbend):
        if typ == b"minf":
            return make_box(b"minf", rebuild_container(buf, cpstart, cbend, patch_minf))
        return buf[bstart:cbend]

    def patch_trak(typ, buf, bstart, cpstart, cbend):
        if typ == b"mdia":
            return make_box(b"mdia", rebuild_container(buf, cpstart, cbend, patch_mdia))
        return buf[bstart:cbend]

    parts = []
    for typ, bstart, cpstart, cbend in iter_boxes_mem(moov_raw, m_pstart, len(moov_raw)):
        if typ == b"trak" and is_video_trak(moov_raw, cpstart, cbend):
            parts.append(make_box(b"trak", rebuild_container(moov_raw, cpstart, cbend, patch_trak)))
        elif typ == b"meta" and src_meta is not None:
            continue
        elif typ == b"udta" and src_meta is not None:
            kept = []
            for utyp, ubstart, _, ubend in iter_boxes_mem(moov_raw, cpstart, cbend):
                if utyp != b"meta":
                    kept.append(moov_raw[ubstart:ubend])
            if kept:
                parts.append(make_box(b"udta", b"".join(kept)))
        else:
            parts.append(moov_raw[bstart:cbend])
    if src_meta is not None:
        parts.append(src_meta)
    return make_box(b"moov", b"".join(parts))


def shift_chunk_offsets(moov_box, shift):
    def walk(buf, pstart, bend):
        parts = []
        for typ, bstart, cpstart, cbend in iter_boxes_mem(buf, pstart, bend):
            if typ in (b"trak", b"mdia", b"minf", b"stbl"):
                parts.append(make_box(typ, walk(buf, cpstart, cbend)))
            elif typ == b"stco":
                ver_flags = buf[cpstart : cpstart + 4]
                count = struct.unpack_from(">I", buf, cpstart + 4)[0]
                offsets = struct.unpack_from(f">{count}I", buf, cpstart + 8)
                new_offsets = [o + shift for o in offsets]
                if any(o < 0 for o in new_offsets):
                    raise ValueError("Offset negativo al ajustar stco.")
                if any(o > 0xFFFFFFFF for o in new_offsets):
                    payload = ver_flags + struct.pack(">I", count) + struct.pack(f">{count}Q", *new_offsets)
                    parts.append(make_box(b"co64", payload))
                else:
                    payload = ver_flags + struct.pack(">I", count) + struct.pack(f">{count}I", *new_offsets)
                    parts.append(make_box(b"stco", payload))
            elif typ == b"co64":
                ver_flags = buf[cpstart : cpstart + 4]
                count = struct.unpack_from(">I", buf, cpstart + 4)[0]
                offsets = struct.unpack_from(f">{count}Q", buf, cpstart + 8)
                new_offsets = [o + shift for o in offsets]
                if any(o < 0 for o in new_offsets):
                    raise ValueError("Offset negativo al ajustar co64.")
                payload = ver_flags + struct.pack(">I", count) + struct.pack(f">{count}Q", *new_offsets)
                parts.append(make_box(b"co64", payload))
            else:
                parts.append(buf[bstart:cbend])
        return b"".join(parts)

    sz = struct.unpack_from(">I", moov_box, 0)[0]
    pstart = 16 if sz == 1 else 8
    return make_box(b"moov", walk(moov_box, pstart, len(moov_box)))


def patch_mov(src_prores, in_hevc, out_hevc):
    src_meta, src_logs, src_colr = extract_src_atoms(src_prores)
    with open(in_hevc, "rb") as fin:
        fin.seek(0, 2)
        total = fin.tell()
        boxes = list(iter_top_boxes(fin, total))
        ftyp_box = None
        moov_box = None
        other_boxes = []
        old_mdat_pos = None
        for typ, pos, sz, hdr_len in boxes:
            if typ == b"ftyp" and ftyp_box is None:
                ftyp_box = (typ, pos, sz, hdr_len)
            elif typ == b"moov" and moov_box is None:
                moov_box = (typ, pos, sz, hdr_len)
            else:
                if typ == b"mdat" and old_mdat_pos is None:
                    old_mdat_pos = pos
                other_boxes.append((typ, pos, sz, hdr_len))
        if not (ftyp_box and moov_box and old_mdat_pos is not None):
            raise ValueError("Estructura MOV inesperada en el archivo de salida.")

        fin.seek(ftyp_box[1])
        ftyp_bytes = fin.read(ftyp_box[2])
        fin.seek(moov_box[1])
        moov_raw = fin.read(moov_box[2])

        patched = patch_moov_structure(moov_raw, moov_box[3], src_meta, src_logs, src_colr)

        pre_mdat = 0
        for typ, _, sz, _ in other_boxes:
            if typ == b"mdat":
                break
            pre_mdat += sz

        cur_moov = patched
        for _ in range(3):
            new_mdat_pos = len(ftyp_bytes) + len(cur_moov) + pre_mdat
            shift = new_mdat_pos - old_mdat_pos
            shifted_moov = shift_chunk_offsets(patched, shift)
            if len(shifted_moov) == len(cur_moov):
                cur_moov = shifted_moov
                break
            cur_moov = shifted_moov
        else:
            new_mdat_pos = len(ftyp_bytes) + len(cur_moov) + pre_mdat
            shift = new_mdat_pos - old_mdat_pos
            cur_moov = shift_chunk_offsets(patched, shift)

        with open(out_hevc, "wb") as fout:
            fout.write(ftyp_bytes)
            fout.write(cur_moov)
            chunk = 8 * 1024 * 1024
            for _, pos, sz, _ in other_boxes:
                fin.seek(pos)
                rem = sz
                while rem > 0:
                    data = fin.read(min(chunk, rem))
                    if not data:
                        raise IOError("Fin de archivo inesperado al copiar mdat.")
                    fout.write(data)
                    rem -= len(data)


def probe(path):
    proc = subprocess.run(
        ["ffprobe", "-v", "error", "-show_streams", "-show_format", "-of", "json", path],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"ffprobe fallo en {path}: {proc.stderr.strip()}")
    return json.loads(proc.stdout)


def video_stream(info):
    for s in info.get("streams", []):
        if s.get("codec_type") == "video":
            return s
    return None


def audio_sig(info):
    return ",".join(
        f"{s.get('codec_name')}/{s.get('sample_rate')}/{s.get('channels')}"
        for s in info.get("streams", [])
        if s.get("codec_type") == "audio"
    )


def validate(src_prores, out_hevc):
    orig = probe(src_prores)
    res = probe(out_hevc)
    sv = video_stream(orig)
    dv = video_stream(res)
    if not dv or dv.get("codec_name") != "hevc" or dv.get("pix_fmt") != "yuv422p10le":
        raise ValueError("La salida no es HEVC 4:2:2 de 10 bits.")
    for field in COLOR_FIELDS:
        sval = sv.get(field) if sv else None
        dval = dv.get(field)
        if sval and sval != "unknown" and sval != dval:
            raise ValueError(f"La etiqueta de color {field} ha cambiado ({sval} -> {dval}).")
    if audio_sig(orig) != audio_sig(res):
        raise ValueError("El formato de audio ha cambiado.")
    stc = (sv.get("tags") or {}).get("timecode") if sv else None
    dtc = (dv.get("tags") or {}).get("timecode")
    if stc and stc != dtc:
        raise ValueError(f"El codigo de tiempo ha cambiado ({stc} -> {dtc}).")
    odur = float((orig.get("format") or {}).get("duration", 0))
    ddur = float((res.get("format") or {}).get("duration", 0))
    if abs(odur - ddur) > 0.15:
        raise ValueError(f"La duracion de la salida no coincide ({odur:.3f}s -> {ddur:.3f}s).")


if __name__ == "__main__":
    patch_mov(sys.argv[1], sys.argv[2], sys.argv[3])
    validate(sys.argv[1], sys.argv[3])
PY
}

shopt -s nullglob nocaseglob
files=("$MASTERS_DIR"/*.mov)
shopt -u nocaseglob

if (( ${#files[@]} == 0 )); then
  echo "Pon los originales ProRes .mov en: $MASTERS_DIR"
  exit 0
fi

echo "Encontrados ${#files[@]} archivo(s) .mov en: $MASTERS_DIR"
echo "Salida:  $OUTPUT_DIR"
echo "Encoder: $ENCODER"
echo

converted=0
skipped=0
non_prores=0
failed=0

for input in "${files[@]}"; do
  base="$(basename "$input")"
  [[ "$base" == ._* ]] && continue

  stem="${base%.*}"
  output="$OUTPUT_DIR/${stem}_HEVC.mov"

  if [[ -e "$output" ]]; then
    echo "SKIP: ya existe $(basename "$output")"
    ((skipped+=1))
    continue
  fi

  src_sig="$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,pix_fmt -of csv=p=0 "$input" | head -n 1)"
  if [[ "$src_sig" != "prores,yuv422p10le" ]]; then
    echo "OMITIDO (no es ProRes 4:2:2 10-bit, es '${src_sig:-desconocido}'): $base"
    ((non_prores+=1))
    continue
  fi

  raw_tmp="$OUTPUT_DIR/.${stem}_HEVC.$$.raw.partial.mov"
  final_tmp="$OUTPUT_DIR/.${stem}_HEVC.$$.partial.mov"
  CURRENT_RAW_TMP="$raw_tmp"
  CURRENT_FINAL_TMP="$final_tmp"
  rm -f "$raw_tmp" "$final_tmp"

  if [[ "$ENCODER" == "x265" ]]; then
    VIDEO_ARGS=(
      -c:v libx265
      -profile:v main422-10
      -pix_fmt +yuv422p10le
      -preset fast
      -b:v 150M
      -g 60
      -x265-params log-level=error
    )
  else
    VIDEO_ARGS=(
      -c:v hevc_videotoolbox
      -profile:v main42210
      -pix_fmt p210le
      -b:v 150M
      -g 60
      -spatial_aq 1
    )
  fi

  echo "START: $base"
  if ffmpeg -hide_banner -loglevel warning -stats -nostdin -y \
      -noautorotate -i "$input" \
      -map '0:v:0' -map '0:a?' -map '0:d?' \
      -map_metadata 0 -map_chapters 0 \
      -fps_mode passthrough \
      "${VIDEO_ARGS[@]}" \
      -tag:v hvc1 \
      -c:a copy \
      -c:d copy \
      -movflags +write_colr \
      "$raw_tmp" \
      && patch_and_validate "$input" "$raw_tmp" "$final_tmp"; then
    rm -f "$raw_tmp"
    touch -r "$input" "$final_tmp"
    mv "$final_tmp" "$output"
    CURRENT_RAW_TMP=""
    CURRENT_FINAL_TMP=""
    echo "DONE:  $(basename "$output")"
    ((converted+=1))
  else
    echo "ERROR: $base"
    cleanup_tmp
    CURRENT_RAW_TMP=""
    CURRENT_FINAL_TMP=""
    ((failed+=1))
  fi
  echo
done

echo "Resumen -> Convertidos: $converted | Existentes: $skipped | No ProRes omitidos: $non_prores | Errores: $failed"
(( failed == 0 ))
