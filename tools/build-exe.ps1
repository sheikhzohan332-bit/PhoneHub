# Builds "FS REMOTE.exe" (the launcher) using the C# compiler that ships with Windows.
# You only need to run this again if you change tools\launcher.cs - normal app updates don't need it.
$ErrorActionPreference = 'Stop'
$tools = Split-Path -Parent $MyInvocation.MyCommand.Path
$root  = Split-Path -Parent $tools
Add-Type -AssemblyName System.Drawing

# ---- icon: teal phone on a dark rounded square (PNG-based .ico, sizes 16-256)
function New-IconPng([int]$s) {
    $bmp = New-Object System.Drawing.Bitmap $s, $s
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.Clear([System.Drawing.Color]::Transparent)
    function RR([float]$x, [float]$y, [float]$w, [float]$h, [float]$r) {
        $p = New-Object System.Drawing.Drawing2D.GraphicsPath
        $d = $r * 2
        $p.AddArc($x, $y, $d, $d, 180, 90); $p.AddArc($x + $w - $d, $y, $d, $d, 270, 90)
        $p.AddArc($x + $w - $d, $y + $h - $d, $d, $d, 0, 90); $p.AddArc($x, $y + $h - $d, $d, $d, 90, 90)
        $p.CloseFigure(); return $p
    }
    $bg = New-Object System.Drawing.SolidBrush ([System.Drawing.ColorTranslator]::FromHtml('#0F1A1A'))
    $g.FillPath($bg, (RR 0 0 ($s - 1) ($s - 1) ($s * 0.22)))
    $teal = [System.Drawing.ColorTranslator]::FromHtml('#2DD4BF')
    $pw = $s * 0.42; $ph = $s * 0.70; $px = ($s - $pw) / 2; $py = ($s - $ph) / 2
    $pen = New-Object System.Drawing.Pen $teal, ([Math]::Max(1.5, $s * 0.07))
    $g.DrawPath($pen, (RR $px $py $pw $ph ($s * 0.08)))
    $dot = $s * 0.09
    $g.FillEllipse((New-Object System.Drawing.SolidBrush $teal), ($s - $dot) / 2, $py + $ph - $dot * 1.9, $dot, $dot)
    $g.Dispose()
    $ms = New-Object System.IO.MemoryStream
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
    return , $ms.ToArray()
}
$sizes = 16, 24, 32, 48, 64, 128, 256
$pngs = $sizes | ForEach-Object { , (New-IconPng $_) }
$ico = Join-Path $tools 'app.ico'
$fs = [System.IO.File]::Create($ico); $bw = New-Object System.IO.BinaryWriter $fs
$bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]$sizes.Count)
$off = 6 + 16 * $sizes.Count
for ($i = 0; $i -lt $sizes.Count; $i++) {
    $d = if ($sizes[$i] -ge 256) { 0 } else { $sizes[$i] }
    $bw.Write([byte]$d); $bw.Write([byte]$d); $bw.Write([byte]0); $bw.Write([byte]0)
    $bw.Write([uint16]1); $bw.Write([uint16]32); $bw.Write([uint32]$pngs[$i].Length); $bw.Write([uint32]$off)
    $off += $pngs[$i].Length
}
foreach ($p in $pngs) { $bw.Write($p) }
$bw.Close()

# ---- compile
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path $csc)) { $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
$out = Join-Path $root 'FS REMOTE.exe'
& $csc /nologo /target:winexe /optimize+ /platform:anycpu "/win32icon:$ico" "/out:$out" `
    /reference:System.Windows.Forms.dll (Join-Path $tools 'launcher.cs')
if ($LASTEXITCODE -ne 0) { Write-Host 'Build failed.' -ForegroundColor Red; exit 1 }
Write-Host "Built $out" -ForegroundColor Green
