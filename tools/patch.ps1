param(
    [ValidateSet('Install','Restore','Check')][string]$Mode = 'Install',
    [string]$GameDir = ''
)
# 한글패치 설치기 (게임 데이터 미포함 차분 패치)
# data.zip 안의 manifest.json과 차분(B4K1)으로 내 PC의 원본 파일에서 한글 파일을 만든다.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
Add-Type -TypeDefinition @'
using System;
using System.IO;
public static class KoDelta {
    static void ReadFull(Stream s, byte[] b, int n) {
        int o = 0; while (o < n) { int r = s.Read(b, o, n - o); if (r <= 0) throw new IOException("delta truncated"); o += r; }
    }
    public static void Apply(string basePath, Stream d, string outPath) {
        byte[] h = new byte[8]; ReadFull(d, h, 8);
        if (h[0] != 'B' || h[1] != '4' || h[2] != 'K' || h[3] != '1') throw new IOException("bad delta header");
        long expected = BitConverter.ToUInt32(h, 4);
        FileStream src = string.IsNullOrEmpty(basePath) ? null : new FileStream(basePath, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20);
        try {
            using (FileStream o = new FileStream(outPath, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1 << 20)) {
                byte[] buf = new byte[1 << 20]; byte[] op = new byte[1]; byte[] num = new byte[8];
                while (true) {
                    int r = d.Read(op, 0, 1);
                    if (r <= 0) break;
                    long len;
                    if (op[0] == 'C') {
                        ReadFull(d, num, 8);
                        long off = BitConverter.ToUInt32(num, 0); len = BitConverter.ToUInt32(num, 4);
                        if (src == null || off + len > src.Length) throw new IOException("copy outside base");
                        src.Position = off;
                        while (len > 0) { int n = (int)Math.Min(buf.Length, len); ReadFull(src, buf, n); o.Write(buf, 0, n); len -= n; }
                    } else if (op[0] == 'L') {
                        ReadFull(d, num, 4); len = BitConverter.ToUInt32(num, 0);
                        while (len > 0) { int n = (int)Math.Min(buf.Length, len); ReadFull(d, buf, n); o.Write(buf, 0, n); len -= n; }
                    } else throw new IOException("bad delta op");
                }
                if (o.Length != expected) throw new IOException("size mismatch");
            }
        } finally { if (src != null) src.Dispose(); }
    }
}
public static class KoUnity {
    static uint BE32(byte[] b, int o) { return (uint)(b[o] << 24 | b[o+1] << 16 | b[o+2] << 8 | b[o+3]); }
    static void ReadFull(Stream s, byte[] b, int n) {
        int o = 0; while (o < n) { int r = s.Read(b, o, n - o); if (r <= 0) throw new IOException("bundle truncated"); o += r; }
    }
    static byte[] Lz4(byte[] src, int size) {
        byte[] dst = new byte[size]; int s = 0, d = 0;
        while (s < src.Length) {
            int tok = src[s++]; int l = tok >> 4;
            if (l == 15) { int b; do { b = src[s++]; l += b; } while (b == 255); }
            Buffer.BlockCopy(src, s, dst, d, l); s += l; d += l;
            if (s >= src.Length) break;
            int dist = src[s] | (src[s+1] << 8); s += 2;
            int m = tok & 15;
            if (m == 15) { int b; do { b = src[s++]; m += b; } while (b == 255); }
            m += 4;
            int from = d - dist; if (dist <= 0 || from < 0) throw new IOException("bad lz4");
            for (int k = 0; k < m; k++) dst[d++] = dst[from + k];
        }
        if (d != size) throw new IOException("lz4 size mismatch");
        return dst;
    }
    static byte[] Unpack(byte[] data, int size, int codec) {
        if (codec == 0) return data;
        if (codec == 2 || codec == 3) return Lz4(data, size);
        throw new IOException("unsupported bundle compression " + codec);
    }
    // 원본 뒤에 압축을 푼 블록을 이어 붙인 임시 기준 파일을 만든다. 표는 (위치, 압축 크기, 원래 크기, 방식) uint32 네 개씩.
    public static void AppendBlocks(string path, Stream table, string outPath) {
        File.Copy(path, outPath, false); File.SetAttributes(outPath, FileAttributes.Normal);
        using (FileStream f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
        using (FileStream o = new FileStream(outPath, FileMode.Append, FileAccess.Write, FileShare.None, 1 << 20))
        using (BinaryReader t = new BinaryReader(table)) {
            int n = (int)t.ReadUInt32();
            for (int i = 0; i < n; i++) {
                long off = t.ReadUInt32(); int c = (int)t.ReadUInt32(); int u = (int)t.ReadUInt32(); int codec = (int)t.ReadUInt32();
                byte[] blk = new byte[c]; f.Position = off; ReadFull(f, blk, c);
                o.Write(Unpack(blk, u, codec), 0, u);
            }
        }
    }
    public static void ToRaw(string path, string outPath) {
        using (FileStream f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
        using (FileStream o = new FileStream(outPath, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1 << 20)) {
            byte[] head = new byte[512]; ReadFull(f, head, (int)Math.Min(512, f.Length));
            int p = 8; uint ver = BE32(head, p); p += 4;
            while (head[p] != 0) p++; p++; while (head[p] != 0) p++; p++;
            p += 8; int csz = (int)BE32(head, p); int usz = (int)BE32(head, p + 4); uint flags = BE32(head, p + 8); p += 12;
            if (ver >= 7) p += (16 - p % 16) % 16;
            byte[] info = new byte[csz];
            if ((flags & 0x80) != 0) { f.Position = f.Length - csz; ReadFull(f, info, csz); }
            else { f.Position = p; ReadFull(f, info, csz); p += csz; }
            if ((flags & 0x200) != 0) p += (16 - p % 16) % 16;
            byte[] table = Unpack(info, usz, (int)(flags & 63));
            int count = (int)BE32(table, 16); int t = 20;
            f.Position = p;
            for (int i = 0; i < count; i++, t += 10) {
                int u = (int)BE32(table, t); int c = (int)BE32(table, t + 4); int bf = table[t + 8] << 8 | table[t + 9];
                byte[] blk = new byte[c]; ReadFull(f, blk, c);
                byte[] raw = Unpack(blk, u, bf & 63);
                o.Write(raw, 0, u);
            }
        }
    }
}
// C77 압축 그림(ITP, IT3)용. 원본 뒤에 압축을 푼 그림을 이어 붙여 차분을 적용한 뒤, 그림 자리를 다시 압축한다.
public static class KoC77 {
    const int BS = 262144;
    static byte[] Unpack(byte[] b, int i) {
        if (BitConverter.ToUInt32(b, i) != 0x80000001u) throw new IOException("bad c77");
        int n = BitConverter.ToInt32(b, i + 4), sz = BitConverter.ToInt32(b, i + 16), q = i + 20, w = 0; byte[] o = new byte[sz];
        for (int k = 0; k < n; k++) {
            int stop = q + 12 + BitConverter.ToInt32(b, q) - 4, size = BitConverter.ToInt32(b, q + 4), kind = BitConverter.ToInt32(b, q + 8), start = w; q += 12;
            if (kind == 0) { Buffer.BlockCopy(b, q, o, w, stop - q); w += stop - q; q = stop; }
            else if (kind == 8) while (q < stop) {
                int len = b[q], x = b[q + 1]; q += 2;
                if (len > 0) { int f = w - x - 1; if (f < start) throw new IOException("bad c77 distance"); for (int t = 0; t < len; t++) o[w++] = o[f++]; o[w++] = b[q++]; }
                else { Buffer.BlockCopy(b, q, o, w, x); q += x; w += x; }
            } else throw new IOException("bad c77 block");
            if (q != stop || w != start + size) throw new IOException("bad c77 size");
        }
        if (w != sz) throw new IOException("bad c77 total");
        return o;
    }
    static bool Key(byte[] a, int s, int p, int i) { return a[s+p] == a[s+i] && a[s+p+1] == a[s+i+1] && a[s+p+2] == a[s+i+2] && a[s+p+3] == a[s+i+3]; }
    static int Slot(int j, int q) { int r = q, i = q & 7; while (i == (j & 7)) { r >>= 5; i = (i * 5 + 1 + r) & 7; } return i; }
    static byte[] PackBlock(byte[] a, int s, int n) {
        byte[] o = new byte[12 + n + 2 * (n / 255 + 4)]; int w = 12, i = 0, lit = 0, kind = 8;
        int[] head = new int[65536], prev = new int[n]; for (int t = 0; t < head.Length; t++) head[t] = -1;
        while (i < n) {
            int L = 0, D = 0;
            if (i + 4 <= n) {
                uint h = (BitConverter.ToUInt32(a, s + i) * 2654435761u) >> 16; int j = head[h];
                while (j >= 0 && i - j <= 256 && !Key(a, s, j, i)) j = prev[j];
                if (j >= 0 && i - j > 256) j = -1;
                prev[i] = head[h]; head[h] = i;
                int q = i - 16; if (q < 0 || !Key(a, s, q, i)) q = -1;
                int c1 = j, c2 = q;
                if (j >= 0 && q >= 0) { if (j == q) c2 = -1; else if (Slot(j, q) < (j & 7)) { c1 = q; c2 = j; } }
                int m = Math.Min(255, n - 1 - i);
                for (int r = 0; r < 2; r++) {
                    int p = r == 0 ? c1 : c2; if (p < 0) continue;
                    int k = 4; while (k < m && a[s + p + k] == a[s + i + k]) k++;
                    if (k > L) { L = Math.Min(k, m); D = i - p; }
                }
            }
            if (L >= 4) { w = Lit(a, s, lit, i, o, w); o[w++] = (byte)L; o[w++] = (byte)(D - 1); o[w++] = a[s + i + L]; i += L + 1; lit = i; }
            else i++;
        }
        w = Lit(a, s, lit, n, o, w);
        if (w - 12 >= n) { Buffer.BlockCopy(a, s, o, 12, n); w = 12 + n; kind = 0; }
        Buffer.BlockCopy(BitConverter.GetBytes(w - 12 + 4), 0, o, 0, 4); Buffer.BlockCopy(BitConverter.GetBytes(n), 0, o, 4, 4); Buffer.BlockCopy(BitConverter.GetBytes(kind), 0, o, 8, 4);
        Array.Resize(ref o, w); return o;
    }
    static int Lit(byte[] a, int s, int lit, int e, byte[] o, int w) {
        while (lit < e) { int k = Math.Min(255, e - lit); o[w++] = 0; o[w++] = (byte)k; Buffer.BlockCopy(a, s + lit, o, w, k); w += k; lit += k; }
        return w;
    }
    static void Pack(byte[] a, int off, int len, Stream o) {
        int n = (len + BS - 1) / BS; byte[][] r = new byte[n][];
        System.Threading.Tasks.Parallel.For(0, n, delegate(int k) { r[k] = PackBlock(a, off + k * BS, Math.Min(BS, len - k * BS)); });
        int sum = 0, mx = 0; foreach (byte[] x in r) { sum += x.Length; mx = Math.Max(mx, x.Length - 8); }
        foreach (uint v in new uint[] { 0x80000001u, (uint)n, (uint)sum, (uint)(mx + 8), (uint)len }) o.Write(BitConverter.GetBytes(v), 0, 4);
        foreach (byte[] x in r) o.Write(x, 0, x.Length);
    }
    static byte[] All(Stream s) { using (MemoryStream m = new MemoryStream()) { s.CopyTo(m); return m.ToArray(); } }
    // 표: 원본에서 풀 자리 수와 위치들, 다시 압축할 자리 수와 (위치, 길이)들. 모두 uint32.
    public static void Build(string basePath, Stream table, Stream delta, string outPath) {
        byte[] t = All(table), d = All(delta), src; int p = 4, nOld = BitConverter.ToInt32(t, 0);
        using (MemoryStream m = new MemoryStream()) {
            byte[] f = File.ReadAllBytes(basePath); m.Write(f, 0, f.Length);
            for (int i = 0; i < nOld; i++, p += 4) { byte[] u = Unpack(f, BitConverter.ToInt32(t, p)); m.Write(u, 0, u.Length); }
            src = m.ToArray();
        }
        if (d[0] != 'B' || d[1] != '4' || d[2] != 'K' || d[3] != '1') throw new IOException("bad delta header");
        byte[] r = new byte[BitConverter.ToUInt32(d, 4)]; int q = 8, w = 0;
        while (q < d.Length) {
            byte op = d[q++]; int len;
            if (op == 'C') { int off = (int)BitConverter.ToUInt32(d, q); len = (int)BitConverter.ToUInt32(d, q + 4); q += 8; Buffer.BlockCopy(src, off, r, w, len); }
            else if (op == 'L') { len = (int)BitConverter.ToUInt32(d, q); q += 4; Buffer.BlockCopy(d, q, r, w, len); q += len; }
            else throw new IOException("bad delta op");
            w += len;
        }
        if (w != r.Length) throw new IOException("size mismatch");
        int nNew = BitConverter.ToInt32(t, p), pos = 0; p += 4;
        using (FileStream o = new FileStream(outPath, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1 << 20)) {
            for (int i = 0; i < nNew; i++, p += 8) {
                int off = BitConverter.ToInt32(t, p), len = BitConverter.ToInt32(t, p + 4);
                o.Write(r, pos, off - pos); Pack(r, off, len, o); pos = off + len;
            }
            o.Write(r, pos, r.Length - pos);
        }
    }
}
'@

function Get-Sha([string]$p) { (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToLowerInvariant() }

function Get-SteamLibraries {
    $roots = New-Object System.Collections.Generic.List[string]
    foreach ($key in 'HKCU:\Software\Valve\Steam', 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam', 'HKLM:\SOFTWARE\Valve\Steam') {
        try {
            $v = Get-ItemProperty -Path $key -ErrorAction Stop
            foreach ($n in 'SteamPath', 'InstallPath') { if ($v.PSObject.Properties[$n]) { $roots.Add(($v.$n -replace '/', '\')) } }
        } catch {}
    }
    $libs = New-Object System.Collections.Generic.List[string]
    foreach ($r in $roots) {
        if (-not $libs.Contains($r)) { $libs.Add($r) }
        $vdf = Join-Path $r 'steamapps\libraryfolders.vdf'
        if (Test-Path -LiteralPath $vdf) {
            foreach ($m in [regex]::Matches((Get-Content -LiteralPath $vdf -Raw), '"path"\s+"([^"]+)"')) {
                $p = $m.Groups[1].Value -replace '\\\\', '\'
                if (-not $libs.Contains($p)) { $libs.Add($p) }
            }
        }
    }
    $libs
}

# 게임 설정 파일의 언어 값을 한국어가 들어간 자리로 맞춘다. 바꾸기 전 값은 백업 폴더에 적어 둔다.
function Get-IniLine($ini, [string]$path) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    $m = [regex]::Match([IO.File]::ReadAllText($path, [Text.Encoding]::GetEncoding(28591)), '(?im)^[ \t]*' + [regex]::Escape($ini.key) + '[ \t]*=[ \t]*([^\r\n]*?)[ \t]*\r?$')
    if ($m.Success) { return $m.Groups[1].Value }
    return ''
}
function Set-IniValue($ini, [string]$path, [string]$value) {
    $enc = [Text.Encoding]::GetEncoding(28591)
    $t = [IO.File]::ReadAllText($path, $enc)
    $re = New-Object Text.RegularExpressions.Regex ('(?im)^[ \t]*' + [regex]::Escape($ini.key) + '[ \t]*=[^\r\n]*')
    if ($re.IsMatch($t)) { $t = $re.Replace($t, ($ini.key + '=' + $value), 1) }
    else {
        $sec = New-Object Text.RegularExpressions.Regex ('(?im)^[ \t]*\[' + [regex]::Escape($ini.section) + '\][^\r\n]*(\r?\n|$)')
        $line = $ini.key + '=' + $value + "`r`n"
        if ($sec.IsMatch($t)) { $m = $sec.Match($t); $nl = if ($m.Groups[1].Value) { '' } else { "`r`n" }; $t = $t.Insert($m.Index + $m.Length, $nl + $line) }
        else { $t = '[' + $ini.section + "]`r`n" + $line + $t }
    }
    [IO.File]::WriteAllText($path, $t, $enc)
}
function Enable-Ini($manifest, [string]$root, [string]$backup) {
    if (-not $manifest.PSObject.Properties['ini']) { return }
    $ini = $manifest.ini; $path = Join-Path $root $ini.file; $mark = Join-Path $backup '_ini_before.txt'
    try {
        $cur = Get-IniLine $ini $path
        if ($cur -eq $ini.value) { return }
        if ((Test-Path -LiteralPath $backup) -and -not (Test-Path -LiteralPath $mark)) { [IO.File]::WriteAllText($mark, $(if ($cur) { $cur } elseif ($cur -eq $null) { '(none)' } else { [string]$ini.restore })) }
        if ($cur -eq $null) { [IO.File]::WriteAllText($path, (($ini.create -join "`r`n") + "`r`n"), [Text.Encoding]::GetEncoding(28591)) }
        else { Set-IniValue $ini $path $ini.value }
        Write-Host "$($ini.file)의 $($ini.key) 값을 $($ini.value)(으)로 맞췄습니다."
    } catch { Write-Host "언어 설정을 바꾸지 못했습니다($($_.Exception.Message)). $($ini.hint)" }
}
function Disable-Ini($manifest, [string]$root, [string]$backup) {
    if (-not $manifest.PSObject.Properties['ini']) { return $true }
    $ini = $manifest.ini; $path = Join-Path $root $ini.file; $mark = Join-Path $backup '_ini_before.txt'
    try {
        if (-not (Test-Path -LiteralPath $mark) -or (Get-IniLine $ini $path) -ne $ini.value) { return $true }
        $old = [IO.File]::ReadAllText($mark).Trim()
        if ($old -eq '(none)') {
            # 패치가 만든 설정 파일이 그대로면 지우고, 게임이 고쳐 쓴 뒤면 언어만 되돌린다.
            if ([IO.File]::ReadAllText($path, [Text.Encoding]::GetEncoding(28591)) -eq (($ini.create -join "`r`n") + "`r`n")) { Remove-Item -LiteralPath $path -Force; return $true }
            $old = [string]$ini.restore
        }
        if ($old -and $old -ne $ini.value) { Set-IniValue $ini $path $old; Write-Host "$($ini.file)의 $($ini.key) 값을 $old(으)로 되돌렸습니다." }
        return $true
    } catch {
        Write-Host "언어 설정을 되돌리지 못했습니다: $($_.Exception.Message)"
        Write-Host "  $($ini.file) 파일이 읽기 전용이거나 다른 프로그램이 쓰고 있는지 확인한 뒤 [원상복구]를 한 번 더 누르세요. 게임 설정에서 표시 언어를 직접 바꿔도 됩니다."
        return $false
    }
}

function Find-Game($manifest, [string]$given) {
    $detect = $manifest.detect -replace '/', '\'
    if ($given) {
        $g = $given.Trim('"')
        if (Test-Path -LiteralPath (Join-Path $g $detect)) { return (Get-Item -LiteralPath $g).FullName }
        throw "지정한 폴더에서 $detect 을(를) 찾지 못했습니다: $g"
    }
    if ($manifest.steam_dir) {
        foreach ($lib in Get-SteamLibraries) {
            $cand = Join-Path $lib ('steamapps\common\' + $manifest.steam_dir)
            try { if (Test-Path -LiteralPath (Join-Path $cand $detect)) { return (Get-Item -LiteralPath $cand).FullName } } catch {}
        }
    }
    Write-Host "게임 폴더를 자동으로 찾지 못했습니다."
    Write-Host "Steam 라이브러리에서 게임 우클릭 > 관리 > 로컬 파일 보기로 열리는 폴더의 경로를 붙여 넣으세요."
    $g = (Read-Host '게임 폴더 경로').Trim().Trim('"')
    if ($g -and (Test-Path -LiteralPath (Join-Path $g $detect))) { return (Get-Item -LiteralPath $g).FullName }
    throw "게임 폴더가 아닙니다. $detect 이(가) 있는 폴더를 지정하세요."
}

$zipPath = Join-Path $PSScriptRoot 'data.zip'
if (-not (Test-Path -LiteralPath $zipPath)) { throw "data.zip이 없습니다. ZIP 압축을 전부 푼 뒤 다시 실행하세요." }
$zip = [IO.Compression.ZipFile]::OpenRead($zipPath)
try {
    $reader = New-Object IO.StreamReader($zip.GetEntry('manifest.json').Open(), [Text.Encoding]::UTF8)
    $manifest = $reader.ReadToEnd() | ConvertFrom-Json
    $reader.Dispose()
    Write-Host "== $($manifest.title) =="
    if ($manifest.process -and (Get-Process -Name $manifest.process -ErrorAction SilentlyContinue)) { throw "게임이 실행 중입니다. 게임을 종료한 뒤 다시 실행하세요." }
    $root = Find-Game $manifest $GameDir
    $backup = Join-Path $root '_ko_patch_backup'
    Write-Host "게임 폴더: $root"

    # 상태 조사
    $plan = @()
    foreach ($f in $manifest.files) {
        if ($f.kind -eq 'replace' -and $f.base_sha256 -eq $f.patched_sha256) { continue }   # 원본과 같은 파일은 바꿀 것도 되돌릴 것도 없다
        $rel = $f.file -replace '/', '\'
        $target = Join-Path $root $rel
        $bak = Join-Path $backup $rel
        $cur = $null
        if (Test-Path -LiteralPath $target -PathType Leaf) { $cur = Get-Sha $target }
        $state = 'other'
        if ($cur -eq $f.patched_sha256) { $state = 'patched' }
        elseif ($f.kind -eq 'replace' -and $cur -eq $f.base_sha256) { $state = 'original' }
        elseif ($f.kind -eq 'add' -and $cur -eq $null) { $state = 'original' }
        elseif ($f.kind -eq 'replace' -and $f.PSObject.Properties['prev'] -and $cur -and @($f.prev) -contains $cur -and (Test-Path -LiteralPath $bak -PathType Leaf) -and (Get-Sha $bak) -eq $f.base_sha256) { $state = 'old' }   # 이전 판의 한글 파일. 백업한 원본으로 새 판을 만든다
        $plan += [pscustomobject]@{ f = $f; rel = $rel; target = $target; bak = $bak; cur = $cur; state = $state }
    }
    $nOrig = @($plan | Where-Object state -eq 'original').Count
    $nPat = @($plan | Where-Object state -eq 'patched').Count
    $nOld = @($plan | Where-Object state -eq 'old').Count
    $other = @($plan | Where-Object state -eq 'other')

    if ($Mode -eq 'Check') {
        Write-Host "파일 $($plan.Count)개: 원본 $nOrig, 한글패치 적용 $nPat, $(if ($nOld) { "이전 판 $nOld, " })알 수 없음 $($other.Count)"
        if ($nOld -and -not $other.Count) { Write-Host "이전 판이 설치되어 있습니다. [설치]를 누르면 바뀐 파일만 새 판으로 바꿉니다." }
        foreach ($p in $other) { Write-Host "  알 수 없는 파일: $($p.rel)" }
        if (Test-Path -LiteralPath $backup) { Write-Host "원본 백업 폴더: $backup" } else { Write-Host "원본 백업 폴더 없음" }
        if ($manifest.PSObject.Properties['ini']) {
            $v = Get-IniLine $manifest.ini (Join-Path $root $manifest.ini.file)
            Write-Host "언어 설정($($manifest.ini.file)): $(if ($v) { $v } else { '없음' })$(if ($v -ne $manifest.ini.value) { ' - ' + $manifest.ini.hint })"
        }
        return
    }

    if ($Mode -eq 'Restore') {
        $bad = @()
        foreach ($p in $plan) {
            if ($p.f.kind -eq 'replace' -and $p.state -ne 'original') {
                if (-not (Test-Path -LiteralPath $p.bak) -or (Get-Sha $p.bak) -ne $p.f.base_sha256) { $bad += $p.rel }
            }
        }
        if ($bad.Count) {
            foreach ($b in $bad) { Write-Host "  원본 백업이 없거나 다릅니다: $b" }
            throw "원본으로 되돌릴 수 없는 파일이 있습니다. Steam에서 '게임 파일 무결성 검사'를 실행하세요."
        }
        $n = 0
        foreach ($p in $plan) {
            if ($p.f.kind -eq 'replace') {
                if ($p.state -ne 'original') { Copy-Item -LiteralPath $p.bak -Destination $p.target -Force; $n++ }
            } elseif ($p.cur -ne $null) {
                if ($p.state -eq 'patched') { Remove-Item -LiteralPath $p.target -Force; $n++ }
                else { Write-Host "  패치가 만든 파일이 아니어서 남겨 둡니다: $($p.rel)" }
            }
        }
        foreach ($p in $plan) { foreach ($x in '.kotmp', '.koraw', '.koold') { $t = $p.target + $x; if (Test-Path -LiteralPath $t -PathType Leaf) { Remove-Item -LiteralPath $t -Force } } }
        $iniOk = Disable-Ini $manifest $root $backup
        if (Test-Path -LiteralPath $backup) {
            foreach ($p in $plan) { if ($p.f.kind -eq 'replace' -and (Test-Path -LiteralPath $p.bak -PathType Leaf)) { Remove-Item -LiteralPath $p.bak -Force } }
            $left = @(Get-ChildItem -LiteralPath $backup -Recurse -Force -File | Where-Object { $_.Name -ne '_ini_before.txt' })
            if ($left.Count) {   # 이 판이 모르는 원본 백업(더 새로운 판이 만든 것)은 지우지 않는다
                foreach ($x in $left) { Write-Host "  이 판이 모르는 원본 백업: $($x.FullName.Substring($backup.Length + 1))" }
                throw "이 판이 아는 파일은 되돌렸지만, 다른 판이 백업한 원본 $($left.Count)개가 남아 있습니다. 마지막으로 설치한 판의 [원상복구]를 눌러 마저 되돌리세요."
            }
            if ($iniOk) { Remove-Item -LiteralPath $backup -Recurse -Force }
            else { Get-ChildItem -LiteralPath $backup -Force | Where-Object { $_.Name -ne '_ini_before.txt' } | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force } }   # 이전 언어 값 기록은 남긴다
        }
        # 패치가 만든 빈 폴더 정리
        foreach ($p in ($plan | Where-Object { $_.f.kind -eq 'add' })) {
            $d = Split-Path -Parent $p.target
            while ($d -and $d.Length -gt $root.Length -and (Test-Path -LiteralPath $d) -and -not (Get-ChildItem -LiteralPath $d -Force | Select-Object -First 1)) {
                Remove-Item -LiteralPath $d -Force; $d = Split-Path -Parent $d
            }
        }
        Write-Host "원상복구 완료 ($($n)개 파일)."
        return
    }

    # Install
    if ($other.Count) {
        foreach ($p in $other) { Write-Host "  이 패치가 모르는 파일: $($p.rel)" }
        $lost = @($other | Where-Object { $_.cur -and $_.f.PSObject.Properties['prev'] -and @($_.f.prev) -contains $_.cur })
        if ($lost.Count) { throw "이전 판이 설치되어 있지만 원본 백업(_ko_patch_backup)이 없거나 내용이 다릅니다. 아무것도 바꾸지 않았습니다. Steam에서 '게임 파일 무결성 검사'로 원본을 되살린 뒤 다시 설치하세요." }
        if (Test-Path -LiteralPath $backup) { throw "설치가 중간에 끊겼거나, 설치한 뒤 바뀐 파일이 있습니다. 아무것도 바꾸지 않았습니다. 먼저 [원상복구]를 누른 뒤 다시 설치하세요. 그사이 게임이 업데이트됐다면 [원상복구] 대신 Steam의 '게임 파일 무결성 검사'를 하세요." }
        throw "게임 버전이 다르거나 다른 모드가 적용된 파일이 있습니다. 아무것도 바꾸지 않았습니다. (게임 업데이트 뒤라면 패치도 새로 만들어야 합니다)"
    }
    $todo = @($plan | Where-Object { $_.state -eq 'original' -or $_.state -eq 'old' })
    if ($nOld) { Write-Host "이전 판에서 새 판으로 바꿉니다." }
    if (-not $todo.Count) { Enable-Ini $manifest $root $backup; Write-Host "이미 설치되어 있습니다."; return }
    foreach ($p in $todo) {
        if ($p.f.kind -eq 'add' -and $p.f.base) {
            $b = Join-Path $root ($p.f.base -replace '/', '\')
            if (-not (Test-Path -LiteralPath $b) -or (Get-Sha $b) -ne $p.f.base_sha256) { throw "원본 파일이 다릅니다: $($p.f.base). 아무것도 바꾸지 않았습니다." }
        }
    }
    # 1) 임시 파일 생성과 검증
    $made = @()
    try {
        $i = 0
        foreach ($p in $todo) {
            $i++
            Write-Progress -Activity '한글 파일 만드는 중' -Status $p.rel -PercentComplete ([int](100 * $i / $todo.Count))
            $tmp = $p.target + '.kotmp'
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
            $dir = Split-Path -Parent $tmp
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
            $base = $null
            if ($p.state -eq 'old') { $base = $p.bak }
            elseif ($p.f.kind -eq 'replace') { $base = $p.target }
            elseif ($p.f.base) { $base = Join-Path $root ($p.f.base -replace '/', '\') }
            $rawTmp = $null
            if ($p.f.PSObject.Properties['transform'] -and $p.f.transform -eq 'unityfs_raw') {
                $rawTmp = $p.target + '.koraw'
                if (Test-Path -LiteralPath $rawTmp) { Remove-Item -LiteralPath $rawTmp -Force }
                $made += $rawTmp
                [KoUnity]::ToRaw($base, $rawTmp)
                if ((Get-Sha $rawTmp) -ne $p.f.base_raw_sha256) { throw "원본 번들의 압축을 푼 결과가 다릅니다: $($p.rel)" }
                $base = $rawTmp
            } elseif ($p.f.PSObject.Properties['transform'] -and $p.f.transform -eq 'append_blocks') {
                $rawTmp = $p.target + '.koraw'
                if (Test-Path -LiteralPath $rawTmp) { Remove-Item -LiteralPath $rawTmp -Force }
                $made += $rawTmp
                $t = $zip.GetEntry($p.f.blocks).Open()
                try { [KoUnity]::AppendBlocks($base, $t, $rawTmp) } finally { $t.Dispose() }
                $base = $rawTmp
            } elseif ($p.f.PSObject.Properties['transform'] -and $p.f.transform -eq 'join') {
                # 원본 뒤에 다른 원본 파일(예: 다른 언어의 대사)을 이어 붙인 임시 기준 파일
                $rawTmp = $p.target + '.koraw'
                if (Test-Path -LiteralPath $rawTmp) { Remove-Item -LiteralPath $rawTmp -Force }
                $made += $rawTmp
                $o = New-Object IO.FileStream($rawTmp, [IO.FileMode]::CreateNew)
                try {
                    foreach ($x in @([pscustomobject]@{ file = $p.f.base; sha256 = $p.f.base_sha256 }) + @($p.f.extra)) {
                        $xr = $x.file -replace '/', '\'; $src = $null
                        foreach ($c in (Join-Path $root $xr), (Join-Path $backup $xr)) { if ((Test-Path -LiteralPath $c -PathType Leaf) -and (Get-Sha $c) -eq $x.sha256) { $src = $c; break } }
                        if (-not $src) { throw "원본 파일이 다릅니다: $($x.file). 아무것도 바꾸지 않았습니다. (다른 모드를 쓰고 있다면 먼저 빼 주세요)" }
                        $b = [IO.File]::ReadAllBytes($src); $o.Write($b, 0, $b.Length)
                    }
                } finally { $o.Dispose() }
                $base = $rawTmp
            }
            $made += $tmp
            $s = $zip.GetEntry($p.f.delta).Open()
            if ($p.f.PSObject.Properties['transform'] -and $p.f.transform -eq 'c77') {
                $t = $zip.GetEntry($p.f.blocks).Open()
                try { [KoC77]::Build($base, $t, $s, $tmp) } finally { $t.Dispose(); $s.Dispose() }
            } else {
                try { [KoDelta]::Apply($base, $s, $tmp) } finally { $s.Dispose() }
            }
            if ($rawTmp) { Remove-Item -LiteralPath $rawTmp -Force }
            if ((Get-Sha $tmp) -ne $p.f.patched_sha256) { throw "만든 파일이 예상과 다릅니다: $($p.rel)" }
        }
        Write-Progress -Activity '한글 파일 만드는 중' -Completed
    } catch {
        foreach ($t in $made) { if (Test-Path -LiteralPath $t) { Remove-Item -LiteralPath $t -Force } }
        throw
    }
    # 2) 원본 백업 후 교체
    $done = @()
    try {
        foreach ($p in $todo) {
            if ($p.f.kind -eq 'replace') {
                $bdir = Split-Path -Parent $p.bak
                if (-not (Test-Path -LiteralPath $bdir)) { New-Item -ItemType Directory -Force -Path $bdir | Out-Null }
                if (-not (Test-Path -LiteralPath $p.bak) -or (Get-Sha $p.bak) -ne $p.f.base_sha256) { Copy-Item -LiteralPath $p.target -Destination $p.bak -Force }
                if ($p.state -eq 'old') {   # 교체가 실패하면 이전 판으로 되돌릴 수 있게 잠시 옮겨 둔다
                    $old = $p.target + '.koold'
                    if (Test-Path -LiteralPath $old) { Remove-Item -LiteralPath $old -Force }
                    Move-Item -LiteralPath $p.target -Destination $old -Force
                } else { Remove-Item -LiteralPath $p.target -Force }
            }
            Move-Item -LiteralPath ($p.target + '.kotmp') -Destination $p.target
            $done += $p
        }
    } catch {
        Write-Host "교체 중 오류가 나서 되돌립니다."
        foreach ($p in $todo) {
            $old = $p.target + '.koold'
            if ($p.state -eq 'old' -and (Test-Path -LiteralPath $old)) {
                if (Test-Path -LiteralPath $p.target) { Remove-Item -LiteralPath $p.target -Force }
                Move-Item -LiteralPath $old -Destination $p.target -Force
            }
        }
        foreach ($p in $done) {
            if ($p.state -eq 'old') { continue }
            if ($p.f.kind -eq 'replace') { Copy-Item -LiteralPath $p.bak -Destination $p.target -Force }
            else { Remove-Item -LiteralPath $p.target -Force -ErrorAction SilentlyContinue }
        }
        foreach ($p in $todo) {
            $t = $p.target + '.kotmp'; if (Test-Path -LiteralPath $t) { Remove-Item -LiteralPath $t -Force }
            if ($p.f.kind -eq 'replace' -and -not (Test-Path -LiteralPath $p.target) -and (Test-Path -LiteralPath $p.bak)) { Copy-Item -LiteralPath $p.bak -Destination $p.target }
        }
        throw
    }
    foreach ($p in $plan) { $t = $p.target + '.koold'; if (Test-Path -LiteralPath $t -PathType Leaf) { Remove-Item -LiteralPath $t -Force } }
    Enable-Ini $manifest $root $backup
    Write-Host "설치 완료 ($($todo.Count)개 파일). 원본은 $backup 에 보관했습니다."
} catch {
    Write-Host ""
    Write-Host "오류: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
} finally {
    $zip.Dispose()
}
