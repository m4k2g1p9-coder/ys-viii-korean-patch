"""Build a game-data-free Korean patch package: B4K1 deltas + manifest in data.zip.

usage: kpkg.py --orig ORIG_ROOT --patched PATCHED_ROOT --out OUT_DIR --name NAME --title TITLE
               --detect REL_PATH [--files LIST.txt] [--base-map OLD=NEW ...]
Every patched file is stored as a delta against its original (or, for new files, against
an optional base file found by --base-map prefix replacement). Nothing from the original
game is copied into the package.
"""
import argparse, hashlib, io, json, struct, zipfile, sys, time
from pathlib import Path
from concurrent.futures import ProcessPoolExecutor

B = 64

def sha(b): return hashlib.sha256(b).hexdigest()

def delta(src, tgt, B=B):
    idx = {}
    for off in range(0, len(src) - B + 1, B):
        idx.setdefault(src[off:off+B], off)
    out = bytearray(b"B4K1" + struct.pack("<I", len(tgt)))
    def lit(a, b):
        if b > a: out.extend(b"L" + struct.pack("<I", b - a) + tgt[a:b])
    pend = cur = 0
    n = len(tgt); get = idx.get
    while cur + B <= n:
        off = get(tgt[cur:cur+B])
        if off is None:
            cur += 1; continue
        # extend backwards into pending literal
        s, t = off, cur
        while s > 0 and t > pend and src[s-1] == tgt[t-1]: s -= 1; t -= 1
        length = cur - t + B; limit = min(len(src) - s, n - t)
        step = 4096
        while length + step <= limit and src[s+length:s+length+step] == tgt[t+length:t+length+step]: length += step
        while length < limit and src[s+length] == tgt[t+length]: length += 1
        lit(pend, t)
        out.extend(b"C" + struct.pack("<II", s, length))
        pend = cur = t + length
    lit(pend, n)
    return bytes(out)

def apply(src, d):
    assert d[:4] == b"B4K1"
    size, = struct.unpack_from("<I", d, 4); p = 8; r = bytearray()
    while p < len(d):
        c = d[p:p+1]; p += 1
        if c == b"C":
            s, l = struct.unpack_from("<II", d, p); p += 8; r += src[s:s+l]
        elif c == b"L":
            l, = struct.unpack_from("<I", d, p); p += 4; r += d[p:p+l]; p += l
        else: raise ValueError("bad op")
    assert len(r) == size
    return bytes(r)


def lz4_block(data, size):
    try:
        import lz4.block
        return lz4.block.decompress(data, uncompressed_size=size)
    except ImportError: pass
    out = bytearray(); p = 0; n = len(data)
    while p < n:
        tok = data[p]; p += 1
        l = tok >> 4
        if l == 15:
            while True:
                b = data[p]; p += 1; l += b
                if b != 255: break
        out += data[p:p+l]; p += l
        if p >= n: break
        dist = data[p] | (data[p+1] << 8); p += 2
        m = tok & 15
        if m == 15:
            while True:
                b = data[p]; p += 1; m += b
                if b != 255: break
        m += 4
        start = len(out) - dist
        if dist <= 0 or start < 0: raise ValueError("bad lz4")
        if dist >= m: out += out[start:start+m]
        else:
            for k in range(m): out.append(out[start+k])
    if len(out) != size: raise ValueError("lz4 size")
    return bytes(out)

def unity_decompress(data, size, codec):
    if codec == 0: return bytes(data)
    if codec in (2, 3): return lz4_block(data, size)
    raise ValueError("unsupported UnityFS codec %d" % codec)

def unityfs_raw(data):
    """Concatenated decompressed data blocks of a compressed UnityFS bundle (None if not applicable)."""
    if not data.startswith(b"UnityFS\0"): return None
    p = 8
    ver, = struct.unpack_from(">I", data, p); p += 4
    p = data.index(b"\0", p) + 1; p = data.index(b"\0", p) + 1
    size, csz, usz, flags = struct.unpack_from(">QIII", data, p); p += 20
    if ver >= 7: p += (-p) % 16
    if flags & 0x80: info = data[-csz:]
    else: info = data[p:p+csz]; p += csz
    if flags & 0x200: p += (-p) % 16
    table = unity_decompress(info, usz, flags & 63)
    count, = struct.unpack_from(">I", table, 16); t = 20
    blocks = [struct.unpack_from(">IIH", table, t + 10*i) for i in range(count)]
    if all((f & 63) == 0 for _, _, f in blocks): return None
    out = bytearray()
    for u, c, f in blocks:
        out += unity_decompress(data[p:p+c], u, f & 63); p += c
    return bytes(out)

C77 = 0x80000001

def itps(b):
    """Positions and lengths of the C77 streams of every ITP texture in a file (0 length: other encoding)."""
    r = []; i = b.find(b"ITP\xffIHDR")
    while i >= 0:
        j = b.index(b"IDAT", i) + 16; m, n, packed, cap, size = struct.unpack_from("<5I", b, j)
        r.append((j, 20 + packed if m == C77 else 0)); i = b.find(b"ITP\xffIHDR", i + 8)
    return r

def c77_raw(b, i):
    m, n, packed, cap, size = struct.unpack_from("<5I", b, i); assert m == C77
    q = i + 20; out = bytearray()
    for _ in range(n):
        count, usize, kind = struct.unpack_from("<III", b, q); q += 12; start = len(out); stop = q + count - 4
        if kind == 0: out += b[q:stop]; q = stop
        elif kind == 8:
            while q < stop:
                l = b[q]; x = b[q+1]; q += 2
                if l:
                    s = len(out) - x - 1; assert s >= start
                    while l: c = out[s:s+l]; out += c; l -= len(c); s += len(c)
                    out.append(b[q]); q += 1
                else: out += b[q:q+x]; q += x
        else: raise ValueError(kind)
        assert q == stop and len(out) == start + usize
    assert len(out) == size
    return bytes(out)

def c77_delta(job):
    """Textures are compared decompressed; the installer re-compresses them with the same C77 encoder."""
    o, n = Path(job[0]).read_bytes(), Path(job[1]).read_bytes(); a, b = itps(o), itps(n)
    same = {o[i:i+k] for i, k in a if k}; new = [(i, k) for i, k in b if k and n[i:i+k] not in same]
    keep = {n[i:i+k] for i, k in b if k}; old = [i for i, k in a if k and (len(a) != len(b) or o[i:i+k] not in keep)]
    src = o + b"".join(c77_raw(o, i) for i in old); out = bytearray(); pos = 0; pack = []
    for i, k in new:
        r = c77_raw(n, i); out += n[pos:i]; pack.append((len(out), len(r))); out += r; pos = i + k
    out = bytes(out + n[pos:]); d = delta(src, out); assert apply(src, d) == out
    table = struct.pack("<I", len(old)) + struct.pack(f"<{len(old)}I", *old) + struct.pack("<I", len(pack)) + b"".join(struct.pack("<2I", *x) for x in pack)
    lit = 0; p = 8
    while p < len(d):
        if d[p:p+1] == b"C": p += 9
        else: l, = struct.unpack_from("<I", d, p + 1); lit += l; p += 5 + l
    return d, table, sha(o), sha(n), len(n), lit

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--orig", type=Path, required=True)
    ap.add_argument("--patched", type=Path, required=True)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--name", required=True)
    ap.add_argument("--title", required=True)
    ap.add_argument("--detect", required=True, help="relative path that must exist in the game folder")
    ap.add_argument("--steam-dir", default="", help="folder name under steamapps/common")
    ap.add_argument("--process", default="", help="game process name to refuse while running")
    ap.add_argument("--files", type=Path)
    ap.add_argument("--base-map", action="append", default=[])
    ap.add_argument("--current", type=Path, help="current game folder; files equal to patched are fine")
    ap.add_argument("--blocks", type=Path, help="JSON {rel: [[offset, csize, usize, codec], ...]}: compressed blocks of the original to append, decompressed, to the delta base")
    ap.add_argument("--c77", action="store_true", help="compare .itp/.it3 textures decompressed (Falcom C77)")
    ap.add_argument("--ini", type=Path, help="JSON {file, section, key, value, restore, create: [lines], hint}: language setting written by the installer")
    ap.add_argument("--prev", type=Path, action="append", default=[], help="released ZIP of an earlier version: its patched hashes let the installer update in place")
    ap.add_argument("--jobs", type=int, default=10)
    a = ap.parse_args()
    extra = json.loads(a.blocks.read_text("utf-8")) if a.blocks else {}
    if a.files:
        rels = [l.strip().replace("\\", "/") for l in a.files.read_text("utf-8-sig").splitlines() if l.strip()]
    else:
        rels = sorted(p.relative_to(a.patched).as_posix() for p in a.patched.rglob("*") if p.is_file())
    a.out.mkdir(parents=True, exist_ok=True)
    rows = []; total = 0
    tex = [r for r in rels if a.c77 and r.endswith((".itp", ".it3")) and (a.orig / r).is_file()]
    ex77 = ProcessPoolExecutor(a.jobs) if tex else None
    order = sorted(tex, key=lambda r: -(a.patched / r).stat().st_size)
    done77 = dict(zip(order, [ex77.submit(c77_delta, (str(a.orig / r), str(a.patched / r))) for r in order]))
    with zipfile.ZipFile(a.out / "data.zip", "w", zipfile.ZIP_DEFLATED, compresslevel=6) as z:
        for i, rel in enumerate(rels):
            t0 = time.time()
            if rel in done77:
                d, table, base_sha, new_sha, n, lit = done77.pop(rel).result()
                if base_sha == new_sha: print(f"[{i+1}/{len(rels)}] same {rel} (skipped)", flush=True); continue
                entry = f"d/{i:05d}.bin"; blocks = f"b/{i:05d}.bin"
                z.writestr(entry, d); z.writestr(blocks, table); total += len(d)
                rows.append({"blocks": blocks, "file": rel, "kind": "replace", "base": rel, "base_sha256": base_sha, "transform": "c77", "base_raw_sha256": None, "patched_sha256": new_sha, "patched_size": n, "delta": entry})
                print(f"[{i+1}/{len(rels)}] c77 {rel} {n} -> delta {len(d)} literal {lit}", flush=True); continue
            new = (a.patched / rel).read_bytes()
            o = a.orig / rel
            if o.is_file() and o.read_bytes() == new: print(f"[{i+1}/{len(rels)}] same {rel} (skipped)", flush=True); continue
            base_rel = None; base_sha = None
            transform = None; raw_sha = None; blocks = None
            if o.is_file():
                src = o.read_bytes(); base_rel = rel; kind = "replace"
                base_sha = sha(src)
                raw = unityfs_raw(src) if rel.endswith(".bundle") else None
                if raw is not None:
                    src = raw; transform = "unityfs_raw"; raw_sha = sha(raw)
                elif rel in extra:
                    t = extra[rel]; transform = "append_blocks"; blocks = f"b/{i:05d}.bin"
                    z.writestr(blocks, struct.pack("<I", len(t)) + b"".join(struct.pack("<4I", *x) for x in t))
                    with ProcessPoolExecutor(8) as ex:
                        src = b"".join([src] + list(ex.map(unity_decompress, [src[x[0]:x[0]+x[1]] for x in t], [x[2] for x in t], [x[3] for x in t], chunksize=8)))
            else:
                kind = "add"; src = b""
                for m in a.base_map:
                    old, newp = m.split("=", 1)
                    if rel.startswith(old):
                        cand = newp + rel[len(old):]
                        base_path = (a.current or a.orig) / cand
                        if base_path.is_file():
                            src = base_path.read_bytes(); base_rel = cand; base_sha = sha(src)
                        break
                if not src and "/ja/" in rel and a.c77:
                    cand = rel.replace("/ja/", "/", 1); base_path = a.orig / cand
                    if not base_path.is_file() and a.current: base_path = a.current / cand
                    if base_path.is_file(): src = base_path.read_bytes(); base_rel = cand; base_sha = sha(src)
            extra_src = []
            if a.c77 and kind == "replace" and rel.startswith("script/ja/"):   # the Japanese lines are also in the game's English script
                x = "script/en/" + rel[10:]; xp = a.orig / x
                if not xp.is_file() and a.current: xp = a.current / x
                if xp.is_file(): e = xp.read_bytes(); src += e; transform = "join"; extra_src = [{"file": x, "sha256": sha(e)}]
            d = delta(src, new, (8 if len(new) < 4 << 20 else 16) if a.c77 else B)
            assert apply(src, d) == new
            entry = f"d/{i:05d}.bin"
            z.writestr(entry, d)
            rows.append({**({"blocks": blocks} if blocks else {}), **({"extra": extra_src} if extra_src else {}), "file": rel, "kind": kind, "base": base_rel, "base_sha256": base_sha if base_rel else None, "transform": transform, "base_raw_sha256": raw_sha,
                         "patched_sha256": sha(new), "patched_size": len(new), "delta": entry})
            total += len(d)
            print(f"[{i+1}/{len(rels)}] {kind} {rel} {len(new)} -> delta {len(d)} ({time.time()-t0:.1f}s)", flush=True)
        for q in a.prev:
            with zipfile.ZipFile(q) as oz, zipfile.ZipFile(io.BytesIO(oz.read("data.zip"))) as dz:
                old = {f["file"]: f for f in json.loads(dz.read("manifest.json"))["files"]}
            gone = [f for f in old if f not in {r["file"] for r in rows}]
            assert not gone, f"files only in {q.name} would be left behind: {gone[:5]}"
            for r in rows:
                o = old.get(r["file"])
                known = [h for h in [o["patched_sha256"], *o.get("prev", [])] if h != r["patched_sha256"]] if o else []   # 그 판이 알던 더 이전 판도 이어받는다
                if not known: continue
                assert r["kind"] == o["kind"] == "replace" and o["base_sha256"] == r["base_sha256"], r["file"]
                for h in known:
                    if h not in r.setdefault("prev", []): r["prev"].append(h)
            new = [r["file"] for r in rows if r["file"] not in old]
            if new: print(f"주의: {q.name}에 없던 파일 {len(new)}개가 늘었습니다. 그 판의 [원상복구]로는 이 파일들이 돌아가지 않습니다.", new[:5])
            print("updates from", q.name, [r["file"] for r in rows if r.get("prev")][:10])
        manifest = {"name": a.name, "title": a.title, "detect": a.detect, "steam_dir": a.steam_dir,
                    "process": a.process, "format": "B4K1", "files": rows}
        if a.ini: manifest["ini"] = json.loads(a.ini.read_text("utf-8"))
        z.writestr("manifest.json", json.dumps(manifest, ensure_ascii=False, indent=1))
    print("files", len(rows), "delta bytes", total, "data.zip", (a.out / "data.zip").stat().st_size)

if __name__ == "__main__":
    main()
