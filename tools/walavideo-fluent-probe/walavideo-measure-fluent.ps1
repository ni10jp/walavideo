param([string]$OutputDirectory = "$PWD\walavideo-fluent-measurements", [switch]$ColorEdgeOnly)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;
public sealed class WalavideoFluentProbe : Form {
    [StructLayout(LayoutKind.Sequential)] struct Margins { public int Left, Right, Top, Bottom; }
    [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);
    [DllImport("dwmapi.dll")] static extern int DwmExtendFrameIntoClientArea(IntPtr hwnd, ref Margins margins);
    [DllImport("dwmapi.dll")] public static extern int DwmFlush();
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool SystemParametersInfo(int action, int param, StringBuilder path, int flags);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool SystemParametersInfo(int action, int param, string path, int flags);
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr context);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    public WalavideoFluentProbe() {
        Text = "walavideo Fluent measurement";
        StartPosition = FormStartPosition.Manual;
        Location = new Point(80, 80);
        ClientSize = new Size(640, 360);
        BackColor = Color.Black;
        TopMost = true;
        ShowInTaskbar = false;
    }
    protected override void OnPaintBackground(PaintEventArgs e) { e.Graphics.Clear(Color.Black); }
    public void Configure(int backdrop, int dark) {
        Marshal.ThrowExceptionForHR(DwmSetWindowAttribute(Handle, 20, ref dark, 4));
        Marshal.ThrowExceptionForHR(DwmSetWindowAttribute(Handle, 38, ref backdrop, 4));
        Margins m = new Margins { Left = -1, Right = -1, Top = -1, Bottom = -1 };
        Marshal.ThrowExceptionForHR(DwmExtendFrameIntoClientArea(Handle, ref m));
        Invalidate();
    }
    public static string Wallpaper() {
        var text = new StringBuilder(32768);
        if (!SystemParametersInfo(0x73, text.Capacity, text, 0)) throw new System.ComponentModel.Win32Exception();
        return text.ToString();
    }
    public static void Wallpaper(string path) {
        if (!SystemParametersInfo(20, 0, path, 2)) throw new System.ComponentModel.Win32Exception();
    }
    public Bitmap CapturePixels() {
        var bounds = RectangleToScreen(ClientRectangle);
        var result = new Bitmap(bounds.Width, bounds.Height);
        using (var g = Graphics.FromImage(result)) g.CopyFromScreen(bounds.Location, Point.Empty, bounds.Size);
        return result;
    }
}
'@

function Wait-Composition([int]$Milliseconds) {
    $stop = [DateTime]::UtcNow.AddMilliseconds($Milliseconds)
    while ([DateTime]::UtcNow -lt $stop) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 40
    }
    [Runtime.InteropServices.Marshal]::ThrowExceptionForHR([WalavideoFluentProbe]::DwmFlush())
}

[void][WalavideoFluentProbe]::SetProcessDpiAwarenessContext([IntPtr](-4))
$directory = [IO.Directory]::CreateDirectory($OutputDirectory).FullName
$screen = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
$originalWallpaper = [WalavideoFluentProbe]::Wallpaper()
$form = [WalavideoFluentProbe]::new()
$background = [System.Windows.Forms.Form]::new()
$background.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$background.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
$background.Bounds = $screen
$background.ShowInTaskbar = $false
$background.TopMost = $true
$records = @()
try {
    $patterns = if ($ColorEdgeOnly) { @('color-edge') } else { @('black', 'white', 'gray', 'red', 'green', 'blue', 'bands', 'color-edge') }
    foreach ($pattern in $patterns) {
        $bitmap = [Drawing.Bitmap]::new($screen.Width, $screen.Height)
        $graphics = [Drawing.Graphics]::FromImage($bitmap)
        if ($pattern -eq 'color-edge') {
            $graphics.Clear([Drawing.Color]::Blue)
            $brush = [Drawing.SolidBrush]::new([Drawing.Color]::Red)
            try { $graphics.FillRectangle($brush, 0, 0, 400, $screen.Height) } finally { $brush.Dispose() }
        } elseif ($pattern -eq 'bands') {
            $colors = @([Drawing.Color]::Black, [Drawing.Color]::White, [Drawing.Color]::Red, [Drawing.Color]::Lime, [Drawing.Color]::Blue)
            for ($i = 0; $i -lt $colors.Length; $i++) {
                $brush = [Drawing.SolidBrush]::new($colors[$i])
                try { $graphics.FillRectangle($brush, [int]($i * $screen.Width / 5), 0, [int][Math]::Ceiling($screen.Width / 5), $screen.Height) }
                finally { $brush.Dispose() }
            }
        } else {
            $color = switch ($pattern) {
                black { [Drawing.Color]::Black }; white { [Drawing.Color]::White }
                gray { [Drawing.Color]::FromArgb(128,128,128) }; red { [Drawing.Color]::Red }
                green { [Drawing.Color]::Lime }; blue { [Drawing.Color]::Blue }
            }
            $graphics.Clear($color)
        }
        $graphics.Dispose()
        $wallpaperPath = Join-Path $directory "walavideo-fluent-$pattern.bmp"
        try { $bitmap.Save($wallpaperPath, [Drawing.Imaging.ImageFormat]::Bmp) } finally { $bitmap.Dispose() }
        $form.Hide()
        [WalavideoFluentProbe]::Wallpaper($wallpaperPath)
        if ($null -ne $background.BackgroundImage) { $background.BackgroundImage.Dispose() }
        $background.BackgroundImage = [Drawing.Image]::FromFile($wallpaperPath)
        $background.Show()
        Wait-Composition 1800
        foreach ($material in @(@('mica',2), @('mica-alt',4), @('acrylic',3))) {
            foreach ($dark in @(0,1)) {
                $form.Configure($material[1], $dark)
                $form.Show(); $form.Activate()
                [void][WalavideoFluentProbe]::SetForegroundWindow($form.Handle)
                Wait-Composition 900
                if ([WalavideoFluentProbe]::GetForegroundWindow() -ne $form.Handle) { throw 'Probe did not become active; material would be a fallback.' }
                $capture = $form.CapturePixels()
                $theme = if ($dark) { 'dark' } else { 'light' }
                $name = "walavideo-fluent-$($material[0])-$theme-$pattern.png"
                try {
                    $capture.Save((Join-Path $directory $name), [Drawing.Imaging.ImageFormat]::Png)
                    $pixel = $capture.GetPixel(320,180)
                    $records += [pscustomobject]@{ material=$material[0]; theme=$theme; pattern=$pattern; file=$name; red=$pixel.R; green=$pixel.G; blue=$pixel.B; width=$capture.Width; height=$capture.Height }
                } finally { $capture.Dispose() }
            }
        }
    }
    [pscustomobject]@{ windows=[Environment]::OSVersion.Version.ToString(); screenWidth=$screen.Width; screenHeight=$screen.Height; samples=$records } |
        ConvertTo-Json -Depth 6 | Set-Content -Encoding UTF8 (Join-Path $directory 'walavideo-fluent-measurements.json')
} finally {
    $form.Dispose()
    if ($null -ne $background.BackgroundImage) { $background.BackgroundImage.Dispose() }
    $background.Dispose()
    [WalavideoFluentProbe]::Wallpaper($originalWallpaper)
}
Write-Host "Measurements saved to $directory"
