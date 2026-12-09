# Laptop TuneUp - module contract (read this fully)

Goal: one hands-off Windows 11 tool that deeply speeds up an old, slow laptop (whole system slow: games like
Minecraft Java AND web browsing). Owner is non-technical; runs it once as admin, walks away 1-3 h, PC reboots at end.
It is packaged as an .exe that runs `powershell.exe -ExecutionPolicy Bypass -File TuneUp.ps1` elevated.

Build: TuneUp.ps1 = core.ps1 + modules/*.ps1 (sorted) + main.ps1, concatenated. Modules ONLY define functions;
main.ps1 calls them in this order:
  Invoke-Diagnostics; Invoke-RestorePoint; Invoke-WindowsRepair; Invoke-SecurityCleanup; Invoke-PreUpdateClean;
  Invoke-WindowsUpdate; Invoke-AppUpdates; Invoke-Debloat; Invoke-StartupCleanup; Invoke-PrivacyBackground;
  Invoke-DeepClean; Invoke-PerformanceTune; Invoke-MinecraftTune; Invoke-DriveOptimize; Write-FinalReport
Each of those is called by main.ps1 as `Invoke-Step 'Friendly name' { Invoke-Xxx }` - you may also use Invoke-Step inside.

Rules
- Windows PowerShell 5.1 syntax only (no ?:, ??, ternary, -Parallel, pwsh-only cmdlets). ASCII characters only in the file.
- Never prompt, never pause, never reboot (main.ps1 reboots at the end). Everything silent/unattended.
- Every external tool via Invoke-Exe with a sensible timeout; anything that could hang goes through Invoke-WithTimeout or Invoke-Exe.
- Be safe and reversible: back up registry keys with Backup-RegKey before deleting; never delete user documents/Downloads/
  passwords/cookies/browser history; do not remove the Microsoft Store, Xbox apps/identity/GameInput, Edge, OneDrive,
  drivers, or anything needed by the Minecraft Launcher.
- Report through Add-Action (what we changed, plain English), Add-Finding (a problem the owner must know about, plain English,
  with what to do), Add-Undo (how to undo a change in plain English). Console progress via Write-TU.
- Guard everything with try/catch or -ErrorAction SilentlyContinue; a failure must never stop the run.
- Elevated process runs as the same user, so HKCU / $env:APPDATA / $env:LOCALAPPDATA are the owner's.

Helpers available (defined in core.ps1, read it): Write-TU, Add-Finding, Add-Action, Add-Undo, Invoke-Step, Set-Reg,
Backup-RegKey, Invoke-Exe, Invoke-WithTimeout, Clear-Folder, Get-FreeGB, Get-UserProfiles, Get-InstalledPrograms,
Set-KeepAwake. Globals: $TU_Root, $TU_Backup, $TU_Log, $TU_Report, $TU_SysDrive ('C'), $TU_Info (hashtable),
$TU_Findings, $TU_Actions, $TU_Undo, $TU_Errors.
$TU_Info keys set by Invoke-Diagnostics (others may read them): RamGB (double), DiskType ('HDD'|'SSD'|'Unknown'),
FreeBeforeGB, DiskHealth, CPU, GPUs (string[]), BiosDate (datetime or $null), OnBattery (bool).
Modules may add their own keys (e.g. FreedGB, ThreatsFound).

Inspiration welcome from well-known public projects (e.g. Chris Titus winutil, Win11Debloat by Raphire, Sophia Script,
O&O ShutUp10 settings) but write our own code; do not paste large chunks of others' code.

Validation: if `pwsh` is installed, parse your file with
  pwsh -NoProfile -Command '$e=$null;[void][System.Management.Automation.Language.Parser]::ParseFile("<file>",[ref]$null,[ref]$e);$e'
and fix any errors. Do not create other files outside your module file. Final answer: 5-10 lines listing your functions and
anything risky you chose to skip.
