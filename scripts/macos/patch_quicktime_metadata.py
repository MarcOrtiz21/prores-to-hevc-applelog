#!/usr/bin/env python3
"""Herramienta de parcheo de atomos QuickTime / VUI SIN re-codificar video para macOS.

Paridad completa con scripts/Patch-QuickTimeMetadata.ps1 (Python 3 stdlib):

Modos disponibles:
  1) RestaurarDesdeProRes
     Copia moov/meta (GPS location.ISO6709, creationdate, model, software), logs (Apple Log)
     y colr desde un ProRes original hacia un HEVC ya existente, colocando moov al inicio
     (faststart) sin tocar el bitstream de video.

  2) FixBlackmagicRec709
     Corrige el bug de Blackmagic Camera 1.x en clips grabados en Apple Log (Rec.2020)
     etiquetados como Rec.709 (1-1-1) y sin atomo logs:
       - Actualiza el VUI del stream HEVC a 9-2-9 mediante
         ffmpeg -c copy -bsf:v hevc_metadata=colour_primaries=9:transfer_characteristics=2:matrix_coefficients=9
       - Reemplaza colr por nclc 9-2-9 e inyecta logs (com.apple.rec2020.apple-log) en stsd,
         preservando moov/meta, rotacion, audio, timecode, faststart y fechas originales.
"""

import argparse
import os
import re
import subprocess
import sys
import uuid
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))

import qt_atoms  # noqa: E402


def find_hevc_files(root_dir: Path) -> list:
    found = []
    for root, _, files in os.walk(root_dir):
        rpath = Path(root)
        for fname in sorted(files):
            if not fname.startswith("._") and fname.lower().endswith("_hevc.mov"):
                found.append(rpath / fname)
    found.sort()
    return found


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Parcheo de metadatos QuickTime y correccion Rec.709 -> Rec.2020 Apple Log sin re-codificar."
    )
    parser.add_argument(
        "--modo",
        required=True,
        choices=("RestaurarDesdeProRes", "FixBlackmagicRec709"),
        help="Operacion a realizar.",
    )
    parser.add_argument("--carpeta-hevc", required=True, help="Carpeta raiz con los archivos *_HEVC.mov.")
    parser.add_argument(
        "--carpeta-prores",
        help="Carpeta con los ProRes originales (si se omite en RestaurarDesdeProRes, busca ../ProRes).",
    )
    parser.add_argument(
        "--solo-con-customgamma-applelog",
        action="store_true",
        help="En FixBlackmagicRec709, procesa solo clips con com.apple.proapps.customgamma = com.apple.rec2020.apple-log.",
    )
    parser.add_argument("--simulacion", action="store_true", help="Muestra que se haria sin modificar nada.")
    args = parser.parse_args()

    ffmpeg = qt_atoms.find_tool("ffmpeg")
    ffprobe = qt_atoms.find_tool("ffprobe")

    hevc_root = Path(args.carpeta_hevc)
    if not hevc_root.is_dir():
        print(f"Error: no existe la carpeta {hevc_root}", file=sys.stderr)
        return 1

    hevc_files = find_hevc_files(hevc_root)
    print(f"Modo: {args.modo} | Clips encontrados: {len(hevc_files)} | Simulacion: {args.simulacion}")

    ok = 0
    skipped = 0
    failed = 0

    for h in hevc_files:
        token = uuid.uuid4().hex
        raw_tmp = h.parent / f".{h.stem}.{token}.remux.mov"
        out_tmp = h.parent / f".{h.stem}.{token}.patched.mov"
        try:
            orig_info = qt_atoms.get_clip_info(ffprobe, str(h))
            ov = qt_atoms.get_video_stream(orig_info)
            orig_rot = qt_atoms.get_rotation(ov)

            if args.modo == "RestaurarDesdeProRes":
                base = re.sub(r"_HEVC$", "", h.stem, flags=re.IGNORECASE)
                if args.carpeta_prores:
                    prores_path = Path(args.carpeta_prores) / f"{base}.mov"
                else:
                    prores_path = h.parent.parent / "ProRes" / f"{base}.mov"

                if not prores_path.is_file():
                    print(f"AVISO: Sin ProRes correspondiente para {h.name} ({prores_path})", file=sys.stderr)
                    skipped += 1
                    continue

                if args.simulacion:
                    print(f"[SIMULACION] Restaurar metadatos: {prores_path} -> {h}")
                    continue

                src_info = qt_atoms.get_clip_info(ffprobe, str(prores_path))
                qt_atoms.patch_mov(str(prores_path), str(h), str(out_tmp))

                new_info = qt_atoms.get_clip_info(ffprobe, str(out_tmp))
                nv = qt_atoms.get_video_stream(new_info)
                if not nv or nv.get("codec_name") != "hevc" or nv.get("pix_fmt") != "yuv422p10le":
                    raise ValueError("Video invalido tras parchear.")
                orig_dur = float((orig_info.get("format") or {}).get("duration", 0))
                new_dur = float((new_info.get("format") or {}).get("duration", 0))
                if abs(orig_dur - new_dur) > 0.05:
                    raise ValueError("Duracion modificada.")
                src_loc = (src_info.get("format") or {}).get("tags", {}).get("com.apple.quicktime.location.ISO6709")
                new_loc = (new_info.get("format") or {}).get("tags", {}).get("com.apple.quicktime.location.ISO6709")
                if src_loc and new_loc != src_loc:
                    raise ValueError("GPS no preservado.")

                qt_atoms.copy_timestamps(str(prores_path), str(out_tmp))
                os.replace(out_tmp, h)
                print(f"OK (Metadatos restaurados): {h}")
                ok += 1
            else:
                # FixBlackmagicRec709
                _, orig_logs, _ = qt_atoms.extract_src_atoms(str(h))
                if ov and ov.get("color_space") == "bt2020nc" and ov.get("color_primaries") == "bt2020" and orig_logs:
                    skipped += 1
                    continue

                custom_gamma = (orig_info.get("format") or {}).get("tags", {}).get("com.apple.proapps.customgamma")
                if args.solo_con_customgamma_applelog and custom_gamma != "com.apple.rec2020.apple-log":
                    print(f"OMITIDO (sin customgamma Apple Log): {h.name}")
                    skipped += 1
                    continue

                if args.simulacion:
                    print(f"[SIMULACION] Rec.709 -> Rec.2020 Apple Log: {h}")
                    continue

                proc = subprocess.run([
                    ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", "-y",
                    "-i", str(h),
                    "-map", "0:v:0", "-map", "0:a?", "-map", "0:d?",
                    "-map_metadata", "0", "-map_chapters", "0",
                    "-c", "copy",
                    "-bsf:v", "hevc_metadata=colour_primaries=9:transfer_characteristics=2:matrix_coefficients=9",
                    "-tag:v", "hvc1",
                    "-movflags", "+write_colr",
                    str(raw_tmp),
                ])
                if proc.returncode != 0:
                    raise RuntimeError(f"FFmpeg remux fallo ({proc.returncode}).")

                qt_atoms.patch_mov(
                    str(h),
                    str(raw_tmp),
                    str(out_tmp),
                    forced_colr=qt_atoms.COLR_REC2020_APPLE_LOG,
                    forced_logs=qt_atoms.LOGS_APPLE_LOG,
                    replace_existing_color=True,
                )
                raw_tmp.unlink()

                new_info = qt_atoms.get_clip_info(ffprobe, str(out_tmp))
                nv = qt_atoms.get_video_stream(new_info)
                _, new_logs, _ = qt_atoms.extract_src_atoms(str(out_tmp))
                new_rot = qt_atoms.get_rotation(nv)

                if not nv or nv.get("color_space") != "bt2020nc" or nv.get("color_primaries") != "bt2020" or not new_logs:
                    raise ValueError("Etiquetas Rec.2020 / logs no aplicadas.")
                if orig_rot != new_rot:
                    raise ValueError(f"Rotacion modificada ({orig_rot} -> {new_rot}).")
                orig_dur = float((orig_info.get("format") or {}).get("duration", 0))
                new_dur = float((new_info.get("format") or {}).get("duration", 0))
                if abs(orig_dur - new_dur) > 0.05:
                    raise ValueError("Duracion modificada.")
                if qt_atoms.get_audio_format(orig_info) != qt_atoms.get_audio_format(new_info):
                    raise ValueError("Audio modificado.")

                qt_atoms.copy_timestamps(str(h), str(out_tmp))
                os.replace(out_tmp, h)
                print(f"OK (Rec.2020 + Apple Log): {h}")
                ok += 1
        except Exception as exc:
            print(f"ERROR en {h}: {exc}", file=sys.stderr)
            failed += 1
        finally:
            for tmp in (raw_tmp, out_tmp):
                if tmp.exists():
                    try:
                        tmp.unlink()
                    except OSError:
                        pass

    print(f"Resumen -> Actualizados: {ok} | Omitidos: {skipped} | Errores: {failed}")
    return 1 if failed > 0 else 0


if __name__ == "__main__":
    sys.exit(main())
