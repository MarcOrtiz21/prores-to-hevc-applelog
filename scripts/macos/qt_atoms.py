#!/usr/bin/env python3
"""Parcheador binario de atomos QuickTime (ISOBMFF) y validacion con ffprobe.

Modulo compartido por los scripts de macOS (sin dependencias externas;
unicamente biblioteca estandar de Python 3).
"""

import json
import os
import shutil
import struct
import subprocess

# Atomo colr nclc 9-2-9 (BT.2020 primaries / Unspecified transfer / BT.2020 NCL matrix)
COLR_REC2020_APPLE_LOG = bytes([
    0x00, 0x00, 0x00, 0x12,  # size = 18
    0x63, 0x6F, 0x6C, 0x72,  # 'colr'
    0x6E, 0x63, 0x6C, 0x63,  # 'nclc'
    0x00, 0x09,              # primaries = 9 (BT.2020)
    0x00, 0x02,              # transfer  = 2 (Unspecified -> Apple Log via 'logs')
    0x00, 0x09,              # matrix    = 9 (BT.2020 NCL)
])

COLOR_FIELDS = ("color_range", "color_space", "color_transfer", "color_primaries")


def make_box(typ: bytes, payload: bytes) -> bytes:
    sz = 8 + len(payload)
    if sz <= 0xFFFFFFFF:
        return struct.pack(">I4s", sz, typ) + payload
    return struct.pack(">I4sQ", 1, typ, 16 + len(payload)) + payload


# Atomo logs 'com.apple.rec2020.apple-log' (35 bytes: 8 cabecera + 27 ASCII)
LOGS_APPLE_LOG = make_box(b"logs", b"com.apple.rec2020.apple-log")


def iter_top_boxes(f, total: int):
    pos = 0
    while pos + 8 <= total:
        f.seek(pos)
        hdr = f.read(8)
        sz, typ = struct.unpack(">I4s", hdr)
        hdr_len = 8
        if sz == 1:
            if pos + 16 > total:
                raise ValueError(f"Caja top-level invalida {typ!r} en {pos} (cabecera extendida truncada)")
            sz = struct.unpack(">Q", f.read(8))[0]
            hdr_len = 16
        elif sz == 0:
            sz = total - pos
        if sz < hdr_len or pos + sz > total:
            raise ValueError(f"Caja top-level invalida {typ!r} en {pos} (size={sz})")
        yield typ, pos, sz, hdr_len
        pos += sz


def iter_boxes_mem(buf: bytes, start: int = 0, end: int = None):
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


def find_child(buf: bytes, start: int, end: int, target_typ: bytes):
    for typ, bstart, pstart, bend in iter_boxes_mem(buf, start, end):
        if typ == target_typ:
            return typ, bstart, pstart, bend
    return None


def is_video_trak(buf: bytes, pstart: int, bend: int) -> bool:
    mdia = find_child(buf, pstart, bend, b"mdia")
    if not mdia:
        return False
    hdlr = find_child(buf, mdia[2], mdia[3], b"hdlr")
    if not hdlr:
        return False
    if hdlr[3] - hdlr[2] >= 12:
        return buf[hdlr[2] + 8 : hdlr[2] + 12] == b"vide"
    return False


def extract_src_atoms(src_path: str):
    """Extrae (moov/meta, video stsd/logs, video stsd/colr) desde un archivo MOV."""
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


def patch_stsd_video(stsd_payload: bytes, src_logs, src_colr, replace_existing: bool = False) -> bytes:
    if len(stsd_payload) < 8:
        return stsd_payload
    hdr = stsd_payload[:8]
    out_entries = []
    first_done = False
    for etyp, ebstart, epstart, ebend in iter_boxes_mem(stsd_payload, 8, len(stsd_payload)):
        if not first_done and epstart + 78 <= ebend:
            first_done = True
            fixed = stsd_payload[epstart : epstart + 78]
            if replace_existing:
                ext_parts = []
                for styp, sbstart, _, sbend in iter_boxes_mem(stsd_payload, epstart + 78, ebend):
                    if styp in (b"colr", b"logs"):
                        continue
                    ext_parts.append(stsd_payload[sbstart:sbend])
                if src_colr:
                    ext_parts.append(src_colr)
                if src_logs:
                    ext_parts.append(src_logs)
                out_entries.append(make_box(etyp, fixed + b"".join(ext_parts)))
            else:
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


def rebuild_container(buf: bytes, pstart: int, bend: int, transform_fn) -> bytes:
    parts = []
    for typ, bstart, cpstart, cbend in iter_boxes_mem(buf, pstart, bend):
        res = transform_fn(typ, buf, bstart, cpstart, cbend)
        if res is not None:
            parts.append(res)
    return b"".join(parts)


def patch_moov_structure(
    moov_raw: bytes,
    m_pstart: int,
    src_meta,
    src_logs,
    src_colr,
    replace_existing_color: bool = False,
) -> bytes:
    def patch_stbl(typ, buf, bstart, cpstart, cbend):
        if typ == b"stsd":
            return make_box(
                b"stsd",
                patch_stsd_video(buf[cpstart:cbend], src_logs, src_colr, replace_existing=replace_existing_color),
            )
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


def shift_chunk_offsets(moov_box: bytes, shift: int) -> bytes:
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


def patch_mov(
    meta_src_path: str,
    in_hevc: str,
    out_hevc: str,
    forced_colr=None,
    forced_logs=None,
    replace_existing_color: bool = False,
) -> None:
    """Inyecta moov/meta, logs y colr, coloca moov al inicio (faststart) y recalcula stco/co64."""
    src_meta, src_logs, src_colr = extract_src_atoms(meta_src_path)
    use_colr = forced_colr if forced_colr is not None else src_colr
    use_logs = forced_logs if forced_logs is not None else src_logs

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

        patched = patch_moov_structure(
            moov_raw,
            moov_box[3],
            src_meta,
            use_logs,
            use_colr,
            replace_existing_color=replace_existing_color,
        )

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


def find_tool(name: str) -> str:
    env_path = f"/opt/homebrew/bin:/usr/local/bin:{os.environ.get('PATH', '')}"
    found = shutil.which(name, path=env_path)
    if not found:
        raise FileNotFoundError(f"Falta {name}. Instalalo con: brew install ffmpeg")
    return found


def get_clip_info(ffprobe: str, path: str) -> dict:
    proc = subprocess.run(
        [ffprobe, "-v", "error", "-show_streams", "-show_format", "-of", "json", path],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"No se pudo inspeccionar {path}: {proc.stderr.strip()}")
    return json.loads(proc.stdout)


def get_video_stream(info: dict):
    for s in info.get("streams", []):
        if s.get("codec_type") == "video":
            return s
    return None


def get_audio_format(info: dict) -> str:
    parts = []
    for s in info.get("streams", []):
        if s.get("codec_type") == "audio":
            parts.append(f"{s.get('codec_name')}/{s.get('sample_rate')}/{s.get('channels')}")
    return ",".join(parts)


def get_rotation(video_stream: dict) -> str:
    if not video_stream:
        return ""
    rots = []
    for sd in video_stream.get("side_data_list", []):
        if "rotation" in sd:
            rots.append(str(sd["rotation"]))
    return "".join(rots)


def validate_converted_clip(orig_info: dict, result_info: dict, max_duration_diff: float = 0.15) -> None:
    """Ejecuta las 6 comprobaciones de integridad con ffprobe."""
    src_v = get_video_stream(orig_info)
    dst_v = get_video_stream(result_info)
    if not dst_v or dst_v.get("codec_name") != "hevc" or dst_v.get("pix_fmt") != "yuv422p10le":
        raise ValueError("La salida no es HEVC 4:2:2 de 10 bits.")

    for field in COLOR_FIELDS:
        src_val = src_v.get(field) if src_v else None
        dst_val = dst_v.get(field)
        if src_val and src_val != "unknown" and src_val != dst_val:
            raise ValueError(f"La etiqueta de color {field} ha cambiado ({src_val} -> {dst_val}).")

    if get_audio_format(orig_info) != get_audio_format(result_info):
        raise ValueError("El formato de audio ha cambiado.")

    src_tc = (src_v.get("tags") or {}).get("timecode") if src_v else None
    dst_tc = (dst_v.get("tags") or {}).get("timecode")
    if src_tc and src_tc != dst_tc:
        raise ValueError(f"El codigo de tiempo ha cambiado ({src_tc} -> {dst_tc}).")

    orig_dur = float((orig_info.get("format") or {}).get("duration", 0))
    dst_dur = float((result_info.get("format") or {}).get("duration", 0))
    if abs(orig_dur - dst_dur) > max_duration_diff:
        raise ValueError(f"La duracion de la salida no coincide ({orig_dur:.3f}s -> {dst_dur:.3f}s).")


def copy_timestamps(src_path: str, dst_path: str) -> None:
    st = os.stat(src_path)
    os.utime(dst_path, ns=(st.st_atime_ns, st.st_mtime_ns))
