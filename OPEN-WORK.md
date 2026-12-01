# Open work — update-studio-kh

Only open work for this repo. Update in the same commit whenever work starts, changes, or finishes.
Keep this file public-safe: no home paths, no hostnames or network addresses, no secrets.
History belongs in git log and receipts; failure patterns belong to the plugin's issue directory.

- [ ] **The feed is stamped before its rows' facts are true** — `published_at` is set at pass start,
  before the assets are read. Measured on the claim-pool 0.2.312 pass: the pass began at
  `18:00:18.859Z` and stamped `18:00:19.120Z`, then read assets for minutes and took in a release
  published at `18:02:53Z`, so the served envelope is stamped 154 s before a release it names. Every
  row's bytes are correct; the stamp's meaning is wrong. **Next:** stamp `published_at` at the moment
  the feed is signed/committed, after every row's asset has been read. Check: a pass started before a
  release lands still stamps after that release's `published_at`. (issue `20261202-1`)
- [ ] **`catalog.json` is generated, but rows still lack `min_macos`** — the feed producer now projects
  a catalog from the same signed rows on every publish and refuses (naming the app and the field)
  rather than write a partial file. The one value a row does not yet carry is `min_macos`, read from
  the shipped bundle; until each app's row carries it in `extras`, the catalog is refused and the
  served file is left untouched. **Next:** capture `min_macos` from each release's bundle at publish
  time so every row gains it, then the page (its own repo) renders the generated file.
- [ ] **A rotate-then-hold readback on the Gateway test Mac is still owed** — 0.1.90 reads each app's
  own `KHHoldTokenFile`, refuses with the file's path when a declared file is missing, and uses the
  shared file only when the plist names none; the contract is measured on this Mac. The Gateway test
  Mac is where the apps that keep their own credential are installed. **Next:** rotate the shared
  token there and hold each of those apps with its own credential, then read back 200.
