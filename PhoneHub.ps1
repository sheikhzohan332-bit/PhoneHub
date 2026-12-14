# Phone Hub - run many Android phones on your PC over USB (uses scrcpy)
param([switch]$Test)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$AppVersion = '1.1.0'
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
function Is-NetSerial([string]$s) { return ($s -match '^[\d.]+:\d+$') }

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
    return ($r -match 'connected to')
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
    try {
        $bat = Get-Online 'Start%20Phone%20Hub.bat'
        [System.IO.File]::WriteAllText((Join-Path $script:AppDir 'Start Phone Hub.bat'), $bat, (New-Object System.Text.ASCIIEncoding))
    } catch { }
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

# ---------------------------------------------------------------- UI
$form = New-Object System.Windows.Forms.Form
$form.Text = "Phone Hub v$AppVersion - USB phones on PC"
$form.Size = New-Object System.Drawing.Size(820, 620)
$form.MinimumSize = New-Object System.Drawing.Size(700, 500)
$form.StartPosition = 'CenterScreen'
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9.5)

$lblTool = New-Object System.Windows.Forms.Label
$lblTool.Location = New-Object System.Drawing.Point(12, 14)
$lblTool.Size = New-Object System.Drawing.Size(400, 22)
$lblTool.Anchor = 'Top,Left,Right'
$form.Controls.Add($lblTool)

$btnUpdate = New-Object System.Windows.Forms.Button
$btnUpdate.Text = 'Check update'
$btnUpdate.Location = New-Object System.Drawing.Point(432, 9)
$btnUpdate.Size = New-Object System.Drawing.Size(120, 30)
$btnUpdate.Anchor = 'Top,Right'
$form.Controls.Add($btnUpdate)

$btnInstall = New-Object System.Windows.Forms.Button
$btnInstall.Text = 'Install scrcpy'
$btnInstall.Location = New-Object System.Drawing.Point(560, 9)
$btnInstall.Size = New-Object System.Drawing.Size(120, 30)
$btnInstall.Anchor = 'Top,Right'
$form.Controls.Add($btnInstall)

$btnRefresh = New-Object System.Windows.Forms.Button
$btnRefresh.Text = 'Refresh'
$btnRefresh.Location = New-Object System.Drawing.Point(688, 9)
$btnRefresh.Size = New-Object System.Drawing.Size(100, 30)
$btnRefresh.Anchor = 'Top,Right'
$form.Controls.Add($btnRefresh)

$lv = New-Object System.Windows.Forms.ListView
$lv.View = 'Details'
$lv.FullRowSelect = $true
$lv.MultiSelect = $true
$lv.HideSelection = $false
$lv.Location = New-Object System.Drawing.Point(12, 48)
$lv.Size = New-Object System.Drawing.Size(776, 240)
$lv.Anchor = 'Top,Left,Right,Bottom'
[void]$lv.Columns.Add('Phone', 220)
[void]$lv.Columns.Add('Serial', 190)
[void]$lv.Columns.Add('Status', 200)
[void]$lv.Columns.Add('On PC', 120)
$form.Controls.Add($lv)

function New-Btn($text, $x, $y, $w) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.Size = New-Object System.Drawing.Size($w, 32)
    $b.Anchor = 'Bottom,Left'
    $form.Controls.Add($b)
    return $b
}
$btnStartAll = New-Btn 'Start ALL'      12 296 120
$btnStopAll  = New-Btn 'Stop ALL'      140 296 120
$btnStartSel = New-Btn 'Start selected' 276 296 130
$btnStopSel  = New-Btn 'Stop selected'  414 296 130
$btnAddIp    = New-Btn 'Add by IP...'   560 296 110
$btnToWifi   = New-Btn 'USB -> WiFi'    678 296 110

$grp = New-Object System.Windows.Forms.GroupBox
$grp.Text = 'Options (apply to phones started after a change)'
$grp.Location = New-Object System.Drawing.Point(12, 336)
$grp.Size = New-Object System.Drawing.Size(776, 92)
$grp.Anchor = 'Bottom,Left,Right'
$form.Controls.Add($grp)

function New-Chk($text, $x, $y, $checked) {
    $c = New-Object System.Windows.Forms.CheckBox
    $c.Text = $text
    $c.Checked = $checked
    $c.AutoSize = $true
    $c.Location = New-Object System.Drawing.Point($x, $y)
    $grp.Controls.Add($c)
    return $c
}
$chkAuto   = New-Chk 'Auto-start new phones'     14 24 $true
$chkScreen = New-Chk 'Turn phone screen off'    214 24 $false
$chkAwake  = New-Chk 'Keep phone awake'         414 24 $true
$chkTop    = New-Chk 'Always on top'            594 24 $false
$chkAudio  = New-Chk 'Phone sound on PC'         14 56 $false
$chkTile   = New-Chk 'Tile windows side by side' 214 56 $true

$lblMax = New-Object System.Windows.Forms.Label
$lblMax.Text = 'Max size (0 = full):'
$lblMax.AutoSize = $true
$lblMax.Location = New-Object System.Drawing.Point(414, 58)
$grp.Controls.Add($lblMax)
$numMax = New-Object System.Windows.Forms.NumericUpDown
$numMax.Minimum = 0; $numMax.Maximum = 4096; $numMax.Increment = 64; $numMax.Value = 1024
$numMax.Location = New-Object System.Drawing.Point(546, 55)
$numMax.Size = New-Object System.Drawing.Size(80, 24)
$grp.Controls.Add($numMax)

$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.ScrollBars = 'Vertical'
$txtLog.Location = New-Object System.Drawing.Point(12, 436)
$txtLog.Size = New-Object System.Drawing.Size(776, 132)
$txtLog.Anchor = 'Bottom,Left,Right'
$txtLog.Font = New-Object System.Drawing.Font('Consolas', 9)
$form.Controls.Add($txtLog)

# ---------------------------------------------------------------- logic
function Log([string]$msg) {
    $txtLog.AppendText(('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $msg) + "`r`n")
}

function Update-ToolStatus {
    if ($script:Scrcpy) {
        $lblTool.Text = "scrcpy ready: $($script:Scrcpy)"
        $lblTool.ForeColor = [System.Drawing.Color]::DarkGreen
        $btnInstall.Enabled = $false
    } else {
        $lblTool.Text = "scrcpy NOT installed - click 'Install scrcpy' (one time)"
        $lblTool.ForeColor = [System.Drawing.Color]::Firebrick
        $btnInstall.Enabled = $true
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
    $inner = '"' + $script:Scrcpy + '" ' + (($opts | ForEach-Object { '"' + $_ + '"' }) -join ' ') + ' > "' + $logFile + '" 2>&1'

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "$env:SystemRoot\System32\cmd.exe"
    $psi.Arguments = '/c "' + $inner + '"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = Split-Path $script:Scrcpy
    if ($script:Adb) { $psi.EnvironmentVariables['ADB'] = $script:Adb }
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
        $script:Running[$serial] = @{ Proc = $p; Slot = $slot; Name = $name; Log = $logFile }
        Log "Started: $name ($serial)"
    } catch {
        Log "Could not start $name : $($_.Exception.Message)"
    }
}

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

        $devs = @(Get-Devices)
        Reconnect-Saved $devs
        foreach ($a in Get-Saved) {
            if (-not ($devs | Where-Object { $_.Serial -eq $a })) {
                $devs += [pscustomobject]@{ Serial = $a; State = 'saved'; Name = $a }
            }
        }
        $seen = @{}
        $lv.BeginUpdate()
        foreach ($d in $devs) {
            $seen[$d.Serial] = $true
            $item = Find-Item $d.Serial
            if (-not $item) {
                $item = New-Object System.Windows.Forms.ListViewItem($d.Name)
                $item.Name = $d.Serial
                [void]$item.SubItems.Add($d.Serial)
                [void]$item.SubItems.Add('')
                [void]$item.SubItems.Add('')
                [void]$lv.Items.Add($item)
                if ($d.State -ne 'saved') { Log "Connected: $($d.Name) ($($d.Serial))" }
            }
            if ($d.State -ne 'saved') { $item.Text = $d.Name }
            $item.Tag = $d
            $item.SubItems[2].Text = State-Text $d.State
            $prev = $script:Known[$d.Serial]
            $script:Known[$d.Serial] = $d.State
            if ($d.State -eq 'unauthorized' -and $prev -ne 'unauthorized') {
                Log "$($d.Name): unlock the phone and tap ALLOW on the USB debugging popup"
            }
            if ($chkAuto.Checked -and $d.State -eq 'device' -and $prev -ne 'device') {
                Start-Phone $d.Serial $d.Name
            }
        }
        foreach ($it in @($lv.Items)) {
            if (-not $seen.ContainsKey($it.Name)) {
                Log "Disconnected: $($it.Text) ($($it.Name))"
                $script:Known.Remove($it.Name)
                $lv.Items.Remove($it)
            }
        }
        foreach ($it in $lv.Items) {
            $it.SubItems[3].Text = $(if ($script:Running.ContainsKey($it.Name)) { 'Running' } else { '-' })
            $it.ForeColor = $(if ($script:Running.ContainsKey($it.Name)) { [System.Drawing.Color]::DarkGreen } else { [System.Drawing.Color]::Black })
        }
        $lv.EndUpdate()
        $form.Text = "Phone Hub v$AppVersion - $($devs.Count) phone(s) connected, $($script:Running.Count) running"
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

# Switch a USB phone to network mode so the cable can be removed
function Move-ToWifi {
    $it = $lv.SelectedItems | Select-Object -First 1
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
        if ($ts) { Log "Done! Unplug the cable. $addr is a Tailscale IP - works from anywhere in the world." }
        else     { Log "Done! Unplug the cable. $addr works on the same WiFi. For abroad use Tailscale." }
    } else {
        Log 'Could not connect over the network. Is the PC on the same WiFi / Tailscale?'
    }
    Refresh-List
}

# ---------------------------------------------------------------- events
$btnAddIp.Add_Click({ Show-AddDialog })
$btnToWifi.Add_Click({ Move-ToWifi })

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miForget = $menu.Items.Add('Forget this IP phone')
$miForget.Add_Click({
    foreach ($it in @($lv.SelectedItems)) {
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
$btnStopAll.Add_Click({ foreach ($s in @($script:Running.Keys)) { Stop-Phone $s }; Refresh-List })
$btnStartSel.Add_Click({ Start-Items $lv.SelectedItems })
$btnStopSel.Add_Click({ Stop-Items $lv.SelectedItems })
$btnRefresh.Add_Click({ Find-Tools; Update-ToolStatus; Refresh-List })
$lv.Add_DoubleClick({
    $it = $lv.SelectedItems | Select-Object -First 1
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

$form.Add_Shown({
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
})

[void]$form.ShowDialog()
