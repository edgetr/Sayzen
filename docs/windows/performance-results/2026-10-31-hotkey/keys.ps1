$ErrorActionPreference='Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type @"
using System;using System.Runtime.InteropServices;
public static class Keys {
 [StructLayout(LayoutKind.Explicit,Size=40)] public struct Input{[FieldOffset(0)]public uint type;[FieldOffset(8)]public ushort vk;[FieldOffset(12)]public uint flags;}
 [DllImport("user32.dll")]static extern uint SendInput(uint n,Input[] a,int size);
 [DllImport("user32.dll")]public static extern IntPtr GetForegroundWindow();
 [DllImport("user32.dll")]public static extern bool SetForegroundWindow(IntPtr h);
 [DllImport("user32.dll")]static extern uint GetWindowThreadProcessId(IntPtr h,IntPtr p);
 [DllImport("kernel32.dll")]static extern uint GetCurrentThreadId();
 [DllImport("user32.dll")]static extern bool AttachThreadInput(uint a,uint b,bool c);
 public static void Activate(IntPtr h){uint t=GetWindowThreadProcessId(GetForegroundWindow(),IntPtr.Zero),me=GetCurrentThreadId();AttachThreadInput(me,t,true);SetForegroundWindow(h);AttachThreadInput(me,t,false);}
 public static void Key(ushort vk,bool up){var a=new[]{new Input{type=1,vk=vk,flags=(up?2u:0u)|((vk==0xA3||vk==0xA5)?1u:0u)}};if(SendInput(1,a,40)!=1)throw new Exception("SendInput failed");}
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
 Start-Sleep -Milliseconds 250
 Key 0xA3 $false 700;Key 0xA3 $true
 Key 0xA2 $false;Key 0xA5 $false;Key 0x51 $false;Key 0x51 $true;Key 0xA5 $true;Key 0xA2 $true
 Key 0xA5 $false;Key 0xA5 $true;Key 0xA5 $false;Key 0xA5 $true;Key 0x1B $false;Key 0x1B $true
 Key 0xA3 $false;Key 0x20 $false;Key 0x20 $true;Key 0xA3 $true;Key 0x1B $false;Key 0x1B $true
 Key 0xA3 $false;Key 0x1B $false;Key 0x1B $true;Key 0xA3 $true
 Key 0xA5 $false;Key 0xA5 $true 650
 'Completed all injections into own foreground form' | Set-Content D:\dev\tools\performance-round2\keys-result.txt
 }catch{ $_ | Out-String | Set-Content D:\dev\tools\performance-round2\keys-result.txt }
 finally{$form.Close()}
})
[Windows.Forms.Application]::Run($form)
