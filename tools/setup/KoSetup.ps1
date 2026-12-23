param(
    [string]$Focus = 'install',
    [int]$Game = 0,
    [string]$TestAction = '',
    [string]$TestDir = '',
    [string]$TestOut = ''
)
# 한글패치 설치 창 (공통)
#   게임 폴더를 고르고 버튼을 누르면, 같은 패키지에 든 설치 스크립트에 그 폴더를 넘겨 실행한다.
#   레지스트리는 읽지도 쓰지도 않는다. 드라이브 문자를 가정하지 않는다.
#   설정은 이 파일 옆의 setup.json 에 있다. 이 파일은 UTF-8(BOM)로 저장해야 한다.
$ErrorActionPreference = 'Stop'
$Here = $PSScriptRoot
$Root = [IO.Path]::GetDirectoryName($Here)
if (-not $TestOut -and $env:KOSETUP_TESTOUT) { $TestOut = $env:KOSETUP_TESTOUT }   # 자동 시험용
$TestMode = ($TestAction -ne '') -or ($TestOut -ne '')

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

function Show-Fatal([string]$text) {
    if ($TestMode) {
        if ($TestOut) { [IO.File]::WriteAllText($TestOut, (@{ fatal = $text } | ConvertTo-Json), (New-Object Text.UTF8Encoding $false)) }
        return
    }
    [void][Windows.Forms.MessageBox]::Show($text, '한글패치 설치', 'OK', 'Error')
}

function P($o, [string]$n, $d = $null) {
    if ($null -ne $o -and $o.PSObject.Properties[$n] -and $null -ne $o.$n) { return $o.$n }
    return $d
}

# ---------- 게임 폴더 찾기 ----------
function Test-Game($game, [string]$dir) {
    if ([string]::IsNullOrWhiteSpace($dir)) { return $false }
    try {
        if (-not [IO.Directory]::Exists($dir)) { return $false }
        foreach ($rel in @(P $game 'detect' @())) {
            $p = [IO.Path]::Combine($dir, $rel)
            if (-not ([IO.File]::Exists($p) -or [IO.Directory]::Exists($p))) { return $false }
        }
        $any = @(P $game 'detectAny' @())
        if ($any.Count) {
            foreach ($rel in $any) {
                $p = [IO.Path]::Combine($dir, $rel)
                if ([IO.File]::Exists($p) -or [IO.Directory]::Exists($p)) { return $true }
            }
            return $false
        }
        return $true
    } catch { return $false }
}

function Format-Dir([string]$dir) {
    if ($null -eq $dir) { return '' }
    $d = $dir.Trim().Trim('"').Trim()
    if ($d.Length -gt 3) { $d = $d.TrimEnd('\', '/') }
    return $d
}

# 고른 폴더가 게임 폴더의 위나 아래여도 찾아 준다.
function Find-GameNear($game, [string]$dir) {
    $dir = Format-Dir $dir
    if (-not $dir) { return $null }
    $cands = New-Object System.Collections.Generic.List[string]
    $cands.Add($dir)
    try {
        foreach ($s in @(P $game 'steamDirs' @())) {
            $cands.Add([IO.Path]::Combine($dir, $s))
            $cands.Add([IO.Path]::Combine($dir, 'steamapps\common', $s))
            $cands.Add([IO.Path]::Combine($dir, 'common', $s))
        }
        foreach ($s in @(P $game 'subDirs' @())) { $cands.Add([IO.Path]::Combine($dir, $s)) }
        $up = $dir
        for ($i = 0; $i -lt 4; $i++) {
            $up = [IO.Path]::GetDirectoryName($up)
            if (-not $up) { break }
            $cands.Add($up)
        }
    } catch {}
    foreach ($c in $cands) { if (Test-Game $game $c) { return (Format-Dir $c) } }
    return $null
}

function Get-SteamLibraries {
    $roots = New-Object System.Collections.Generic.List[string]
    foreach ($v in @(${env:ProgramFiles(x86)}, $env:ProgramFiles)) { if ($v) { $roots.Add([IO.Path]::Combine($v, 'Steam')) } }
    try {
        foreach ($d in [IO.DriveInfo]::GetDrives()) {
            try {
                if ($d.DriveType -ne 'Fixed' -and $d.DriveType -ne 'Removable') { continue }
                if (-not $d.IsReady) { continue }
            } catch { continue }
            foreach ($s in 'Steam', 'SteamLibrary', 'Program Files (x86)\Steam', 'Program Files\Steam', 'Games\Steam', 'Games\SteamLibrary', 'Game\Steam', 'Games') {
                $roots.Add($d.Name + $s)
            }
        }
    } catch {}
    $libs = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    foreach ($r in $roots) {
        try {
            if (-not [IO.Directory]::Exists([IO.Path]::Combine($r, 'steamapps'))) { continue }
            if (-not $seen.ContainsKey($r.ToLowerInvariant())) { $seen[$r.ToLowerInvariant()] = 1; $libs.Add($r) }
            foreach ($vdf in @([IO.Path]::Combine($r, 'steamapps\libraryfolders.vdf'), [IO.Path]::Combine($r, 'config\libraryfolders.vdf'))) {
                if (-not [IO.File]::Exists($vdf)) { continue }
                foreach ($m in [regex]::Matches([IO.File]::ReadAllText($vdf), '(?im)^\s*"(?:path|\d+)"\s+"([^"\r\n]+)"')) {
                    $p = (Format-Dir ($m.Groups[1].Value -replace '\\\\', '\'))
                    if ($p -notmatch '^[A-Za-z]:\\' -and $p -notmatch '^\\\\') { continue }
                    if (-not $seen.ContainsKey($p.ToLowerInvariant())) { $seen[$p.ToLowerInvariant()] = 1; $libs.Add($p) }
                }
            }
        } catch {}
    }
    return $libs
}

function Find-GameAuto($game) {
    # 1) 패치를 게임 폴더 안이나 옆에 풀어 둔 경우
    $up = $Root
    for ($i = 0; $i -lt 3 -and $up; $i++) {
        if (Test-Game $game $up) { return (Format-Dir $up) }
        $up = [IO.Path]::GetDirectoryName($up)
    }
    # 2) Steam 라이브러리 (드라이브마다 흔한 위치 + libraryfolders.vdf)
    if ($null -eq $script:SteamLibs) { $script:SteamLibs = @(Get-SteamLibraries) }
    foreach ($lib in $script:SteamLibs) {
        try {
            $apps = [IO.Path]::Combine($lib, 'steamapps')
            $names = New-Object System.Collections.Generic.List[string]
            $appId = P $game 'steamAppId' ''
            if ($appId) {
                $acf = [IO.Path]::Combine($apps, "appmanifest_$appId.acf")
                if ([IO.File]::Exists($acf)) {
                    $m = [regex]::Match([IO.File]::ReadAllText($acf), '(?im)^\s*"installdir"\s+"([^"\\/:\r\n]+)"')
                    if ($m.Success) { $names.Add($m.Groups[1].Value) }
                }
            }
            foreach ($s in @(P $game 'steamDirs' @())) { $names.Add($s) }
            foreach ($n in $names) {
                $c = [IO.Path]::Combine($apps, 'common', $n)
                if (Test-Game $game $c) { return (Format-Dir $c) }
                foreach ($s in @(P $game 'subDirs' @())) {
                    $c2 = [IO.Path]::Combine($c, $s)
                    if (Test-Game $game $c2) { return (Format-Dir $c2) }
                }
            }
        } catch {}
    }
    # 3) 그 밖에 알려진 위치 (%ProgramFiles% 같은 환경 변수와 ?:\ 로 시작하는 모든 드라이브 표기를 쓸 수 있다)
    foreach ($e in @(P $game 'extraDirs' @())) {
        try {
            $list = @([Environment]::ExpandEnvironmentVariables($e))
            if ($e.StartsWith('?:\')) {
                $list = @()
                foreach ($d in [IO.DriveInfo]::GetDrives()) {
                    try { if ($d.DriveType -eq 'Fixed' -and $d.IsReady) { $list += ($d.Name + $e.Substring(3)) } } catch {}
                }
            }
            foreach ($c in $list) { if (Test-Game $game $c) { return (Format-Dir $c) } }
        } catch {}
    }
    return $null
}

# ---------- 설치 스크립트 실행 ----------
function Q([string]$a) {
    if ($a -match '^[A-Za-z0-9_\-\.:\\/=]+$' -and -not $a.EndsWith('\')) { return $a }
    $s = $a -replace '(\\*)"', '$1$1\"'
    $s = $s -replace '(\\+)$', '$1$1'
    return '"' + $s + '"'
}

function New-Psi([string]$file, [string]$argLine, [string]$workDir) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $file
    $psi.Arguments = $argLine
    $psi.WorkingDirectory = $workDir
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.CreateNoWindow = (-not $script:HasConsole)
    $psi.StandardOutputEncoding = $script:OutEnc
    $psi.StandardErrorEncoding = $script:OutEnc
    $psi.EnvironmentVariables['PYTHONIOENCODING'] = 'utf-8'
    $psi.EnvironmentVariables['PYTHONUTF8'] = '1'
    return $psi
}

function Find-Python([string]$min) {
    $v = $min.Split('.')
    $check = '-c "import sys; sys.exit(0 if sys.version_info >= (' + $v[0] + ', ' + $v[1] + ') else 1)"'
    foreach ($c in @(, @('py', '-3')) + @(, @('python')) + @(, @('python3'))) {
        try {
            $pre = ''
            if ($c.Count -gt 1) { $pre = ($c[1..($c.Count - 1)] -join ' ') + ' ' }
            $p = [Diagnostics.Process]::Start((New-Psi $c[0] ($pre + $check) $Root))
            $p.StandardInput.Close()
            if (-not $p.WaitForExit(20000)) { try { $p.Kill() } catch {}; continue }
            if ($p.ExitCode -eq 0) { return , $c }
        } catch {}
    }
    return $null
}

function New-Pump($stream) {
    $s = @{ Stream = $stream; Buf = (New-Object byte[] 8192); Dec = $script:OutEnc.GetDecoder(); Done = $false; Carry = ''; Broken = $false }
    $s.Task = $stream.ReadAsync($s.Buf, 0, $s.Buf.Length)
    return $s
}

function Add-Log([string]$t) {
    if (-not $t) { return }
    $t = (($t -replace "`r`n", "`n") -replace "`r", "`n") -replace "`n", "`r`n"
    $script:txtLog.AppendText($t)
}

function Step-Pump($s) {
    while (-not $s.Done -and $s.Task.IsCompleted) {
        if ($s.Task.IsFaulted -or $s.Task.IsCanceled) { $s.Done = $true; break }
        $n = $s.Task.Result
        if ($n -le 0) { $s.Done = $true; break }
        if (-not $s.Broken) {
            # 글자 변환이 실패해도 읽기는 계속한다. (읽기를 멈추면 설치 스크립트가 출력에서 막힌다)
            try {
                $chars = New-Object char[] ($script:OutEnc.GetMaxCharCount($n))
                $c = $s.Dec.GetChars($s.Buf, 0, $n, $chars, 0)
                # 끝난 줄만 찍는다. (표준 출력과 표준 오류의 글자가 한 줄에 섞이지 않게)
                $text = $s.Carry + (New-Object string ($chars, 0, $c))
                $hold = ''
                if ($text.EndsWith("`r")) { $hold = "`r"; $text = $text.Substring(0, $text.Length - 1) }
                $cut = $text.LastIndexOfAny([char[]]"`r`n")
                if ($cut -lt 0) { $s.Carry = $text + $hold }
                else {
                    Add-Log $text.Substring(0, $cut + 1)
                    $s.Carry = $text.Substring($cut + 1) + $hold
                }
            } catch {
                $s.Broken = $true
                Add-Log ("(출력을 표시하지 못했습니다: " + $_.Exception.Message + ")`n")
            }
        }
        $s.Task = $s.Stream.ReadAsync($s.Buf, 0, $s.Buf.Length)
    }
    if ($s.Done -and $s.Carry) { Add-Log ($s.Carry.TrimEnd("`r") + "`n"); $s.Carry = '' }
}

function Start-Engine($action, [string]$dir) {
    $run = [IO.Path]::Combine($Root, $action.run)
    if (-not [IO.File]::Exists($run)) { throw "설치에 필요한 파일이 없습니다: $($action.run)`r`nZIP 압축을 전부 푼 뒤 다시 실행하세요." }
    $argv = @(foreach ($a in @(P $action 'args' @())) { Q (([string]$a).Replace('{dir}', $dir)) })
    $work = [IO.Path]::GetDirectoryName($run)
    $ext = [IO.Path]::GetExtension($run).ToLowerInvariant()
    switch ($ext) {
        '.ps1' {
            $exe = [IO.Path]::Combine($PSHOME, 'powershell.exe')
            $line = '-NoProfile -ExecutionPolicy Bypass -NonInteractive -File ' + (Q $run) + ' ' + ($argv -join ' ')
        }
        { $_ -eq '.bat' -or $_ -eq '.cmd' } {
            $exe = $env:ComSpec
            $line = '/d /c "' + ('"' + $run + '"') + ' ' + ($argv -join ' ') + '"'
        }
        '.py' {
            $min = [string](P $action 'python' '3.8')
            $py = Find-Python $min
            if (-not $py) { throw "PYTHON:$min" }
            $exe = $py[0]
            $pre = @()
            if ($py.Count -gt 1) { $pre += $py[1..($py.Count - 1)] }
            $pre += @(P $action 'pyFlags' @())
            $line = (($pre + @((Q $run)) + $argv) -join ' ')
        }
        default {
            $exe = $run
            $line = ($argv -join ' ')
        }
    }
    $p = [Diagnostics.Process]::Start((New-Psi $exe $line $work))
    try { $p.StandardInput.Close() } catch {}
    return @{ Proc = $p; Out = (New-Pump $p.StandardOutput.BaseStream); Err = (New-Pump $p.StandardError.BaseStream); ExitAt = $null; Action = $action }
}

# 단순 복사·삭제만 하는 패치용 (스크립트 없이 이 창이 직접 처리한다)
function Invoke-Builtin($action, [string]$dir) {
    $n = 0
    foreach ($c in @(P $action 'copy' @())) {
        $from = [IO.Path]::GetFullPath([IO.Path]::Combine($Root, $c.from))
        $to = [IO.Path]::Combine($dir, (P $c 'to' ''))
        if (-not [IO.Directory]::Exists($from)) { throw "패치 파일 폴더가 없습니다: $($c.from)`r`nZIP 압축을 전부 푼 뒤 다시 실행하세요." }
        $files = [IO.Directory]::GetFiles($from, '*', 'AllDirectories')
        Add-Log "복사: $($c.from) -> $to ($($files.Count)개 파일)`n"
        foreach ($f in $files) {
            $dst = [IO.Path]::Combine($to, $f.Substring($from.Length).TrimStart('\'))
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dst))
            [IO.File]::Copy($f, $dst, $true)
            $n++
            if ($n % 20 -eq 0) { [Windows.Forms.Application]::DoEvents() }
        }
    }
    foreach ($r in @(P $action 'remove' @())) {
        $t = [IO.Path]::GetFullPath([IO.Path]::Combine($dir, $r))
        if (-not $t.StartsWith($dir, [StringComparison]::OrdinalIgnoreCase) -or $t.Length -le $dir.Length + 1) { throw "지울 수 없는 경로입니다: $r" }
        if ([IO.Directory]::Exists($t)) { [IO.Directory]::Delete($t, $true); Add-Log "삭제: $t`n"; $n++ }
        elseif ([IO.File]::Exists($t)) { [IO.File]::Delete($t); Add-Log "삭제: $t`n"; $n++ }
        else { Add-Log "없음(건너뜀): $t`n" }
    }
    Add-Log "완료 ($($n)개 항목)`n"
}

# ---------- 창 ----------
function Notify([string]$text, [string]$icon = 'Information') {
    if ($TestMode) { $script:TestNotes += $text; return }
    [void][Windows.Forms.MessageBox]::Show($script:form, $text, $script:form.Text, 'OK', $icon)
}
function Confirm-Ask([string]$text, [string]$icon = 'Question') {
    if ($TestMode) { $script:TestNotes += "ASK: $text"; return $true }
    return ([Windows.Forms.MessageBox]::Show($script:form, $text, $script:form.Text, 'YesNo', $icon, 'Button2') -eq 'Yes')
}

function Get-CurrentGame { return $script:Games[[Math]::Max(0, $script:GameIndex)] }

function Update-State {
    $g = Get-CurrentGame
    $d = Format-Dir $script:txtDir.Text
    if (-not $d) {
        $script:lblState.ForeColor = [Drawing.Color]::DimGray
        $script:lblState.Text = '게임이 설치된 폴더를 골라 주세요. 경로를 붙여 넣거나 폴더를 이 창에 끌어다 놓아도 됩니다.'
    } elseif (Test-Game $g $d) {
        $script:lblState.ForeColor = [Drawing.Color]::FromArgb(0, 120, 60)
        $script:lblState.Text = '게임 폴더를 확인했습니다.'
    } else {
        $script:lblState.ForeColor = [Drawing.Color]::FromArgb(190, 40, 30)
        $what = (@(P $g 'detect' @()) + @(P $g 'detectAny' @())) -join ', '
        if ([IO.Directory]::Exists($d)) { $script:lblState.Text = "이 폴더에서 게임 파일($what)을 찾지 못했습니다." }
        else { $script:lblState.Text = '없는 폴더입니다. [찾아보기]로 다시 골라 주세요.' }
    }
}

function Set-Dir([string]$dir) {
    $g = Get-CurrentGame
    $near = Find-GameNear $g $dir
    if ($near) { $script:txtDir.Text = $near } else { $script:txtDir.Text = (Format-Dir $dir) }
    Update-State
}

function Set-Busy([bool]$busy) {
    foreach ($b in $script:ActionButtons) { $b.Enabled = -not $busy }
    $script:btnBrowse.Enabled = -not $busy
    $script:txtDir.ReadOnly = $busy
    if ($script:cmbGame) { $script:cmbGame.Enabled = -not $busy }
    $script:bar.Visible = $busy
    $script:Busy = $busy
}

function Complete-Run([int]$code) {
    $action = $script:Run.Action
    $script:Run = $null
    $script:Timer.Stop()
    Set-Busy $false
    $label = [string]$action.label
    $ok = @(P $action 'okCodes' @(0)) -contains $code
    $warn = @(P $action 'warnCodes' @()) -contains $code
    $script:LastCode = $code
    if ($ok) {
        Add-Log "`n[$label] 끝났습니다.`n"
        Notify ([string](P $action 'done' "$label 작업이 끝났습니다.")) 'Information'
    } elseif ($warn) {
        Add-Log "`n[$label] 일부만 끝났습니다. (코드 $code)`n"
        Notify "$label 작업이 일부만 끝났습니다. 아래 기록을 확인해 주세요." 'Warning'
    } else {
        Add-Log "`n[$label] 실패했습니다. (코드 $code)`n"
        $last = (@($script:txtLog.Lines | Where-Object { $_.Trim() -and $_ -notmatch '^\[|^\s|^\+|^At |CategoryInfo|FullyQualifiedErrorId|^Press any key|^계속하려면 아무 키|^FAILED with exit code' }) | Select-Object -Last 1)
        Notify ("$label 작업을 마치지 못했습니다.`r`n`r`n$last`r`n`r`n자세한 이유는 창 아래 기록에 있습니다. [기록 복사]로 복사해 제보하면 원인을 찾는 데 도움이 됩니다.") 'Error'
    }
    Update-State
    if ($TestMode) { Complete-Test }
}

function Invoke-Action($action) {
    if ($script:Busy) { return }
    $g = Get-CurrentGame
    $dir = Format-Dir $script:txtDir.Text
    if (-not $dir) { Notify '게임이 설치된 폴더를 먼저 골라 주세요.' 'Warning'; return }
    $near = Find-GameNear $g $dir
    if ($near) { $dir = $near; $script:txtDir.Text = $dir }
    elseif (-not [IO.Directory]::Exists($dir)) { Notify "없는 폴더입니다.`r`n$dir" 'Warning'; return }
    else {
        $what = (@(P $g 'detect' @()) + @(P $g 'detectAny' @())) -join ', '
        if (-not (Confirm-Ask "이 폴더에서 게임 파일($what)을 찾지 못했습니다.`r`n$dir`r`n`r`n그래도 계속할까요?" 'Warning')) { return }
    }
    Update-State
    foreach ($name in @(P $g 'process' @())) {
        if (Get-Process -Name $name -ErrorAction SilentlyContinue) { Notify '게임이 실행 중입니다. 게임을 끈 뒤 다시 눌러 주세요.' 'Warning'; return }
    }
    $ask = P $action 'confirm' ''
    if ($ask -and -not (Confirm-Ask ([string]$ask))) { return }
    Add-Log "`n[$($action.label)] $dir`n"
    Set-Busy $true
    try {
        if ($action.PSObject.Properties['run']) {
            $script:Run = Start-Engine $action $dir
            $script:Timer.Start()
        } else {
            $script:Run = @{ Action = $action }
            $code = 0
            try { Invoke-Builtin $action $dir } catch { Add-Log ("오류: " + $_.Exception.Message + "`n"); $code = 1 }
            Complete-Run $code
        }
    } catch {
        $script:Run = $null
        Set-Busy $false
        $msg = $_.Exception.Message
        if ($msg -like 'PYTHON:*') {
            $min = $msg.Substring(7)
            Add-Log "Python $min 이상을 찾지 못했습니다.`n"
            if ($TestMode) { $script:TestNotes += 'NOPYTHON'; Complete-Test; return }
            if ([Windows.Forms.MessageBox]::Show($script:form, "이 패치는 Python $min 이상이 있어야 설치할 수 있습니다.`r`nPython 내려받기 페이지를 열까요? (설치할 때 'Add python.exe to PATH'를 켜 주세요)", $script:form.Text, 'YesNo', 'Warning') -eq 'Yes') {
                Start-Process 'https://www.python.org/downloads/'
            }
        } else {
            Add-Log ("오류: $msg`n")
            Notify $msg 'Error'
            if ($TestMode) { $script:LastCode = -1; Complete-Test }
        }
    }
}

function Complete-Test {
    if ($TestOut) {
        $res = @{ exit = $script:LastCode; dir = $script:txtDir.Text; state = $script:lblState.Text; notes = @($script:TestNotes); log = $script:txtLog.Text }
        [IO.File]::WriteAllText($TestOut, ($res | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))
    }
    $script:TestDone = $true
    [Windows.Forms.Application]::ExitThread()
}

try {
    $cfgPath = [IO.Path]::Combine($Here, 'setup.json')
    if (-not [IO.File]::Exists($cfgPath)) { throw "setup.json 이 없습니다. ZIP 압축을 전부 푼 뒤 다시 실행하세요." }
    $cfg = [IO.File]::ReadAllText($cfgPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
    $script:Games = @($cfg.games)
    $script:GameIndex = [Math]::Min([Math]::Max(0, $Game), $script:Games.Count - 1)
    $script:SteamLibs = $null
    $script:Run = $null
    $script:Busy = $false
    $script:LastCode = $null
    $script:TestNotes = @()
    $script:ActionButtons = @()

    # 설치 스크립트의 한글 출력을 UTF-8로 받는다. (숨겨진 콘솔을 자식 프로세스가 물려받는다)
    $script:HasConsole = $false
    try {
        [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false
        $script:HasConsole = ([Console]::OutputEncoding.CodePage -eq 65001)
    } catch {}
    if ($script:HasConsole) { $script:OutEnc = New-Object Text.UTF8Encoding $false }
    else { $script:OutEnc = [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage) }

    try {
        Add-Type -Namespace KoSetup -Name Native -MemberDefinition '[DllImport("user32.dll")] public static extern bool SetProcessDPIAware();'
        [void][KoSetup.Native]::SetProcessDPIAware()
    } catch {}
    [Windows.Forms.Application]::EnableVisualStyles()

    $font = New-Object Drawing.Font('맑은 고딕', 9)
    $form = New-Object Windows.Forms.Form
    $script:form = $form
    $form.SuspendLayout()
    $form.AutoScaleDimensions = New-Object Drawing.SizeF(96, 96)
    $form.AutoScaleMode = 'Dpi'
    $form.Text = [string](P $cfg 'title' '한글패치 설치')
    $form.Font = $font
    $form.ClientSize = New-Object Drawing.Size(680, 520)
    $form.MinimumSize = New-Object Drawing.Size(560, 420)
    $form.StartPosition = 'CenterScreen'

    $form.AllowDrop = $true
    try { $form.Icon = [Drawing.Icon]::ExtractAssociatedIcon([IO.Path]::Combine($PSHOME, 'powershell.exe')) } catch {}

    $lblTitle = New-Object Windows.Forms.Label
    $lblTitle.Text = [string](P $cfg 'title' '한글패치 설치')
    $lblTitle.Font = New-Object Drawing.Font('맑은 고딕', 14, [Drawing.FontStyle]::Bold)
    $lblTitle.SetBounds(18, 14, 644, 30)
    $lblTitle.Anchor = 'Top,Left,Right'
    $form.Controls.Add($lblTitle)

    $lblNote = New-Object Windows.Forms.Label
    $lblNote.Text = [string](P $cfg 'note' '게임이 설치된 폴더를 확인하고 [설치]를 누르세요. 게임은 꺼 둔 상태여야 합니다.')
    $lblNote.ForeColor = [Drawing.Color]::DimGray
    $lblNote.SetBounds(20, 48, 640, 20)
    $lblNote.Anchor = 'Top,Left,Right'
    $form.Controls.Add($lblNote)

    $y = 80
    $script:cmbGame = $null
    if ($script:Games.Count -gt 1) {
        $lblGame = New-Object Windows.Forms.Label
        $lblGame.Text = '게임'
        $lblGame.SetBounds(20, $y + 4, 96, 20)
        $form.Controls.Add($lblGame)
        $cmb = New-Object Windows.Forms.ComboBox
        $cmb.DropDownStyle = 'DropDownList'
        foreach ($g in $script:Games) { [void]$cmb.Items.Add([string]$g.name) }
        $cmb.SetBounds(120, $y, 300, 24)
        $cmb.SelectedIndex = $script:GameIndex
        $form.Controls.Add($cmb)
        $script:cmbGame = $cmb
        $y += 36
    }

    $lblDir = New-Object Windows.Forms.Label
    $lblDir.Text = '게임 설치 폴더'
    $lblDir.SetBounds(20, $y + 4, 96, 20)
    $form.Controls.Add($lblDir)

    $txtDir = New-Object Windows.Forms.TextBox
    $script:txtDir = $txtDir
    $txtDir.SetBounds(120, $y, 432, 24)
    $txtDir.Anchor = 'Top,Left,Right'
    $form.Controls.Add($txtDir)

    $btnBrowse = New-Object Windows.Forms.Button
    $script:btnBrowse = $btnBrowse
    $btnBrowse.Text = '찾아보기...'
    $btnBrowse.SetBounds(560, $y - 1, 100, 26)
    $btnBrowse.Anchor = 'Top,Right'
    $form.Controls.Add($btnBrowse)
    $y += 30

    $lblState = New-Object Windows.Forms.Label
    $script:lblState = $lblState
    $lblState.SetBounds(120, $y, 540, 20)
    $lblState.Anchor = 'Top,Left,Right'
    $form.Controls.Add($lblState)
    $y += 30

    $panel = New-Object Windows.Forms.FlowLayoutPanel
    $script:panel = $panel
    $panel.SetBounds(16, $y, 648, 44)
    $panel.Anchor = 'Top,Left,Right'
    $panel.WrapContents = $false
    $form.Controls.Add($panel)
    $y += 50

    $txtLog = New-Object Windows.Forms.TextBox
    $script:txtLog = $txtLog
    $txtLog.Multiline = $true
    $txtLog.ReadOnly = $true
    $txtLog.ScrollBars = 'Vertical'
    $txtLog.BackColor = [Drawing.Color]::White
    $txtLog.SetBounds(20, $y, 640, 520 - $y - 56)
    $txtLog.Anchor = 'Top,Bottom,Left,Right'
    $form.Controls.Add($txtLog)

    $bar = New-Object Windows.Forms.ProgressBar
    $script:bar = $bar
    $bar.Style = 'Marquee'
    $bar.MarqueeAnimationSpeed = 30
    $bar.Visible = $false
    $bar.SetBounds(20, 520 - 42, 400, 22)
    $bar.Anchor = 'Bottom,Left,Right'
    $form.Controls.Add($bar)

    $btnCopy = New-Object Windows.Forms.Button
    $btnCopy.Text = '기록 복사'
    $btnCopy.SetBounds(440, 520 - 44, 104, 28)
    $btnCopy.Anchor = 'Bottom,Right'
    $form.Controls.Add($btnCopy)

    $btnClose = New-Object Windows.Forms.Button
    $btnClose.Text = '닫기'
    $btnClose.SetBounds(556, 520 - 44, 104, 28)
    $btnClose.Anchor = 'Bottom,Right'
    $form.Controls.Add($btnClose)

    $form.ResumeLayout($false)
    $form.PerformLayout()

    function Build-Buttons {
        $script:panel.Controls.Clear()
        $script:ActionButtons = @()
        $g = Get-CurrentGame
        foreach ($a in @($g.actions)) {
            $b = New-Object Windows.Forms.Button
            $b.Text = [string]$a.label
            $b.AutoSize = $true
            $b.AutoSizeMode = 'GrowOnly'
            $b.MinimumSize = New-Object Drawing.Size(($script:btnBrowse.Width + 16), ($script:btnBrowse.Height + 8))
            $b.Margin = New-Object Windows.Forms.Padding(4, 4, 6, 4)
            $b.Tag = $a
            if ([string]$a.id -eq $Focus) {
                $b.Font = New-Object Drawing.Font('맑은 고딕', 9, [Drawing.FontStyle]::Bold)
                $script:form.AcceptButton = $null
                $script:FocusButton = $b
            }
            $b.Add_Click({ param($s, $e) try { Invoke-Action $s.Tag } catch { Add-Log ("오류: " + $_.Exception.Message + "`n") } })
            $script:panel.Controls.Add($b)
            $script:ActionButtons += $b
        }
    }

    $script:Timer = New-Object Windows.Forms.Timer
    $script:Timer.Interval = 100
    $script:Timer.Add_Tick({
        try {
            $r = $script:Run
            if (-not $r -or -not $r.Proc) { return }
            Step-Pump $r.Out
            Step-Pump $r.Err
            if ($r.Proc.HasExited) {
                if (-not $r.ExitAt) { $r.ExitAt = [DateTime]::Now }
                if (($r.Out.Done -and $r.Err.Done) -or ([DateTime]::Now - $r.ExitAt).TotalSeconds -gt 3) {
                    Complete-Run $r.Proc.ExitCode
                }
            }
        } catch {
            # 같은 오류를 0.1초마다 되풀이해 찍지 않는다.
            if (-not $script:TickFailed) { $script:TickFailed = $true; Add-Log ("오류: " + $_.Exception.Message + "`n") }
        }
    })

    $btnBrowse.Add_Click({
        $dlg = New-Object Windows.Forms.FolderBrowserDialog
        $dlg.Description = "게임이 설치된 폴더를 고르세요. (Steam: 라이브러리에서 게임 우클릭 > 관리 > 로컬 파일 보기로 열리는 폴더)"
        $dlg.ShowNewFolderButton = $false
        $cur = Format-Dir $script:txtDir.Text
        try { if ($cur -and [IO.Directory]::Exists($cur)) { $dlg.SelectedPath = $cur } } catch {}
        if ($dlg.ShowDialog($script:form) -eq 'OK') { Set-Dir $dlg.SelectedPath }
        $dlg.Dispose()
    })
    $txtDir.Add_TextChanged({ Update-State })
    $txtDir.Add_Leave({ if (-not $script:Busy -and $script:txtDir.Text.Trim()) { Set-Dir $script:txtDir.Text } })
    $form.Add_DragEnter({ param($s, $e) if ($e.Data.GetDataPresent([Windows.Forms.DataFormats]::FileDrop)) { $e.Effect = 'Copy' } })
    $form.Add_DragDrop({
        param($s, $e)
        if ($script:Busy) { return }
        $items = @($e.Data.GetData([Windows.Forms.DataFormats]::FileDrop))
        if ($items.Count) {
            $p = [string]$items[0]
            try { if ([IO.File]::Exists($p)) { $p = [IO.Path]::GetDirectoryName($p) } } catch {}
            Set-Dir $p
        }
    })
    $btnCopy.Add_Click({ try { if ($script:txtLog.Text) { [Windows.Forms.Clipboard]::SetText($script:txtLog.Text) } } catch {} })
    $btnClose.Add_Click({ $script:form.Close() })
    $form.Add_FormClosing({
        param($s, $e)
        if ($script:Busy -and -not $TestMode) {
            $e.Cancel = $true
            [void][Windows.Forms.MessageBox]::Show($script:form, '작업이 끝날 때까지 기다려 주세요. 도중에 닫으면 게임 파일이 망가질 수 있습니다.', $script:form.Text, 'OK', 'Warning')
        }
    })
    if ($script:cmbGame) {
        $script:cmbGame.Add_SelectedIndexChanged({
            $script:GameIndex = $script:cmbGame.SelectedIndex
            Build-Buttons
            $found = Find-GameAuto (Get-CurrentGame)
            if ($found) { $script:txtDir.Text = $found } else { $script:txtDir.Text = '' }
            Update-State
        })
    }

    $startUi = {
        try {
            Build-Buttons
            if ($TestDir) { $script:txtDir.Text = $TestDir }
            elseif ($env:KOSETUP_DIR) { Set-Dir $env:KOSETUP_DIR }   # 실행 파일 위에 끌어다 놓은 폴더
            else {
                $found = Find-GameAuto (Get-CurrentGame)
                if ($found) { $script:txtDir.Text = $found; Add-Log "게임 폴더를 찾았습니다: $found`n" }
                else { Add-Log "게임 폴더를 자동으로 찾지 못했습니다. [찾아보기]로 골라 주세요.`n" }
            }
            Update-State
            if ($script:FocusButton) { $script:FocusButton.Select() }
            if ($TestMode) {
                [Windows.Forms.Application]::DoEvents()
                if ($TestAction) {
                    $a = @((Get-CurrentGame).actions | Where-Object { [string]$_.id -eq $TestAction })[0]
                    if (-not $a) { $script:TestNotes += "no action $TestAction"; Complete-Test } else { Invoke-Action $a; if (-not $script:Busy -and -not $script:TestDone) { Complete-Test } }
                } else { Complete-Test }
            }
        } catch { Add-Log ("오류: " + $_.Exception.Message + "`n"); if ($TestMode) { $script:TestNotes += $_.Exception.Message; Complete-Test } }
    }

    if ($TestMode) {
        # 자동 시험: 창을 화면에 띄우지 않고(포커스도 뺏지 않고) 같은 동작을 실행한다.
        $script:TestDone = $false
        $null = $form.Handle
        & $startUi
        if (-not $script:TestDone) { [Windows.Forms.Application]::Run() }
    } else {
        $form.Add_Shown($startUi)
        [void]$form.ShowDialog()
    }
} catch {
    Show-Fatal ("설치 창을 열지 못했습니다.`r`n" + $_.Exception.Message)
    exit 1
}
