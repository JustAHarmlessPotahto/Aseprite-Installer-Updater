# Aseprite-Installer-Updater
I (think I) made a two-click Windows installer / auto-updater (double-click to start a .bat!) that compiles Aseprite from official source—with automatic Git, VS Build Tools, Skia matching, backups, and rollback.

[Download the Windows installer/updater](./Aseprite-Installer-Updater.bat).

Run the `.bat` file by double-clicking it, or use these optional command-line switches:

On first run, the updater checks the `.bat` file's directory and likely subfolders for a validated Aseprite installation. It asks you to choose an existing folder or confirm a new installation path before creating one.

- `--config` opens the directory and preference configuration.
- `--reset-config` resets preferences only; it does not delete installations, backups, or dependency caches.
- `--clean` removes only the dedicated AIU build directory (and refuses unowned custom build folders).
- `--backups` lists AIU backups and lets you restore or delete a selected backup.

The code is free-to-use for personal use only, modification is not permitted.
I am open to suggestions and will fix bugs (can't promise a regular schedule though). Windows may show a warning prompt stating that the publisher could not be verified. If you are not sure on whether to run the .bat file, please verify the code (your PC definitely comes before a two-click master-updater!). 

**BETA SOFTWARE — USE AT YOUR OWN RISK**

This project is currently in beta. It may contain bugs, incomplete features, or unexpected behaviour. Please report issues through the GitHub Issues page.

This is an unofficial, community-developed utility. It is **not affiliated with, endorsed by, sponsored by, or associated with Aseprite or its developers**.

Aseprite is a separate project. All Aseprite trademarks, source code, and other associated rights belong to their respective owners.
