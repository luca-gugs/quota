# Quota

A native macOS menu-bar panel showing plan usage for your Claude and Codex accounts, with an optional large desktop widget.

**Status (2026-10-01): working with live data.** The panel reads real Claude and Codex usage and refreshes it automatically. The desktop widget needs a build signed with your personal team (see below).

## How it reads usage

Quota never manages logins itself.

- **Claude with [claude-swap](https://github.com/realiti4/claude-swap)** (preferred): if `cswap` is installed, Quota runs `cswap list --json` and shows every account it manages, live, with the active one marked. claude-swap owns the stored logins and their refreshes. It's installed pinned (`uv tool install 'claude-swap==0.26.0'`). Switch accounts with the **Switch** button on a Claude card (or right-click → Switch Claude Code to This Account), or with `cswap switch` in a terminal. Quota resolves the account's current slot by email + organization at click time, runs `cswap switch N --json`, and shows claude-swap's reason if it refuses. Running Claude Code sessions pick up the change within about 30 seconds. Don't use `cswap auto`.
- **Claude without claude-swap** (fallback): reads the login Claude Code stores in the Keychain (`Claude Code-credentials`, via `/usr/bin/security`). It then calls the same usage and profile endpoints Claude Code's `/usage` uses (`api.anthropic.com/api/oauth/usage` and `/profile`). The endpoints are undocumented and may change. Quota is read-only: it never refreshes, copies, stores, or logs the token. If the token has expired, the card says so until Claude Code refreshes it.
- **Codex**: runs `codex app-server` and calls `account/read` and `account/rateLimits/read`. Codex owns authentication. The `codex` path is found through your login shell, so nvm and Homebrew installs work, or you can set it in Settings.

Claude accounts are keyed by email plus organization, which both Claude sources report. Codex accounts are keyed by their account ID. Without claude-swap, when you log out of one Claude account and into another, the previous account's card stays with its last reading ("updated 3 hr. ago"). Once a window's reset time passes, that window shows "Reset since last reading" instead of old usage. Right-click a card to forget it.

Refreshes run every 5 minutes, when you open the panel (if more than a minute has passed), after waking from sleep, and on demand.

Quota lives in the menu bar. Opening it again from Spotlight, Finder, or the app launcher shows the same usage panel in a window, which helps when the menu bar has no room for the icon (for example beside a MacBook notch). Clicking the desktop widget does the same. Only one copy runs at a time: launching a second copy hands off to the running one.

**Alerts:** when any window (session, weekly, per-model such as Fable, or Codex weekly) reaches 90%, Quota posts a notification once, and again only after that window resets. If another Claude account has room on the same limit, the notification names it. Change the threshold, turn alerts off, or send a test in Settings. Notifications only work in a signed build.

## Build and run

Requires Xcode with the macOS SDK and macOS 14 or later. Python 3 is only needed to regenerate the project.

```sh
make check   # tests + unsigned app/widget build
build/DerivedData.noindex/Build/Products/Debug/Quota.app/Contents/MacOS/Quota --print-usage   # one refresh, printed as JSON (no tokens)
```

`make check` builds unsigned. An unsigned build runs the menu-bar panel, but it can't post notifications or share data with the widget.

```sh
make install   # tests, signed Release build, signature checks, install to /Applications, relaunch
```

`make install` signs with the team in the ignored `Quota/Configuration/Local.xcconfig` (`DEVELOPMENT_TEAM`), and refuses any team listed in `QUOTA_NEVER_SIGN_WITH` there. It selects the certificate by the team ID inside it, not by display name, because certificate names can be misleading. It signs by fingerprint with manual signing and no automatic provisioning. Before touching `/Applications`, it verifies the team on both the app and the widget, the App Group entitlements, and the widget sandbox. It only ever replaces an existing Quota.app. Re-run it after every change; notification permission and Open at login persist across reinstalls. Build products go under `build/*.noindex` and are unregistered from LaunchServices, so only `/Applications/Quota.app` shows up in the app launcher and widget gallery.

`make generate` regenerates `Quota.xcodeproj`, the Info.plists, and the entitlements from `scripts/generate-project.py`.

## Layout

- `Quota/Core/Snapshot.swift`: shared model, account merge rules, and the atomic snapshot store (app and widget).
- `Quota/Core/UsageParsing.swift`: pure parsers for Claude and Codex responses.
- `Quota/App/Providers.swift`: Keychain, HTTP, and `codex app-server` access, all with timeouts.
- `Quota/App/Notifications.swift` and `Quota/Core/LimitAlerts.swift`: limit alerts (delivery, and the testable decision of when to alert).
- `Quota/App/QuotaApp.swift`: refresh model, menu-bar panel, settings, and the `--print-usage` diagnostic.
- `Quota/Widget/QuotaWidget.swift`: large widget reading the shared snapshot.
- `Quota/Assets.xcassets`: app icon, rendered from `scripts/make-icon.swift` with `make icon` (a usage gauge; no Anthropic or OpenAI marks).
- `Quota/Tests/SnapshotTests.swift`: store, account switching, and parser tests against synthetic fixtures.

The companion app is not sandboxed, because it runs the Codex CLI and reads Claude Code's Keychain item. The widget is sandboxed and reads only the shared snapshot, which never contains credentials.
