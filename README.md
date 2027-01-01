# Aseprite-Installer-Updater
I (think I) made a two-click Windows installer / auto-updater (double-click to start a .bat!) that compiles Aseprite from official source—with automatic Git, VS Build Tools, Skia matching, backups, and rollback.

[Download the Windows installer/updater](./Aseprite-Installer-Updater.bat).

Run the `.bat` file by double-clicking it. The startup menu lets you start an update, configure AIU, manage backups, reset preferences, or quit. Existing command-line switches remain available:

On first run, the updater checks the `.bat` file's directory and likely subfolders for a validated Aseprite installation. It asks you to choose an existing folder or confirm a new installation path before creating one.

- `--config` opens the directory and preference configuration.
- `--reset-config` resets preferences only; it does not delete installations, backups, or dependency caches.
- `--clean` removes only the dedicated AIU build directory (and refuses unowned custom build folders).
- `--backups` lists AIU backups and lets you restore or delete a selected backup.

The backup manager labels backups **Valid**, **Incomplete**, or **Corrupted**. Only **Valid** backups can be restored or deleted; incomplete and damaged folders are retained. A legacy backup without a completion marker is considered valid only when its available payload and SHA-256 manifest verify. Older backups may not contain managed-file or empty-directory metadata. Such backups can be restored when their available file hashes verify, but restored files are not assumed to be AIU-managed, and the updater warns when restoration details are unavailable.

Backups preserve file contents, relative paths, SHA-256 hashes, and file/directory creation and last-write timestamps where Windows permits. Other filesystem properties (such as ACLs, ownership, alternate data streams, or all timestamp precision) are not guaranteed to be preserved.

AIU uses Windows PowerShell 5.1 included with supported Windows installations; PowerShell 7 is not required.

AIU checks configured directory overlap before work begins. Recursive cleanup is limited to verified AIU staging, backup, cache, and build contents; changed or unclassified files are retained, and an older build folder without a verifiable ownership inventory may require choosing a new empty build folder.

Dependency discovery revalidates saved paths and AIU cache contents, then searches `PATH` and selected local folders before offering a broader drive scan or verified download for only missing components. The default download cache is `AIU-Dependencies` beside the `.bat` file. External CMake, Ninja, and Skia installations are used in place and are never copied, marked as AIU-owned, or removed by dependency cleanup. Outdated components can be updated into a separate AIU-managed cache by default; in-place updates require a verified AIU ownership record. Version checks do not by themselves prove an external binary's publisher or origin.

The code is free-to-use for personal use only, modification is not permitted.
I am open to suggestions and will fix bugs (can't promise a regular schedule though). Windows may show a warning prompt stating that the publisher could not be verified. If you are not sure on whether to run the .bat file, please verify the code (your PC definitely comes before a two-click master-updater!). 

**BETA SOFTWARE — USE AT YOUR OWN RISK**

This project is currently in beta. It may contain bugs, incomplete features, or unexpected behaviour. Please report issues through the GitHub Issues page.

This is an unofficial, community-developed utility. It is **not affiliated with, endorsed by, sponsored by, or associated with Aseprite or its developers**.

Aseprite is a separate project. All Aseprite trademarks, source code, and other associated rights belong to their respective owners.
