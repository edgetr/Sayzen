param([int[]]$ThreadIds)
Add-Type @"
using System;using System.Runtime.InteropServices;
public static class ThreadNames {
[DllImport("kernel32.dll")]static extern IntPtr OpenThread(uint access,bool inherit,uint id);
[DllImport("kernel32.dll")]static extern int GetThreadDescription(IntPtr thread,out IntPtr text);
[DllImport("kernel32.dll")]static extern IntPtr LocalFree(IntPtr ptr);
[DllImport("kernel32.dll")]static extern bool CloseHandle(IntPtr h);
public static string Name(uint id){var h=OpenThread(0x0800,false,id);if(h==IntPtr.Zero)return "unavailable";try{IntPtr s;if(GetThreadDescription(h,out s)<0)return "unavailable";try{return Marshal.PtrToStringUni(s);}finally{LocalFree(s);}}finally{CloseHandle(h);}}
}
"@
foreach($id in $ThreadIds){[pscustomobject]@{tid=$id;name=[ThreadNames]::Name($id)}}
