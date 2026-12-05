<p align="center">
  <img src="assets/Assets.xcassets/AppIcon.appiconset/AppIcon-mac-256.png" width="128" height="128" alt="whyCloud Backup logo">
</p>

<h1 align="center">whyCloud Backup</h1>

<p align="center">
  Scheduled local iPhone and iPad backups on macOS.
</p>

**whyCloud Backup** is a lightweight macOS menu bar app for backing up your iPhones and iPads locally on a schedule.

## How it works

- **Waits for an unlock:** Apple doesn’t allow backups to start while an iPhone or iPad is locked without its passcode. During your scheduled window, the app watches Wi-Fi and kicks off the backup as soon as it catches your device unlocked.
- **Same mechanism as Finder:** Backups run through macOS’s built-in backup system (the same one **Finder** uses), saving encrypted backups into Finder’s normal `MobileSync/Backup` folder.
- **Once per schedule:** Each device backs up once per configured day interval inside an allowed time window (or anytime if none are set), retrying later if disconnected.

## 1. Set up your Mac

1. Download the latest release from [Releases](https://github.com/vecmezoni/whycloud-backup/releases) (requires macOS 14 or later) and drag **whyCloud Backup** to **Applications**.
2. Launch **whyCloud Backup**, click **Grant Full Disk Access…** in the menu bar, and enable it in **System Settings ▸ Privacy & Security ▸ Full Disk Access**.
3. Open **Settings…** to set how often in days to back up (**Frequency**) and add any **Allowed Times** windows (leave empty to allow backups at any time). You can also toggle **Open at Login** in the menu bar.

## 2. Set up your iPhone or iPad

1. Click **Pair New Device…** in the menu bar, connect your device via USB, unlock it, and tap **Trust** + enter your passcode when prompted (pairing also enables Wi-Fi backups).
2. Encrypted backups are required. If encryption isn't already enabled on the device, open **Devices ▸ *Your Device* ▸ Encryption ▸ Turn On Encryption…** in the menu bar to set a backup password. Keep this password safe — backups cannot be restored without it.
3. Keep your Mac and device on the same Wi-Fi network. Whenever the device is unlocked inside an allowed window (or anytime if no window is set), **whyCloud Backup** will back it up automatically.

## Disclaimer

This software is provided as-is. **The author holds no responsibility for your backups** or any data loss — always verify that your backups are intact.

## Technical details

- **Discovery & pairing:** Dynamically loads macOS’s `MobileDevice.framework` to listen for USB and Wi-Fi device connections in real time. Pairing over USB establishes trust, turns on Wi-Fi sync (`EnableWifiConnections`), and lets the app manage backup encryption passwords.
- **Unlock detection:** When a backup is due, the app polls attached Wi-Fi devices every 75 seconds to confirm encryption is enabled (`WillEncrypt`) and the device is unlocked (`PasswordProtected`). Once seen unlocked, it waits 25 seconds before starting so a quick check of your phone doesn’t trigger a backup.
- **Running backups:** Devices are queued one at a time using macOS’s built-in `AppleMobileBackup` tool, saving straight into Finder’s `~/Library/Application Support/MobileSync/Backup/` folder (which requires Full Disk Access). Idle system sleep is paused while pairing or a backup is active.
- **Retries & reliability:** Locked or asleep devices quietly retry (after 75 seconds if locked, 4 minutes if unreachable) without using up failure retries; actual backup errors retry up to 3 times per window (15 min, then 45 min). State is written atomically (`fsync` + `rename`) under `~/Library/Application Support/whyCloud Backup/`, an `flock` guard prevents duplicate instances, and updates check GitHub Releases via `AppUpdater`.
