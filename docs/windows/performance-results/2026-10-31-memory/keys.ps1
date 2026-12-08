$ErrorActionPreference='Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type @"
using System;using System.Runtime.InteropServices;
public static class Keys {
 [StructLayout(LayoutKind.Explicit,Size=40)] public struct Input{[FieldOffset(0)]public uint type;[FieldOffset(8)]public ushort vk;[FieldOffset(10)]public ushort scan;[FieldOffset(12)]public uint flags;}
 [DllImport("user32.dll")]static extern uint SendInput(uint n,Input[] a,int size);
 [DllImport("user32.dll")]public static extern IntPtr GetForegroundWindow();
 [DllImport("user32.dll")]public static extern bool SetForegroundWindow(IntPtr h);
 [DllImport("user32.dll")]static extern uint GetWindowThreadProcessId(IntPtr h,IntPtr p);
 [DllImport("kernel32.dll")]static extern uint GetCurrentThreadId();
 [DllImport("user32.dll")]static extern bool AttachThreadInput(uint a,uint b,bool c);
 public static void Activate(IntPtr h){uint t=GetWindowThreadProcessId(GetForegroundWindow(),IntPtr.Zero),me=GetCurrentThreadId();AttachThreadInput(me,t,true);SetForegroundWindow(h);AttachThreadInput(me,t,false);}
 delegate IntPtr Hook(int c,IntPtr w,IntPtr l);
 static Hook Callback=OnKey; static IntPtr Handle,Target; static System.Text.StringBuilder Log=new System.Text.StringBuilder();
 [DllImport("user32.dll")]static extern IntPtr SetWindowsHookExW(int id,Hook hook,IntPtr mod,uint tid);
 [DllImport("user32.dll")]static extern bool UnhookWindowsHookEx(IntPtr h);
 [DllImport("user32.dll")]static extern IntPtr CallNextHookEx(IntPtr h,int code,IntPtr w,IntPtr l);
 [DllImport("kernel32.dll",CharSet=CharSet.Unicode)]static extern IntPtr GetModuleHandleW(string name);
 static IntPtr OnKey(int c,IntPtr w,IntPtr l){if(c==0&&GetForegroundWindow()==Target)Log.AppendLine(string.Format("vk={0:X} scan={1:X} flags={2:X} w={3:X} time={4}",Marshal.ReadInt32(l),Marshal.ReadInt32(l,4),Marshal.ReadInt32(l,8),w.ToInt64(),Marshal.ReadInt32(l,12)));return CallNextHookEx(Handle,c,w,l);}
 public static void StartTrace(IntPtr h){Target=h;Handle=SetWindowsHookExW(13,Callback,GetModuleHandleW(null),0);if(Handle==IntPtr.Zero)throw new Exception("Hook failed");}
 public static string EndTrace(){UnhookWindowsHookEx(Handle);return Log.ToString();}
 public static void Key(ushort vk,bool up){var a=new[]{new Input{type=1,vk=vk,scan=(ushort)(vk==0xA2?0x1D:0),flags=(up?2u:0u)|((vk==0xA3||vk==0xA5)?1u:0u)}};if(SendInput(1,a,40)!=1)throw new Exception("SendInput failed");}
}
"@
$form=New-Object Windows.Forms.Form
$form.Text='Sayzen shortcut acceptance target'
$edit=New-Object Windows.Forms.TextBox
$edit.Dock='Fill'
$edit.Multiline=$true
$form.Controls.Add($edit)
function Key([int]$k,[bool]$up,[int]$wait=60){
 if([Keys]::GetForegroundWindow() -ne $form.Handle){throw 'Own test window lost focus'}
 [Keys]::Key($k,$up)
 Start-Sleep -Milliseconds $wait
 [Windows.Forms.Application]::DoEvents()
}
$form.Add_Shown({
 try {
 [Keys]::Activate($form.Handle);[void]$edit.Focus()
 $previous=[Windows.Forms.InputLanguage]::CurrentInputLanguage
 $us=[Windows.Forms.InputLanguage]::InstalledInputLanguages | Where-Object {$_.Culture.Name -eq 'en-US'} | Select-Object -First 1
 if(-not $us){throw 'US input language unavailable'}
 [Windows.Forms.InputLanguage]::CurrentInputLanguage=$us
 [Keys]::StartTrace($form.Handle)
 Start-Sleep -Milliseconds 250
 Key 0xA5 $false;Key 0xA5 $true;Key 0xA5 $false;Key 0xA5 $true
 Key 0x1B $false;Key 0x1B $true 700
 Key 0xA3 $false 700;Key 0xA3 $true 700
 # Turkish Q AltGr produces @. DoEvents lets the owned textbox receive it.
 $tr=[Windows.Forms.InputLanguage]::InstalledInputLanguages | Where-Object {$_.Culture.Name -eq 'tr-TR'} | Select-Object -First 1
 if(-not $tr){throw 'Turkish layout unavailable'}
 [Windows.Forms.InputLanguage]::CurrentInputLanguage=$tr
 Key 0xA5 $false;Key 0x51 $false;Key 0x51 $true;Key 0xA5 $true 700
 if($edit.Text -ne '@'){throw "Expected @; got $($edit.Text)"}
 Key 0xA3 $false;Key 0x20 $false;Key 0x20 $true;Key 0xA3 $true;Key 0x1B $false;Key 0x1B $true 700
 Key 0xA3 $false;Key 0x1B $false;Key 0x1B $true;Key 0xA3 $true 700
 Key 0xA5 $false;Key 0xA5 $true 700
 # Explicit Left Ctrl uses scan 1D and must cancel a held shortcut as typing.
 Key 0xA3 $false;Key 0xA2 $false;Key 0xA2 $true;Key 0xA3 $true 700
 'Completed all injections into own foreground form' | Set-Content D:\dev\tools\memory-trials\keys-result.txt
 }catch{ $_ | Out-String | Set-Content D:\dev\tools\memory-trials\keys-result.txt }
 finally{[Keys]::EndTrace() | Set-Content D:\dev\tools\memory-trials\key-events.txt;if($previous){[Windows.Forms.InputLanguage]::CurrentInputLanguage=$previous};$form.Close()}
})
[Windows.Forms.Application]::Run($form)
