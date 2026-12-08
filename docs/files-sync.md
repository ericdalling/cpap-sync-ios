# Sync directly to Files

Choose a writable folder in Files, then tap **Start Sync** (or tap it first to choose a folder). Once the folder is selected, the app checks the card and asks iOS to join its Wi-Fi if needed. The app remembers the selection when iOS and the provider allow it. Use a dedicated folder under **On My iPhone** or **On My iPad** to keep your data local. Choosing a cloud provider lets that provider upload your data; the app does not send it anywhere itself.

The sync preserves the card's folder structure and compares files at the same relative path. Missing or changed files are written atomically; identical files are left intact. It never writes to the card or deletes unrelated files. Existing app-private backups and their export option remain separate. If the provider loses access, choose the folder again. Keep the app open until syncing finishes.

The card's existing listing metadata is not enough to prove that an arbitrary Files copy and the card still have identical content. This first slice downloads ambiguous entries to compare bytes, without rewriting ones that match. It does not claim a network-speed improvement. #34 tracks validation of reliable version metadata for true network skips; #39 tracks the physical folder/provider and interruption checks.

If a transfer fails or is canceled, **Copy diagnostic report** retains the last aggregate for that attempt without a filename or network details. Counts reflect completed processing; files that were still pending aren't reported as saved.
