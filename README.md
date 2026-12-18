# UpMon

A small tool that runs on one Windows PC and answers one question at a glance: **is anything we depend on down right now?**

- **Vendor status pages**: Atlassian Statuspage (used by Jira, GitHub, Zoom, Cloudflare, Dropbox and many others), Instatus, Status.io, Slack, Google Workspace/Cloud, and any RSS/Atom status feed.
- **Cloud websites without a status page**: HTTP check, with an optional "page must contain this text" rule and an optional slow-response threshold.
- **On-premise Windows servers**: ping, TCP ports (for example 445, 1433, 3389) and Windows services (for example `MSSQLSERVER`, `NTDS`, `W3SVC`).
- **Dashboard**: a single `dashboard.html` file that refreshes itself, plus `status.json`. Dark mode by default, with a light-mode toggle and your own logo.
- **Settings page**: add, edit and remove what's monitored, and export or import the config, from your browser on the monitor PC. No hand-editing of JSON needed.
- **Alerts**: email (SMTP) and/or a Microsoft Teams channel, sent when something goes down and again when it recovers.

There's no install, no database and no server. It's plain PowerShell, so it works with the Windows PowerShell 5.1 that ships with Windows 10/11 and Server 2016+, and with PowerShell 7. The only things it keeps on disk are three small files in `output\`.

![Dashboard preview](docs/dashboard-preview.png)

## Quick start

1. Download or clone this repository to the PC that will run it, for example `C:\UpMon`.
2. Double-click **`Start-UpMon.cmd`**. On first run it copies `config.example.json` to `config.json`.
3. Add your vendors, websites and servers on the settings page at **http://localhost:8765/settings**. You can also edit `config.json` by hand; its comments explain every option. The example server entries are disabled until you put in real host names.

The dashboard opens in your browser and refreshes every check interval. Config changes are picked up on the next check, so you don't need to restart.

If Windows blocks the files because they were downloaded, right-click each one, choose **Properties** and tick **Unblock**. Or run `Get-ChildItem C:\UpMon -Recurse | Unblock-File`.

**Your settings stay private.** `config.json`, `smtp-credential.xml`, `output\` and a root-level `logo.png` are listed in `.gitignore`, so your real host names, Teams webhook URL and email settings are never committed. Only `config.example.json` is tracked.

## Settings page

While UpMon is running, open **http://localhost:8765/settings** on the PC that runs it. The dashboard served at http://localhost:8765/ also has a **⚙ Settings** button.

**What you can do there:**
- **Add vendor status pages, websites and servers** with a form. Fields that don't apply to the chosen status page type are hidden. Typos are caught before saving: bad URLs, invalid port numbers, duplicate names, and a server with no checks.
- **Edit, disable or delete** anything already configured. Disabled items stay in the config but aren't checked or shown on the dashboard.
- **See each item's current status** next to it, refreshed every 10 seconds.
- **Export** the whole config as a file, to keep a copy or move UpMon to another PC. The export includes your Teams webhook URL and email settings, so store it somewhere private.
- **Import** a config file to replace the current one. You'll see a summary of what's in the file first, with a warning if it has no alert settings.

**How saving works:**
- Changes are written to `config.json` straight away, and UpMon re-checks within a few seconds rather than waiting for the next interval.
- Before every save or import, the previous `config.json` is copied to `config-backups\`. The last 20 versions are kept, and the folder is ignored by git.
- Saving from the page rewrites `config.json` without its explanatory `//` comments. `config.example.json` keeps the full reference, and hand-editing `config.json` still works.
- If someone edits `config.json` by hand while the page is open, the page refuses to overwrite their change. It reloads the latest version and asks you to redo yours.

**Who can use it:**
- Only the PC running UpMon. The page listens on `localhost`, so other computers can't reach it, and the dashboard opened from the network share has no Settings button.
- **Anyone logged in to that PC** can use it, including other user accounts. The page can change things the monitor does with its account's rights, such as where the dashboard is written. If people you don't trust can log in to the monitor PC, turn the page off.
- **Requests from other websites are blocked**, so a web page open in a browser on that PC can't change your config.

**Settings:**
- Use a different port with `"WebPort"` in Settings, or set it to `0` to turn the page off. A port change needs a restart.
- The page only runs while UpMon runs continuously. It isn't available in `-Once` mode.

## Theme and logo

Both live under `Settings` in `config.json`:

```json
"Theme": "dark",
"LogoPath": "logo.png",
"LogoHeight": 44
```

- **Theme**: `dark` (default), `light`, or `auto` (follows each viewer's Windows light/dark setting). There's also a **Light / Dark** button on the dashboard. Each person's choice is remembered in their own browser and overrides the default.
- **LogoPath**: the example config points at `assets/logo-example.png`. To use your own, save it as `logo.png` next to `config.json` (git ignores it) and set `"LogoPath": "logo.png"`. Any `.png` or `.jpg` (`.gif`, `.svg` and `.webp` also work), shown top-left. Relative paths are relative to `config.json`; full paths like `C:\\Branding\\logo.png` work too (double the backslashes in JSON). Set it to `""` for no logo.
  - Replacing the file is picked up on the next check, no restart needed.
  - The logo is embedded inside `dashboard.html`, so it still shows when the dashboard is opened from a network share.
  - A transparent PNG under ~200 KB works best, and should look right on both dark and light backgrounds.
- **LogoHeight**: the logo's height in pixels. Width scales to match, up to 220 px.

## Vendor history bars

Each vendor status page card shows a bar for the last 24 hours, one block per hour. Hover over a block to see which incidents were active then. Under the bar:

- **incident-free %**: the share of the window with no degraded or outage incident.
- **affected**: the total time affected.

Planned maintenance (blue) and "no impact" notices (faded green) are shown but don't count against the percentage.

- **No local history is kept.** The bar is rebuilt from the vendor's own published incident records each time.
  - **Atlassian Statuspage:** reads `/api/v2/incidents.json` and `/api/v2/scheduled-maintenances.json`.
  - **Google:** reads the same `incidents.json` already used for current status.
  - These are re-downloaded every `HistoryRefreshMinutes` (default 5). Current status is still checked every interval.
- **The window is set by `HistoryHours`** in Settings (default 24, max 168). Longer windows use 2- or 4-hour blocks.
- **Component filters apply.** If an entry has `"Components"`, the bar only shows incidents affecting those components.
- **Not every type has a bar.** Instatus, Status.io, Slack and RSS sources don't have one, because they don't publish usable incident history.
- **Vendors' own uptime figures can differ slightly.** Vendors often weight partial outages differently. The percentage here is based purely on when incidents were open.
- **"(partial)" note:** Statuspage only publishes each vendor's 50 most recent incidents. On a very busy page that may not reach back over the whole window, and the bar then says "(partial)".
- **To hide the bar** for a vendor, add `"ShowHistory": false` to its entry.

## Adding vendor status pages

Usually you just paste the status page URL. `Type` defaults to `auto`, which detects Atlassian Statuspage and Instatus:

```json
{ "Name": "Twilio", "Url": "https://status.twilio.com" }
```

**Quick test for Atlassian Statuspage:** open `<status url>/api/v2/summary.json` in a browser. If you see JSON, it will work.

| Type | Use for | Required fields |
|---|---|---|
| `auto` / `statuspage` | Atlassian Statuspage (the most common) | `Url` |
| `instatus` | Pages hosted on Instatus | `Url` |
| `statusio` | Status.io pages | `PageId` (from the page's API link), `Url` for the link |
| `slack` | Slack | none |
| `google` | Google Workspace or Google Cloud | `Url` = `.../incidents.json` |
| `rss` | Anything with an RSS/Atom feed (Azure, AWS, and others) | `Url` = feed URL; `RecentHours` (default 6) |

**Only care about part of a big vendor?** Add `"Components": ["Jira", "Login"]` to `statuspage` or `google` entries. The card will then only go red for those components and the incidents that affect them.

**Microsoft 365:** the real M365 service health is only available via the Graph API with an Entra app registration, which is not included here. As a stand-in, add `https://www.office.com` as a website, and/or the Azure RSS feed.

**RSS caveat:** feeds don't say "resolved", so any post in the last `RecentHours` shows as *Degraded*. Treat it as "there's news, go look".

## Servers

```json
{ "Name": "SQL01", "Host": "sql01.corp.local", "Ping": true, "Ports": [1433], "Services": ["MSSQLSERVER"] }
```

- **Ping**: set it to `false` if ICMP is blocked. If only ping fails while the ports and services are fine, the server shows as *Degraded*, not *Outage*.
- **Ports**: checks that a TCP connection opens. This needs no permissions, and it's the most reliable "is it up" check.
- **Services**: these need the account running the monitor to be a **local admin on the target**, plus remote service management allowed through the firewall. That means the "Remote Service Management" rule on Windows PowerShell 5.1, or WMI/DCOM on PowerShell 7. If you can't get those rights, use a port check instead (SQL → 1433, IIS → 443, file shares → 445, RDP → 3389).

## Status meanings

| Status | Meaning |
|---|---|
| Operational | All good |
| Maintenance | The vendor reports planned maintenance in progress |
| Degraded | Partial problems: vendor minor incident, slow site, ping blocked but services up |
| Outage | Vendor major outage, site down or wrong response, server unreachable or a service stopped |
| Unknown | The monitor couldn't run the check (for example the vendor API couldn't be reached). The card says why. |

If the monitor itself stops, the dashboard shows a red **"has not been updated"** banner after 3 missed intervals, so old green lights won't fool anyone.

## Alerts

Alerts fire on **changes**, not on every check. You get one message when something breaks, another if it gets worse, and one when it recovers.

- Websites and servers must fail `FailuresBeforeAlert` checks in a row (default 2) before alerting. This filters out blips.
- Vendor status pages alert on the first change, because the vendor has already confirmed it.
- Changes in the same check are grouped into one message.
- Test your setup with: `.\UpMon.ps1 -TestAlerts`

### Microsoft Teams

1. In the Teams channel, open **⋯ → Workflows** and choose **"Post to a channel when a webhook request is received"**.
2. Copy the URL it gives you.
3. In `config.json`, set `Alerts.Teams.Enabled` to `true` and paste the URL into `WebhookUrl`.

The old Office 365 "Incoming Webhook" connector URLs also work, but Microsoft is retiring those.

### Email

Set the fields under `Alerts.Email`. If your SMTP server needs a login, run this once **as the same Windows user that will run the monitor**:

```powershell
.\UpMon.ps1 -SaveSmtpCredential
```

This saves the password encrypted with Windows DPAPI, so only that user on that PC can read it.

**Office 365:** SMTP AUTH is often disabled per mailbox or tenant-wide. If sending fails, either:
- enable SMTP AUTH for a dedicated mailbox, or
- use your org's SMTP relay or an Exchange connector: set `Port` to 25 and don't create a credential file.

## Deploying for your team

**Recommended setup: run the monitor on one always-on PC, and write the dashboard to a network share.**

```
  Monitor PC (C:\UpMon)  --writes-->  \\fileserver\IT\Status\dashboard.html  <--opens-- everyone
        |
        +--sends-->  Teams channel / email
```

1. **Pick the monitor PC.** Any Windows machine that stays on: a utility or management server, a jump box, or a desktop that never sleeps. Copy the folder to a **local** disk, for example `C:\UpMon`.
2. **Create the share folder**, for example `\\fileserver\IT\Status`. Give the monitor's account **Modify** permission and everyone else **Read**.
3. **In config.json set** `"OutputFolder": "\\\\fileserver\\IT\\Status"`. Backslashes are doubled in JSON.
4. **Pick the account that runs the monitor.** If you use Windows **service** checks, use a domain service account that's a local admin on the monitored servers. Port, ping, website and vendor checks don't need any special rights.
5. **Run it as a scheduled task at startup.** Run this in an elevated PowerShell, from `C:\UpMon` (it uses the current folder); you'll be prompted for the service account's password:
   ```powershell
   $a = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$PWD\UpMon.ps1`""
   $t = New-ScheduledTaskTrigger -AtStartup
   $set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit 0 -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -StartWhenAvailable
   $c = Get-Credential -Message 'Account the monitor runs as (e.g. CORP\svc-upmon)'
   Register-ScheduledTask -TaskName 'UpMon' -Action $a -Trigger $t -Settings $set -User $c.UserName -Password $c.GetNetworkCredential().Password -RunLevel Highest
   ```
   If you'd rather not keep it running, Task Scheduler can instead run `UpMon.ps1 -Once` every few minutes. Each run checks everything once and exits; state is kept in `state.json`, so you won't get duplicate alerts.
6. **If email needs a login**, save the SMTP credential **as that same account on that same PC**. The saved file can only be decrypted by the account and PC that created it.
   ```powershell
   Start-Process powershell -Credential (Get-Credential CORP\svc-upmon) -ArgumentList '-NoProfile -ExecutionPolicy Bypass -File C:\UpMon\UpMon.ps1 -SaveSmtpCredential'
   ```
7. **Share the link** `\\fileserver\IT\Status\dashboard.html`: bookmark it, pin it in a Teams channel, or put it on a wall screen. It opens in Edge or Chrome straight from the share.

### Why keep the script on a local disk, not on the share?

The file server is probably one of the things you're monitoring. If the monitor itself ran from the share, a file-server outage would also kill the monitor, right when you need it. Run locally, the monitor keeps checking and **still sends Teams/email alerts while the share is down**. The dashboard simply catches up when the share returns, and viewers see the "not updated" banner in the meantime.

### Do config and logo work on a share?

Yes. You can run the monitor from the share, or keep just the config on it. Relative paths (`LogoPath`, `OutputFolder`, `CredentialFile`) are resolved relative to wherever `config.json` lives, including `\\server\share` paths.

- **Logo:** only the monitor reads the image. It's embedded inside `dashboard.html`, so viewers don't need access to the logo file and nothing breaks if they can't reach it.
- **Config:** only the monitor reads it. Edits are picked up on the next check, wherever the file lives.
- **To let the team edit the config without logging into the monitor PC:** keep the script local and point it at a config on the share by adding `-ConfigPath "\\fileserver\IT\Status\config.json"` to the scheduled task arguments. Put `logo.png` next to that config. Restrict write access to the IT staff who should edit it.
- **Only run one monitor per output folder.** Two would fight over the dashboard and send duplicate alerts. If another PC wrote the dashboard in the last few minutes, the script refuses to start and says which PC. Use `-Force` to override, for example when moving to a new PC.
- `Start-UpMon.cmd` also works when launched from a `\\server\share` path.

### Teams and SharePoint

- **Teams:** the alerts are the main integration. You can also add the share link to a channel as a tab or pinned post.
- **SharePoint Online** won't render uploaded `.html` files; it downloads them instead. So embedding the live dashboard in a SharePoint page needs a web server, which this tool deliberately avoids. Alternative: `status.json` is a simple JSON file that Power Automate can read, for example to update a SharePoint list.

## Files

| File | Purpose |
|---|---|
| `UpMon.ps1` | The monitor |
| `Start-UpMon.cmd` | Double-click launcher |
| `config.example.json` | Example settings, tracked in git |
| `config.json` | Your real settings: created on first run, ignored by git |
| `config-backups\` | Previous versions, saved automatically by the settings page (ignored by git) |
| `dashboard-template.html` | Dashboard layout (edit colours or text here if you like) |
| `settings.html` | The settings page served at http://localhost:8765/settings |
| `assets/logo-example.png` | Generic placeholder logo |
| `output\dashboard.html` | The live dashboard |
| `output\status.json` | Current status as JSON |
| `output\state.json` | Remembers what's already been alerted, so restarts don't re-alert |

## Requirements

Windows PowerShell 5.1 (built into Windows 10/11 and Server 2016+) or PowerShell 7+. Nothing to install.

## License

UpMon is free software, licensed under the [GNU General Public License v3.0](LICENSE).

You can use, change and share it. If you distribute a modified version, you must make your source available under the same license. Using it inside your own organisation doesn't count as distributing it.
