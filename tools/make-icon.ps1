# Draws assets\app.ico from the Phosphor "virtual-reality" icon: Ember headset on a rounded Ink square (the Midnight palette).
# Run with: powershell -STA -NoProfile -ExecutionPolicy Bypass -File tools\make-icon.ps1   (WPF needs a single-threaded apartment)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationCore, WindowsBase

$root = Split-Path $PSScriptRoot
$svg = [xml](Get-Content -LiteralPath (Join-Path $root 'assets\phosphor-virtual-reality.svg') -Raw)
$geo = [System.Windows.Media.Geometry]::Parse($svg.svg.path.d)
$bounds = $geo.Bounds

function New-Brush([string]$hex) {
    $b = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString($hex))
    $b.Freeze(); return $b
}
$ink = New-Brush '#080D1F'
$ember = New-Brush '#E8765C'

function New-Png([int]$size) {
    $visual = New-Object System.Windows.Media.DrawingVisual
    $dc = $visual.RenderOpen()
    $radius = $size * 0.22
    $dc.DrawRoundedRectangle($ink, $null, (New-Object System.Windows.Rect 0, 0, $size, $size), $radius, $radius)
    $scale = $size * 0.74 / $bounds.Width
    $tx = ($size - $bounds.Width * $scale) / 2 - $bounds.X * $scale
    $ty = ($size - $bounds.Height * $scale) / 2 - $bounds.Y * $scale
    $group = New-Object System.Windows.Media.TransformGroup
    $group.Children.Add((New-Object System.Windows.Media.ScaleTransform $scale, $scale))
    $group.Children.Add((New-Object System.Windows.Media.TranslateTransform $tx, $ty))
    $dc.PushTransform($group)
    $dc.DrawGeometry($ember, $null, $geo)
    $dc.Pop()
    $dc.Close()
    $bmp = New-Object System.Windows.Media.Imaging.RenderTargetBitmap $size, $size, 96, 96, ([System.Windows.Media.PixelFormats]::Pbgra32)
    $bmp.Render($visual)
    $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
    $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bmp))
    $ms = New-Object System.IO.MemoryStream
    $enc.Save($ms)
    return , $ms.ToArray()
}

# An .ico file is a small header, one entry per size, then each size as a PNG.
$sizes = 16, 24, 32, 48, 64, 128, 256
$pngs = foreach ($s in $sizes) { , (New-Png $s) }
$out = New-Object System.IO.MemoryStream
$w = New-Object System.IO.BinaryWriter $out
$w.Write([uint16]0); $w.Write([uint16]1); $w.Write([uint16]$sizes.Count)
$offset = 6 + 16 * $sizes.Count
for ($i = 0; $i -lt $sizes.Count; $i++) {
    $dim = if ($sizes[$i] -ge 256) { 0 } else { $sizes[$i] }
    $w.Write([byte]$dim); $w.Write([byte]$dim); $w.Write([byte]0); $w.Write([byte]0)
    $w.Write([uint16]1); $w.Write([uint16]32); $w.Write([uint32]$pngs[$i].Length); $w.Write([uint32]$offset)
    $offset += $pngs[$i].Length
}
foreach ($p in $pngs) { $w.Write($p) }
$w.Flush()
$icoPath = Join-Path $root 'assets\app.ico'
[System.IO.File]::WriteAllBytes($icoPath, $out.ToArray())
[System.IO.File]::WriteAllBytes((Join-Path $root 'assets\app-preview.png'), $pngs[$sizes.Count - 1])
Write-Output ("Wrote {0} ({1} bytes, sizes {2})" -f $icoPath, (Get-Item $icoPath).Length, ($sizes -join ','))
