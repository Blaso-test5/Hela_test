# capture-independent.ps1
# Cattura screenshot della finestra Hela a intervalli regolari, indipendentemente dal proxy.
param(
    [string]$ProcessName = "Hela-Win64-Shipping",
    [string]$OutDir,
    [int]$IntervalMs = 500,
    [int]$DurationSeconds = 60
)
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$deadline = (Get-Date).AddSeconds($DurationSeconds)
$i = 0
while ((Get-Date) -lt $deadline) {
    $proc = Get-Process -Name $ProcessName -ErrorAction SilentlyContinue
    if ($proc -and $proc.MainWindowHandle -ne 0) {
        $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
        $bmp = New-Object System.Drawing.Bitmap $bounds.Width, $bounds.Height
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
        $ts = (Get-Date).ToString("yyyyMMdd-HHmmss-fff")
        $bmp.Save((Join-Path $OutDir "capture-$ts.png"), [System.Drawing.Imaging.ImageFormat]::Png)
        $g.Dispose(); $bmp.Dispose()
        $i++
    }
    Start-Sleep -Milliseconds $IntervalMs
}
Write-Output "Catture salvate: $i in $OutDir"
