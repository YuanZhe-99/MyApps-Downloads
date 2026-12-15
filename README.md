# MyApps-Downloads

Independent pure-Dart package for download queues, aria2 JSON-RPC 2.0 control (including magnet `followedBy` GID chaining and restart recovery), resumable HTTP(S) downloads, configurable directory organization (`Year/Quarter/Anime/Episode`), automatic sidecar subtitle discovery, manual-copy auto-matching, portable per-library incremental SQLite index databases (`.myanime_index.db`, with automatic migration from legacy `.myanime_index.json`), and multi-library coordination (local folders, Android SAF, and SMB shares).

This package contains **no Flutter dependencies and no app-specific binaries**. Applications supply platform `aria2c` lifecycle management, SAF/SMB filesystem adapters, and store-flavor exclusion.
