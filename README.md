# Laptop TuneUp

A one-click tool that repairs, cleans and speeds up a slow Windows 10/11 laptop. It's built for people who aren't technical: one button, then walk away.

## How to use it

1. Go to **Releases** on the right side of this page and download **LaptopTuneUp.exe**.
2. Plug in the charger, save your work and close other programs.
3. Double-click **LaptopTuneUp.exe**.
   - If a blue **"Windows protected your PC"** box appears, click **More info**, then **Run anyway**. This happens because the tool is new and not signed. It is not a virus, and you can read all of its code here.
   - Click **Yes** when Windows asks for permission.
4. Click the green **Start Tune-Up** button and leave the laptop alone for **1 to 3 hours**.
5. When it's done, the laptop restarts by itself and a short report opens. The report explains what was found and fixed.

## What it does

| Step | What happens |
|---|---|
| Health check | Checks the drive type (hard drive or SSD), drive health, memory, free space, battery wear, temperature and laptop age |
| Safety | Makes a **System Restore point** before changing anything |
| Repair | Runs DISM and SFC (Windows system file repair) and scans the disk for errors |
| Security | Updates Microsoft Defender and runs a **full virus scan**, blocks junk-ware, uninstalls known adware and fake "PC cleaner" or "driver updater" programs, removes browser hijacks (forced extensions, search engine, proxy, hosts file) and resets the network stack |
| Updates | Installs pending Windows and driver updates, and updates apps through winget |
| Debloat | Removes preinstalled junk apps (Candy Crush, TikTok and similar), turns off non-essential startup programs, and turns off ads, tips, widgets, telemetry and background apps |
| Deep clean | Clears temp files, browser caches (**not** passwords, cookies or history), crash dumps, shader caches, old update files and the Recycle Bin, then runs Disk Cleanup and the component store cleanup |
| Speed tuning | Sets the max-performance power plan, turns off Game DVR background recording, turns on Game Mode and GPU scheduling, forces games onto the faster graphics chip, sets visual effects for performance and turns on Storage Sense |
| Minecraft | Gives Java Minecraft the right amount of RAM and lighter video settings |
| Drive | Defragments a hard drive, or TRIMs an SSD |
| Report | Saves **Laptop TuneUp Report.txt** on the desktop in plain English, including any hardware problem a tool can't fix (for example, a hard drive that should be replaced with an SSD) |

It never deletes documents, pictures, downloads, passwords or browser history. It also never removes the Microsoft Store, Xbox apps, Edge, OneDrive or anything the Minecraft launcher needs.

## Undoing changes

- **Everything:** Start, type *Create a restore point*, then System Restore, and pick **"Before Laptop TuneUp"**.
- **Startup programs:** Task Manager, then Startup apps, right-click a program and choose Enable.
- **Removed apps:** reinstall them from the Microsoft Store.
- Registry backups and the full log are saved in `C:\ProgramData\LaptopTuneUp`.

## For developers

- `core.ps1`: shared helpers. `modules/*.ps1`: the steps. `main.ps1`: the order they run in. `Gui.ps1`: the window.
- `build.sh` joins them into `dist/TuneUp.ps1` and compiles `dist/LaptopTuneUp.exe` with mingw-w64. The exe is a small C launcher that asks for admin rights and contains both scripts.
- GitHub Actions builds the tool and does a full run of the exe on a Windows runner (`-AutoStart -NoReboot -CI`, with short timeouts). Pushing a tag `v*` publishes a release.
- You can also run the script directly: `powershell -ExecutionPolicy Bypass -File dist\TuneUp.ps1 -NoReboot`
