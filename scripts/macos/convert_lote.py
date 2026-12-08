#!/usr/bin/env python3
"""Conversor ProRes 4:2:2 10-bit a HEVC por lotes para macOS (Python 3 stdlib).

Paridad completa con scripts/Convertir-Lote.ps1:
- Recorre carpetas recursivamente (omitiendo HEVC, Proxy, Fotos, CAMARA NORMAL, __MACOSX, _ParaBorrar).
- Modos ConservarProRes y SoloHEVC, simulacion (--simulacion), reanudable y con logs.
- Soporta hevc_videotoolbox (hardware Apple Silicon, por defecto) y libx265 (--encoder x265).
- Conserva -noautorotate, audio sin remuestrear, timecode, atomos QuickTime (moov/meta, logs, colr),
  faststart, fechas originales y 6 comprobaciones automaticas con ffprobe.
"""

import argparse
import datetime
import os
import re
import signal
import subprocess
import sys
import time
import uuid
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))

import qt_atoms  # noqa: E402

SKIP_FOLDER_NAMES = {"hevc", "proxy", "fotos", "camara normal", "__macosx", "_paraborrar"}


def should_skip_folder(path: Path) -> bool:
    return any(part.lower() in SKIP_FOLDER_NAMES for part in path.parts)


def get_output_directory(clip: Path, modo: str) -> Path:
    parent = clip.parent
    if modo == "SoloHEVC":
        if parent.name.lower() == "prores" and parent.parent != parent:
            return parent.parent
        return parent
    if parent.name.lower() in ("prores", "media") and parent.parent != parent:
        return parent.parent / "HEVC"
    return parent / "HEVC"


class Logger:
    def __init__(self, log_path: Path):
        self.log_path = log_path

    def log(self, msg: str) -> None:
        ts = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        line = f"[{ts}] {msg}"
        print(line, flush=True)
        with open(self.log_path, "a", encoding="utf-8") as f:
            f.write(line + "\n")


def start_caffeinate():
    if os.path.exists("/usr/bin/caffeinate"):
        return subprocess.Popen(
            ["/usr/bin/caffeinate", "-i", "-w", str(os.getpid())],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
    return None


def build_ffmpeg_args(ffmpeg: str, src: Path, raw_tmp: Path, encoder: str) -> list:
    if encoder == "x265":
        video_args = [
            "-c:v", "libx265",
            "-profile:v", "main422-10",
            "-pix_fmt", "+yuv422p10le",
            "-preset", "fast",
            "-b:v", "150M",
            "-g", "60",
            "-x265-params", "log-level=error",
        ]
    else:
        video_args = [
            "-c:v", "hevc_videotoolbox",
            "-profile:v", "main42210",
            "-pix_fmt", "p210le",
            "-b:v", "150M",
            "-g", "60",
            "-spatial_aq", "1",
        ]
    return [
        ffmpeg,
        "-hide_banner", "-loglevel", "warning", "-stats", "-nostdin", "-n",
        "-noautorotate", "-i", str(src),
        "-map", "0:v:0", "-map", "0:a?", "-map", "0:d?",
        "-map_metadata", "0", "-map_chapters", "0",
        "-fps_mode", "passthrough",
        *video_args,
        "-tag:v", "hvc1",
        "-c:a", "copy", "-c:d", "copy",
        "-movflags", "+write_colr",
        str(raw_tmp),
    ]


def collect_clips(carpetas: list, logger: Logger) -> list:
    clips = []
    for folder_str in carpetas:
        folder = Path(folder_str)
        if not folder.is_dir():
            logger.log(f"AVISO: No existe la carpeta: {folder}")
            continue
        found = []
        for root, dirs, files in os.walk(folder):
            root_path = Path(root)
            dirs[:] = sorted(d for d in dirs if d.lower() not in SKIP_FOLDER_NAMES)
            if should_skip_folder(root_path):
                continue
            for fname in sorted(files):
                lower = fname.lower()
                if (
                    lower.endswith(".mov")
                    and not fname.startswith("._")
                    and not lower.endswith("_hevc.mov")
                    and not lower.endswith(".partial.mov")
                ):
                    found.append(root_path / fname)
        found.sort()
        clips.extend(found)
    return clips


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Conversor ProRes 4:2:2 10-bit a HEVC Apple Log por lotes para macOS."
    )
    parser.add_argument("--carpetas", nargs="+", required=True, help="Carpetas raiz a recorrer recursivamente.")
    parser.add_argument(
        "--modo",
        choices=("ConservarProRes", "SoloHEVC"),
        default="ConservarProRes",
        help="ConservarProRes crea HEVC/ y mantiene originales; SoloHEVC borra el ProRes tras 6 validaciones.",
    )
    parser.add_argument("--nombre-lote", default="Lote", help="Nombre identificativo para el log.")
    parser.add_argument(
        "--encoder",
        choices=("videotoolbox", "x265"),
        default="videotoolbox",
        help="hevc_videotoolbox (hardware Apple Silicon, por defecto) o libx265 (CPU).",
    )
    parser.add_argument("--simulacion", action="store_true", help="Muestra que se haria sin modificar nada.")
    args = parser.parse_args()

    logs_dir = SCRIPT_DIR / "Logs"
    logs_dir.mkdir(parents=True, exist_ok=True)
    safe_name = re.sub(r"[^\w\-]", "_", args.nombre_lote)
    log_path = logs_dir / f"{datetime.datetime.now().strftime('%Y%m%d_%H%M%S')}_{safe_name}.log"
    logger = Logger(log_path)

    ffmpeg = qt_atoms.find_tool("ffmpeg")
    ffprobe = qt_atoms.find_tool("ffprobe")

    if args.encoder == "x265":
        caps = subprocess.run(
            [ffmpeg, "-hide_banner", "-h", "encoder=libx265"],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        if caps.returncode != 0 or not re.search(r"\byuv422p10le\b", caps.stdout):
            raise RuntimeError("Esta compilacion de FFmpeg no tiene libx265 con soporte 4:2:2 de 10 bits.")

    logger.log(
        f"=== INICIO LOTE: {args.nombre_lote} | Modo: {args.modo} | Encoder: {args.encoder} | Simulacion: {args.simulacion} ==="
    )
    logger.log(f"FFmpeg: {ffmpeg}")

    clips = collect_clips(args.carpetas, logger)
    if not clips:
        logger.log("No se encontraron clips .mov candidatos en las carpetas indicadas.")
        return 0

    total_gb = sum(c.stat().st_size for c in clips) / (1024 ** 3)
    logger.log(f"Clips candidatos encontrados: {len(clips)} ({total_gb:.2f} GB)")

    converted = 0
    skipped = 0
    non_prores = 0
    deleted_prores = 0
    failed = 0
    freed_bytes = 0
    batch_start = time.monotonic()

    caff_proc = None if args.simulacion else start_caffeinate()
    current_temps = []

    def handle_signal(signum, _frame):
        for p in current_temps:
            try:
                if p.exists():
                    p.unlink()
            except OSError:
                pass
        raise KeyboardInterrupt(f"Interrumpido por senal {signum}")

    signal.signal(signal.SIGTERM, handle_signal)

    try:
        for idx, clip in enumerate(clips, start=1):
            out_dir = get_output_directory(clip, args.modo)
            output = out_dir / f"{clip.stem}_HEVC.mov"

            if output.is_file():
                try:
                    existing_info = qt_atoms.get_clip_info(ffprobe, str(output))
                    ev = qt_atoms.get_video_stream(existing_info)
                    if ev and ev.get("codec_name") == "hevc" and ev.get("pix_fmt") == "yuv422p10le":
                        logger.log(f"[{idx}/{len(clips)}] Ya existe (valido): {output}")
                        skipped += 1
                        continue
                    logger.log(f"[{idx}/{len(clips)}] AVISO: Salida existente invalida, se re-codifica: {output}")
                    if not args.simulacion:
                        output.unlink()
                except Exception:
                    logger.log(f"[{idx}/{len(clips)}] AVISO: Salida existente corrupta, se re-codifica: {output}")
                    if not args.simulacion:
                        output.unlink()

            try:
                original = qt_atoms.get_clip_info(ffprobe, str(clip))
                src_v = qt_atoms.get_video_stream(original)
                if not src_v or src_v.get("codec_name") != "prores" or src_v.get("pix_fmt") != "yuv422p10le":
                    cname = f"{src_v.get('codec_name')}/{src_v.get('pix_fmt')}" if src_v else "desconocido"
                    logger.log(f"[{idx}/{len(clips)}] OMITIDO (no es ProRes 422 10-bit, es {cname}): {clip}")
                    non_prores += 1
                    continue

                clip_size = clip.stat().st_size
                if args.simulacion:
                    logger.log(
                        f"[{idx}/{len(clips)}] [SIMULACION] {clip} ({clip_size / (1024**3):.2f} GB) -> {output} (Modo={args.modo})"
                    )
                    continue

                out_dir.mkdir(parents=True, exist_ok=True)
                token = uuid.uuid4().hex
                raw_tmp = out_dir / f".{clip.stem}.{token}.raw.partial.mov"
                final_tmp = out_dir / f".{clip.stem}.{token}.partial.mov"
                current_temps = [raw_tmp, final_tmp]
                try:
                    t0 = time.monotonic()
                    dur = float((original.get("format") or {}).get("duration", 0))
                    logger.log(
                        f"[{idx}/{len(clips)}] Convirtiendo: {clip} ({clip_size / (1024**3):.2f} GB, {dur:.1f}s)"
                    )

                    proc = subprocess.run(build_ffmpeg_args(ffmpeg, clip, raw_tmp, args.encoder))
                    if proc.returncode != 0:
                        raise RuntimeError(f"FFmpeg termino con error ({proc.returncode}).")

                    qt_atoms.patch_mov(str(clip), str(raw_tmp), str(final_tmp))
                    raw_tmp.unlink()

                    result = qt_atoms.get_clip_info(ffprobe, str(final_tmp))
                    qt_atoms.validate_converted_clip(original, result)
                    qt_atoms.copy_timestamps(str(clip), str(final_tmp))

                    os.replace(final_tmp, output)
                    out_size = output.stat().st_size
                    elapsed = time.monotonic() - t0
                    ratio = (out_size / clip_size * 100.0) if clip_size > 0 else 0.0
                    logger.log(
                        f"[{idx}/{len(clips)}] OK en {elapsed:.1f}s: "
                        f"{clip_size / (1024**3):.2f} GB -> {out_size / (1024**3):.2f} GB ({ratio:.1f}%) | {output}"
                    )
                    converted += 1

                    if args.modo == "SoloHEVC":
                        if output.is_file() and output.stat().st_size > 0:
                            saved = clip_size - out_size
                            clip.unlink()
                            deleted_prores += 1
                            freed_bytes += saved
                            logger.log(
                                f"[{idx}/{len(clips)}] ProRes original eliminado "
                                f"(ahorrado {saved / (1024**3):.2f} GB): {clip.name}"
                            )
                            if clip.parent.name.lower() == "prores" and not any(clip.parent.iterdir()):
                                try:
                                    clip.parent.rmdir()
                                    logger.log(f"[{idx}/{len(clips)}] Carpeta ProRes vacia eliminada: {clip.parent}")
                                except OSError:
                                    pass
                finally:
                    for tmp in (raw_tmp, final_tmp):
                        if tmp.exists():
                            try:
                                tmp.unlink()
                            except OSError:
                                pass
                    current_temps = []
            except KeyboardInterrupt:
                raise
            except Exception as exc:
                logger.log(f"[{idx}/{len(clips)}] ERROR en {clip}: {exc}")
                failed += 1
    except KeyboardInterrupt as exc:
        logger.log(f"Lote interrumpido por el usuario: {exc}")
        return 130
    finally:
        if caff_proc is not None:
            caff_proc.terminate()

    elapsed_total = str(datetime.timedelta(seconds=int(time.monotonic() - batch_start)))
    logger.log(f"=== FIN LOTE: {args.nombre_lote} en {elapsed_total} ===")
    logger.log(
        f"Convertidos: {converted} | Ya existentes: {skipped} | No ProRes omitidos: {non_prores} | "
        f"ProRes borrados: {deleted_prores} ({freed_bytes / (1024**3):.2f} GB liberados) | Errores: {failed}"
    )
    logger.log(f"Log guardado en: {log_path}")
    return 1 if failed > 0 else 0


if __name__ == "__main__":
    sys.exit(main())
