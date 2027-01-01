---
name: Windows PC
description: Operations, diagnostics, hardware monitoring, crash triage, and performance optimization for Mohand's Windows 11 workstation & Gaming PC (MOHANDL3G-PC, 192.168.0.50). Use whenever inspecting Gaming PC specs, diagnosing game crashes or BSODs, running remote PowerShell commands via SSH, monitoring GPU/thermals/VRAM, checking Resizable BAR or drivers, verifying network link speed, managing startup hygiene, working with C:\Portables and C:\Data, or working with WSL.
---

# Windows PC & Gaming PC Operations (MOHANDL3G-PC)

The workstation is Windows 11 IoT Enterprise (26H2, Build 26300.10253 x86_64, `MOHANDL3G-PC` at `192.168.0.50`). Default agent syntax is Linux/bash (the agent runs in LXC CT 103 on PVE) - verify target before choosing syntax.

---

## 1. Access & Remote Execution Harness

### SSH Connection
- Target: `ssh gamingpc` (`MohandL3G@192.168.0.50`, Windows 11 IoT Enterprise, PowerShell 7.7.1).
- OpenSSH Server is active and authenticated via public key.
- **Admin Key Requirement:** Windows OpenSSH redirects admin users (`MohandL3G`) to `C:\ProgramData\ssh\administrators_authorized_keys` with strict ACLs (`icacls.exe "C:\ProgramData\ssh\administrators_authorized_keys" /inheritance:r /grant "Administrators:F" /grant "SYSTEM:F"`).
- **Default Shell Gotcha (Store Updates):**
  When PowerShell updates via WindowsApps, the physical path changes. If `HKLM:\SOFTWARE\OpenSSH\DefaultShell` points to an old binary, OpenSSH rejects all logins with `User not allowed because shell does not exist`.
  *Fix:* `Set-ItemProperty -Path "HKLM:\SOFTWARE\OpenSSH" -Name "DefaultShell" -Value (Get-Process -Id $PID).Path -Force; Restart-Service sshd`.
- **In-Place Repair / Upgrade Recovery:**
  Running `setup.exe` removes the `OpenSSH.Server` optional capability and may reset `vEthernet (External)` to `Public`. Use `dism.exe /Online /Add-Capability /CapabilityName:OpenSSH.Server~~~~0.0.1.0` (PowerShell 7's `Add-WindowsCapability` / `Get-WindowsPackage` can fail with `Class not registered`), set `sshd` to `Automatic`, and allow port 22 with `-Profile Any`.

### Mandatory Remote Execution Pattern: Stdin Heredoc
Passing inline PowerShell strings over SSH often causes remote quote-stripping and premature variable expansion (e.g. bash or remote pwsh expanding `$_` into nothingness or syntax errors).
**Always pipe PowerShell scripts over stdin via heredoc:**

```bash
ssh gamingpc 'pwsh -NoProfile -' << 'EOF'
# Exact PowerShell code runs without quoting or dollar-sign issues
Get-CimInstance Win32_Processor | Select-Object Name, NumberOfCores
EOF
```

### Syntax & Tool Rules
- **No `rg` on Windows**: `rg` is not installed on the Windows host; always use `Select-String`.
- **Windows Services**: Prefer `sc.exe` for stubborn services (`sc.exe query <svc>`, `sc.exe stop <svc>`, `sc.exe config <svc> start= disabled`).
- **Paths**: Windows repositories use normal `C:\...` paths.
- **Git & Browser Testing**: Do NOT reach out to the Windows PC for Git operations or web automation when local CT 103 tools (`gh`, Playwright MCP) can perform them locally.

---

## 2. Hardware Profile & Fact Sheet

- **CPU**: 13th Gen Intel Core i5-13400F (10 cores / 16 threads: 6 P-cores + 4 E-cores, up to 4.60 GHz, 20 MB L3 Cache, LGA1700).
- **GPU**: NVIDIA GeForce RTX 5060 8 GB GDDR6/GDDR7 (MSI `DEV_2D05&SUBSYS_53711462`, 3,840 CUDA cores, 145W TDP cap, Driver 621.47, VBIOS `98.06.21.40.5f`).
  * **Resizable BAR (ReBAR)**: Must remain **Enabled** (`BAR1 Memory Usage: Total: 8192 MiB`). If disabled, the legacy 256 MiB aperture causes severe DX12/Vulkan stuttering and GPU bus stalls.
  * **TDR Delay**: Configured to `TdrDelay = 8` and `TdrDdiDelay = 8` in `HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers` to prevent premature `VIDEO_TDR_FAILURE` (0x116) crashes.
- **Display**: Gigabyte G27QA 27-inch 2560×1440 (1440p QHD) @ **180 Hz**.
- **Motherboard**: Gigabyte H610M K DDR4 (BIOS version `FH`, dated 2025-12-02, Hardware TPM 2.0).
- **RAM**: 32 GB DDR4-3200 dual-channel (2x 16 GB in slots `DDR4-A1` and `DDR4-B1`).
- **Storage**: 2 TB Kingston NV3 PCIe 4.0 NVMe SSD (`KINGSTON SNV3S2000G`), `C:\` partition ~1.82 TiB NTFS.
- **Power Scheme**: `Ultimate Performance` scheme active (`e9a42b02-d5df-448d-aa00-03f14749eb61`).
- **Power Supply & APC UPS Advisory**: Connected to an APC UPS with a degraded/dead battery pending replacement. Sudden mains cuts or voltage dips immediately cut power to the PC, logging Event ID 41 (Kernel-Power) with `BugcheckCode = 0`, `PowerButtonTimestamp = 0`, and no minidump (hardware/GPU did not crash).
- **Memory Integrity (HVCI)**: Disabled in `HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity` for 1% low gaming frametimes. Hyper-V and WSL2 remain fully enabled (`hypervisorlaunchtype = Auto`).

---

## 3. Directory Layout & User Standards

### `C:\Portables` (Portable Applications & Gaming Tools)
- **`DSZ`** (`C:\Portables\DSZ\dsz.exe`): The user's chosen PlayStation 5 DualSense controller utility (configured to run minimized). Note: `DualSenseX` was abandoned/removed in favor of `DSZ`.
- **`BCUninstaller`**: Bulk Crap Uninstaller for clean software removals.
- **`LosslessCut-win-x64`**: Fast lossless video editor.
- **`Flatline`** (`C:\Portables\Flatline\Flatline.exe`): Portable VRR-aware frame-pacing & FPS limiter (`v1.96.361`, `Flatline-portable.ini`); bundles `PresentMon.exe` and `FlatlinePacer.dll`/`FlatlinePacer32.dll`. Used to cap DOOM: The Dark Ages smoothly at 171 FPS within the 180 Hz G27QA VRR window.
- **`nvidiaProfileInspector` & `nvidiaDlssGlom`**: GPU profile tuning and DLSS dll swaps.
- **`ProcessExplorer`**: Sysinternals process manager.
- **`platform-tools`** (`C:\Portables\platform-tools\adb.exe`): Google standalone Android Platform-Tools (`adb 1.0.41` / `37.0.3-16887417`, added to User `PATH`; no Android Studio or full SDK).
- **`SteamAchievementManager-7.0.41`**, **`TrophyVault`**, **`SteamEdit`**: Steam achievement and library tools.
- **Modding / Tools**: `CheatEvolution`, `SmokeAPI`, `mouse2joystick_custom_CEMU`, `SysDVR`, `WandEnhancer`.

### `C:\Data` (User Data & Storage)
- Contains user folders: `Backups`, `DaVinci`, `EpicGames`, `HyperV`, `WSL2`, `Ventoy.vhdx`, and emulation/game tables (`Bloodborne bbport 1.09 v2.1.CT`).

### Cloudreve Storage & Rclone UI
- **Cloudreve WebDAV Network Shortcut**: Previously accessed via Windows Network Shortcut at `C:\Users\MohandL3G\AppData\Roaming\Microsoft\Windows\Network Shortcuts\Cloudreve` (`\\cloudreve.mohandl3g.ly@SSL\DavWWWRoot\dav`). *(Note: `%AppData%\Microsoft\Windows\Network Shortcuts` was cleared during the 2026-12-16 in-place repair and left empty per user; never pin sleeping/offline LAN PCs there, as unreachable SMB shortcuts deadlock Explorer's `CChangeNotify` thread.)*
- **Rclone UI**: `C:\Program Files\Rclone UI\Rclone UI.exe`.
- **Internal Managed Engine**: Self-contained runtime under `C:\Users\MohandL3G\AppData\Local\com.rclone.ui\rclone-versions\v1.76.0\rclone.exe` (auto-update active).
- **CLI in PATH**: User PATH contains `C:\Users\MohandL3G\AppData\Local\com.rclone.ui\bin`, exposing the managed `rclone.exe` to PowerShell without needing an external package.
- **Standalone Policy**: Do not install standalone `Rclone.Rclone` from WinGet/UniGetUI; Rclone UI handles both the GUI daemon and terminal CLI natively.
- **Scheduled Sync Tasks History**: Previous hourly scheduled syncs under `\RcloneUI\` in Windows Task Scheduler were purged in favor of the direct WebDAV mount.

---

## 4. Common Diagnostics & Recipes

### Hardware & Thermal Telemetry
```bash
# Run fastfetch for full system overview
ssh gamingpc "fastfetch"

# GPU status, temperatures, power draw, and fan speed
ssh gamingpc "nvidia-smi"

# Verify Resizable BAR status (must report 8192 MiB)
ssh gamingpc "nvidia-smi -q" | grep -A 4 "BAR1 Memory Usage"
```

### Crash Dump, LiveKernelReports & Black Screen Triage
```bash
ssh gamingpc 'pwsh -NoProfile -' << 'EOF'
# Check kernel minidumps, user crash dumps, and GPU watchdog live dumps
Get-ChildItem C:\Windows\Minidump -ErrorAction SilentlyContinue | Select-Object Name, Length, LastWriteTime
Get-ChildItem "$env:LOCALAPPDATA\CrashDumps" -ErrorAction SilentlyContinue | Select-Object Name, Length, LastWriteTime
Get-ChildItem C:\Windows\LiveKernelReports\WATCHDOG -File -ErrorAction SilentlyContinue | Select-Object Name, Length, LastWriteTime

# Query recent Windows Error Reporting (WER) system crash events
Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-WER-SystemErrorReporting'} -MaxEvents 5 -ErrorAction SilentlyContinue |
    Select-Object TimeCreated, Message | Format-List
EOF
```
- **Black Screen / LiveKernelDump `0x1A8`, `0x141` & BugCheck `0x116` Triage**:
  * **`0x1A8` (`VIDEO_DXGKRNL_BLACK_SCREEN_LIVEDUMP`, P1=`0xA`)**: Occurs when Windows detects a connected physical display but graphics mode-set fails or the GPU enters `NV_ERR_GPU_IS_LOST`. DWM crashes with `0xc00001ad`.
  * **`0x116` (`VIDEO_TDR_FAILURE`, `0xffffffffc000009a STATUS_INSUFFICIENT_RESOURCES`) & `0x141` (`VIDEO_ENGINE_TIMEOUT_DETECTED`)**: Recurring pattern observed across `621.14 / 621.24 / 621.40 / 621.47` alongside `WHEA-Logger` Event `17` corrected PCIe AER errors on `PCI\VEN_8086&DEV_460D` (`Bus 0:1:0` / `PEG10` Root Port feeding the RTX 5060). Also check `C:\Windows\LiveKernelReports\WATCHDOG-*.dmp` (root folder, not only `WATCHDOG\`), as full live dumps can exceed 10 GB.
  * **USB Storage Stalls (`StoreJet` `Disk 1`)**: Check `disk` Event `153` (I/O retries) and `UASPStor` Event `129` (`Reset to device`) when diagnosing game stalls alongside `0x116` crashes.
  * **Remediation**:
    1. Issue `Restart-Computer -Force` over SSH to power-cycle the PCIe bus and cold-boot GPU firmware.
    2. Disable PCIe Link State Power Management (ASPM):
       `powercfg /setacvalueindex SCHEME_CURRENT SUB_PCIEXPRESS ee12f906-d277-404b-b6da-e5fa1a576df5 0; powercfg /setactive SCHEME_CURRENT`
    3. If recurring on high refresh rates (1440p @ 180Hz), fallback monitor refresh rate to 165Hz/144Hz, lock the PCIe x16 slot to **Gen 3** in UEFI BIOS, and reseat the GPU/power cable. Also consider rolling back via DDU outside the `621.xx` driver branch.

### Network Adapter & Link Speed Check
The physical network adapter is a Realtek PCIe GbE Family Controller:
```bash
ssh gamingpc 'pwsh -NoProfile -' << 'EOF'
# Check current negotiated link speed (should be 1 Gbps / 1000 Mbps)
Get-NetAdapter | Select-Object Name, Status, LinkSpeed

# Ensure energy-saving throttles remain disabled
Get-NetAdapterAdvancedProperty -Name "Ethernet" |
    Where-Object { $_.DisplayName -match "Energy|Green|Gigabit Lite|Power Saving" } |
    Select-Object DisplayName, DisplayValue
EOF
```
*Note*: If the link speed reports 100 Mbps, verify the physical Ethernet cable (must be 8-wire Cat5e or Cat6) and check the connected switch port.

### Startup Hygiene & Bloatware Watchdog
```bash
ssh gamingpc 'pwsh -NoProfile -' << 'EOF'
# Check startup commands
Get-ItemProperty "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run"
Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run"

# Guard against Gigabyte BIOS auto-injection or lingering services
Get-Service *Gigabyte*, *EasyTune*, *XTU* -ErrorAction SilentlyContinue
Get-ScheduledTask *GraphicsCardEngine* -ErrorAction SilentlyContinue
EOF
```
*Rule*: Gigabyte software (`EasyTune`, `@BIOS`, `GigabyteUpdateService`, `AppCenter`) and Intel XTU are removed. After repairs or reboots, Gigabyte's UEFI WPBT can re-inject `GigabyteUpdateService.exe` (stop + set `StartType = Disabled`, and disable "Gigabyte Utilities Downloader Configuration" in UEFI BIOS), and Windows repairs may re-add `OneDriveSetup` (`/thfirstsetup`) under `HKCU`, `HKU\S-1-5-19`, and `HKU\S-1-5-20` `...\Run`.
*`C:\Windows.old` Cleanup*: Use Disk Cleanup's `Previous Installations` handler (`StateFlags0099 = 2` on `HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VolumeCaches\Previous Installations`, then `cleanmgr.exe /d C: /sagerun:99`), NOT `Remove-Item`, because `C:\Windows.old` contains NTFS hardlinks to live system/user files.

### Steam Client / CEF Slowness (Orphaned Mod Proxy Hooks)
If Steam takes minutes to launch or hangs 10–30s loading Store/Library pages, check `C:\Program Files (x86)\Steam\logs\cef_log.txt` for missing plugin/extension warnings and search `C:\Program Files (x86)\Steam\bin\cef\` for leftover third-party proxy DLLs (e.g. **Millennium** `cef.win64\VERSION.dll` / `cef.win7x64\version.dll` — compare against `C:\WINDOWS\SYSTEM32\VERSION.dll` in `steamwebhelper` loaded modules). Remove orphaned hooks and purge `%LOCALAPPDATA%\Steam\htmlcache` with Steam closed.

### Explorer & Desktop Auto-Refresh Failure (F5 Glitch Triage)
- **Symptom:** Files created or deleted in Explorer or Desktop do not update automatically; deleted files linger as "ghost" icons giving "Item Not Found" errors on second deletion; manual F5 is required even after restarting `explorer.exe`.
- **Verified Primary Root Cause (2026-11-26/27 via `Windows.Storage.pdb`):**
  1. **Unreachable SMB Network Location Shortcut Deadlocks `CChangeNotify`:** The single-threaded central shell notification pump (`windows.storage.dll!CChangeNotify::s_ThreadProc`) blocks indefinitely inside `CheckForSpecialFolder` when probing an offline/sleeping UNC shortcut in `%AppData%\Microsoft\Windows\Network Shortcuts` (e.g. `LinWord (desktop-j3e3993)\target.lnk` -> `\\desktop-j3e3993\LinWord`). Because `CChangeNotify` is single-threaded, restarting `explorer.exe` immediately re-freezes all `SHChangeNotify` delivery system-wide.
  2. **`SeparateProcess = 1` Causes Zombie `/factory` Hosts:** On Windows 11 24H2/26H2 (WinUI 3 tabbed Explorer), **keep `SeparateProcess = 0`**. Setting it to `1` spawns isolated `explorer.exe /factory,{ceff45ee...}` processes that survive Task Manager restarts, leak handles/SMB leases, and desync shell notifications.
  3. **Secondary Factors:** Orphaned `Desktop\NameSpace` entries (e.g. uninstalled cloud clients), dead `MountPoints2` SMB shares, saturated `BagMRU`/`Bags` (>5,000 entries), `NoActiveDesktopChanges = 1`, `DontRefresh` != `0`, stalled `sihost.exe`, and stale jump-list (`f01b4d95cf55d32a.automaticDestinations-ms`) / icon cache databases.
- **Session 0 Gotcha (SSH):** `ssh gamingpc` runs in Session 0. `FindWindow("Progman")` returns `0` there, and you must **never** call `Start-Process explorer.exe` directly from SSH (rely on `AutoRestartShell` or launch via an `Interactive` scheduled task using `C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe`).
- **Permanent Remediation Recipe:**
```powershell
# 1. Inspect Network Shortcuts for offline/hanging SMB targets & move/remove stale ones
Get-ChildItem "$env:APPDATA\Microsoft\Windows\Network Shortcuts" -Force -ErrorAction SilentlyContinue

# 2. Stop all Explorer instances (including any /factory zombies) and Shell Infrastructure Host
Stop-Process -Name explorer, sihost -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 2

# 3. Keep unified Explorer process (SeparateProcess = 0), disable net crawling, fix policy flags
Set-ItemProperty "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" -Name "NoNetCrawling" -Value 1 -Type DWord -Force
Set-ItemProperty "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" -Name "SeparateProcess" -Value 0 -Type DWord -Force
Set-ItemProperty "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" -Name "NavPaneExpandToCurrentFolder" -Value 1 -Type DWord -Force

if (Test-Path "HKLM:\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer") {
    Set-ItemProperty "HKLM:\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer" -Name "NoActiveDesktopChanges" -Value 0 -Type DWord -Force
}

@(
    "HKLM:\SOFTWARE\Classes\CLSID\{BDEADE7F-C265-11D0-BCED-00A0C90AB50F}\Instance",
    "HKLM:\SOFTWARE\WOW6432Node\Classes\CLSID\{BDEADE7F-C265-11D0-BCED-00A0C90AB50F}\Instance"
) | ForEach-Object {
    if (-not (Test-Path $_)) { New-Item -Path $_ -Force | Out-Null }
    Set-ItemProperty -Path $_ -Name "DontRefresh" -Value 0 -Type DWord -Force
}

# 4. Purge stale Explorer Quick Access jump-list, dead MountPoints2, and icon/thumb caches
Remove-Item "$env:APPDATA\Microsoft\Windows\Recent\AutomaticDestinations\f01b4d95cf55d32a.automaticDestinations-ms" -Force -ErrorAction SilentlyContinue
Get-ChildItem "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\MountPoints2" -ErrorAction SilentlyContinue |
    Where-Object { $_.PSChildName -like "##*" } |
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
Get-ChildItem "$env:LOCALAPPDATA\Microsoft\Windows\Explorer" -Filter "*cache*.db" -ErrorAction SilentlyContinue |
    Remove-Item -Force -ErrorAction SilentlyContinue
Remove-Item "$env:LOCALAPPDATA\IconCache.db" -Force -ErrorAction SilentlyContinue

# 5. Let Winlogon auto-respawn sihost.exe & explorer.exe in Session 1 (verify with Get-CimInstance Win32_Process)
#    To verify auto-refresh live, query Desktop SysListView32 LVM_GETITEMCOUNT (0x1004) from an Interactive scheduled task.
```

---

## 5. WSL & SSH Key Quirks

- WSL 2 (Debian) is installed on the workstation. Before using Linux commands "in WSL", confirm it is running (`wsl --list --running`). When deliberately started, Windows repositories appear under `/mnt/c/...`.
- Do not install or run Node/npm on Windows when the task can be done in CT 103 or on PVE.
- **`ssh pve` alias gotcha**:
  The `ssh pve` alias works from Windows pwsh ONLY (`C:\Users\MohandL3G\.ssh\config` -> `192.168.0.51`). WSL's OpenSSH does not load it.
  From WSL, use the IP directly with a permission-fixed key copy (the Windows key is `0777` on the `/mnt/c` mount and ssh refuses it):
  ```bash
  mkdir -p /tmp/keys
  cp /mnt/c/Users/MohandL3G/.ssh/id_ed25519 /tmp/keys/id_ed25519
  chmod 600 /tmp/keys/id_ed25519
  ssh -i /tmp/keys/id_ed25519 root@192.168.0.51 'pct list'
  ```
