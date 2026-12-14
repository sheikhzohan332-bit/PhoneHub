# Phone Hub - run many Android phones on your PC over USB (uses scrcpy)
param([switch]$Test)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$AppVersion = '1.3.0'
$UpdateBase = 'https://raw.githubusercontent.com/sheikhzohan332-bit/PhoneHub/main'

[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$script:AppDir  = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:AppFile = $MyInvocation.MyCommand.Path
$script:LogDir  = Join-Path $script:AppDir 'logs'
$script:Scrcpy  = $null
$script:Adb     = $null
$script:Running = @{}   # serial -> @{ Proc; Slot; Name; Log }
$script:Known   = @{}   # serial -> last seen adb state
$script:Busy    = $false
$script:SavedFile = Join-Path $script:AppDir 'devices.txt'   # IP phones to keep connected
$script:Tick    = 0
$script:Reconn  = @{}   # address -> background 'adb connect' process
$script:NamesFile = Join-Path $script:AppDir 'names.txt'     # serial <TAB> your name for the phone
$script:Names   = @{}
$script:Info    = @{}   # serial -> @{ Level; Charging; Android; At; Warned }
$script:Jobs    = New-Object System.Collections.ArrayList   # background adb tasks
$script:ShotDir = Join-Path $script:AppDir 'screenshots'
$script:AutoDone = @{}  # serial -> already auto-started
if (-not (Test-Path $script:LogDir)) { New-Item -ItemType Directory -Path $script:LogDir | Out-Null }

# ---------------------------------------------------------------- tools
function Resolve-Exe([string]$path) {
    try {
        $it = Get-Item $path -ErrorAction Stop
        if ($it.LinkType -and $it.Target) {
            $t = @($it.Target)[0]
            if (Test-Path $t) { return (Get-Item $t).FullName }
        }
        return $it.FullName
    } catch { return $null }
}

function Find-Tools {
    $cands = New-Object System.Collections.Generic.List[string]
    $cands.Add((Join-Path $script:AppDir 'scrcpy\scrcpy.exe'))
    $cmd = Get-Command scrcpy.exe -ErrorAction SilentlyContinue
    if ($cmd) { $cands.Add($cmd.Source) }
    $pkg = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
    if (Test-Path $pkg) {
        Get-ChildItem $pkg -Directory -Filter 'Genymobile.scrcpy*' -ErrorAction SilentlyContinue | ForEach-Object {
            Get-ChildItem $_.FullName -Filter scrcpy.exe -Recurse -ErrorAction SilentlyContinue | ForEach-Object { $cands.Add($_.FullName) }
        }
    }
    $cands.Add((Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links\scrcpy.exe'))

    $script:Scrcpy = $null
    foreach ($c in $cands) {
        if ($c -and (Test-Path $c)) { $script:Scrcpy = Resolve-Exe $c; if ($script:Scrcpy) { break } }
    }

    # Prefer the adb that ships with scrcpy (same version = no server restarts)
    $script:Adb = $null
    if ($script:Scrcpy) {
        $a = Join-Path (Split-Path $script:Scrcpy) 'adb.exe'
        if (Test-Path $a) { $script:Adb = $a }
    }
    if (-not $script:Adb) {
        $c = Get-Command adb.exe -ErrorAction SilentlyContinue
        if ($c) { $script:Adb = $c.Source }
    }
}

function Get-Devices {
    $list = @()
    if (-not $script:Adb) { return $list }
    $out = & $script:Adb devices -l 2>$null
    foreach ($line in $out) {
        if (-not $line -or -not $line.Trim()) { continue }
        if ($line -match '^List of devices' -or $line -match '^\*') { continue }
        if ($line -match '^(\S+)\s+(\S+)\s*(.*)$') {
            $serial = $Matches[1]; $state = $Matches[2]; $rest = $Matches[3]
            $model = ''
            if ($rest -match 'model:(\S+)') { $model = $Matches[1] -replace '_', ' ' }
            if (-not $model) { $model = 'Android phone' }
            $list += [pscustomobject]@{ Serial = $serial; State = $state; Name = $model }
        }
    }
    return $list
}

function State-Text([string]$s) {
    switch ($s) {
        'device'       { 'Ready' }
        'unauthorized' { 'Tap ALLOW on the phone' }
        'offline'      { 'Offline - reconnecting' }
        'saved'        { 'Not reachable - retrying' }
        default        { $s }
    }
}

# ---------------------------------------------------------------- IP / WiFi phones
function Get-Saved {
    if (-not (Test-Path $script:SavedFile)) { return @() }
    return @(Get-Content $script:SavedFile | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}
function Save-Address([string]$a) {
    if (@(Get-Saved) -notcontains $a) { Add-Content -Path $script:SavedFile -Value $a }
}
function Forget-Address([string]$a) {
    Set-Content -Path $script:SavedFile -Value @(Get-Saved | Where-Object { $_ -ne $a })
}
function Is-NetSerial([string]$s) { return ($s -match '^[\d.]+:\d+$' -or $s -match '_adb-tls-connect') }

# Runs adb and returns its output, keeping the window responsive
function Invoke-Adb([string]$argLine, [int]$timeoutMs = 15000) {
    if (-not $script:Adb) { return 'adb not found - install scrcpy first' }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:Adb
    $psi.Arguments = $argLine
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync()
    $e = $p.StandardError.ReadToEndAsync()
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not $p.WaitForExit(100)) {
        [System.Windows.Forms.Application]::DoEvents()
        if ($sw.ElapsedMilliseconds -gt $timeoutMs) { try { $p.Kill() } catch { }; return 'timed out - phone not reachable' }
    }
    [void]$o.Wait(1500); [void]$e.Wait(1500)
    $out = ''
    if ($o.IsCompleted) { $out += $o.Result }
    if ($e.IsCompleted) { $out += $e.Result }
    return $out.Trim()
}

function Connect-Address([string]$addr) {
    Log "Connecting to $addr ..."
    $r = Invoke-Adb "connect $addr" 20000
    Log "  $r"
    if ($r -match 'connected to') { return $true }
    Explain-ConnectFail $addr
    return $false
}

# Tells the user WHY an IP connection failed
function Explain-ConnectFail([string]$addr) {
    $parts = $addr -split ':'
    $h = $parts[0]; $port = [int]$parts[1]
    $open = $false
    try {
        $c = New-Object System.Net.Sockets.TcpClient
        $ar = $c.BeginConnect($h, $port, $null, $null)
        $open = $ar.AsyncWaitHandle.WaitOne(3000) -and $c.Connected
        $c.Close()
    } catch { }
    if ($open) {
        Log "  -> Port $port is open but the phone refused adb. With 'Wireless debugging' you must PAIR first: use 'Pair with QR' (same WiFi) or a pairing code."
        return
    }
    $ping = $false
    try { $ping = ((New-Object System.Net.NetworkInformation.Ping).Send($h, 2000).Status -eq 'Success') } catch { }
    if ($ping) {
        Log "  -> Phone found at $h but port $port is closed. Use the port under 'IP address & Port' on the Wireless debugging screen (it changes every time), or plug USB once and click 'USB -> WiFi'."
    } elseif ($h -match '^100\.') {
        Log "  -> Can't reach $h. Tailscale must be ON and logged in to the SAME account on both this PC and the phone."
    } else {
        Log "  -> Can't reach $h. PC and phone must be on the same WiFi. For another country use Tailscale and the phone's 100.x.x.x IP."
    }
}

function Wait-Ui([int]$ms) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ms) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 50 }
}

# Keep saved IP phones connected (runs in the background, never blocks)
function Reconnect-Saved($devs) {
    $script:Tick++
    if (-not $script:Adb -or ($script:Tick % 4) -ne 1) { return }
    foreach ($a in Get-Saved) {
        $d = $devs | Where-Object { $_.Serial -eq $a } | Select-Object -First 1
        if ($d -and $d.State -eq 'device') { continue }
        $prev = $script:Reconn[$a]
        if ($prev -and -not $prev.HasExited) { continue }
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $script:Adb
        $psi.Arguments = "connect $a"
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        try { $script:Reconn[$a] = [System.Diagnostics.Process]::Start($psi) } catch { }
    }
}

# ---------------------------------------------------------------- QR code generator (byte mode, ECC M, v1-10)
$qrSource = @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Text;

public static class PhQr {
    static readonly int[] EccPerBlock = { 0, 10, 16, 26, 18, 24, 16, 18, 22, 22, 26 };
    static readonly int[] NumBlocks   = { 0, 1, 1, 1, 2, 2, 4, 4, 4, 5, 5 };

    static int RawModules(int ver) {
        int r = (16 * ver + 128) * ver + 64;
        if (ver >= 2) { int na = ver / 7 + 2; r -= (25 * na - 10) * na - 55; if (ver >= 7) r -= 36; }
        return r;
    }
    static int DataCodewords(int ver) { return RawModules(ver) / 8 - EccPerBlock[ver] * NumBlocks[ver]; }

    static void AppendBits(List<bool> bits, int val, int len) {
        for (int i = len - 1; i >= 0; i--) bits.Add(((val >> i) & 1) != 0);
    }

    public static bool[,] Encode(string text) {
        byte[] data = Encoding.UTF8.GetBytes(text);
        int ver = 1;
        for (; ver <= 10; ver++) {
            int ccBits0 = ver <= 9 ? 8 : 16;
            if (4 + ccBits0 + data.Length * 8 <= DataCodewords(ver) * 8) break;
        }
        if (ver > 10) throw new ArgumentException("Text too long for QR");
        int cc = ver <= 9 ? 8 : 16;
        List<bool> bits = new List<bool>();
        AppendBits(bits, 4, 4);
        AppendBits(bits, data.Length, cc);
        foreach (byte b in data) AppendBits(bits, b, 8);
        int cap = DataCodewords(ver) * 8;
        AppendBits(bits, 0, Math.Min(4, cap - bits.Count));
        AppendBits(bits, 0, (8 - bits.Count % 8) % 8);
        for (int pad = 0xEC; bits.Count < cap; pad ^= 0xEC ^ 0x11) AppendBits(bits, pad, 8);
        byte[] dataCw = new byte[bits.Count / 8];
        for (int i = 0; i < bits.Count; i++) if (bits[i]) dataCw[i >> 3] |= (byte)(1 << (7 - (i & 7)));

        Qr q = new Qr(ver);
        q.DrawFunction();
        q.DrawCodewords(AddEcc(dataCw, ver));
        int best = 0; long bestP = long.MaxValue;
        for (int m = 0; m < 8; m++) {
            q.ApplyMask(m); q.DrawFormat(m);
            long p = q.Penalty();
            if (p < bestP) { bestP = p; best = m; }
            q.ApplyMask(m);
        }
        q.ApplyMask(best); q.DrawFormat(best);
        return q.M;
    }

    static byte[] AddEcc(byte[] data, int ver) {
        int nb = NumBlocks[ver], ecl = EccPerBlock[ver];
        int raw = RawModules(ver) / 8;
        int nShort = nb - raw % nb;
        int shortLen = raw / nb;
        byte[] div = RsDivisor(ecl);
        List<byte[]> blocks = new List<byte[]>();
        int k = 0;
        for (int i = 0; i < nb; i++) {
            int dl = shortLen - ecl + (i < nShort ? 0 : 1);
            byte[] dat = new byte[dl];
            Array.Copy(data, k, dat, 0, dl); k += dl;
            byte[] ecc = RsRemainder(dat, div);
            byte[] blk = new byte[shortLen + 1];
            Array.Copy(dat, 0, blk, 0, dl);
            Array.Copy(ecc, 0, blk, shortLen + 1 - ecl, ecl);
            blocks.Add(blk);
        }
        byte[] result = new byte[raw];
        int r = 0;
        for (int i = 0; i < shortLen + 1; i++)
            for (int j = 0; j < nb; j++)
                if (i != shortLen - ecl || j >= nShort) result[r++] = blocks[j][i];
        return result;
    }

    static byte[] RsDivisor(int deg) {
        byte[] r = new byte[deg]; r[deg - 1] = 1; int root = 1;
        for (int i = 0; i < deg; i++) {
            for (int j = 0; j < deg; j++) { r[j] = Mul(r[j], root); if (j + 1 < deg) r[j] ^= r[j + 1]; }
            root = Mul(root, 2);
        }
        return r;
    }
    static byte[] RsRemainder(byte[] data, byte[] div) {
        byte[] r = new byte[div.Length];
        foreach (byte b in data) {
            int f = b ^ r[0];
            Array.Copy(r, 1, r, 0, r.Length - 1); r[r.Length - 1] = 0;
            for (int i = 0; i < r.Length; i++) r[i] ^= Mul(div[i], f);
        }
        return r;
    }
    static byte Mul(int x, int y) {
        int z = 0;
        for (int i = 7; i >= 0; i--) { z = (z << 1) ^ ((z >> 7) * 0x11D); z ^= ((y >> i) & 1) * x; }
        return (byte)z;
    }

    public static Bitmap Render(string text, int scale) {
        bool[,] m = Encode(text);
        int n = m.GetLength(0), border = 4;
        int px = (n + border * 2) * scale;
        Bitmap bmp = new Bitmap(px, px);
        using (Graphics g = Graphics.FromImage(bmp)) {
            g.Clear(Color.White);
            for (int y = 0; y < n; y++) for (int x = 0; x < n; x++)
                if (m[y, x]) g.FillRectangle(Brushes.Black, (x + border) * scale, (y + border) * scale, scale, scale);
        }
        return bmp;
    }

    class Qr {
        public int Size; int Ver; public bool[,] M; bool[,] F;
        public Qr(int ver) { Ver = ver; Size = ver * 4 + 17; M = new bool[Size, Size]; F = new bool[Size, Size]; }
        void Set(int x, int y, bool dark) { M[y, x] = dark; F[y, x] = true; }
        static bool Bit(int x, int i) { return ((x >> i) & 1) != 0; }

        public void DrawFunction() {
            for (int i = 0; i < Size; i++) { Set(6, i, i % 2 == 0); Set(i, 6, i % 2 == 0); }
            Finder(3, 3); Finder(Size - 4, 3); Finder(3, Size - 4);
            int[] al = AlignPos(); int n = al.Length;
            for (int i = 0; i < n; i++) for (int j = 0; j < n; j++)
                if (!((i == 0 && j == 0) || (i == 0 && j == n - 1) || (i == n - 1 && j == 0))) Align(al[i], al[j]);
            DrawFormat(0);
            DrawVersion();
        }
        void Finder(int x, int y) {
            for (int dy = -4; dy <= 4; dy++) for (int dx = -4; dx <= 4; dx++) {
                int d = Math.Max(Math.Abs(dx), Math.Abs(dy)); int xx = x + dx, yy = y + dy;
                if (xx >= 0 && xx < Size && yy >= 0 && yy < Size) Set(xx, yy, d != 2 && d != 4);
            }
        }
        void Align(int x, int y) {
            for (int dy = -2; dy <= 2; dy++) for (int dx = -2; dx <= 2; dx++)
                Set(x + dx, y + dy, Math.Max(Math.Abs(dx), Math.Abs(dy)) != 1);
        }
        int[] AlignPos() {
            if (Ver == 1) return new int[0];
            int n = Ver / 7 + 2;
            int step = (Ver * 4 + n * 2 + 1) / (n * 2 - 2) * 2;
            int[] r = new int[n]; r[0] = 6;
            for (int i = n - 1, pos = Size - 7; i >= 1; i--, pos -= step) r[i] = pos;
            return r;
        }
        public void DrawFormat(int mask) {
            int data = mask;   // ECC level M = 00
            int rem = data;
            for (int i = 0; i < 10; i++) rem = (rem << 1) ^ ((rem >> 9) * 0x537);
            int bits = ((data << 10) | rem) ^ 0x5412;
            for (int i = 0; i <= 5; i++) Set(8, i, Bit(bits, i));
            Set(8, 7, Bit(bits, 6)); Set(8, 8, Bit(bits, 7)); Set(7, 8, Bit(bits, 8));
            for (int i = 9; i < 15; i++) Set(14 - i, 8, Bit(bits, i));
            for (int i = 0; i < 8; i++) Set(Size - 1 - i, 8, Bit(bits, i));
            for (int i = 8; i < 15; i++) Set(8, Size - 15 + i, Bit(bits, i));
            Set(8, Size - 8, true);
        }
        void DrawVersion() {
            if (Ver < 7) return;
            int rem = Ver;
            for (int i = 0; i < 12; i++) rem = (rem << 1) ^ ((rem >> 11) * 0x1F25);
            int bits = (Ver << 12) | rem;
            for (int i = 0; i < 18; i++) { bool b = Bit(bits, i); int a = Size - 11 + i % 3, c = i / 3; Set(a, c, b); Set(c, a, b); }
        }
        public void DrawCodewords(byte[] data) {
            int i = 0;
            for (int right = Size - 1; right >= 1; right -= 2) {
                if (right == 6) right = 5;
                for (int vert = 0; vert < Size; vert++) for (int j = 0; j < 2; j++) {
                    int x = right - j; bool up = ((right + 1) & 2) == 0;
                    int y = up ? Size - 1 - vert : vert;
                    if (!F[y, x] && i < data.Length * 8) { M[y, x] = Bit(data[i >> 3], 7 - (i & 7)); i++; }
                }
            }
        }
        public void ApplyMask(int m) {
            for (int y = 0; y < Size; y++) for (int x = 0; x < Size; x++) {
                bool inv;
                switch (m) {
                    case 0: inv = (x + y) % 2 == 0; break;
                    case 1: inv = y % 2 == 0; break;
                    case 2: inv = x % 3 == 0; break;
                    case 3: inv = (x + y) % 3 == 0; break;
                    case 4: inv = (x / 3 + y / 2) % 2 == 0; break;
                    case 5: inv = x * y % 2 + x * y % 3 == 0; break;
                    case 6: inv = (x * y % 2 + x * y % 3) % 2 == 0; break;
                    default: inv = ((x + y) % 2 + x * y % 3) % 2 == 0; break;
                }
                if (!F[y, x] && inv) M[y, x] = !M[y, x];
            }
        }
        public long Penalty() {
            long p = 0; int dark = 0;
            for (int a = 0; a < Size; a++) {
                int runR = 1, runC = 1;
                for (int b = 0; b < Size; b++) {
                    if (M[a, b]) dark++;
                    if (b > 0) {
                        if (M[a, b] == M[a, b - 1]) runR++; else { if (runR >= 5) p += runR - 2; runR = 1; }
                        if (M[b, a] == M[b - 1, a]) runC++; else { if (runC >= 5) p += runC - 2; runC = 1; }
                    }
                }
                if (runR >= 5) p += runR - 2;
                if (runC >= 5) p += runC - 2;
            }
            for (int y = 0; y < Size - 1; y++) for (int x = 0; x < Size - 1; x++) {
                bool c = M[y, x];
                if (c == M[y, x + 1] && c == M[y + 1, x] && c == M[y + 1, x + 1]) p += 3;
            }
            int total = Size * Size;
            int k = (Math.Abs(dark * 20 - total * 10) + total - 1) / total - 1;
            p += k * 10;
            return p;
        }
    }
}
'@
if (-not ('PhQr' -as [type])) { Add-Type -TypeDefinition $qrSource -ReferencedAssemblies System.Drawing -Language CSharp }

# ---------------------------------------------------------------- phone names
function Load-Names {
    $script:Names = @{}
    if (-not (Test-Path $script:NamesFile)) { return }
    foreach ($l in Get-Content $script:NamesFile) {
        $p = $l -split "`t", 2
        if ($p.Count -eq 2 -and $p[0] -and $p[1]) { $script:Names[$p[0]] = $p[1] }
    }
}
function Save-Names {
    $lines = @($script:Names.Keys | Sort-Object | ForEach-Object { "$_`t$($script:Names[$_])" })
    Set-Content -Path $script:NamesFile -Value $lines -Encoding UTF8
}
function Get-DisplayName([string]$serial, [string]$model) {
    if ($script:Names.ContainsKey($serial)) { return $script:Names[$serial] }
    return $model
}

# ---------------------------------------------------------------- background adb tasks
# Kind: 'info' (battery/android, silent) | 'action' (logged) | 'file' (output is a file)
function Start-AdbJob([string]$serial, [string]$argLine, [string]$label, [string]$kind, [string]$outFile) {
    if (-not $script:Adb) { return }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    if ($outFile) {
        # binary output (screenshots) goes straight into a file through cmd
        $psi.FileName = "$env:SystemRoot\System32\cmd.exe"
        $psi.Arguments = '/c ""' + $script:Adb + '" -s "' + $serial + '" ' + $argLine + ' > "' + $outFile + '""'
    } else {
        $psi.FileName = $script:Adb
        $psi.Arguments = "-s `"$serial`" $argLine"
    }
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
        [void]$script:Jobs.Add(@{
            Proc = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync()
            Serial = $serial; Label = $label; Kind = $kind; File = $outFile; Start = [DateTime]::Now
        })
    } catch { Log "Could not run adb: $($_.Exception.Message)" }
}

function Update-Info([string]$serial, [string]$text) {
    $i = $script:Info[$serial]
    if (-not $i) { $i = @{ Warned = $false }; $script:Info[$serial] = $i }
    $i.At = [DateTime]::Now
    if ($text -match 'level:\s*(\d+)') { $i.Level = [int]$Matches[1] }
    $i.Charging = ($text -match '(AC|USB|Wireless) powered:\s*true')
    $ver = ($text -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^\d+(\.\d+)*$' } | Select-Object -Last 1)
    if ($ver) { $i.Android = $ver }
    if ($text -match 'SN=(\S+)') { $i.Hw = $Matches[1] } elseif (-not $i.Hw) { $i.Hw = $serial }
    if ($i.Level -ne $null) {
        if ($i.Level -le 15 -and -not $i.Charging -and -not $i.Warned) {
            $it = Find-Item $serial
            $n = $(if ($it) { $it.Text } else { $serial })
            Log "WARNING: $n battery is $($i.Level)% and not charging!"
            $i.Warned = $true
        }
        if ($i.Level -ge 20 -or $i.Charging) { $i.Warned = $false }
    }
}

function Poll-Jobs {
    foreach ($j in @($script:Jobs)) {
        $timeout = $(if ($j.Kind -eq 'action' -and ($j.Label -like 'Install*' -or $j.Label -like 'Send*')) { 1800 } else { 60 })
        if (-not $j.Proc.HasExited) {
            if (([DateTime]::Now - $j.Start).TotalSeconds -gt $timeout) {
                try { & taskkill.exe /PID $j.Proc.Id /T /F 2>$null | Out-Null } catch { }
                if ($j.Kind -ne 'info') { Log "$(Get-DisplayName $j.Serial $j.Serial): $($j.Label) - timed out" }
                $script:Jobs.Remove($j)
            }
            continue
        }
        $out = ''
        if ($j.Out.Wait(500)) { $out += $j.Out.Result }
        if ($j.Err.Wait(500)) { $out += $j.Err.Result }
        $out = $out.Trim()
        $script:Jobs.Remove($j)
        $it = Find-Item $j.Serial
        $n = $(if ($it) { $it.Text } else { $j.Serial })
        switch ($j.Kind) {
            'info' { Update-Info $j.Serial $out }
            'file' {
                if ((Test-Path $j.File) -and (Get-Item $j.File).Length -gt 1000) { Log "$($n): $($j.Label) saved -> $(Split-Path $j.File -Leaf)" }
                else { Log "$($n): $($j.Label) FAILED"; Remove-Item $j.File -ErrorAction SilentlyContinue }
            }
            default {
                $first = ($out -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 1)
                if (-not $first) { $first = 'done' }
                Log "$($n): $($j.Label) -> $first"
            }
        }
    }
}

# Ask every ready phone for battery + Android version (every 30 s, in the background)
function Request-Info($devs) {
    foreach ($d in $devs) {
        if ($d.State -ne 'device') { continue }
        $i = $script:Info[$d.Serial]
        if ($i -and $i.At -and ([DateTime]::Now - $i.At).TotalSeconds -lt 30) { continue }
        if (@($script:Jobs | Where-Object { $_.Serial -eq $d.Serial -and $_.Kind -eq 'info' }).Count) { continue }
        if (-not $i) { $script:Info[$d.Serial] = @{ Warned = $false; At = [DateTime]::Now } } else { $i.At = [DateTime]::Now }
        Start-AdbJob $d.Serial 'shell "dumpsys battery; getprop ro.build.version.release; echo SN=$(getprop ro.serialno)"' 'info' 'info' $null
    }
}

# ---------------------------------------------------------------- online update
function Get-Online([string]$name) {
    $url = "$UpdateBase/$name" + '?t=' + [DateTime]::UtcNow.Ticks
    $req = [System.Net.HttpWebRequest]::Create($url)
    $req.Timeout = 6000
    $req.ReadWriteTimeout = 15000
    $req.Headers['Cache-Control'] = 'no-cache'
    $resp = $req.GetResponse()
    try {
        $rd = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        return $rd.ReadToEnd()
    } finally { $resp.Close() }
}

function Get-LatestVersion {
    try { return [version]((Get-Online 'version.txt').Trim()) } catch { return $null }
}

# Downloads the new app, checks it, replaces this file. Returns $true when done.
function Install-Update([version]$latest) {
    $code = Get-Online 'PhoneHub.ps1'
    $tmp = Join-Path $env:TEMP ('PhoneHub_' + $latest + '.ps1')
    [System.IO.File]::WriteAllText($tmp, $code, (New-Object System.Text.UTF8Encoding($true)))
    $err = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($tmp, [ref]$null, [ref]$err)
    if ($err.Count -gt 0) { throw "Downloaded file is broken ($($err.Count) errors) - update skipped." }
    if ($code -notmatch "\`$AppVersion = '$([regex]::Escape($latest.ToString()))'") { throw 'Downloaded file has the wrong version - update skipped.' }
    Copy-Item $script:AppFile ($script:AppFile + '.bak') -Force
    Copy-Item $tmp $script:AppFile -Force
    Remove-Item $tmp -ErrorAction SilentlyContinue
    foreach ($bn in @('Start Phone Hub.bat', 'FS REMOTE.bat')) {
        try {
            $bat = Get-Online ($bn -replace ' ', '%20')
            [System.IO.File]::WriteAllText((Join-Path $script:AppDir $bn), $bat, (New-Object System.Text.ASCIIEncoding))
        } catch { }
    }
    return $true
}

if ($Test) {
    Find-Tools
    "version: $AppVersion   online: $(Get-LatestVersion)"
    "scrcpy : $($script:Scrcpy)"
    "adb    : $($script:Adb)"
    Get-Devices | Format-Table -AutoSize | Out-String
    return
}

# ---------------------------------------------------------------- UI  (FS REMOTE dark theme)
$uiHelpers = @'
using System;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public class FsDarkColors : ProfessionalColorTable {
    static Color C(int r, int g, int b) { return Color.FromArgb(r, g, b); }
    public override Color ToolStripDropDownBackground { get { return C(24, 32, 43); } }
    public override Color ImageMarginGradientBegin { get { return C(24, 32, 43); } }
    public override Color ImageMarginGradientMiddle { get { return C(24, 32, 43); } }
    public override Color ImageMarginGradientEnd { get { return C(24, 32, 43); } }
    public override Color MenuBorder { get { return C(43, 57, 73); } }
    public override Color MenuItemBorder { get { return C(31, 90, 82); } }
    public override Color MenuItemSelected { get { return C(23, 49, 47); } }
    public override Color MenuItemSelectedGradientBegin { get { return C(23, 49, 47); } }
    public override Color MenuItemSelectedGradientEnd { get { return C(23, 49, 47); } }
    public override Color SeparatorDark { get { return C(43, 57, 73); } }
    public override Color SeparatorLight { get { return C(24, 32, 43); } }
}

public static class FsWin {
    [DllImport("dwmapi.dll")]
    static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
    public static void DarkTitle(IntPtr hwnd) {
        int on = 1;
        try { DwmSetWindowAttribute(hwnd, 20, ref on, 4); } catch { }
    }
}
'@
if (-not ('FsWin' -as [type])) { Add-Type -TypeDefinition $uiHelpers -ReferencedAssemblies System.Windows.Forms, System.Drawing -Language CSharp }

function C([string]$hex) { return [System.Drawing.ColorTranslator]::FromHtml($hex) }
$Theme = @{
    Bg = (C '#0B0F14'); Side = (C '#10161E'); Card = (C '#121821'); Card2 = (C '#18202B'); Input = (C '#0E131A')
    Line = (C '#1E2836'); Line2 = (C '#2B3949'); Hover = (C '#223041')
    Text = (C '#E6EDF5'); Soft = (C '#C3CEDB'); Muted = (C '#93A1B3'); Dim = (C '#6B7A8D')
    Accent = (C '#2DD4BF'); AccentDk = (C '#04201C'); AccentBg = (C '#17312F'); AccentTx = (C '#5EEAD4'); AccentLine = (C '#1F5A52')
    Warn = (C '#FBBF24'); WarnBg = (C '#2B1D10'); WarnLine = (C '#7A4A12'); Blue = (C '#93B4FF'); Orange = (C '#FDBA74')
}
$dot = ' ' + [string][char]0xB7 + ' '
$FontUI   = New-Object System.Drawing.Font('Segoe UI', 10)
$FontSemi = 'Segoe UI Semibold'
$IconFont = $(if (@((New-Object System.Drawing.Text.InstalledFontCollection).Families | ForEach-Object { $_.Name }) -contains 'Segoe Fluent Icons') { 'Segoe Fluent Icons' } else { 'Segoe MDL2 Assets' })
$Ico = @{
    Phone = 0xE8EA; Qr = 0xED14; Add = 0xE710; Wifi = 0xE701; Bolt = 0xE945; Settings = 0xE713; Refresh = 0xE72C
    Screen = 0xE7F4; Mic = 0xE720; Camera = 0xE722; Upload = 0xE898; Package = 0xE7B8; Photo = 0xE91B; Link = 0xE71B
    Keyboard = 0xE765; Power = 0xE7E8; Close = 0xE711; Play = 0xE768; Stop = 0xE71A; Download = 0xE896
}

$script:IconCache = @{}
function Icon([int]$code, [int]$size, [System.Drawing.Color]$color) {
    $k = "$code|$size|$($color.ToArgb())"
    if ($script:IconCache.ContainsKey($k)) { return $script:IconCache[$k] }
    $bmp = New-Object System.Drawing.Bitmap(($size + 4), ($size + 4))
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
    $f = New-Object System.Drawing.Font($IconFont, $size, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    $b = New-Object System.Drawing.SolidBrush($color)
    $g.DrawString([string][char]$code, $f, $b, 0, 1)
    $g.Dispose(); $f.Dispose(); $b.Dispose()
    $script:IconCache[$k] = $bmp
    return $bmp
}

# Rounded corners + optional 1px border for panels and labels
$script:Radius = @{}
function Round-Path([System.Drawing.Rectangle]$rc, [int]$r) {
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = [Math]::Max(2, $r * 2)
    $p.AddArc($rc.X, $rc.Y, $d, $d, 180, 90)
    $p.AddArc($rc.Right - $d, $rc.Y, $d, $d, 270, 90)
    $p.AddArc($rc.Right - $d, $rc.Bottom - $d, $d, $d, 0, 90)
    $p.AddArc($rc.X, $rc.Bottom - $d, $d, $d, 90, 90)
    $p.CloseFigure()
    return $p
}
function Apply-Round($ctrl) {
    $i = $script:Radius[$ctrl]
    if (-not $i -or $ctrl.Width -lt 4 -or $ctrl.Height -lt 4) { return }
    $ctrl.Region = New-Object System.Drawing.Region((Round-Path (New-Object System.Drawing.Rectangle(0, 0, $ctrl.Width, $ctrl.Height)) $i.R))
}
function Make-Round($ctrl, [int]$r, $border) {
    $script:Radius[$ctrl] = @{ R = $r; B = $border }
    $ctrl.Add_Resize({ Apply-Round $this })
    $ctrl.Add_Paint({
        $i = $script:Radius[$this]
        if (-not $i -or $i.B -eq $null) { return }
        $_.Graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $pth = Round-Path (New-Object System.Drawing.Rectangle(0, 0, ($this.Width - 1), ($this.Height - 1))) $i.R
        $pen = New-Object System.Drawing.Pen($i.B, 1.5)
        $_.Graphics.DrawPath($pen, $pth); $pen.Dispose(); $pth.Dispose()
    })
    Apply-Round $ctrl
}
function Set-Border($ctrl, $color) {
    $i = $script:Radius[$ctrl]
    if ($i -and $i.B -ne $color) { $i.B = $color; $ctrl.Invalidate() }
}

function New-Label([string]$text, [float]$size, $color, [bool]$semi) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text
    $l.AutoSize = $true
    $l.ForeColor = $color
    $l.BackColor = [System.Drawing.Color]::Transparent
    $l.Font = New-Object System.Drawing.Font($(if ($semi) { $FontSemi } else { 'Segoe UI' }), $size)
    return $l
}

# kind: primary | secondary | ghost | nav | danger
function New-UiButton([string]$text, [string]$kind, [int]$icon, [int]$w, [int]$h) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.FlatStyle = 'Flat'
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    $b.Font = New-Object System.Drawing.Font($FontSemi, 9.5)
    $b.FlatAppearance.BorderSize = 1
    $b.Height = $(if ($h) { $h } else { 40 })
    $b.Margin = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    switch ($kind) {
        'primary' { $b.BackColor = $Theme.Accent; $b.ForeColor = $Theme.AccentDk; $b.FlatAppearance.BorderColor = $Theme.Accent; $b.FlatAppearance.MouseOverBackColor = $Theme.AccentTx }
        'ghost'   { $b.BackColor = $Theme.Side; $b.ForeColor = $Theme.Soft; $b.FlatAppearance.BorderColor = $Theme.Side; $b.FlatAppearance.MouseOverBackColor = $Theme.Card2 }
        'nav'     { $b.BackColor = $Theme.Side; $b.ForeColor = $Theme.Soft; $b.FlatAppearance.BorderColor = $Theme.Side; $b.FlatAppearance.MouseOverBackColor = $Theme.Card2; $b.Font = New-Object System.Drawing.Font('Segoe UI', 10) }
        'danger'  { $b.BackColor = $Theme.WarnBg; $b.ForeColor = $Theme.Warn; $b.FlatAppearance.BorderColor = $Theme.WarnBg; $b.FlatAppearance.MouseOverBackColor = (C '#3A2A12') }
        default   { $b.BackColor = $Theme.Card2; $b.ForeColor = $Theme.Text; $b.FlatAppearance.BorderColor = $Theme.Line2; $b.FlatAppearance.MouseOverBackColor = $Theme.Hover }
    }
    if ($icon) {
        $b.Image = Icon $icon 16 $b.ForeColor
        $b.ImageAlign = 'MiddleLeft'
        $b.TextImageRelation = 'ImageBeforeText'
    }
    if ($kind -eq 'nav') {
        $b.TextAlign = 'MiddleLeft'
        $b.Padding = New-Object System.Windows.Forms.Padding(10, 0, 0, 0)
        $b.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 4)
    } else {
        $b.Padding = New-Object System.Windows.Forms.Padding(8, 0, 10, 0)
    }
    if ($w) { $b.Width = $w } else { $b.AutoSize = $true; $b.AutoSizeMode = 'GrowOnly'; $b.MinimumSize = New-Object System.Drawing.Size(0, $b.Height) }
    return $b
}

# Dark styling for dialogs built elsewhere in the app
function Apply-Theme($ctl) {
    foreach ($c in $ctl.Controls) {
        if ($c -is [System.Windows.Forms.TextBox] -or $c -is [System.Windows.Forms.NumericUpDown] -or $c -is [System.Windows.Forms.ComboBox]) {
            $c.BackColor = $Theme.Input; $c.ForeColor = $Theme.Text
            if ($c -is [System.Windows.Forms.TextBox]) { $c.BorderStyle = 'FixedSingle' }
        } elseif ($c -is [System.Windows.Forms.Button]) {
            $c.FlatStyle = 'Flat'; $c.Cursor = [System.Windows.Forms.Cursors]::Hand
            if ($c.DialogResult -eq 'OK') { $c.BackColor = $Theme.Accent; $c.ForeColor = $Theme.AccentDk; $c.FlatAppearance.BorderColor = $Theme.Accent }
            else { $c.BackColor = $Theme.Card2; $c.ForeColor = $Theme.Text; $c.FlatAppearance.BorderColor = $Theme.Line2 }
        } elseif ($c -is [System.Windows.Forms.Label] -or $c -is [System.Windows.Forms.CheckBox]) {
            $c.ForeColor = $Theme.Text
        }
        if ($c.Controls.Count) { Apply-Theme $c }
    }
}
function Theme-Form($f) {
    $f.BackColor = $Theme.Side
    $f.ForeColor = $Theme.Text
    Apply-Theme $f
    $f.Add_HandleCreated({ [FsWin]::DarkTitle($this.Handle) })
}

# ---- only one copy may run (two copies fight over the same phones and log files)
$script:Mutex = New-Object System.Threading.Mutex($false, 'Local\FS_REMOTE_PhoneHub')
$gotIt = $false
try { $gotIt = $script:Mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $gotIt = $true }
if (-not $gotIt) {
    [void][System.Windows.Forms.MessageBox]::Show('FS REMOTE is already open. Look for it in the taskbar.', 'FS REMOTE', 'OK', 'Information')
    return
}

# ---- main window
$form = New-Object System.Windows.Forms.Form
$form.Text = "FS REMOTE v$AppVersion"
$wa0 = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$form.Size = New-Object System.Drawing.Size([Math]::Min(1320, $wa0.Width - 40), [Math]::Min(860, $wa0.Height - 30))
$form.MinimumSize = New-Object System.Drawing.Size(1000, 640)
$form.StartPosition = 'CenterScreen'
$form.Font = $FontUI
$form.BackColor = $Theme.Bg
$form.ForeColor = $Theme.Text
$form.AllowDrop = $true
$form.Add_HandleCreated({ [FsWin]::DarkTitle($this.Handle) })

# Hidden list: the app's data model (cards below are drawn from it)
$lv = New-Object System.Windows.Forms.ListView
$lv.View = 'Details'
$script:Selected = @{}
function Get-Selected { return @($lv.Items | Where-Object { $script:Selected[$_.Name] }) }

# ---- main area (added first so it fills what the sidebar leaves)
$main = New-Object System.Windows.Forms.Panel
$main.Dock = 'Fill'
$main.BackColor = $Theme.Bg
$main.Padding = New-Object System.Windows.Forms.Padding(28, 22, 28, 18)
$form.Controls.Add($main)

# cards
$flow = New-Object System.Windows.Forms.FlowLayoutPanel
$flow.Dock = 'Fill'
$flow.AutoScroll = $true
$flow.BackColor = $Theme.Bg
$flow.AllowDrop = $true
$flow.Padding = New-Object System.Windows.Forms.Padding(0, 4, 0, 0)
$main.Controls.Add($flow)
$empty = New-Label "No phones yet.`r`nPlug in a phone with USB debugging ON, or click 'Pair with QR'." 11 $Theme.Muted $false
$empty.Margin = New-Object System.Windows.Forms.Padding(4, 24, 0, 0)
$flow.Controls.Add($empty)

# log (bottom)
$sp = New-Object System.Windows.Forms.Panel; $sp.Dock = 'Bottom'; $sp.Height = 14; $main.Controls.Add($sp)
$logPanel = New-Object System.Windows.Forms.Panel
$logPanel.Dock = 'Bottom'
$logPanel.Height = 160
$logPanel.BackColor = $Theme.Input
$logPanel.Padding = New-Object System.Windows.Forms.Padding(16, 10, 10, 10)
Make-Round $logPanel 14 $Theme.Line
$main.Controls.Add($logPanel)
$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.ScrollBars = 'Vertical'
$txtLog.Dock = 'Fill'
$txtLog.BorderStyle = 'None'
$txtLog.BackColor = $Theme.Input
$txtLog.ForeColor = $Theme.Soft
$txtLog.Font = New-Object System.Drawing.Font('Consolas', 9.5)
$logPanel.Controls.Add($txtLog)
$logHead = New-Label 'Activity' 10.5 $Theme.Text $true
$logHead.Dock = 'Top'
$logHead.Padding = New-Object System.Windows.Forms.Padding(0, 0, 0, 6)
$logPanel.Controls.Add($logHead)

# bulk bar (shown when phones are selected)
$bulk = New-Object System.Windows.Forms.FlowLayoutPanel
$bulk.Dock = 'Top'
$bulk.Height = 58
$bulk.BackColor = $Theme.AccentBg
$bulk.Padding = New-Object System.Windows.Forms.Padding(12, 9, 8, 0)
$bulk.WrapContents = $false
$bulk.Visible = $false
Make-Round $bulk 12 $Theme.AccentLine
$bulkLabel = New-Label '0 selected' 10.5 $Theme.AccentTx $true
$bulkLabel.Margin = New-Object System.Windows.Forms.Padding(4, 9, 14, 0)
$bulk.Controls.Add($bulkLabel)
function Add-Bulk([string]$text, [int]$icon, [string]$kind) {
    $b = New-UiButton $text $(if ($kind) { $kind } else { 'secondary' }) $icon 0 38
    if (-not $kind) { $b.BackColor = (C '#0F2421'); $b.FlatAppearance.BorderColor = (C '#0F2421') }
    $bulk.Controls.Add($b)
    return $b
}
$bkApk   = Add-Bulk 'Install APK' $Ico.Package
$bkSend  = Add-Bulk 'Send files' $Ico.Upload
$bkShot  = Add-Bulk 'Screenshot' $Ico.Photo
$bkLink  = Add-Bulk 'Open link' $Ico.Link
$bkType  = Add-Bulk 'Type text' $Ico.Keyboard
$bkMic   = Add-Bulk 'Mic' $Ico.Mic
$bkCam   = Add-Bulk 'Camera' $Ico.Camera
$bkBoot  = Add-Bulk 'Restart' $Ico.Power 'danger'
$bkClear = Add-Bulk 'Clear' $Ico.Close 'ghost'
$bkClear.BackColor = $Theme.AccentBg; $bkClear.FlatAppearance.BorderColor = $Theme.AccentBg
$bulk.Controls.SetChildIndex($bkClear, 1)   # right after "N selected", so it never falls off the edge
$sp = New-Object System.Windows.Forms.Panel; $sp.Dock = 'Top'; $sp.Height = 14; $main.Controls.Add($sp)
$main.Controls.Add($bulk)

# stat tiles
$sp = New-Object System.Windows.Forms.Panel; $sp.Dock = 'Top'; $sp.Height = 16; $main.Controls.Add($sp)
$stats = New-Object System.Windows.Forms.TableLayoutPanel
$stats.Dock = 'Top'
$stats.Height = 92
$stats.ColumnCount = 4
$stats.RowCount = 1
[void]$stats.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
for ($k = 0; $k -lt 4; $k++) { [void]$stats.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 25))) }
$main.Controls.Add($stats)
function New-Stat([string]$caption, $color, [int]$col) {
    $p = New-Object System.Windows.Forms.Panel
    $p.Dock = 'Fill'
    $p.BackColor = $Theme.Card
    $p.Margin = New-Object System.Windows.Forms.Padding($(if ($col -eq 0) { 0 } else { 8 }), 0, $(if ($col -eq 3) { 0 } else { 8 }), 0)
    Make-Round $p 14 $Theme.Line
    $c = New-Label $caption 9.5 $Theme.Muted $false; $c.Location = New-Object System.Drawing.Point(18, 14)
    $v = New-Label '0' 20 $color $true; $v.Location = New-Object System.Drawing.Point(16, 36)
    $p.Controls.Add($c); $p.Controls.Add($v)
    $stats.Controls.Add($p, $col, 0)
    return $v
}
$statConn  = New-Stat 'Connected' $Theme.Text 0
$statRun   = New-Stat 'On screen' $Theme.AccentTx 1
$statLow   = New-Stat 'Low battery' $Theme.Warn 2
$statMedia = New-Stat 'Mic / camera on' $Theme.Text 3

# header
$sp = New-Object System.Windows.Forms.Panel; $sp.Dock = 'Top'; $sp.Height = 16; $main.Controls.Add($sp)
$header = New-Object System.Windows.Forms.Panel
$header.Dock = 'Top'
$header.Height = 64
$main.Controls.Add($header)
$hTitle = New-Label 'Devices' 20 $Theme.Text $true
$hTitle.Location = New-Object System.Drawing.Point(0, 0)
$hSub = New-Label 'Looking for phones...' 10 $Theme.Muted $false
$hSub.Location = New-Object System.Drawing.Point(3, 40)
$header.Controls.Add($hTitle); $header.Controls.Add($hSub)
$hButtons = New-Object System.Windows.Forms.FlowLayoutPanel
$hButtons.Dock = 'Right'
$hButtons.AutoSize = $true
$hButtons.WrapContents = $false
$hButtons.Padding = New-Object System.Windows.Forms.Padding(0, 10, 0, 0)
$header.Controls.Add($hButtons)
$btnStartAll = New-UiButton 'Start all' 'secondary' $Ico.Play 0 42
$btnStopAll  = New-UiButton 'Stop all' 'secondary' $Ico.Stop 0 42
$btnQr2      = New-UiButton 'Pair with QR' 'primary' $Ico.Qr 0 42
$btnQr2.Margin = New-Object System.Windows.Forms.Padding(0)
$hButtons.Controls.Add($btnStartAll); $hButtons.Controls.Add($btnStopAll); $hButtons.Controls.Add($btnQr2)
# kept for the old wiring; work on the selected phones
$btnStartSel = New-UiButton 'Start selected' 'secondary' 0 0 0
$btnStopSel  = New-UiButton 'Stop selected' 'secondary' 0 0 0

# ---- sidebar
$side = New-Object System.Windows.Forms.Panel
$side.Dock = 'Left'
$side.Width = 236
$side.BackColor = $Theme.Side
$side.Padding = New-Object System.Windows.Forms.Padding(16, 20, 16, 16)
$form.Controls.Add($side)

$sideBottom = New-Object System.Windows.Forms.Panel
$sideBottom.Dock = 'Bottom'
$sideBottom.Height = 150
$sideBottom.BackColor = $Theme.Card
Make-Round $sideBottom 12 $Theme.Line
$side.Controls.Add($sideBottom)
$lblVer = New-Label "FS REMOTE v$AppVersion" 9.5 $Theme.Text $true
$lblVer.Location = New-Object System.Drawing.Point(14, 12)
$lblTool = New-Label '' 9 $Theme.Muted $false
$lblTool.AutoSize = $false
$lblTool.Location = New-Object System.Drawing.Point(14, 34)
$lblTool.Size = New-Object System.Drawing.Size(176, 20)
$btnUpdate = New-UiButton 'Check for update' 'secondary' $Ico.Download 176 36
$btnUpdate.Location = New-Object System.Drawing.Point(14, 60)
$btnInstall = New-UiButton 'Install scrcpy' 'primary' $Ico.Download 176 36
$btnInstall.Location = New-Object System.Drawing.Point(14, 102)
$sideBottom.Controls.AddRange(@($lblVer, $lblTool, $btnUpdate, $btnInstall))

$nav = New-Object System.Windows.Forms.FlowLayoutPanel
$nav.Dock = 'Fill'
$nav.FlowDirection = 'TopDown'
$nav.WrapContents = $false
$nav.BackColor = $Theme.Side
$side.Controls.Add($nav)
$nav.BringToFront()   # Fill must be laid out last

$logo = New-Object System.Windows.Forms.Panel
$logo.Size = New-Object System.Drawing.Size(204, 52)
$logo.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 22)
$mark = New-Label 'FS' 12 $Theme.AccentDk $true
$mark.AutoSize = $false
$mark.Size = New-Object System.Drawing.Size(42, 42)
$mark.TextAlign = 'MiddleCenter'
$mark.BackColor = $Theme.Accent
$mark.Location = New-Object System.Drawing.Point(2, 4)
Make-Round $mark 10 $null
$brand = New-Label 'FS REMOTE' 13 $Theme.Text $true
$brand.Location = New-Object System.Drawing.Point(52, 3)
$tag = New-Label 'Phone control center' 8.5 $Theme.Muted $false
$tag.Location = New-Object System.Drawing.Point(54, 28)
$logo.Controls.AddRange(@($mark, $brand, $tag))
$nav.Controls.Add($logo)

function Add-Nav([string]$text, [int]$icon) {
    $b = New-UiButton $text 'nav' $icon 204 44
    $nav.Controls.Add($b)
    return $b
}
$navDevices = Add-Nav '  Devices' $Ico.Phone
$navDevices.BackColor = $Theme.AccentBg; $navDevices.ForeColor = $Theme.AccentTx; $navDevices.FlatAppearance.BorderColor = $Theme.AccentBg
$navDevices.Image = Icon $Ico.Phone 16 $Theme.AccentTx
$btnQr      = Add-Nav '  Pair with QR' $Ico.Qr
$btnAddIp   = Add-Nav '  Add by IP' $Ico.Add
$btnToWifi  = Add-Nav '  USB to WiFi' $Ico.Wifi
$btnActions = Add-Nav '  More actions' $Ico.Bolt
$btnSettings = Add-Nav '  Settings' $Ico.Settings
$btnRefresh = Add-Nav '  Refresh' $Ico.Refresh

# ---- settings window (the options live here)
$settingsForm = New-Object System.Windows.Forms.Form
$settingsForm.Text = 'FS REMOTE settings'
$settingsForm.ClientSize = New-Object System.Drawing.Size(440, 380)
$settingsForm.StartPosition = 'CenterParent'
$settingsForm.FormBorderStyle = 'FixedDialog'
$settingsForm.MaximizeBox = $false; $settingsForm.MinimizeBox = $false
$settingsForm.Font = $FontUI
$sTitle = New-Label 'Settings' 15 $Theme.Text $true; $sTitle.Location = New-Object System.Drawing.Point(22, 16)
$sHint = New-Label 'Changes apply to phones you start after this.' 9.5 $Theme.Muted $false; $sHint.Location = New-Object System.Drawing.Point(24, 50)
$settingsForm.Controls.AddRange(@($sTitle, $sHint))
function New-Chk([string]$text, [int]$y, [bool]$checked) {
    $c = New-Object System.Windows.Forms.CheckBox
    $c.Text = $text
    $c.Checked = $checked
    $c.AutoSize = $true
    $c.Location = New-Object System.Drawing.Point(24, $y)
    $c.Font = New-Object System.Drawing.Font('Segoe UI', 10.5)
    $settingsForm.Controls.Add($c)
    return $c
}
$chkAuto   = New-Chk 'Open new phones automatically' 86 $true
$chkScreen = New-Chk 'Turn the phone screen off while mirroring' 118 $false
$chkAwake  = New-Chk 'Keep phones awake' 150 $true
$chkTop    = New-Chk 'Phone windows always on top' 182 $false
$chkAudio  = New-Chk 'Play phone sound on this PC' 214 $false
$chkTile   = New-Chk 'Place phone windows side by side' 246 $true
$lblMax = New-Label 'Picture size (0 = full quality)' 10.5 $Theme.Text $false
$lblMax.Location = New-Object System.Drawing.Point(24, 286)
$numMax = New-Object System.Windows.Forms.NumericUpDown
$numMax.Minimum = 0; $numMax.Maximum = 4096; $numMax.Increment = 64; $numMax.Value = 1024
$numMax.Location = New-Object System.Drawing.Point(250, 283)
$numMax.Size = New-Object System.Drawing.Size(90, 26)
$sOk = New-Object System.Windows.Forms.Button
$sOk.Text = 'Done'; $sOk.DialogResult = 'OK'
$sOk.Location = New-Object System.Drawing.Point(318, 330); $sOk.Size = New-Object System.Drawing.Size(100, 36)
$settingsForm.AcceptButton = $sOk
$settingsForm.Controls.AddRange(@($lblMax, $numMax, $sOk))
Theme-Form $settingsForm
$sHint.ForeColor = $Theme.Muted

# ---- phone cards
$script:Cards = @{}
$script:ForceTargets = $null

function Card-Of($ctrl) {
    $c = $ctrl
    while ($c -and -not ($c.Tag -is [string] -and $script:Cards.ContainsKey($c.Tag))) { $c = $c.Parent }
    return $c
}
function With-Phone([string]$serial, [scriptblock]$sb) {
    $it = Find-Item $serial
    if (-not $it) { return }
    $script:ForceTargets = @($it)
    try { & $sb } finally { $script:ForceTargets = $null }
}

function New-CardButton([string]$text, [int]$icon, [int]$x) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.Tag = $icon
    $b.FlatStyle = 'Flat'
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    $b.Font = New-Object System.Drawing.Font('Segoe UI', 8.5)
    $b.Size = New-Object System.Drawing.Size(70, 58)
    $b.Location = New-Object System.Drawing.Point($x, 140)
    $b.TextImageRelation = 'ImageAboveText'
    $b.FlatAppearance.BorderSize = 1
    $b.Padding = New-Object System.Windows.Forms.Padding(0, 4, 0, 2)
    return $b
}
function Style-CardButton($b, [bool]$on, [bool]$off) {
    if ($off)    { $bg = $Theme.Card;     $fg = (C '#4B5766'); $bd = $Theme.Line }
    elseif ($on) { $bg = $Theme.AccentBg; $fg = $Theme.AccentTx;   $bd = $Theme.AccentLine }
    else         { $bg = $Theme.Card2;    $fg = $Theme.Soft;       $bd = $Theme.Line2 }
    if ($b.BackColor -ne $bg) { $b.BackColor = $bg; $b.FlatAppearance.MouseOverBackColor = $(if ($on) { $Theme.AccentLine } else { $Theme.Hover }) }
    if ($b.ForeColor -ne $fg) { $b.ForeColor = $fg; $b.Image = Icon ([int]$b.Tag) 20 $fg }
    $b.FlatAppearance.BorderColor = $bd
    $b.Enabled = -not $off
}

function New-Card([string]$serial) {
    $p = New-Object System.Windows.Forms.Panel
    $p.Size = New-Object System.Drawing.Size(336, 214)
    $p.Margin = New-Object System.Windows.Forms.Padding(0, 0, 16, 16)
    $p.BackColor = $Theme.Card
    $p.Tag = $serial
    $p.AllowDrop = $true
    $p.Cursor = [System.Windows.Forms.Cursors]::Hand
    Make-Round $p 16 $Theme.Line

    $chk = New-Object System.Windows.Forms.CheckBox
    $chk.Location = New-Object System.Drawing.Point(18, 20)
    $chk.Size = New-Object System.Drawing.Size(18, 18)
    $chk.BackColor = $Theme.Card
    $chk.Add_CheckedChanged({
        $card = Card-Of $this
        if ($this.Checked) { $script:Selected[$card.Tag] = $true } else { $script:Selected.Remove($card.Tag) }
        Update-Selection
    })

    $name = New-Label '' 12 $Theme.Text $true
    $name.AutoSize = $false; $name.AutoEllipsis = $true
    $name.Location = New-Object System.Drawing.Point(44, 13); $name.Size = New-Object System.Drawing.Size(186, 26)
    $sub = New-Label '' 8.5 $Theme.Muted $false
    $sub.Font = New-Object System.Drawing.Font('Consolas', 8.5)
    $sub.AutoSize = $false; $sub.AutoEllipsis = $true
    $sub.Location = New-Object System.Drawing.Point(45, 40); $sub.Size = New-Object System.Drawing.Size(272, 18)

    $chip = New-Label '' 8.5 $Theme.Blue $true
    $chip.AutoSize = $false
    $chip.TextAlign = 'MiddleCenter'
    $chip.BackColor = $Theme.Card2
    $chip.Location = New-Object System.Drawing.Point(232, 14); $chip.Size = New-Object System.Drawing.Size(88, 24)
    Make-Round $chip 12 $null

    $barBg = New-Object System.Windows.Forms.Panel
    $barBg.BackColor = $Theme.Line
    $barBg.Location = New-Object System.Drawing.Point(18, 78); $barBg.Size = New-Object System.Drawing.Size(240, 8)
    Make-Round $barBg 4 $null
    $bar = New-Object System.Windows.Forms.Panel
    $bar.BackColor = $Theme.Accent
    $bar.Location = New-Object System.Drawing.Point(0, 0); $bar.Size = New-Object System.Drawing.Size(0, 8)
    $barBg.Controls.Add($bar)
    $batt = New-Label '' 10 $Theme.Text $true
    $batt.AutoSize = $false; $batt.TextAlign = 'MiddleRight'
    $batt.Location = New-Object System.Drawing.Point(258, 70); $batt.Size = New-Object System.Drawing.Size(62, 22)

    $status = New-Label '' 8.5 $Theme.AccentTx $true
    $status.AutoSize = $false; $status.TextAlign = 'MiddleCenter'
    $status.Location = New-Object System.Drawing.Point(18, 102); $status.Size = New-Object System.Drawing.Size(116, 24)
    Make-Round $status 12 $null
    $meta = New-Label '' 9 $Theme.Muted $false
    $meta.Location = New-Object System.Drawing.Point(142, 105)

    $bScr = New-CardButton 'Screen' $Ico.Screen 18
    $bMic = New-CardButton 'Mic' $Ico.Mic 96
    $bCam = New-CardButton 'Camera' $Ico.Camera 174
    $bFil = New-CardButton 'Files' $Ico.Upload 252

    $bScr.Add_Click({
        $s = (Card-Of $this).Tag; $it = Find-Item $s
        if ($script:Running.ContainsKey($s)) { Stop-Items @($it) } else { Start-Items @($it) }
    })
    $bMic.Add_Click({ $s = (Card-Of $this).Tag; With-Phone $s { Toggle-Mic } })
    $bCam.Add_Click({
        $s = (Card-Of $this).Tag
        if ($script:Extra.ContainsKey("$s|cam")) { Stop-Extra "$s|cam" } else { Start-Extra (Find-Item $s) 'front' }
        Refresh-List
    })
    $bFil.Add_Click({
        $s = (Card-Of $this).Tag
        $dlg = New-Object System.Windows.Forms.OpenFileDialog
        $dlg.Multiselect = $true
        $dlg.Title = 'Send files to this phone (Download folder; APKs install)'
        if ($dlg.ShowDialog($form) -eq 'OK') { $files = $dlg.FileNames; With-Phone $s { Handle-Files $files } }
    })

    $p.Controls.AddRange(@($chk, $name, $sub, $chip, $barBg, $batt, $status, $meta, $bScr, $bMic, $bCam, $bFil))

    # click = select, double-click = screen on/off, right-click = menu, drop = send to this phone
    $p.Add_Click({ $c = $script:Cards[$this.Tag]; $c.Check.Checked = -not $c.Check.Checked })
    $p.Add_DoubleClick({
        $s = $this.Tag; $it = Find-Item $s
        if ($script:Running.ContainsKey($s)) { Stop-Items @($it) } else { Start-Items @($it) }
    })
    foreach ($c in @($p, $name, $sub, $chip, $status, $meta, $batt)) { $c.ContextMenuStrip = $menu }
    $p.Add_DragEnter({ if ($_.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) { $_.Effect = 'Copy' } })
    $p.Add_DragDrop({
        $files = @($_.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop))
        $s = $this.Tag
        if ($files.Count) { With-Phone $s { Handle-Files $files } }
    })

    return @{ Panel = $p; Check = $chk; Name = $name; Sub = $sub; Chip = $chip; Bar = $bar; Batt = $batt; Status = $status; Meta = $meta; Screen = $bScr; Mic = $bMic; Cam = $bCam; Files = $bFil }
}

function Update-Selection {
    $n = @(Get-Selected).Count
    $bulk.Visible = ($n -gt 0)
    $bulkLabel.Text = "$n selected"
    foreach ($s in $script:Cards.Keys) {
        $c = $script:Cards[$s]
        $inf = $script:Info[$s]
        $col = $(if ($script:Selected[$s]) { $Theme.Accent } elseif ($inf -and $inf.Warned) { $Theme.WarnLine } else { $Theme.Line })
        Set-Border $c.Panel $col
    }
}

function Update-Cards {
    $flow.SuspendLayout()
    $present = @{}
    foreach ($it in $lv.Items) {
        $s = $it.Name
        $present[$s] = $true
        $c = $script:Cards[$s]
        if (-not $c) { $c = New-Card $s; $script:Cards[$s] = $c; $flow.Controls.Add($c.Panel) }
        $d = $it.Tag
        $state = $(if ($d) { $d.State } else { 'saved' })
        $ready = ($state -eq 'device')
        $inf = $script:Info[$s]

        if ($c.Name.Text -ne $it.Text) { $c.Name.Text = $it.Text }
        $model = $(if ($d -and $d.Name -and $d.Name -ne $s) { $d.Name + $dot } else { '' })
        $c.Sub.Text = $model + $s

        if (-not (Is-NetSerial $s))           { $c.Chip.Text = 'USB';       $c.Chip.ForeColor = $Theme.AccentTx }
        elseif ($s -match '_adb-tls-connect') { $c.Chip.Text = 'WiFi - QR'; $c.Chip.ForeColor = $Theme.Blue }
        elseif ($s -match '^100\.')           { $c.Chip.Text = 'Internet';  $c.Chip.ForeColor = $Theme.Orange }
        else                                  { $c.Chip.Text = 'WiFi';      $c.Chip.ForeColor = $Theme.Blue }

        if ($ready -and $inf -and $inf.Level -ne $null) {
            $low = ($inf.Level -le 15 -and -not $inf.Charging)
            $c.Bar.Width = [int](240 * [Math]::Min(100, $inf.Level) / 100)
            $c.Bar.BackColor = $(if ($low) { $Theme.Warn } else { $Theme.Accent })
            $c.Batt.Text = "$($inf.Level)%"
            $c.Batt.ForeColor = $(if ($low) { $Theme.Warn } else { $Theme.Text })
            $c.Meta.Text = "Android $($inf.Android)" + $(if ($inf.Charging) { $dot + 'charging' } else { '' })
        } else {
            $c.Bar.Width = 0; $c.Batt.Text = '-'; $c.Batt.ForeColor = $Theme.Dim
            $c.Meta.Text = $(if ($inf -and $inf.Android) { "Android $($inf.Android)" } else { '' })
        }

        $onScreen = $script:Running.ContainsKey($s)
        if ($onScreen)                      { $c.Status.Text = 'On screen';    $c.Status.BackColor = $Theme.AccentBg; $c.Status.ForeColor = $Theme.AccentTx }
        elseif ($ready)                     { $c.Status.Text = 'Ready';        $c.Status.BackColor = (C '#1B2433'); $c.Status.ForeColor = $Theme.Soft }
        elseif ($state -eq 'unauthorized')  { $c.Status.Text = 'Tap Allow';    $c.Status.BackColor = $Theme.WarnBg; $c.Status.ForeColor = $Theme.Warn }
        else                                { $c.Status.Text = 'Reconnecting'; $c.Status.BackColor = $Theme.Line; $c.Status.ForeColor = $Theme.Muted }

        Style-CardButton $c.Screen $onScreen (-not $ready)
        Style-CardButton $c.Mic $script:Extra.ContainsKey("$s|mic") (-not $ready)
        Style-CardButton $c.Cam $script:Extra.ContainsKey("$s|cam") (-not $ready)
        Style-CardButton $c.Files $false (-not $ready)

        $want = [bool]$script:Selected[$s]
        if ($c.Check.Checked -ne $want) { $c.Check.Checked = $want }
    }
    foreach ($s in @($script:Cards.Keys)) {
        if (-not $present[$s]) {
            $flow.Controls.Remove($script:Cards[$s].Panel)
            $script:Cards[$s].Panel.Dispose()
            $script:Cards.Remove($s)
            $script:Selected.Remove($s)
        }
    }
    $empty.Visible = ($lv.Items.Count -eq 0)
    $flow.ResumeLayout()

    # header + stat tiles
    $total = $lv.Items.Count
    $conn = @($lv.Items | Where-Object { $_.Tag -and $_.Tag.State -eq 'device' }).Count
    $low = @($script:Info.Values | Where-Object { $_.Warned }).Count
    $statConn.Text = "$conn / $total"
    $statRun.Text = "$($script:Running.Count)"
    $statLow.Text = "$low"
    $statMedia.Text = "$($script:Extra.Count)"
    $hSub.Text = "$total phone(s)" + $dot + "$($script:Running.Count) on screen" + $dot + 'drop files on a phone card to send them'
    Update-Selection
}

# bulk bar wiring
$bkApk.Add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Filter = 'Android apps (*.apk)|*.apk'; $dlg.Multiselect = $true
    if ($dlg.ShowDialog($form) -eq 'OK') { Install-Apks $dlg.FileNames }
})
$bkSend.Add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Multiselect = $true; $dlg.Title = 'Files to send (Download folder; APKs install)'
    if ($dlg.ShowDialog($form) -eq 'OK') { Handle-Files $dlg.FileNames }
})
$bkShot.Add_Click({ Take-Screenshots })
$bkLink.Add_Click({ Open-Link })
$bkType.Add_Click({ Send-Text })
$bkMic.Add_Click({ Toggle-Mic })
$bkCam.Add_Click({ Open-Camera 'front' })
$bkBoot.Add_Click({ Restart-Phones })
$bkClear.Add_Click({ $script:Selected = @{}; Update-Cards })
$btnQr2.Add_Click({ Show-QrDialog })
$btnSettings.Add_Click({ [void]$settingsForm.ShowDialog($form) })
$flow.Add_DragEnter({ if ($_.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) { $_.Effect = 'Copy' } })
$flow.Add_DragDrop({ $files = @($_.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop)); if ($files.Count) { Handle-Files $files } })

# ---------------------------------------------------------------- logic
function Log([string]$msg) {
    $txtLog.AppendText(('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $msg) + "`r`n")
}

function Update-ToolStatus {
    if ($script:Scrcpy) {
        $lblTool.Text = 'Engine ready (scrcpy)'
        $lblTool.ForeColor = $Theme.AccentTx
        $btnInstall.Visible = $false
        $sideBottom.Height = 110
    } else {
        $lblTool.Text = 'scrcpy not installed'
        $lblTool.ForeColor = $Theme.Warn
        $btnInstall.Visible = $true
        $sideBottom.Height = 150
    }
}

function Get-FreeSlot {
    $used = @($script:Running.Values | ForEach-Object { $_.Slot })
    $i = 0
    while ($used -contains $i) { $i++ }
    return $i
}

function Start-Phone([string]$serial, [string]$name) {
    if (-not $script:Scrcpy) { Log "scrcpy not found. Click 'Install scrcpy' first."; return }
    if ($script:Running.ContainsKey($serial)) { return }

    $safeName = ($name -replace '[^A-Za-z0-9 ._-]', '')
    $opts = New-Object System.Collections.Generic.List[string]
    $opts.Add('-s'); $opts.Add($serial)
    $opts.Add("--window-title=$safeName ($serial)")

    $slot = Get-FreeSlot
    if ($chkTile.Checked) {
        $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
        $h = $wa.Height - 60
        $w = [int]($h * 0.47)
        $cols = [Math]::Max(1, [int][Math]::Floor($wa.Width / ($w + 8)))
        $x = $wa.X + 8 + ($slot % $cols) * ($w + 8)
        $y = $wa.Y + 32 + [int][Math]::Floor($slot / $cols) * 36
        $opts.Add("--window-x=$x"); $opts.Add("--window-y=$y"); $opts.Add("--window-height=$h")
    }
    $max = [int]$numMax.Value
    if (Is-NetSerial $serial) {
        # over WiFi / internet: smaller picture + lower bitrate = less lag
        if ($max -eq 0 -or $max -gt 800) { $max = 800 }
        $opts.Add('--video-bit-rate=2M')
    }
    if ($max -gt 0) { $opts.Add("--max-size=$max") }
    if ($chkScreen.Checked)  { $opts.Add('--turn-screen-off') }
    if ($chkAwake.Checked)   { $opts.Add('--stay-awake') }
    if ($chkTop.Checked)     { $opts.Add('--always-on-top') }
    if (-not $chkAudio.Checked) { $opts.Add('--no-audio') }

    $logFile = Join-Path $script:LogDir (($serial -replace '[^A-Za-z0-9._-]', '_') + '.log')
    try {
        $p = Launch-Scrcpy $opts $logFile
        $script:Running[$serial] = @{ Proc = $p; Slot = $slot; Name = $name; Log = $logFile }
        Log "Started: $name ($serial)"
    } catch {
        Log "Could not start $name : $($_.Exception.Message)"
    }
}

# Starts scrcpy hidden behind cmd so its messages go to a log file
function Launch-Scrcpy($opts, [string]$logFile) {
    $inner = '"' + $script:Scrcpy + '" ' + (($opts | ForEach-Object { '"' + $_ + '"' }) -join ' ') + ' > "' + $logFile + '" 2>&1'
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "$env:SystemRoot\System32\cmd.exe"
    $psi.Arguments = '/c "' + $inner + '"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = Split-Path $script:Scrcpy
    if ($script:Adb) { $psi.EnvironmentVariables['ADB'] = $script:Adb }
    return [System.Diagnostics.Process]::Start($psi)
}

# ---- phone mic and phone camera (extra scrcpy sessions next to the screen window)
$script:Extra = @{}   # "serial|mic" or "serial|cam" -> @{ Proc; Name; Log; Label; Facing }

# Camera sensors are mounted sideways, so the picture needs turning. Saved per phone + camera.
$script:CamRotFile = Join-Path $script:AppDir 'camera-rotation.txt'
$script:CamRot = @{}
if (Test-Path $script:CamRotFile) {
    foreach ($l in Get-Content $script:CamRotFile) { $p = $l -split "`t"; if ($p.Count -eq 2) { $script:CamRot[$p[0]] = [int]$p[1] } }
}
function Get-CamRot([string]$serial, [string]$facing) {
    $hw = $(if ($script:Info[$serial] -and $script:Info[$serial].Hw) { $script:Info[$serial].Hw } else { $serial })
    $k = "$hw|$facing"
    if ($script:CamRot.ContainsKey($k)) { return $script:CamRot[$k] }
    return $(if ($facing -eq 'front') { 270 } else { 90 })
}
function Set-CamRot([string]$serial, [string]$facing, [int]$deg) {
    $hw = $(if ($script:Info[$serial] -and $script:Info[$serial].Hw) { $script:Info[$serial].Hw } else { $serial })
    $script:CamRot["$hw|$facing"] = $deg
    Set-Content -Path $script:CamRotFile -Value @($script:CamRot.Keys | ForEach-Object { "$_`t$($script:CamRot[$_])" })
}

function Start-Extra($it, [string]$kind) {   # kind: mic | back | front
    if (-not $script:Scrcpy) { Log "scrcpy not found. Click 'Install scrcpy' first."; return }
    $serial = $it.Name; $name = $it.Text
    $isMic = ($kind -eq 'mic')
    $key = $serial + $(if ($isMic) { '|mic' } else { '|cam' })
    $need = $(if ($isMic) { 11 } else { 12 })
    $inf = $script:Info[$serial]
    if ($inf -and $inf.Android) {
        $maj = 0; [void][int]::TryParse((($inf.Android -split '\.')[0]), [ref]$maj)
        if ($maj -gt 0 -and $maj -lt $need) { Log "$($name): needs Android $need or newer (this phone has $($inf.Android))"; return }
    }
    if ($script:Extra.ContainsKey($key)) { Stop-Extra $key }

    $safeName = ($name -replace '[^A-Za-z0-9 ._-]', '')
    $opts = New-Object System.Collections.Generic.List[string]
    $opts.Add('-s'); $opts.Add($serial)
    $opts.Add('--no-control')
    if ($isMic) {
        $label = 'Phone mic'
        $opts.Add('--no-video'); $opts.Add('--audio-source=mic')
    } else {
        $label = "Camera ($kind)"
        $opts.Add('--video-source=camera'); $opts.Add("--camera-facing=$kind"); $opts.Add('--no-audio')
        $opts.Add("--capture-orientation=$(Get-CamRot $serial $kind)")
        $opts.Add("--window-title=$safeName - Camera ($kind)")
        if (Is-NetSerial $serial) { $opts.Add('--max-size=800'); $opts.Add('--video-bit-rate=2M') } else { $opts.Add('--max-size=1280') }
    }
    $logFile = Join-Path $script:LogDir (($serial -replace '[^A-Za-z0-9._-]', '_') + "_$kind.log")
    try {
        $p = Launch-Scrcpy $opts $logFile
        $script:Extra[$key] = @{ Proc = $p; Name = $name; Log = $logFile; Label = $label; Facing = $kind }
        Log "Started $($label): $name"
    } catch { Log "Could not start $label : $($_.Exception.Message)" }
}

function Stop-Extra([string]$key) {
    if (-not $script:Extra.ContainsKey($key)) { return }
    $r = $script:Extra[$key]
    if (-not $r.Proc.HasExited) { & taskkill.exe /PID $r.Proc.Id /T /F 2>$null | Out-Null }
    $script:Extra.Remove($key)
    Log "Stopped $($r.Label): $($r.Name)"
}
function Stop-AllExtra { foreach ($k in @($script:Extra.Keys)) { Stop-Extra $k } }

function Stop-Phone([string]$serial) {
    if (-not $script:Running.ContainsKey($serial)) { return }
    $r = $script:Running[$serial]
    if (-not $r.Proc.HasExited) { & taskkill.exe /PID $r.Proc.Id /T /F 2>$null | Out-Null }
    $script:Running.Remove($serial)
    Log "Stopped: $($r.Name) ($serial)"
}

function Find-Item([string]$serial) {
    foreach ($it in $lv.Items) { if ($it.Name -eq $serial) { return $it } }
    return $null
}

function Refresh-List {
    if ($script:Busy) { return }
    $script:Busy = $true
    try {
        if (-not $script:Scrcpy) { Find-Tools; Update-ToolStatus }

        # windows the user closed, or phones that were unplugged
        foreach ($s in @($script:Running.Keys)) {
            $r = $script:Running[$s]
            if ($r.Proc.HasExited) {
                $code = $r.Proc.ExitCode
                $script:Running.Remove($s)
                if ($code -eq 0) { Log "Closed: $($r.Name)" }
                else {
                    Log "$($r.Name) stopped with an error (code $code):"
                    if (Test-Path $r.Log) {
                        Get-Content $r.Log -Tail 4 -ErrorAction SilentlyContinue | ForEach-Object { Log "   $_" }
                    }
                }
            }
        }

        foreach ($k in @($script:Extra.Keys)) {
            $r = $script:Extra[$k]
            if ($r.Proc.HasExited) {
                $code = $r.Proc.ExitCode
                $script:Extra.Remove($k)
                if ($code -eq 0) { Log "Closed $($r.Label): $($r.Name)" }
                else {
                    Log "$($r.Label) on $($r.Name) stopped with an error (code $code):"
                    if (Test-Path $r.Log) { Get-Content $r.Log -Tail 4 -ErrorAction SilentlyContinue | ForEach-Object { Log "   $_" } }
                }
            }
        }

        $devs = @(Get-Devices)
        Reconnect-Saved $devs
        Request-Info $devs
        foreach ($a in Get-Saved) {
            if (-not ($devs | Where-Object { $_.Serial -eq $a })) {
                $devs += [pscustomobject]@{ Serial = $a; State = 'saved'; Name = $a }
            }
        }
        # The same phone can show up twice (USB + WiFi, or QR + IP). Keep one: USB > QR (mDNS) > IP.
        $rawSerials = @($devs | ForEach-Object { $_.Serial })
        $bestBy = @{}
        foreach ($d in $devs) {
            if ($d.State -ne 'device' -or -not $script:Info[$d.Serial]) { continue }
            $hw = $script:Info[$d.Serial].Hw; if (-not $hw) { continue }
            $pr = $(if (-not (Is-NetSerial $d.Serial)) { 0 } elseif ($d.Serial -match '_adb-tls-connect') { 1 } else { 2 })
            if (-not $bestBy.ContainsKey($hw) -or $pr -lt $bestBy[$hw].P) { $bestBy[$hw] = @{ P = $pr; S = $d.Serial } }
        }
        $devs = @($devs | Where-Object {
            $inf = $script:Info[$_.Serial]
            (-not $inf) -or (-not $inf.Hw) -or $_.State -ne 'device' -or $bestBy[$inf.Hw].S -eq $_.Serial -or $script:Running.ContainsKey($_.Serial)
        })

        $seen = @{}
        $lv.BeginUpdate()
        foreach ($d in $devs) {
            $seen[$d.Serial] = $true
            $item = Find-Item $d.Serial
            if (-not $item) {
                $item = New-Object System.Windows.Forms.ListViewItem($d.Name)
                $item.Name = $d.Serial
                [void]$item.SubItems.Add($d.Serial)
                for ($k = 0; $k -lt 4; $k++) { [void]$item.SubItems.Add('') }
                [void]$lv.Items.Add($item)
                if ($d.State -ne 'saved') { Log "Connected: $(Get-DisplayName $d.Serial $d.Name) ($($d.Serial))" }
            }
            if ($d.State -ne 'saved' -or $script:Names.ContainsKey($d.Serial)) { $item.Text = Get-DisplayName $d.Serial $d.Name }
            $item.Tag = $d
            $item.SubItems[2].Text = State-Text $d.State
            $inf = $script:Info[$d.Serial]
            if ($d.State -eq 'device' -and $inf -and $inf.Level -ne $null) {
                $item.SubItems[3].Text = "$($inf.Level)%" + $(if ($inf.Charging) { ' charging' } else { '' })
                $item.SubItems[4].Text = [string]$inf.Android
            } elseif ($d.State -ne 'device') {
                $item.SubItems[3].Text = ''
            }
            $prev = $script:Known[$d.Serial]
            $script:Known[$d.Serial] = $d.State
            if ($d.State -eq 'unauthorized' -and $prev -ne 'unauthorized') {
                Log "$($d.Name): unlock the phone and tap ALLOW on the USB debugging popup"
            }
            # auto-start once we know which phone it is (so duplicates never open twice)
            if ($d.State -ne 'device') { $script:AutoDone.Remove($d.Serial) }
            elseif ($chkAuto.Checked -and -not $script:AutoDone[$d.Serial] -and $script:Info[$d.Serial] -and $script:Info[$d.Serial].Hw) {
                $script:AutoDone[$d.Serial] = $true
                Start-Phone $d.Serial $item.Text
            }
        }
        foreach ($it in @($lv.Items)) {
            if (-not $seen.ContainsKey($it.Name)) {
                if ($rawSerials -notcontains $it.Name) { Log "Disconnected: $($it.Text) ($($it.Name))" }
                $script:Known.Remove($it.Name)
                $lv.Items.Remove($it)
            }
        }
        foreach ($it in $lv.Items) {
            $parts = @()
            if ($script:Running.ContainsKey($it.Name))          { $parts += 'Screen' }
            if ($script:Extra.ContainsKey("$($it.Name)|mic"))   { $parts += 'Mic' }
            if ($script:Extra.ContainsKey("$($it.Name)|cam"))   { $parts += 'Cam' }
            $it.SubItems[5].Text = $(if ($parts.Count) { $parts -join '+' } else { '-' })
            $inf = $script:Info[$it.Name]
            if ($inf -and $inf.Warned) { $it.ForeColor = [System.Drawing.Color]::Firebrick }
            elseif ($script:Running.ContainsKey($it.Name)) { $it.ForeColor = [System.Drawing.Color]::DarkGreen }
            else { $it.ForeColor = [System.Drawing.Color]::Black }
        }
        $lv.EndUpdate()
        Update-Cards
    } finally {
        $script:Busy = $false
    }
}

function Start-Items($items) {
    foreach ($it in @($items)) {
        if ($it.Tag -and $it.Tag.State -eq 'device') { Start-Phone $it.Name $it.Text }
        elseif ($it.Tag) { Log "$($it.Text): not ready ($(State-Text $it.Tag.State))" }
    }
    Refresh-List
}
function Stop-Items($items) {
    foreach ($it in @($items)) { Stop-Phone $it.Name }
    Refresh-List
}

function Show-AddDialog {
    $d = New-Object System.Windows.Forms.Form
    $d.Text = 'Add phone by IP'
    $d.ClientSize = New-Object System.Drawing.Size(450, 250)
    $d.StartPosition = 'CenterParent'
    $d.FormBorderStyle = 'FixedDialog'
    $d.MaximizeBox = $false; $d.MinimizeBox = $false
    $d.Font = $form.Font

    function Add-Lbl($t, $x, $y, $w, $h) {
        $l = New-Object System.Windows.Forms.Label
        $l.Text = $t; $l.Location = New-Object System.Drawing.Point($x, $y); $l.Size = New-Object System.Drawing.Size($w, $h)
        $d.Controls.Add($l)
    }
    function Add-Tb($x, $y, $w) {
        $t = New-Object System.Windows.Forms.TextBox
        $t.Location = New-Object System.Drawing.Point($x, $y); $t.Size = New-Object System.Drawing.Size($w, 24)
        $d.Controls.Add($t); return $t
    }
    Add-Lbl 'Phone address  (IP:port, e.g. 100.101.5.20:5555)' 14 12 420 20
    $tbAddr = Add-Tb 14 34 420
    Add-Lbl "First time with Android 'Wireless debugging'? Fill these from 'Pair device with pairing code'. Otherwise leave empty." 14 74 420 38
    Add-Lbl 'Pair address (IP:port)' 14 116 250 20
    $tbPair = Add-Tb 14 138 250
    Add-Lbl 'Pairing code' 280 116 154 20
    $tbCode = Add-Tb 280 138 154

    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'Connect'; $ok.Location = New-Object System.Drawing.Point(244, 200); $ok.Size = New-Object System.Drawing.Size(92, 32)
    $ok.DialogResult = 'OK'; $d.Controls.Add($ok); $d.AcceptButton = $ok
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Cancel'; $cancel.Location = New-Object System.Drawing.Point(342, 200); $cancel.Size = New-Object System.Drawing.Size(92, 32)
    $cancel.DialogResult = 'Cancel'; $d.Controls.Add($cancel); $d.CancelButton = $cancel

    Theme-Form $d
    if ($d.ShowDialog($form) -ne 'OK') { return }
    $addr = $tbAddr.Text.Trim()
    if (-not $addr) { return }
    if ($addr -notmatch ':\d+$') { $addr += ':5555' }

    $code = $tbCode.Text.Trim()
    if ($code) {
        $pa = $tbPair.Text.Trim()
        if (-not $pa) { Log 'Pair address is missing.'; return }
        Log "Pairing with $pa ..."
        $r = Invoke-Adb "pair $pa $code" 20000
        Log "  $r"
        if ($r -notmatch 'Successfully paired') { Log 'Pairing failed - check the code and try again.'; return }
    }
    if (Connect-Address $addr) {
        Save-Address $addr
        Log "Saved $addr - Phone Hub will reconnect it by itself."
    } else {
        $ans = [System.Windows.Forms.MessageBox]::Show("Could not reach $addr right now.`r`n`r`nSave it anyway? Phone Hub will keep trying in the background.", 'Phone Hub', 'YesNo', 'Question')
        if ($ans -eq 'Yes') { Save-Address $addr; Log "Saved $addr - will keep retrying." }
    }
    Refresh-List
}

# Android 11+ "Pair device with QR code": PC shows a QR, phone scans it, adb finds the phone over mDNS
function New-Secret([int]$len) {
    $chars = 'abcdefghjkmnpqrstuvwxyz23456789'
    $bytes = New-Object byte[] $len
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    return -join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })
}

function Show-QrDialog {
    if (-not $script:Adb) { Log 'adb not found - install scrcpy first.'; return }
    $script:QrSt = @{
        Name = 'phonehub-' + (New-Secret 6); Pass = New-Secret 8
        Phase = 'scan'; Busy = $false; Ip = $null; Before = @(); Deadline = $null; ConnTried = $false
    }

    $d = New-Object System.Windows.Forms.Form
    $d.Text = 'Pair phone with QR code'
    $d.ClientSize = New-Object System.Drawing.Size(420, 560)
    $d.StartPosition = 'CenterParent'
    $d.FormBorderStyle = 'FixedDialog'
    $d.MaximizeBox = $false; $d.MinimizeBox = $false
    $d.Font = $form.Font
    $d.BackColor = [System.Drawing.Color]::White

    $help = New-Object System.Windows.Forms.Label
    $help.Location = New-Object System.Drawing.Point(16, 12)
    $help.Size = New-Object System.Drawing.Size(390, 96)
    $help.Text = "On the phone (Android 11 or newer):`r`n1. Settings > Developer options > Wireless debugging > ON`r`n2. Tap 'Pair device with QR code'`r`n3. Scan this code`r`nPhone and PC must be on the SAME WiFi."
    $d.Controls.Add($help)

    $pic = New-Object System.Windows.Forms.PictureBox
    $pic.Location = New-Object System.Drawing.Point(40, 112)
    $pic.Size = New-Object System.Drawing.Size(340, 340)
    $pic.SizeMode = 'CenterImage'
    $pic.Image = [PhQr]::Render("WIFI:T:ADB;S:$($script:QrSt.Name);P:$($script:QrSt.Pass);;", 8)
    $d.Controls.Add($pic)

    $script:QrStatus = New-Object System.Windows.Forms.Label
    $script:QrStatus.Location = New-Object System.Drawing.Point(16, 460)
    $script:QrStatus.Size = New-Object System.Drawing.Size(390, 50)
    $script:QrStatus.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
    $script:QrStatus.Text = 'Waiting for the phone to scan...'
    $d.Controls.Add($script:QrStatus)

    $close = New-Object System.Windows.Forms.Button
    $close.Text = 'Close'
    $close.Location = New-Object System.Drawing.Point(314, 516)
    $close.Size = New-Object System.Drawing.Size(92, 32)
    $close.DialogResult = 'Cancel'
    $d.Controls.Add($close); $d.CancelButton = $close

    $t = New-Object System.Windows.Forms.Timer
    $t.Interval = 1000
    $t.Add_Tick({
        if ($script:QrSt.Busy -or $script:QrSt.Phase -eq 'done') { return }
        $script:QrSt.Busy = $true
        try {
            if ($script:QrSt.Phase -eq 'scan') {
                $svc = Invoke-Adb 'mdns services' 5000
                foreach ($line in ($svc -split "`r?`n")) {
                    if ($line -match ('^' + [regex]::Escape($script:QrSt.Name) + '\s+_adb-tls-pairing\._tcp\.?\s+(\S+)')) {
                        $addr = $Matches[1]
                        $script:QrStatus.Text = 'Phone scanned the code - pairing...'
                        Log "QR: phone found at $addr, pairing..."
                        $r = Invoke-Adb "pair $addr $($script:QrSt.Pass)" 20000
                        Log "  $r"
                        if ($r -match 'Successfully paired') {
                            $script:QrSt.Ip = ($addr -split ':')[0]
                            $script:QrSt.Before = @(Get-Devices | ForEach-Object { $_.Serial })
                            $script:QrSt.Deadline = [DateTime]::Now.AddSeconds(20)
                            $script:QrSt.Phase = 'connect'
                            $script:QrStatus.Text = 'Paired! Connecting...'
                        } else {
                            $script:QrStatus.Text = 'Pairing failed. Close this window and try again.'
                            $script:QrStatus.ForeColor = $Theme.Warn
                            $script:QrSt.Phase = 'done'
                        }
                        break
                    }
                }
            } elseif ($script:QrSt.Phase -eq 'connect') {
                $new = @(Get-Devices | Where-Object { $_.State -eq 'device' -and $script:QrSt.Before -notcontains $_.Serial })
                if ($new.Count) {
                    $script:QrSt.Phase = 'done'
                    $script:QrStatus.Text = "Connected: $($new[0].Name). You can close this window."
                    $script:QrStatus.ForeColor = $Theme.AccentTx
                    Log "QR: connected $($new[0].Name) ($($new[0].Serial))"
                    Refresh-List
                    return
                }
                # adb normally connects by itself; after 5 s connect manually
                $left = ($script:QrSt.Deadline - [DateTime]::Now).TotalSeconds
                if ($left -lt 15 -and -not $script:QrSt.ConnTried) {
                    $svc = Invoke-Adb 'mdns services' 5000
                    foreach ($line in ($svc -split "`r?`n")) {
                        if ($line -match '_adb-tls-connect\._tcp\.?\s+(\d+\.\d+\.\d+\.\d+):(\d+)' -and $Matches[1] -eq $script:QrSt.Ip) {
                            $script:QrSt.ConnTried = $true
                            [void](Connect-Address "$($Matches[1]):$($Matches[2])")
                            break
                        }
                    }
                }
                if ($left -le 0) {
                    $script:QrSt.Phase = 'done'
                    $script:QrStatus.Text = 'Paired, but could not connect. Turn Wireless debugging OFF and ON on the phone.'
                    $script:QrStatus.ForeColor = $Theme.Warn
                }
            }
        } finally { $script:QrSt.Busy = $false }
    })
    $d.Add_Shown({ $t.Start() })
    $d.Add_FormClosed({ $t.Stop(); $t.Dispose() })
    Theme-Form $d
    $pic.BackColor = [System.Drawing.Color]::White
    $script:QrStatus.ForeColor = $Theme.AccentTx
    [void]$d.ShowDialog($form)
    $t.Stop()
    Refresh-List
}

# Switch a USB phone to network mode so the cable can be removed
function Move-ToWifi {
    $it = (Get-Selected) | Select-Object -First 1
    if (-not $it -or -not $it.Tag -or $it.Tag.State -ne 'device') { Log 'Select a Ready USB phone in the list first.'; return }
    $serial = $it.Name
    if (Is-NetSerial $serial) { Log "$($it.Text) is already on the network."; return }

    $ipOut = Invoke-Adb "-s $serial shell ip -f inet addr show" 8000
    $ips = @([regex]::Matches($ipOut, 'inet (\d+\.\d+\.\d+\.\d+)') | ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -notmatch '^127\.' })
    $ts  = $ips | Where-Object { $_ -match '^100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.' } | Select-Object -First 1
    $lan = $ips | Where-Object { $_ -match '^(192\.168\.|10\.|172\.(1[6-9]|2\d|3[01])\.)' } | Select-Object -First 1
    $ip = $(if ($ts) { $ts } elseif ($lan) { $lan } else { $ips | Select-Object -First 1 })
    if (-not $ip) { Log 'The phone has no network IP. Turn on WiFi (or Tailscale) on the phone.'; return }

    Log "Switching $($it.Text) to network mode (port 5555)..."
    Log ('  ' + (Invoke-Adb "-s $serial tcpip 5555" 10000))
    Wait-Ui 3000
    $addr = "$($ip):5555"
    if (Connect-Address $addr) {
        Save-Address $addr
        $script:Names[$addr] = $(if ($script:Names.ContainsKey($serial)) { $script:Names[$serial] } else { $it.Text })
        Save-Names
        if ($ts) { Log "Done! Unplug the cable. $addr is a Tailscale IP - works from anywhere in the world." }
        else     { Log "Done! Unplug the cable. $addr works on the same WiFi. For abroad use Tailscale." }
    } else {
        Log 'Could not connect over the network. Is the PC on the same WiFi / Tailscale?'
    }
    Refresh-List
}

# ---------------------------------------------------------------- bulk actions
Add-Type -AssemblyName Microsoft.VisualBasic
function Ask([string]$prompt, [string]$title, [string]$default = '') {
    return [Microsoft.VisualBasic.Interaction]::InputBox($prompt, $title, $default)
}

# Selected ready phones, or ALL ready phones when nothing is selected
function Get-Targets {
    if ($script:ForceTargets) { return @($script:ForceTargets | Where-Object { $_ -and $_.Tag -and $_.Tag.State -eq 'device' }) }
    $sel = @((Get-Selected) | Where-Object { $_.Tag -and $_.Tag.State -eq 'device' })
    if ($sel.Count -eq 0) { $sel = @($lv.Items | Where-Object { $_.Tag -and $_.Tag.State -eq 'device' }) }
    if ($sel.Count -eq 0) { Log 'No ready phones.' }
    return $sel
}
function Target-Text($t) { if ($script:ForceTargets -and $t.Count -eq 1) { return $t[0].Text }; if (@(Get-Selected).Count) { "$($t.Count) selected phone(s)" } else { "ALL $($t.Count) phone(s)" } }

function Install-Apks($files) {
    $t = @(Get-Targets); if (-not $t.Count) { return }
    foreach ($f in $files) {
        Log "Installing $(Split-Path $f -Leaf) on $(Target-Text $t) ..."
        foreach ($it in $t) { Start-AdbJob $it.Name "install -r `"$f`"" "Install $(Split-Path $f -Leaf)" 'action' $null }
    }
}

# Copies files/folders from the PC into the phone's Download folder
function Push-Files($files) {
    $t = @(Get-Targets); if (-not $t.Count) { return }
    foreach ($f in $files) {
        $leaf = Split-Path $f -Leaf
        Log "Sending $leaf to $(Target-Text $t) -> Download folder ..."
        foreach ($it in $t) { Start-AdbJob $it.Name "push `"$f`" /sdcard/Download/" "Send $leaf" 'action' $null }
    }
}

# APKs get installed, everything else is copied to Download
function Handle-Files($files) {
    $files = @($files)
    $apks  = @($files | Where-Object { $_ -like '*.apk' })
    $other = @($files | Where-Object { $_ -notlike '*.apk' })
    if ($apks.Count)  { Install-Apks $apks }
    if ($other.Count) { Push-Files $other }
}

function Toggle-Mic {
    $t = @(Get-Targets); if (-not $t.Count) { return }
    foreach ($it in $t) {
        $key = "$($it.Name)|mic"
        if ($script:Extra.ContainsKey($key)) { Stop-Extra $key } else { Start-Extra $it 'mic' }
    }
    Refresh-List
}
function Open-Camera([string]$facing) {
    $t = @(Get-Targets); if (-not $t.Count) { return }
    foreach ($it in $t) { Start-Extra $it $facing }
    Refresh-List
}
# Turns the open camera by 90 degrees and remembers it for next time
function Rotate-Camera {
    $t = @(Get-Targets); if (-not $t.Count) { return }
    $any = $false
    foreach ($it in $t) {
        $cam = $script:Extra["$($it.Name)|cam"]
        if (-not $cam) { continue }
        $any = $true
        $deg = ((Get-CamRot $it.Name $cam.Facing) + 90) % 360
        Set-CamRot $it.Name $cam.Facing $deg
        Log "$($it.Text): camera ($($cam.Facing)) rotation -> $deg degrees"
        Start-Extra $it $cam.Facing
    }
    if (-not $any) { Log 'Open a phone camera first, then use Rotate camera.' }
    Refresh-List
}

function Stop-Media {
    $t = @(Get-Targets)
    foreach ($it in $t) { Stop-Extra "$($it.Name)|mic"; Stop-Extra "$($it.Name)|cam" }
    Refresh-List
}

function Take-Screenshots {
    $t = @(Get-Targets); if (-not $t.Count) { return }
    if (-not (Test-Path $script:ShotDir)) { New-Item -ItemType Directory -Path $script:ShotDir | Out-Null }
    $stamp = Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'
    Log "Taking screenshots of $(Target-Text $t) -> screenshots folder"
    foreach ($it in $t) {
        $safe = ($it.Text -replace '[^A-Za-z0-9 ._-]', '').Trim(); if (-not $safe) { $safe = 'phone' }
        $file = Join-Path $script:ShotDir "$($stamp)_$safe.png"
        Start-AdbJob $it.Name 'exec-out screencap -p' 'Screenshot' 'file' $file
    }
}

function Send-Shell([string]$cmd, [string]$label) {
    $t = @(Get-Targets); if (-not $t.Count) { return }
    Log "$label on $(Target-Text $t)"
    foreach ($it in $t) { Start-AdbJob $it.Name "shell `"$cmd`"" $label 'action' $null }
}

function Quote-Shell([string]$s) { return "'" + ($s -replace "'", "'\''" -replace '"', '\"') + "'" }

function Send-Text {
    $text = Ask 'Text to type on the phone(s) (English letters, numbers and symbols only):' 'Type text'
    if (-not $text) { return }
    if ($text -match '[^\x20-\x7E]') { Log 'Only English letters/numbers/symbols can be typed this way.'; return }
    Send-Shell ('input text ' + (Quote-Shell ($text -replace ' ', '%s'))) 'Type text'
}

function Open-Link {
    $url = Ask 'Link to open on the phone(s):' 'Open link' 'https://'
    if (-not $url -or $url -eq 'https://') { return }
    if ($url -notmatch '^[a-zA-Z][a-zA-Z0-9+.-]*://') { $url = 'https://' + $url }
    Send-Shell ('am start -a android.intent.action.VIEW -d ' + (Quote-Shell $url)) 'Open link'
}

function Restart-Phones {
    $t = @(Get-Targets); if (-not $t.Count) { return }
    $msg = "Restart $(Target-Text $t)?"
    if (@($t | Where-Object { Is-NetSerial $_.Name }).Count) {
        $msg += "`r`n`r`nWARNING: WiFi/IP phones will NOT come back by themselves after a restart - they need USB once again (USB -> WiFi)."
    }
    if ([System.Windows.Forms.MessageBox]::Show($msg, 'Restart phones', 'YesNo', 'Warning') -ne 'Yes') { return }
    foreach ($it in $t) { Stop-Phone $it.Name; Start-AdbJob $it.Name 'reboot' 'Restart' 'action' $null }
}

function Rename-Phone {
    $it = (Get-Selected) | Select-Object -First 1
    if (-not $it) { Log 'Select a phone first.'; return }
    $model = $(if ($it.Tag) { $it.Tag.Name } else { $it.Name })
    $new = Ask "New name for this phone ($($it.Name)).`r`nLeave empty to use the original name." 'Rename phone' $it.Text
    if ($new -eq $null) { return }
    $new = $new.Trim() -replace "`t", ' '
    if ($new) { $script:Names[$it.Name] = $new } else { $script:Names.Remove($it.Name) }
    Save-Names
    $it.Text = Get-DisplayName $it.Name $model
    Log "Renamed $($it.Name) -> $($it.Text) (window title changes next start)"
}

$actMenu = New-Object System.Windows.Forms.ContextMenuStrip
$actMenu.Renderer = New-Object System.Windows.Forms.ToolStripProfessionalRenderer((New-Object FsDarkColors))
$actMenu.ForeColor = $Theme.Text
$actMenu.Items.Add('Install APK...').Add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Filter = 'Android apps (*.apk)|*.apk'
    $dlg.Multiselect = $true
    if ($dlg.ShowDialog($form) -eq 'OK') { Install-Apks $dlg.FileNames }
})
$actMenu.Items.Add('Send files to phone...').Add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Filter = 'All files (*.*)|*.*'
    $dlg.Multiselect = $true
    $dlg.Title = 'Files to send (they go to the phone''s Download folder)'
    if ($dlg.ShowDialog($form) -eq 'OK') { Handle-Files $dlg.FileNames }
})
[void]$actMenu.Items.Add('-')
$actMenu.Items.Add('Phone mic -> PC  (on / off)').Add_Click({ Toggle-Mic })
$actMenu.Items.Add('Phone camera - back').Add_Click({ Open-Camera 'back' })
$actMenu.Items.Add('Phone camera - front').Add_Click({ Open-Camera 'front' })
$actMenu.Items.Add('Rotate camera 90 degrees').Add_Click({ Rotate-Camera })
$actMenu.Items.Add('Stop mic + camera').Add_Click({ Stop-Media })
[void]$actMenu.Items.Add('-')
$actMenu.Items.Add('Take screenshot').Add_Click({ Take-Screenshots })
$actMenu.Items.Add('Open screenshots folder').Add_Click({
    if (-not (Test-Path $script:ShotDir)) { New-Item -ItemType Directory -Path $script:ShotDir | Out-Null }
    Start-Process explorer.exe $script:ShotDir
})
[void]$actMenu.Items.Add('-')
$actMenu.Items.Add('Open link...').Add_Click({ Open-Link })
$actMenu.Items.Add('Type text...').Add_Click({ Send-Text })
$actMenu.Items.Add('Wake up screen').Add_Click({ Send-Shell 'input keyevent 224' 'Wake up' })
$actMenu.Items.Add('Go to Home screen').Add_Click({ Send-Shell 'input keyevent 3' 'Home' })
[void]$actMenu.Items.Add('-')
$actMenu.Items.Add('Restart phone(s)...').Add_Click({ Restart-Phones })
$btnActions.Add_Click({ $actMenu.Show($btnActions, 0, $btnActions.Height) })

$lv.Add_DragEnter({ if ($_.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) { $_.Effect = 'Copy' } })
$lv.Add_DragDrop({
    $files = @($_.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop))
    if ($files.Count) { Handle-Files $files }
})

# ---------------------------------------------------------------- events
$btnAddIp.Add_Click({ Show-AddDialog })
$btnQr.Add_Click({ Show-QrDialog })
$btnToWifi.Add_Click({ Move-ToWifi })

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$menu.Renderer = New-Object System.Windows.Forms.ToolStripProfessionalRenderer((New-Object FsDarkColors))
$menu.ForeColor = $Theme.Text
# right-click a card: act on it (keep the selection if it is part of it)
$menu.Add_Opening({
    $card = Card-Of $menu.SourceControl
    if ($card -and -not $script:Selected[$card.Tag]) { $script:Selected = @{ $card.Tag = $true }; Update-Cards }
})
$menu.Items.Add('Camera - back').Add_Click({ Open-Camera 'back' })
$menu.Items.Add('Rotate camera 90 degrees').Add_Click({ Rotate-Camera })
$menu.Items.Add('Wake up screen').Add_Click({ Send-Shell 'input keyevent 224' 'Wake up' })
$menu.Items.Add('Restart phone...').Add_Click({ Restart-Phones })
[void]$menu.Items.Add('-')
$menu.Items.Add('Rename phone...').Add_Click({ Rename-Phone })
$miForget = $menu.Items.Add('Forget this IP phone')
$miForget.Add_Click({
    foreach ($it in @((Get-Selected))) {
        if (@(Get-Saved) -contains $it.Name) {
            Stop-Phone $it.Name
            Forget-Address $it.Name
            Invoke-Adb "disconnect $($it.Name)" 5000 | Out-Null
            Log "Forgot $($it.Name)"
        }
    }
    Refresh-List
})
$lv.ContextMenuStrip = $menu
$btnStartAll.Add_Click({ Start-Items $lv.Items })
$btnStopAll.Add_Click({ foreach ($s in @($script:Running.Keys)) { Stop-Phone $s }; Stop-AllExtra; Refresh-List })
$btnStartSel.Add_Click({ Start-Items (Get-Selected) })
$btnStopSel.Add_Click({ Stop-Items (Get-Selected) })
$btnRefresh.Add_Click({ Find-Tools; Update-ToolStatus; Refresh-List })
$lv.Add_DoubleClick({
    $it = (Get-Selected) | Select-Object -First 1
    if (-not $it) { return }
    if ($script:Running.ContainsKey($it.Name)) { Stop-Items $it } else { Start-Items $it }
})
$btnInstall.Add_Click({
    Log 'Opening installer window (winget). Follow it, then this app finds scrcpy by itself.'
    Start-Process powershell.exe -ArgumentList '-NoProfile -NoExit -Command "winget install --id Genymobile.scrcpy -e; Write-Host; Write-Host Done - you can close this window."'
})

function Check-Update([bool]$quiet) {
    $latest = Get-LatestVersion
    if (-not $latest) { if (-not $quiet) { Log 'Update check failed - no internet?' }; return }
    if ($latest -le [version]$AppVersion) { if (-not $quiet) { Log "You have the latest version ($AppVersion)." }; return }
    Log "New version $latest available (you have $AppVersion)."
    $ans = [System.Windows.Forms.MessageBox]::Show("New version $latest is available (you have $AppVersion).`r`n`r`nUpdate now? The app will restart and running phones will close.", 'Phone Hub update', 'YesNo', 'Information')
    if ($ans -ne 'Yes') { return }
    try {
        Install-Update $latest | Out-Null
        Log "Updated to $latest - restarting..."
        foreach ($s in @($script:Running.Keys)) { Stop-Phone $s }
        Stop-AllExtra
        try { $script:Mutex.ReleaseMutex() } catch { }
        Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$($script:AppFile)`""
        $script:Restarting = $true
        $form.Close()
    } catch {
        Log "Update failed: $($_.Exception.Message)"
    }
}
$btnUpdate.Add_Click({ Check-Update $false })

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 2500
$timer.Add_Tick({ Refresh-List })

$jobTimer = New-Object System.Windows.Forms.Timer
$jobTimer.Interval = 700
$jobTimer.Add_Tick({ Poll-Jobs })

$form.Add_Shown({
    Load-Names
    $jobTimer.Start()
    Find-Tools
    Update-ToolStatus
    Log 'Plug in phones with USB debugging ON. Double-click a phone to start/stop it.'
    Refresh-List
    $timer.Start()
    Check-Update $true
})
$form.Add_FormClosing({
    $timer.Stop()
    foreach ($s in @($script:Running.Keys)) { Stop-Phone $s }
    Stop-AllExtra
})

[void]$form.ShowDialog()
