# Changelog

PimWatch uses [semantic versioning](https://semver.org). The module and the app share one version number, and each release is a git tag (`v0.3.0`).

- **MAJOR:** a breaking change (renamed commands, a config format that needs migrating)
- **MINOR:** a new feature
- **PATCH:** a bug fix

## 0.4.0 (2026-12-17)

### PIM Watch for Windows (new)
- **Standalone tray app,** `module/PimWatch/PimWatch-Tray.ps1`: PowerShell 7 with WPF. It doesn't need Claude, and it needs no app registration, since it uses the same Az PowerShell sign-in as the module.
- **Same features as the Claude app:** tray icon with count and colour, expiry notifications, deactivate, activate from the eligible list, the hidden double-click on the countdown, and privacy mode on Alt+Shift+P (global).
- **Closing the window hides it to the tray.** Exit is in the tray menu.
- **Install:** `./install.ps1 -Tray` adds it to Startup and the Start menu. To start it by hand, run `Start-PimWatchTray`.

## 0.3.1 (2026-12-14)

### App
- **Renew is now a double-click on the countdown.** Alt+click opened Claude's comment mode in the artifact viewer instead.

## 0.3.0 (2026-12-04)

### App
- **Privacy mode (Alt+Shift+P, global shortcut):** blurs the window and strips roles and subscriptions from the tray tooltip and menu. It also holds back notifications until you unhide. The mode persists across restarts.
- **Renew is hidden** from the interface.
- **Quieter texts:** no status while keeping an active role going; only failures are shown and notified.
- **Version shown in the footer,** with a warning when the module is older than the app.

### Module
- `Get-PimAppStatus` reports the module version.

## 0.2.0 (2026-12-02)

- **Renamed** PimCockpit → PimWatch (module, data folder `~/.pimwatch`, app).
- **PIM Watch tray app** (Claude desktop app): tray countdown, expiry notifications, renew/deactivate/activate, background refresh.
- **App entry points:** `Get-PimAppStatus` and `Invoke-PimAppAction` (JSON output, no prompts).
- **`Connect-Pim -Remember`** keeps the sign-in, so the app can refresh in the background.
- **Table:** active roles only by default (`pim -All` for eligible ones), invariant date format, SCOPE always visible.
- **Connect-Pim** no longer asks for a subscription.
- **`install.ps1`** for a one-command install.

## 0.1.0 (2026-12-02)

- **First version** (as PimCockpit): status across Azure resources, Entra roles and PIM groups; prompt segment; bundles; policy-aware durations; safe renew; audit log.
