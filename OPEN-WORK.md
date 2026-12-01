# Open work — update-studio-kh

Only open work for this repo. Update in the same commit whenever work starts, changes, or finishes.
Keep this file public-safe: no home paths, no hostnames or network addresses, no secrets.
History belongs in git log and receipts; failure patterns belong to the plugin's issue directory.

- [ ] **A rotate-then-hold readback on the Gateway test Mac is still owed** — 0.1.90 reads each app's
  own `KHHoldTokenFile`, refuses with the file's path when a declared file is missing, and uses the
  shared file only when the plist names none; the contract is measured on this Mac. The Gateway test
  Mac is where the apps that keep their own credential are installed. **Next:** rotate the shared
  token there and hold each of those apps with its own credential, then read back 200.
