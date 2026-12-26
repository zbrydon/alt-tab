# AltTab

Option+Tab window switcher for macOS. Single Swift file, ~120KB binary, no dependencies, Command Line Tools only. Requires the Accessibility permission. Screen Recording is optional: with it, tiles show live window previews; without it, app icons.

## Build and run

```sh
make run        # build AltTab.app and launch it
make install    # copy to ~/Applications and launch
```

On first launch, grant Accessibility (and optionally Screen Recording) in System Settings > Privacy & Security, then relaunch (`make run`).

Launch at login: System Settings > General > Login Items > add `~/Applications/AltTab.app`.

Quit: `killall AltTab`.

## Keys

| Keys              | Action                                              |
| ----------------- | --------------------------------------------------- |
| Option+Tab        | next window (quick tap toggles the two most recent) |
| Option+Shift+Tab  | previous window                                     |
| Option+Arrow keys | move selection (wraps at the edges)                 |
| Option+Esc        | cancel                                              |
| release Option    | switch to selection                                 |

The selected tile shows a close button (closes that window) and a quit button (quits its app). Hover to select, click a tile to switch to it, click anywhere else to cancel.

## Tests

```sh
make test                      # every scenario, about 2.5 minutes
make test ONLY=tab-switch      # one scenario, or several separated by commas
make test REPEAT=3             # each scenario three times
make test-apps                 # Ghostty, Firefox Developer Edition and Zed
```

The tests drive the real AltTab.app with real key presses, clicks and windows, then check which window has focus. They take over keyboard and focus, so keep your hands off while they run; `killall e2e` stops them. The terminal needs the Accessibility permission.

They quit the running AltTab and afterwards restore its saved order and relaunch it. `make test` uses small test apps (`tests/Fixture.swift`). `make test-apps` opens new windows in the real apps and closes them again.

"Inconclusive" means a scenario could not be set up, usually because something else took focus. Run it again.

## Keeping the permission across rebuilds

macOS ties the Accessibility grant to the code signature. The default ad-hoc signature changes every build, so the grant is lost. Fix it once with a self-signed certificate:

1. Create the identity from the CLI (Keychain Access's Certificate Assistant may not be available):
   ```sh
   d=$(mktemp -d) && chmod 700 "$d"
   printf '[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=AltTab Local\n[ext]\nbasicConstraints=critical,CA:false\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\n' > "$d/c.cnf"
   /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$d/c.cnf" -keyout "$d/k.pem" -out "$d/c.pem"
   /usr/bin/openssl pkcs12 -export -inkey "$d/k.pem" -in "$d/c.pem" -out "$d/id.p12" -passout pass:x
   security import "$d/id.p12" -k ~/Library/Keychains/login.keychain-db -P x -T /usr/bin/codesign
   rm -rf "$d"
   ```
   `security find-identity -p codesigning` shows it as `CSSMERR_TP_NOT_TRUSTED`; that is fine for local signing.
2. `make` (the Makefile signs with `AltTab Local` by default; override with `make SIGN_ID="..."`, or `SIGN_ID=-` for ad-hoc). When codesign asks for keychain access, choose Allow, not Always Allow: Always Allow lets any process you run sign as `AltTab Local` and inherit this app's Accessibility and Screen Recording grants.
3. Re-grant Accessibility and Screen Recording once. Later rebuilds keep them.

If the permission gets stuck, `make reset` clears it.
