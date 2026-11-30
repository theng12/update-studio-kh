# Open work — update-studio-kh

Only open work for this repo. Update in the same commit whenever work starts, changes, or finishes.
Keep this file public-safe: no home paths, no hostnames or network addresses, no secrets.
History belongs in git log and receipts; failure patterns belong to the plugin's issue directory.

- [ ] **A failed check still reads as “Not checked yet”** — after a successful check the page shows
  the time and source; a check that fails shows neither, and the reason it failed is not on the page,
  so a Mac on the public feed can fail every check and look merely unchecked. **Next:** render the
  last check's outcome and reason from the helper's own record, including a failed one.
- [ ] **The first paint still waits for the first check** — the window shows “Checking…” until a
  check finishes, and a check's own feed reads are bounded at a minute each across several sources,
  so a Mac whose feed cannot be reached still waits before any row appears. 0.1.90 removed the
  artwork from that wait, not the check itself. **Next:** draw the apps installed on this Mac from
  disk on the first paint, marked as not yet compared with the feed, and let the check's rows
  replace them.
- [ ] **Feed artwork is named but published nowhere** — measured 2026-11-30 on the live feed: 7 of 14
  rows name an `<sha>-icon.png` and the other 7 name none, and every named address still answers 404,
  so a fresh Mac draws a placeholder on every card. 0.1.90 stops the list waiting on them and draws
  an installed app from its own bundle; it cannot invent artwork. **Next:** the feed producer
  publishes the icons the rows name — beside each release's own assets or beside the feed, which
  `Agent.feedIcon` tries — and rows with no icon field get one from their app's bundle at publish
  time. The feed build should also print one line per row whose icon does not answer anonymously
  (`icon: <app> <name> does not answer (404); its card shows a placeholder`), so a row pointing at
  nothing is never silent.
- [ ] **A rotate-then-hold readback on the Gateway test Mac is still owed** — 0.1.90 reads each app's
  own `KHHoldTokenFile`, refuses with the file's path when a declared file is missing, and uses the
  shared file only when the plist names none; the contract is measured on this Mac. The Gateway test
  Mac is where the apps that keep their own credential are installed. **Next:** rotate the shared
  token there and hold each of those apps with its own credential, then read back 200.
