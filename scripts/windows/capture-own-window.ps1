# Captures only the chosen Sayzen client rectangle, with pixels outside its HWND region transparent.
# Debug builds: first invoke sayzen_preview_capture from main for the selected overlay.
param([string]$Out,[int]$Width=0,[double]$X=0,[double]$Y=0,[double]$W=0,[double]$H=0)
Add-Type -AssemblyName System.Drawing
Add-Type -ReferencedAssemblies System.Drawing.dll @"
using System;using System.Runtime.InteropServices;using System.Collections.Generic;
public static class OwnWindow {
 [StructLayout(LayoutKind.Sequential)] public struct RECT{public int L,T,R,B;}
 public delegate bool EnumProc(IntPtr h,IntPtr p);
 [DllImport("user32.dll")]public static extern bool EnumWindows(EnumProc p,IntPtr a);
 [DllImport("user32.dll")]public static extern uint GetWindowThreadProcessId(IntPtr h,out uint p);
 [DllImport("user32.dll")]public static extern bool GetWindowRect(IntPtr h,out RECT r);
 [DllImport("user32.dll")]public static extern bool GetClientRect(IntPtr h,out RECT r);
 [StructLayout(LayoutKind.Sequential)] public struct POINT{public int X,Y;}
 [DllImport("user32.dll")]public static extern bool ClientToScreen(IntPtr h,ref POINT p);
 [DllImport("user32.dll")]public static extern uint GetDpiForWindow(IntPtr h);
 [DllImport("user32.dll")]public static extern bool SetWindowDisplayAffinity(IntPtr h,uint f);
 [DllImport("user32.dll")]public static extern bool PrintWindow(IntPtr h,IntPtr dc,uint f);
 [DllImport("user32.dll")]public static extern bool IsWindowVisible(IntPtr h);
 [DllImport("user32.dll")]public static extern bool SetProcessDpiAwarenessContext(IntPtr p);
 [DllImport("gdi32.dll")]public static extern IntPtr CreateRectRgn(int l,int t,int r,int b);
 [DllImport("user32.dll")]public static extern int GetWindowRgn(IntPtr h,IntPtr r);
 [DllImport("gdi32.dll")]public static extern bool PtInRegion(IntPtr r,int x,int y);
 [DllImport("gdi32.dll")]public static extern bool DeleteObject(IntPtr r);
 public static void Mask(System.Drawing.Bitmap bmp,IntPtr h,int x,int y){var r=CreateRectRgn(0,0,0,0);int kind=GetWindowRgn(h,r);System.Console.WriteLine("region kind="+kind);if(kind!=0)for(int py=0;py<bmp.Height;py++)for(int px=0;px<bmp.Width;px++)if(!PtInRegion(r,x+px,y+py))bmp.SetPixel(px,py,System.Drawing.Color.Transparent);DeleteObject(r);}
 public static List<IntPtr> Own(uint pid){var list=new List<IntPtr>();EnumWindows((h,p)=>{uint n;GetWindowThreadProcessId(h,out n);if(n==pid&&IsWindowVisible(h))list.Add(h);return true;},IntPtr.Zero);return list;}
}
"@
[OwnWindow]::SetProcessDpiAwarenessContext([IntPtr](-4)) | Out-Null
$proc=Get-Process Sayzen
$Captured=$false
foreach($handle in [OwnWindow]::Own($proc.Id)){
 $rect=New-Object OwnWindow+RECT;[OwnWindow]::GetWindowRect($handle,[ref]$rect)|Out-Null
 $scale=[OwnWindow]::GetDpiForWindow($handle)/96.0
 $dw=$rect.R-$rect.L;$dh=$rect.B-$rect.T
 "own hwnd=$handle width=$dw height=$dh dpiScale=$scale"
 $client=New-Object OwnWindow+RECT;[OwnWindow]::GetClientRect($handle,[ref]$client)|Out-Null; $origin=New-Object OwnWindow+POINT;[OwnWindow]::ClientToScreen($handle,[ref]$origin)|Out-Null
 if($Out -and [Math]::Abs($client.R/$scale-$Width) -lt 5){
  $clip=New-Object System.Drawing.Rectangle ([int]($X*$scale)+$origin.X),([int]($Y*$scale)+$origin.Y),([int]($W*$scale)),([int]($H*$scale))
  if ($X -lt 0 -or $Y -lt 0 -or $W -le 0 -or $H -le 0 -or
      ($X+$W)*$scale -gt $client.R -or ($Y+$H)*$scale -gt $client.B) { throw 'Crop must stay inside the own client window.' }
  $bmp=New-Object System.Drawing.Bitmap $clip.Width,$clip.Height;$g=[System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen($clip.X,$clip.Y,0,0,$bmp.Size);$g.Dispose();[OwnWindow]::Mask($bmp,$handle,$clip.X-$rect.L,$clip.Y-$rect.T)
  $clip=New-Object System.Drawing.Rectangle 0,0,$bmp.Width,$bmp.Height
  $crop=$bmp.Clone($clip,$bmp.PixelFormat);$crop.Save($Out,[System.Drawing.Imaging.ImageFormat]::Png);$crop.Dispose();$bmp.Dispose();"saved own HWND crop $Out";$Captured=$true;break
 }
}
if ($Out -and -not $Captured) { throw 'No visible Sayzen client matched the requested width.' }
