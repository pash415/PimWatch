# PimWatch

See which Azure PIM roles you have active, when they expire, and renew them before they lapse. It works across all of a customer's subscriptions at once, and comes in two parts:

- **`module/PimWatch`**: a PowerShell 7 module covering status, the prompt segment, bundles, renew, deactivate and an audit log. It works for Azure resource roles, Entra roles and PIM groups.
- **`app/`**: **PIM Watch**, a tray app for Windows and Mac. It shows the countdown in the system tray and notifies you before a role expires, so no terminal is needed. It runs as a Claude desktop app and uses the module in the background.

```
#   STATE   LEFT  ENDS        ROLE         SCOPE
0   ACTIVE  0:11  15:24       Contributor  cust-prod-app
1   ACTIVE  2:47  18:00       Owner        cust-shared-hub

2 active · 30 eligible (pim -All to list them) · 15:13:02
```

## Quick start

```powershell
# PowerShell 7+ (winget install Microsoft.PowerShell)
git clone https://github.com/pash415/PimWatch.git
cd PimWatch
./install.ps1            # adds -WithExtras for toasts and the interactive picker
Connect-Pim -TenantId <customer-tenant> -SkipGraph
pim
```

Without `-SkipGraph`, Entra roles and PIM groups are included too. That needs `Microsoft.Graph.Authentication` and admin consent in the customer tenant (see Known limits).

## Architecture

```
PIM Watch (tray app, app/index.html)      terminal: pim, pimr, pimw, prompt segment
            │  writes ~/.pimwatch/req-*.json,           │
            │  runs pwsh app-runner.ps1                   │
            ▼                                             ▼
                  PimWatch module (PowerShell 7)
                  Get-PimAppStatus / Invoke-PimAppAction (JSON, no prompts)
                        │ Az.Accounts (Invoke-AzRestMethod)   │ Microsoft Graph (optional)
                        ▼                                     ▼
       ARM Microsoft.Authorization role*Schedule* APIs   roleManagement + privilegedAccess/group
```

All Azure logic lives in the module, so the terminal commands and the app behave the same way.

## Daily use

| Command | What it does |
|---|---|
| `Connect-Pim -TenantId <customer> [-ClientId <app>] [-Remember]` | Connects Az and Graph to the same tenant, requesting only the PIM scopes. By default the sign-in lasts for this process only. `-Remember` keeps it in Az's normal encrypted user cache, which the tray app needs |
| `pim` | Shows your active roles, soonest expiry first, red when under `WarnMinutes`. `pim -All` also lists the eligible ones |
| `pimw` | Opens a live dashboard with desktop alerts. Keys: **r** renew expiring · **a** activate · **d** deactivate · **q** quit |
| `pima` | Opens a picker to activate roles |
| `pima acme-deploy` | Activates a whole bundle from `config.json`. Shows the list and asks y/N first (`-Force` skips this) |
| `pima -Role Contributor -Scope 'acme-*' -Duration max` | Activates by wildcard, using the longest duration the policy allows |
| `pimr` | Renews everything expiring within `WarnMinutes` (`-Within 60`, `-Pick`). Waits for the deactivation to finish, retries the activation, and alerts loudly if a role ends up inactive |
| `pimd -All` | Deactivates everything when you're done |
| `Get-PimLog -Since (Get-Date).AddDays(-30)` | Shows the activation history (audit trail and time reporting) |

Durations accept `PT4H`, `4h`, `90m` or `max`. If a request exceeds the role's policy maximum it's **clamped**, and the tool tells you. If the policy requires a ticket, the tool asks for one. When a policy can't be read (common for non-admin users on Entra roles), the tool says so. If Azure then rejects the duration, it retries with 1 hour.

## Prompt segment: always visible, no command needed

```powershell
# In $PROFILE
Import-Module PimWatch
function prompt { "$(Get-PimPrompt) PS $($PWD.Path)> " }
```

This shows `PIM 3 ▲0:11`, meaning 3 active roles with 11 minutes left on the soonest. It's green, then yellow, then red as that time runs down. The segment reads only a local cache, so it adds no delay. Any `pim*` command refreshes the cache, and a trailing `?` means the data is over 30 minutes old.
For oh-my-posh, add a `command` segment that runs `Get-PimPrompt -NoColor`.

## Versions

The module and the app share one version, which you can see with `Get-Module PimWatch -ListAvailable` or in the app's footer. [CHANGELOG.md](CHANGELOG.md) lists what changed, and each release has a git tag.

To release a new version:
1. Bump `ModuleVersion` in `module/PimWatch/PimWatch.psd1` and `APP_VERSION` in `app/index.html`.
2. Add a section to `CHANGELOG.md`.
3. Commit, then tag it with `git tag v0.4.0` and `git push --follow-tags`.

To update your own install: `git pull`, then `./install.ps1`.

## PIM Watch for Windows (no Claude needed)

This is a standalone tray app in PowerShell 7 (WPF), with the same features as the Claude desktop app.

```powershell
git clone https://github.com/pash415/PimWatch.git
cd PimWatch
./install.ps1 -Tray
```

That command installs the module, adds **PIM Watch** to Startup and the Start menu, and starts it. The first time, click **Sign in** in the window and enter the customer's tenant. The sign-in is then remembered.

- **No app registration.** It signs in through Az PowerShell (Microsoft's own pre-approved app), as you, with your own rights.
- **Closing the window hides it to the tray.** Exit is in the tray menu.
- **Alt+Shift+P** hides everything (privacy mode).
- **Requirements:** Windows, PowerShell 7 and Az.Accounts (`install.ps1` installs Az.Accounts).

## Tray app: PIM Watch

`app/index.html` is a Claude artifact that installs as a desktop app from the Claude desktop app, through the artifact `desktop` capability. It shows:

- a tray icon with the number of active roles and the time left on the soonest (green, then yellow, then red)
- a notification before a role expires
- a window to renew, deactivate and activate roles, with a justification and duration
- a background refresh every 5 minutes

It needs the module installed, and `Connect-Pim -Remember` (the app's **Sign in** button runs it), so it can refresh without an open terminal.

## Roadmap

- **v2, a standalone Electron app:** calls the PIM REST APIs directly, signing in with MSAL, so it runs without PowerShell or the Claude desktop app. A colleague asked for this, so it can be shared within Accigo. The open decision is the client ID: an own multi-tenant app registration, or reusing an existing sign-in.

## Design choices: the CISO view

- **Nothing renews automatically.** Renewing is always a deliberate key press or command, so just-in-time stays just-in-time.
- **Renewing means deactivating and then activating again.** PIM has no in-place extend for activations. Expect a few seconds without access during the swap, and Azure refuses to deactivate a role in the first 5 minutes after activation.
- **No tokens are written to disk by default.** `Connect-Pim` uses `-Scope Process` for Az and `-ContextScope Process` for Graph. `~/.pimwatch/` holds only `status.json` (role and scope names plus end times) and `activations.csv`. On Mac and Linux both files are chmod 600 and the folder is 700. Set `"Cache": false` to turn the cache off; the prompt segment won't work without it.
- **No global default justification.** It's typed for each activation, or set per bundle item for routine tasks. Renewals always ask.
- **Confirmation for broad actions:** activating several roles, or any Entra role, through a wildcard or bundle lists them and asks y/N first.
- **Renewing a role that needs approval asks first,** because access stays off until someone approves.
- **Eligibility inherited through a group works.** Requests always carry your own object id, not the group's.

## Known limits

- **Graph consent:** the 6 delegated PIM scopes need admin consent. Consenting them on the shared *Microsoft Graph Command Line Tools* app grants them to every Graph PowerShell user in the tenant. A cleaner option to offer the customer is a dedicated app registration with "assignment required" and Conditional Access, used through `-ClientId`. Without Graph, `Connect-Pim -SkipGraph` still gives you Azure resource roles.
- **Undocumented tenant-root ARM query:** `asTarget()` at tenant root returns every scope in one call. It works, but it isn't documented, so if it's refused the module loops over subscriptions instead.
- **Group names:** if Graph refuses `$expand=group`, the Scope column shows group ids. Bundle items for groups then need the id, or the `GroupMember.Read.All` scope so names can be looked up.
- **MFA and authentication context:** if Conditional Access requires a step-up on activation, the request fails with a hint. Reconnect, or activate that role once in the portal. "MFA on activation" can be satisfied by the MFA from your sign-in hours earlier; for critical roles, an authentication context with sign-in frequency set to *every time* is the real control.
- **Approval-required roles:** these return `PendingApproval` (shown in yellow) and appear as active once approved.
- **One tenant per session.** To switch customers, run `Connect-Pim -TenantId <other>`.
