<#
.SYNOPSIS
    UpMon: lightweight status monitor for vendor status pages, cloud websites and on-prem Windows servers.

.DESCRIPTION
    Runs locally. No database, no install, no server. Reads config.json, checks everything in
    parallel, writes a self-refreshing dashboard (dashboard.html) plus status.json, and sends
    email / Microsoft Teams alerts when something changes state.

    Works with Windows PowerShell 5.1 (built into Windows 10/11/Server) and PowerShell 7+.

.PARAMETER ConfigPath
    Path to the config file. Defaults to config.json next to this script.

.PARAMETER Once
    Run one round of checks, write the dashboard, send any alerts, and exit.
    Use this if you'd rather drive it from Task Scheduler every few minutes.

.PARAMETER SaveSmtpCredential
    Prompt for the SMTP username/password and save it encrypted (Windows DPAPI: only your
    Windows account on this PC can decrypt it) to the file named in Alerts.Email.CredentialFile.

.PARAMETER TestAlerts
    Send a test message to every enabled alert channel and exit.

.PARAMETER Force
    Start even if another computer appears to be running the monitor against the same output folder.

.EXAMPLE
    .\UpMon.ps1
.EXAMPLE
    .\UpMon.ps1 -Once
.EXAMPLE
    .\UpMon.ps1 -SaveSmtpCredential
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json'),
    [switch]$Once,
    [switch]$SaveSmtpCredential,
    [switch]$TestAlerts,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

# Older Windows PowerShell defaults to TLS 1.0; most status APIs require 1.2+.
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch { }
# Let corporate proxies authenticate with the logged-in user's Windows credentials.
try { [Net.WebRequest]::DefaultWebProxy.Credentials = [Net.CredentialCache]::DefaultCredentials } catch { }

#region ---------- Config ----------------------------------------------------------------------

function Get-Prop($obj, [string]$name, $default) {
    # Safe property read for objects from ConvertFrom-Json (works under StrictMode).
    if ($null -ne $obj -and $obj.PSObject.Properties.Name -contains $name -and $null -ne $obj.$name -and "$($obj.$name)" -ne '') {
        return $obj.$name
    }
    return $default
}

function Read-Config([string]$path) {
    if (-not (Test-Path $path)) { throw "Config file not found: $path" }
    # Allow whole-line // comments so the config can be self-documenting.
    $raw = Get-Content -Path $path -Raw -Encoding UTF8
    $raw = [regex]::Replace($raw, '(?m)^\s*//.*$', '')
    try { $cfg = $raw | ConvertFrom-Json }
    catch { throw "config.json is not valid JSON: $($_.Exception.Message)" }

    $s = Get-Prop $cfg 'Settings' $null
    # ProviderPath gives a plain \\server\share\... path; .Path can carry a PowerShell provider prefix that .NET file APIs reject.
    $baseDir = Split-Path -Parent (Resolve-Path -LiteralPath $path).ProviderPath
    $out = Get-Prop $s 'OutputFolder' 'output'
    if (-not [IO.Path]::IsPathRooted($out)) { $out = Join-Path $baseDir $out }

    $settings = [pscustomobject]@{
        Title               = Get-Prop $s 'DashboardTitle' 'UpMon'
        IntervalSeconds     = [int](Get-Prop $s 'IntervalSeconds' 60)
        TimeoutSeconds      = [int](Get-Prop $s 'TimeoutSeconds' 10)
        FailuresBeforeAlert = [math]::Max(1, [int](Get-Prop $s 'FailuresBeforeAlert' 2))
        MaxParallel         = [math]::Max(1, [int](Get-Prop $s 'MaxParallel' 16))
        OpenDashboard       = [bool](Get-Prop $s 'OpenDashboardOnStart' $true)
        OutputFolder        = $out
        BaseDir             = $baseDir
        Theme               = ([string](Get-Prop $s 'Theme' 'dark')).ToLowerInvariant()
        LogoPath            = [string](Get-Prop $s 'LogoPath' '')
        LogoHeight          = [int](Get-Prop $s 'LogoHeight' 44)
        HistoryHours        = [math]::Min(168, [math]::Max(1, [int](Get-Prop $s 'HistoryHours' 24)))
        HistoryRefreshMin   = [math]::Max(1, [int](Get-Prop $s 'HistoryRefreshMinutes' 5))
        WebPort             = [int](Get-Prop $s 'WebPort' 8765)
    }
    if (@('dark','light','auto') -notcontains $settings.Theme) {
        Write-Warning "Settings.Theme must be dark, light or auto (got '$($settings.Theme)'); using dark."
        $settings.Theme = 'dark'
    }
    if ($settings.LogoPath -and -not [IO.Path]::IsPathRooted($settings.LogoPath)) { $settings.LogoPath = Join-Path $baseDir $settings.LogoPath }

    # Build a flat list of targets with stable ids (used to remember state between runs).
    $targets = New-Object System.Collections.Generic.List[object]
    foreach ($sect in @(@('StatusPages','statuspage'), @('Websites','website'), @('Servers','server'))) {
        $i = 0
        foreach ($t in @(Get-Prop $cfg $sect[0] @())) {
            $i++
            if ([bool](Get-Prop $t 'Disabled' $false)) { continue }
            $name = Get-Prop $t 'Name' "$($sect[1]) $i"
            $targets.Add([pscustomobject]@{
                Id       = ($sect[1] + ':' + $name).ToLowerInvariant()
                Kind     = $sect[1]
                Name     = $name
                Group    = Get-Prop $t 'Group' ''
                Def      = $t
            })
        }
    }
    [pscustomobject]@{ Settings = $settings; Alerts = (Get-Prop $cfg 'Alerts' $null); Targets = $targets }
}

#endregion

#region ---------- Checks (each runs in its own runspace) --------------------------------------

# Everything a check needs lives inside this scriptblock, because runspaces don't share functions.
$CheckScript = {
    param($Target, $TimeoutSeconds, $HistoryCache, $HistoryHours, $HistoryRefreshMin)

    $ErrorActionPreference = 'Stop'
    $Def = $Target.Def

    function P($obj, [string]$name, $default) {
        if ($null -ne $obj -and $obj.PSObject.Properties.Name -contains $name -and $null -ne $obj.$name -and "$($obj.$name)" -ne '') { return $obj.$name }
        return $default
    }

    # Status severity: Operational < Maintenance < Degraded < Outage. Unknown = couldn't check.
    $Rank = @{ Operational = 0; Maintenance = 1; Degraded = 2; Outage = 3; Unknown = 2 }
    function Worst([string[]]$list) {
        $w = 'Operational'
        foreach ($s in $list) { if ($s -and $Rank[$s] -gt $Rank[$w]) { $w = $s } }
        return $w
    }

    function New-Http {
        try { Add-Type -AssemblyName System.Net.Http } catch { }
        $h = New-Object System.Net.Http.HttpClientHandler
        $h.AllowAutoRedirect = $true
        try { $h.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate } catch { }
        try { $h.DefaultProxyCredentials = [System.Net.CredentialCache]::DefaultCredentials } catch { }
        $c = New-Object System.Net.Http.HttpClient($h)
        $c.Timeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
        $c.DefaultRequestHeaders.UserAgent.ParseAdd('UpMon/1.0 (PowerShell)')
        return $c
    }

    function Invoke-Get([string]$url) {
        $client = New-Http
        try {
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $resp = $client.GetAsync($url).GetAwaiter().GetResult()
            $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            $sw.Stop()
            return [pscustomobject]@{ Code = [int]$resp.StatusCode; Body = $body; Ms = [int]$sw.ElapsedMilliseconds; Url = $resp.RequestMessage.RequestUri.AbsoluteUri }
        } finally { $client.Dispose() }
    }

    function Get-Json([string]$url) {
        $r = Invoke-Get $url
        if ($r.Code -lt 200 -or $r.Code -ge 300) { throw "HTTP $($r.Code) from $url" }
        try { return ($r.Body | ConvertFrom-Json) } catch { throw "Response from $url was not JSON" }
    }

    function Get-InnerMessage($err) {
        $e = $err.Exception
        while ($e.InnerException) { $e = $e.InnerException }
        if ($e -is [System.Threading.Tasks.TaskCanceledException]) { return "Timed out after $TimeoutSeconds s" }
        return $e.Message
    }

    function Base-Url([string]$u) { return $u.Trim().TrimEnd('/') }

    # ---------------- Status page providers ----------------

    # ---------------- Recent history (from the vendor's own incident records) ----------------
    # Nothing is stored locally: each check re-reads the vendor's recent incidents and keeps the
    # ones that overlap the last $HistoryHours hours. The dashboard turns these spans into a bar.

    function Matches-Filter($names, $filter) {
        if (-not $filter) { return $true }
        $names = @($names)
        if ($names.Count -eq 0) { return $true }   # incident not tied to components: assume it applies
        return @($names | Where-Object { $n = $_; @($filter | Where-Object { $n -like "*$_*" }).Count -gt 0 }).Count -gt 0
    }

    function To-Utc($v) {
        if (-not $v) { return $null }
        if ($v -is [DateTime]) { return [DateTimeOffset]::new($v.ToUniversalTime()) }   # ConvertFrom-Json in PS7 pre-parses dates
        [DateTimeOffset]$d = [DateTimeOffset]::MinValue
        if ([DateTimeOffset]::TryParse([string]$v, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$d)) { return $d.ToUniversalTime() }
        return $null
    }

    function New-History($spans, [bool]$partial) {
        $now = [DateTimeOffset]::UtcNow
        $from = $now.AddHours(-$HistoryHours)
        $kept = @()
        foreach ($sp in $spans) {
            if (-not $sp.Start) { continue }
            $end = if ($sp.End) { $sp.End } else { $now }
            if ($end -lt $from -or $sp.Start -gt $now) { continue }
            $kept += [pscustomobject]@{
                Start = $sp.Start.ToString('o'); End = $(if ($sp.End) { $sp.End.ToString('o') } else { $null })
                Level = $sp.Level; Name = [string]$sp.Name; Url = [string]$sp.Url
            }
        }
        return [pscustomobject]@{ Hours = $HistoryHours; From = $from.ToString('o'); To = $now.ToString('o'); Spans = @($kept); Partial = $partial }
    }

    function Get-Cached([string]$key, [scriptblock]$fetch) {
        $hit = $HistoryCache[$key]
        if ($hit -and ([DateTime]::UtcNow - $hit.At).TotalMinutes -lt $HistoryRefreshMin) { return $hit.Value }
        $v = & $fetch
        $HistoryCache[$key] = @{ At = [DateTime]::UtcNow; Value = $v }
        return $v
    }

    function Get-StatuspageHistory([string]$base, $filter) {
        $impactLevel = @{ critical = 'Outage'; major = 'Outage'; minor = 'Degraded'; none = 'Notice'; maintenance = 'Maintenance' }
        $raw = Get-Cached "sp:$base" {
            $inc = Get-Json "$base/api/v2/incidents.json"
            $mnt = $null
            try { $mnt = Get-Json "$base/api/v2/scheduled-maintenances.json" } catch { }
            @{ Incidents = @(P $inc 'incidents' @()); Maint = $(if ($mnt) { @(P $mnt 'scheduled_maintenances' @()) } else { @() }) }
        }
        $spans = @()
        $oldest = $null
        foreach ($i in $raw.Incidents) {
            $start = To-Utc (P $i 'started_at' (P $i 'created_at' $null))
            if ($start -and (-not $oldest -or $start -lt $oldest)) { $oldest = $start }
            if (-not (Matches-Filter (@(P $i 'components' @()) | ForEach-Object { $_.name }) $filter)) { continue }
            $lvl = $impactLevel[[string](P $i 'impact' 'minor')]; if (-not $lvl) { $lvl = 'Degraded' }
            $spans += @{ Start = $start; End = (To-Utc (P $i 'resolved_at' $null)); Level = $lvl; Name = $i.name; Url = (P $i 'shortlink' '') }
        }
        foreach ($m in $raw.Maint) {
            if (@('in_progress', 'verifying', 'completed') -notcontains [string]$m.status) { continue }
            if (-not (Matches-Filter (@(P $m 'components' @()) | ForEach-Object { $_.name }) $filter)) { continue }
            $start = To-Utc (P $m 'started_at' (P $m 'scheduled_for' $null))
            $end = if ($m.status -eq 'completed') { To-Utc (P $m 'resolved_at' (P $m 'scheduled_until' $null)) } else { $null }
            $spans += @{ Start = $start; End = $end; Level = 'Maintenance'; Name = $m.name; Url = (P $m 'shortlink' '') }
        }
        # The API returns the 50 most recent incidents; on a very busy page that may not reach back far enough.
        $partial = $raw.Incidents.Count -ge 50 -and $oldest -and $oldest -gt [DateTimeOffset]::UtcNow.AddHours(-$HistoryHours)
        return New-History $spans $partial
    }

    function Test-Statuspage([string]$base, $filter) {
        # Atlassian Statuspage (also used by GitHub, Zoom, Cloudflare, Dropbox, Twilio, and many more)
        $j = Get-Json "$base/api/v2/summary.json"
        $compMap = @{ operational = 'Operational'; under_maintenance = 'Maintenance'; degraded_performance = 'Degraded'; partial_outage = 'Degraded'; major_outage = 'Outage' }
        $compLabel = @{ under_maintenance = 'Maintenance'; degraded_performance = 'Degraded performance'; partial_outage = 'Partial outage'; major_outage = 'Major outage' }
        $impactMap = @{ none = 'Operational'; maintenance = 'Maintenance'; minor = 'Degraded'; major = 'Outage'; critical = 'Outage' }

        $comps = @(P $j 'components' @()) | Where-Object { -not (P $_ 'group' $false) }
        if ($filter) {
            $comps = @($comps | Where-Object { $n = $_.name; @($filter | Where-Object { $n -like "*$_*" }).Count -gt 0 })
        }
        $statuses = New-Object System.Collections.Generic.List[string]
        $details = New-Object System.Collections.Generic.List[string]
        foreach ($c in $comps) {
            if ($c.status -ne 'operational') {
                $statuses.Add($compMap[[string]$c.status])
                $details.Add("$($c.name): $($compLabel[[string]$c.status])")
            }
        }

        $incidents = @(P $j 'incidents' @()) + @(@(P $j 'scheduled_maintenances' @()) | Where-Object { $_.status -eq 'in_progress' })
        foreach ($inc in $incidents) {
            if ($filter) {
                $affected = @(P $inc 'components' @()) | ForEach-Object { $_.name }
                $hit = @($affected | Where-Object { $a = $_; @($filter | Where-Object { $a -like "*$_*" }).Count -gt 0 })
                if ($affected.Count -gt 0 -and $hit.Count -eq 0) { continue }
            }
            $impact = [string](P $inc 'impact' 'minor')
            if ($inc.PSObject.Properties.Name -contains 'scheduled_for') { $impact = 'maintenance' }
            $sev = $impactMap[$impact]; if (-not $sev) { $sev = 'Degraded' }
            if ($sev -ne 'Operational') { $statuses.Add($sev) }
            $details.Insert(0, "$(if ($impact -eq 'maintenance') {'Maintenance'} else {'Incident'}): $($inc.name) ($($inc.status))")
        }

        if (-not $filter) {
            $ind = [string](P (P $j 'status' $null) 'indicator' 'none')
            if ($impactMap.ContainsKey($ind)) { $statuses.Add($impactMap[$ind]) }
        }
        $overall = Worst $statuses
        $summary = if ($overall -eq 'Operational') { 'All systems operational' } else { [string](P (P $j 'status' $null) 'description' $overall) }
        if ($filter -and $overall -ne 'Operational') { $summary = "Issues affecting monitored components" }
        $history = $null
        if ([bool](P $Def 'ShowHistory' $true)) {
            try { $history = Get-StatuspageHistory $base $filter } catch { }   # history is a bonus: never fail the check over it
        }
        return @{ Status = $overall; Summary = $summary; Details = $details.ToArray(); Link = [string](P (P $j 'page' $null) 'url' $base); History = $history }
    }

    function Test-Instatus([string]$base) {
        $j = Get-Json "$base/summary.json"
        $page = P $j 'page' $null
        if (-not $page) { throw "Not an Instatus page" }
        $map = @{ UP = 'Operational'; HASISSUES = 'Degraded'; UNDERMAINTENANCE = 'Maintenance' }
        $st = $map[[string]$page.status]; if (-not $st) { $st = 'Degraded' }
        $details = @()
        foreach ($i in @(P $j 'activeIncidents' @())) {
            $details += "Incident: $($i.name) ($($i.status))"
            if ([string](P $i 'impact' '') -match 'MAJOR') { $st = 'Outage' }
        }
        foreach ($m in @(P $j 'activeMaintenances' @())) { $details += "Maintenance: $($m.name)" }
        $summary = @{ Operational = 'All systems operational'; Degraded = 'Some systems are experiencing issues'; Maintenance = 'Under maintenance'; Outage = 'Major outage' }[$st]
        return @{ Status = $st; Summary = $summary; Details = $details; Link = [string](P $page 'url' $base) }
    }

    function Test-StatusIo([string]$pageId, [string]$link) {
        $j = Get-Json "https://api.status.io/1.0/status/$pageId"
        $r = $j.result
        $code = [int]$r.status_overall.status_code
        $st = if ($code -le 100) { 'Operational' } elseif ($code -eq 200) { 'Maintenance' } elseif ($code -le 400) { 'Degraded' } else { 'Outage' }
        $details = @()
        foreach ($c in @(P $r 'status' @())) {
            if ([int]$c.status_code -gt 100) { $details += "$($c.name): $($c.status)" }
        }
        foreach ($i in @(P $r 'incidents' @())) { $details = @("Incident: $($i.name)") + $details }
        return @{ Status = $st; Summary = [string]$r.status_overall.status; Details = $details; Link = $link }
    }

    function Test-Slack {
        $j = Get-Json 'https://slack-status.com/api/v2.0.0/current'
        $st = 'Operational'; $details = @()
        foreach ($i in @(P $j 'active_incidents' @())) {
            $sev = switch ([string]$i.type) { 'outage' { 'Outage' } 'incident' { 'Degraded' } default { 'Degraded' } }
            if ($Rank[$sev] -gt $Rank[$st]) { $st = $sev }
            $details += "$((Get-Culture).TextInfo.ToTitleCase([string]$i.type)): $($i.title)"
        }
        if ($j.status -eq 'ok' -and $details.Count -eq 0) { $st = 'Operational' }
        $summary = if ($st -eq 'Operational') { 'All systems operational' } else { "$($details.Count) active issue(s)" }
        return @{ Status = $st; Summary = $summary; Details = $details; Link = 'https://slack-status.com' }
    }

    function Test-GoogleIncidents([string]$url, [string]$link, $filter) {
        # Google Cloud (status.cloud.google.com/incidents.json) and Google Workspace
        # (www.google.com/appsstatus/dashboard/incidents.json) share this format.
        $all = Get-Json $url
        $st = 'Operational'; $details = @(); $spans = @()
        $from = [DateTimeOffset]::UtcNow.AddHours(-$HistoryHours)
        foreach ($i in @($all)) {
            $end = To-Utc (P $i 'end' $null)
            if ($end -and $end -ge $from) {
                $prods = @(P $i 'affected_products' @()) | ForEach-Object { $_.title }
                if (Matches-Filter $prods $filter) {
                    $lvl = if ([string](P $i 'status_impact' '') -eq 'SERVICE_OUTAGE') { 'Outage' } elseif ([string](P $i 'status_impact' '') -eq 'SERVICE_INFORMATION') { 'Notice' } else { 'Degraded' }
                    $spans += @{ Start = (To-Utc (P $i 'begin' $null)); End = $end; Level = $lvl; Name = (([string](P $i 'external_desc' 'Incident')).Split("`n")[0]); Url = '' }
                }
            }
            if ($end) { continue }   # resolved
            $products = @(P $i 'affected_products' @()) | ForEach-Object { $_.title }
            if ($filter) {
                $hit = @($products | Where-Object { $p = $_; @($filter | Where-Object { $p -like "*$_*" }).Count -gt 0 })
                if ($hit.Count -eq 0) { continue }
            }
            $sev = switch ([string](P $i 'status_impact' '')) { 'SERVICE_OUTAGE' { 'Outage' } 'SERVICE_DISRUPTION' { 'Degraded' } default { 'Degraded' } }
            if ($Rank[$sev] -gt $Rank[$st]) { $st = $sev }
            $desc = ([string](P $i 'external_desc' 'Incident')).Split("`n")[0]
            if ($desc.Length -gt 140) { $desc = $desc.Substring(0, 140) + '...' }
            $details += "$($products -join ', '): $desc"
            $spans += @{ Start = (To-Utc (P $i 'begin' $null)); End = $null; Level = $sev; Name = $desc; Url = '' }
        }
        $summary = if ($st -eq 'Operational') { 'No active incidents' } else { "$($details.Count) active incident(s)" }
        $history = if ([bool](P $Def 'ShowHistory' $true)) { New-History $spans $false } else { $null }
        return @{ Status = $st; Summary = $summary; Details = $details; Link = $link; History = $history }
    }

    function Test-Feed([string]$url, [string]$link, [double]$hours) {
        # Generic RSS/Atom: any entry published in the last N hours is shown as a possible issue.
        $r = Invoke-Get $url
        if ($r.Code -lt 200 -or $r.Code -ge 300) { throw "HTTP $($r.Code) from $url" }
        [xml]$x = $r.Body
        $items = @()
        if ($x.rss) { foreach ($n in @($x.rss.channel.item)) { if ($n) { $items += [pscustomobject]@{ T = [string]$n.title; D = [string]$n.pubDate } } } }
        elseif ($x.feed) {
            foreach ($n in @($x.feed.entry)) {
                if (-not $n) { continue }
                $t = if ($n.title -is [string]) { $n.title } else { $n.title.'#text' }
                $d = if ($n.updated) { $n.updated } else { $n.published }
                $items += [pscustomobject]@{ T = [string]$t; D = [string]$d }
            }
        } else { throw "Not an RSS or Atom feed" }
        $cutoff = [DateTimeOffset]::UtcNow.AddHours(-$hours)
        $recent = @()
        foreach ($it in $items) {
            $d = $null
            $txt = $it.D -replace '\s+(GMT|UTC|UT|Z)$', ' +0000' -replace '\s+PDT$', ' -0700' -replace '\s+PST$', ' -0800' -replace '\s+EDT$', ' -0400' -replace '\s+EST$', ' -0500'
            [DateTimeOffset]$parsed = [DateTimeOffset]::MinValue
            if ([DateTimeOffset]::TryParse($txt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)) { $d = $parsed }
            if ($d -and $d -ge $cutoff) { $recent += $it.T }
        }
        $st = if ($recent.Count -gt 0) { 'Degraded' } else { 'Operational' }
        $summary = if ($recent.Count -gt 0) { "$($recent.Count) update(s) in the last $hours h" } else { "No updates in the last $hours h" }
        return @{ Status = $st; Summary = $summary; Details = @($recent | Select-Object -First 5); Link = $link }
    }

    # ---------------- Website / server checks ----------------

    function Test-Website {
        $url = [string](P $Def 'Url' '')
        if (-not $url) { throw "Website has no Url" }
        $expected = @(P $Def 'ExpectedStatus' @()) | ForEach-Object { [int]$_ }
        $contains = [string](P $Def 'Contains' '')
        $slowMs = [int](P $Def 'SlowMs' 0)
        try { $r = Invoke-Get $url }
        catch { return @{ Status = 'Outage'; Summary = (Get-InnerMessage $_); Details = @(); Link = $url } }

        $ok = if ($expected.Count -gt 0) { $expected -contains $r.Code } else { $r.Code -ge 200 -and $r.Code -lt 400 }
        if (-not $ok) { return @{ Status = 'Outage'; Summary = "HTTP $($r.Code)"; Details = @(); Link = $url; ResponseMs = $r.Ms } }
        if ($contains -and $r.Body.IndexOf($contains, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
            return @{ Status = 'Outage'; Summary = "Page loaded (HTTP $($r.Code)) but expected text was missing"; Details = @("Expected: '$contains'"); Link = $url; ResponseMs = $r.Ms }
        }
        if ($slowMs -gt 0 -and $r.Ms -gt $slowMs) {
            return @{ Status = 'Degraded'; Summary = "Slow: $($r.Ms) ms (limit $slowMs ms)"; Details = @(); Link = $url; ResponseMs = $r.Ms }
        }
        return @{ Status = 'Operational'; Summary = "HTTP $($r.Code) in $($r.Ms) ms"; Details = @(); Link = $url; ResponseMs = $r.Ms }
    }

    function Test-Server {
        $hostName = [string](P $Def 'Host' $Target.Name)
        $timeoutMs = [int]([math]::Min($TimeoutSeconds, 5) * 1000)
        $checks = New-Object System.Collections.Generic.List[object]

        if ([bool](P $Def 'Ping' $true)) {
            $ok = $false; $msg = ''
            try {
                $p = New-Object System.Net.NetworkInformation.Ping
                for ($try = 0; $try -lt 2 -and -not $ok; $try++) {
                    $reply = $p.Send($hostName, $timeoutMs)
                    if ($reply.Status -eq 'Success') { $ok = $true; $msg = "$($reply.RoundtripTime) ms" } else { $msg = [string]$reply.Status }
                }
                $p.Dispose()
            } catch { $msg = (Get-InnerMessage $_) }
            $checks.Add([pscustomobject]@{ Name = 'Ping'; Ok = $ok; Info = $msg })
        }

        foreach ($port in @(P $Def 'Ports' @())) {
            $ok = $false; $msg = ''
            $tcp = New-Object System.Net.Sockets.TcpClient
            try {
                $task = $tcp.ConnectAsync($hostName, [int]$port)
                if ($task.Wait($timeoutMs) -and $tcp.Connected) { $ok = $true; $msg = 'open' } else { $msg = 'no response' }
            } catch { $msg = 'refused' } finally { $tcp.Close() }
            $checks.Add([pscustomobject]@{ Name = "Port $port"; Ok = $ok; Info = $msg })
        }

        $services = @(P $Def 'Services' @())
        if ($services.Count -gt 0) {
            $found = @{}
            $svcError = $null
            try {
                $isLocal = @('localhost', '127.0.0.1', '.', $env:COMPUTERNAME) -contains $hostName
                if ($PSVersionTable.PSEdition -ne 'Core' -or $isLocal) {
                    # Windows PowerShell 5.1: Get-Service talks to the Service Control Manager over RPC.
                    $params = @{ ErrorAction = 'SilentlyContinue' }
                    if (-not $isLocal) { $params.ComputerName = $hostName }
                    foreach ($svc in (Get-Service @params)) { $found[$svc.Name.ToLower()] = $svc; $found[$svc.DisplayName.ToLower()] = $svc }
                    if ($found.Count -eq 0) { throw "Could not read services (check permissions / firewall)" }
                } else {
                    # PowerShell 7 on Windows: use CIM over DCOM (same firewall rules as WMI).
                    $opt = New-CimSessionOption -Protocol Dcom
                    $s = New-CimSession -ComputerName $hostName -SessionOption $opt -OperationTimeoutSec $TimeoutSeconds
                    try {
                        foreach ($svc in (Get-CimInstance -CimSession $s -ClassName Win32_Service)) {
                            $o = [pscustomobject]@{ Name = $svc.Name; Status = $(if ($svc.State -eq 'Running') { 'Running' } else { $svc.State }) }
                            $found[$svc.Name.ToLower()] = $o; $found[$svc.DisplayName.ToLower()] = $o
                        }
                    } finally { Remove-CimSession $s }
                }
            } catch { $svcError = (Get-InnerMessage $_) }

            foreach ($name in $services) {
                if ($svcError) { $checks.Add([pscustomobject]@{ Name = "Service $name"; Ok = $false; Info = $svcError }); continue }
                $svc = $found[([string]$name).ToLower()]
                if (-not $svc) { $checks.Add([pscustomobject]@{ Name = "Service $name"; Ok = $false; Info = 'not found' }) }
                else { $checks.Add([pscustomobject]@{ Name = "Service $name"; Ok = ([string]$svc.Status -eq 'Running'); Info = ([string]$svc.Status).ToLower() }) }
            }
        }

        if ($checks.Count -eq 0) { throw "No checks configured (set Ping, Ports or Services)" }
        $failed = @($checks | Where-Object { -not $_.Ok })
        $netChecks = @($checks | Where-Object { $_.Name -eq 'Ping' -or $_.Name -like 'Port *' })
        $unreachable = $netChecks.Count -gt 0 -and @($netChecks | Where-Object { $_.Ok }).Count -eq 0

        if ($failed.Count -eq 0) { $st = 'Operational'; $summary = "All $($checks.Count) checks passing" }
        elseif ($unreachable) { $st = 'Outage'; $summary = 'Server unreachable' }
        else { $st = 'Outage'; $summary = ($failed | ForEach-Object { "$($_.Name) $($_.Info)" }) -join '; ' }
        # A failing ping on its own (with ports/services fine) is usually just ICMP being blocked.
        if ($failed.Count -eq 1 -and $failed[0].Name -eq 'Ping' -and $checks.Count -gt 1) { $st = 'Degraded'; $summary = 'Ping failed but other checks pass' }

        return @{ Status = $st; Summary = $summary; Details = @(); Link = ''; Checks = $checks.ToArray() }
    }

    # ---------------- Dispatch ----------------

    $result = $null
    try {
        switch ($Target.Kind) {
            'website' { $result = Test-Website }
            'server'  { $result = Test-Server }
            'statuspage' {
                $type = ([string](P $Def 'Type' 'auto')).ToLower()
                $url = [string](P $Def 'Url' '')
                $filter = @(P $Def 'Components' @())
                if ($filter.Count -eq 0) { $filter = $null }
                switch ($type) {
                    'statuspage' { $result = Test-Statuspage (Base-Url $url) $filter }
                    'atlassian'  { $result = Test-Statuspage (Base-Url $url) $filter }
                    'instatus'   { $result = Test-Instatus (Base-Url $url) }
                    'statusio'   { $result = Test-StatusIo ([string](P $Def 'PageId' '')) $url }
                    'slack'      { $result = Test-Slack }
                    'google'     { $result = Test-GoogleIncidents $url ([string](P $Def 'Link' $url)) $filter }
                    'rss'        { $result = Test-Feed $url ([string](P $Def 'Link' $url)) ([double](P $Def 'RecentHours' 6)) }
                    'auto' {
                        $base = Base-Url $url
                        try { $result = Test-Statuspage $base $filter }
                        catch {
                            try { $result = Test-Instatus $base }
                            catch { throw "Couldn't detect the status page type for $url. Set ""Type"" (statuspage, instatus, statusio, slack, google, rss) - see README." }
                        }
                    }
                    default { throw "Unknown status page Type '$type'" }
                }
                if (-not $result.Link) { $result.Link = $url }
            }
        }
    } catch {
        $result = @{ Status = 'Unknown'; Summary = "Check failed: $(Get-InnerMessage $_)"; Details = @(); Link = [string](P $Def 'Url' '') }
    }

    [pscustomobject]@{
        Id         = $Target.Id
        Kind       = $Target.Kind
        Name       = $Target.Name
        Group      = $Target.Group
        Status     = $result.Status
        Summary    = [string]$result.Summary
        Details    = @($result.Details | Where-Object { $_ } | Select-Object -First 8 | ForEach-Object { [string]$_ })
        Link       = [string]$result.Link
        ResponseMs = $(if ($result.ContainsKey('ResponseMs')) { $result.ResponseMs } else { $null })
        Checks     = $(if ($result.ContainsKey('Checks')) { $result.Checks } else { @() })
        History    = $(if ($result.ContainsKey('History')) { $result.History } else { $null })
        CheckedAt  = (Get-Date).ToUniversalTime().ToString('o')
    }
}

# Shared between check runspaces: vendor incident history only changes slowly, so it's re-fetched every few minutes, not every check.
$HistoryCache = [hashtable]::Synchronized(@{})

function Invoke-AllChecks($targets, $settings) {
    $pool = [runspacefactory]::CreateRunspacePool(1, $settings.MaxParallel)
    $pool.Open()
    $jobs = foreach ($t in $targets) {
        $ps = [powershell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddScript($CheckScript).AddArgument($t).AddArgument($settings.TimeoutSeconds).AddArgument($HistoryCache).AddArgument($settings.HistoryHours).AddArgument($settings.HistoryRefreshMin)
        [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke(); Target = $t }
    }
    $results = foreach ($j in @($jobs)) {
        try {
            $out = $j.PS.EndInvoke($j.Handle)
            if ($out -and $out.Count -gt 0) { $out[$out.Count - 1] }
            else { throw ($j.PS.Streams.Error | Select-Object -First 1) }
        } catch {
            [pscustomobject]@{ Id = $j.Target.Id; Kind = $j.Target.Kind; Name = $j.Target.Name; Group = $j.Target.Group
                Status = 'Unknown'; Summary = "Check crashed: $($_.Exception.Message)"; Details = @(); Link = ''; ResponseMs = $null; Checks = @()
                CheckedAt = (Get-Date).ToUniversalTime().ToString('o') }
        } finally { $j.PS.Dispose() }
    }
    $pool.Close(); $pool.Dispose()
    return @($results)
}

#endregion

#region ---------- State (tiny JSON file, so restarts don't re-alert) -------------------------

function Read-State([string]$path) {
    $state = @{}
    if (Test-Path $path) {
        try {
            $obj = Get-Content $path -Raw | ConvertFrom-Json
            foreach ($p in $obj.PSObject.Properties) {
                $state[$p.Name] = @{ Status = $p.Value.Status; Since = $p.Value.Since; Fails = [int]$p.Value.Fails; Alerted = $p.Value.Alerted }
            }
        } catch { Write-Warning "Ignoring unreadable state file: $($_.Exception.Message)" }
    }
    return $state
}

function Update-State($state, $results, $settings) {
    # Returns a list of alert events. Alert once a problem has persisted FailuresBeforeAlert checks,
    # alert again if it gets worse/changes, and alert on recovery if we previously alerted.
    $events = @()
    $now = (Get-Date).ToUniversalTime().ToString('o')
    foreach ($r in $results) {
        $s = $state[$r.Id]
        if (-not $s) { $s = @{ Status = 'Operational'; Since = $now; Fails = 0; Alerted = 'Operational' }; $state[$r.Id] = $s }
        if ($s.Status -ne $r.Status) { $s.Since = $now }
        $s.Status = $r.Status
        $isProblem = $r.Status -ne 'Operational'
        if ($isProblem) { $s.Fails = $s.Fails + 1 } else { $s.Fails = 0 }

        # Vendor status pages are already authoritative, so they alert on the first change
        # (unless we simply couldn't reach the vendor's API, which gets the normal grace period).
        $need = if ($r.Kind -eq 'statuspage' -and $r.Status -ne 'Unknown') { 1 } else { $settings.FailuresBeforeAlert }
        if ($isProblem -and $s.Fails -ge $need -and $s.Alerted -ne $r.Status) {
            $events += [pscustomobject]@{ Result = $r; Previous = $s.Alerted; Recovered = $false }
            $s.Alerted = $r.Status
        } elseif (-not $isProblem -and $s.Alerted -ne 'Operational') {
            $events += [pscustomobject]@{ Result = $r; Previous = $s.Alerted; Recovered = $true }
            $s.Alerted = 'Operational'
        }
        $r | Add-Member -NotePropertyName Since -NotePropertyValue $s.Since -Force
    }
    # Forget targets that were removed from config.
    foreach ($k in @($state.Keys)) { if (-not ($results | Where-Object { $_.Id -eq $k })) { $state.Remove($k) } }
    return ,$events
}

#endregion

#region ---------- Alerts ---------------------------------------------------------------------

function Get-CredPath($alerts, $settings) {
    $email = Get-Prop $alerts 'Email' $null
    $f = Get-Prop $email 'CredentialFile' 'smtp-credential.xml'
    if (-not [IO.Path]::IsPathRooted($f)) { $f = Join-Path $settings.BaseDir $f }
    return $f
}

function Send-EmailAlert($alerts, $settings, [string]$subject, [string]$html) {
    $e = Get-Prop $alerts 'Email' $null
    if (-not [bool](Get-Prop $e 'Enabled' $false)) { return $false }
    $msg = New-Object System.Net.Mail.MailMessage
    $msg.From = [string](Get-Prop $e 'From' '')
    foreach ($to in @(Get-Prop $e 'To' @())) { if ($to) { $msg.To.Add([string]$to) } }
    $msg.Subject = $subject
    $msg.Body = $html
    $msg.IsBodyHtml = $true
    $smtp = New-Object System.Net.Mail.SmtpClient([string](Get-Prop $e 'SmtpServer' ''), [int](Get-Prop $e 'Port' 25))
    $smtp.EnableSsl = [bool](Get-Prop $e 'UseSsl' $false)
    $smtp.Timeout = 20000
    $credFile = Get-CredPath $alerts $settings
    if (Test-Path $credFile) {
        $cred = Import-Clixml $credFile
        $smtp.Credentials = $cred.GetNetworkCredential()
    }
    try { $smtp.Send($msg) } finally { $msg.Dispose(); $smtp.Dispose() }
    return $true
}

function Send-TeamsAlert($alerts, [string]$title, $facts, [string]$color, [string]$dashboardNote) {
    $t = Get-Prop $alerts 'Teams' $null
    if (-not [bool](Get-Prop $t 'Enabled' $false)) { return $false }
    $url = [string](Get-Prop $t 'WebhookUrl' '')
    if (-not $url) { throw "Teams is enabled but WebhookUrl is empty" }
    $body = @(
        @{ type = 'TextBlock'; text = $title; weight = 'Bolder'; size = 'Medium'; color = $color; wrap = $true }
    )
    foreach ($f in $facts) {
        $body += @{ type = 'TextBlock'; text = $f; wrap = $true; spacing = 'Small' }
    }
    if ($dashboardNote) { $body += @{ type = 'TextBlock'; text = $dashboardNote; isSubtle = $true; size = 'Small'; wrap = $true } }
    # Format accepted by Teams "Workflows" webhooks (Power Automate) and the older Incoming Webhook connector.
    $payload = @{
        type = 'message'
        attachments = @(@{
            contentType = 'application/vnd.microsoft.card.adaptive'
            content = @{ '$schema' = 'http://adaptivecards.io/schemas/adaptive-card.json'; type = 'AdaptiveCard'; version = '1.4'; body = $body; msteams = @{ width = 'Full' } }
        })
    }
    $json = $payload | ConvertTo-Json -Depth 12
    Invoke-RestMethod -Uri $url -Method Post -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($json)) | Out-Null
    return $true
}

function Send-Alerts($events, $config) {
    $events = @($events)
    if ($events.Count -eq 0) { return }
    $alerts = $config.Alerts
    $onRecovery = [bool](Get-Prop $alerts 'AlertOnRecovery' $true)
    $list = @($events | Where-Object { -not $_.Recovered -or $onRecovery })
    if ($list.Count -eq 0) { return }

    $down = @($list | Where-Object { -not $_.Recovered })
    $up = @($list | Where-Object { $_.Recovered })
    $label = @{ Outage = 'OUTAGE'; Degraded = 'DEGRADED'; Maintenance = 'MAINTENANCE'; Unknown = 'CHECK FAILED' }
    $kindLabel = @{ statuspage = 'Vendor'; website = 'Website'; server = 'Server' }

    $parts = @()
    if ($down.Count) { $parts += "$($down.Count) problem(s)" }
    if ($up.Count) { $parts += "$($up.Count) recovered" }
    $subject = "[$($config.Settings.Title)] " + ($parts -join ', ') + ': ' + (($list | ForEach-Object { $_.Result.Name }) -join ', ')
    if ($subject.Length -gt 200) { $subject = $subject.Substring(0, 197) + '...' }

    $lines = foreach ($e in $list) {
        $r = $e.Result
        $tag = if ($e.Recovered) { 'RECOVERED' } else { $label[$r.Status] }
        $extra = if ($r.Details.Count) { ' - ' + ($r.Details -join '; ') } else { '' }
        [pscustomobject]@{ Tag = $tag; Kind = $kindLabel[$r.Kind]; Name = $r.Name; Text = "$($r.Summary)$extra"; Link = $r.Link; Recovered = $e.Recovered; Status = $r.Status }
    }

    $dash = Join-Path $config.Settings.OutputFolder 'dashboard.html'
    $teamsColor = if ($down.Count) { 'Attention' } else { 'Good' }
    $facts = $lines | ForEach-Object {
        $n = if ($_.Link) { "[$($_.Name)]($($_.Link))" } else { $_.Name }
        "**$($_.Tag)** - $($_.Kind): $n - $($_.Text)"
    }

    $enc = { param($s) [System.Net.WebUtility]::HtmlEncode([string]$s) }
    $rows = ($lines | ForEach-Object {
        $c = if ($_.Recovered) { '#1a7f37' } elseif ($_.Status -eq 'Outage') { '#cf222e' } else { '#9a6700' }
        $name = if ($_.Link) { "<a href=""$(& $enc $_.Link)"">$(& $enc $_.Name)</a>" } else { & $enc $_.Name }
        "<tr><td style='padding:6px 10px;color:$c;font-weight:bold'>$(& $enc $_.Tag)</td><td style='padding:6px 10px'>$(& $enc $_.Kind)</td><td style='padding:6px 10px'>$name</td><td style='padding:6px 10px'>$(& $enc $_.Text)</td></tr>"
    }) -join "`n"
    $html = "<div style='font-family:Segoe UI,Arial,sans-serif;font-size:14px'><p>Status changes detected at $(Get-Date -Format 'yyyy-MM-dd HH:mm'):</p><table style='border-collapse:collapse' border='1' bordercolor='#ddd'>$rows</table><p style='color:#666;font-size:12px'>Dashboard: $(& $enc $dash)</p></div>"

    try { if (Send-EmailAlert $alerts $config.Settings $subject $html) { Write-Log "Email alert sent: $subject" } }
    catch { Write-Log "Email alert FAILED: $($_.Exception.Message)" 'Red' }
    try { if (Send-TeamsAlert $alerts $subject $facts $teamsColor '') { Write-Log "Teams alert sent" } }
    catch { Write-Log "Teams alert FAILED: $($_.Exception.Message)" 'Red' }
}

#endregion

#region ---------- Dashboard -------------------------------------------------------------------

$script:LogoCache = @{ Key = $null; Uri = $null }
function Get-LogoDataUri($s) {
    # The logo is embedded into dashboard.html (base64), so the page stays a single file that works
    # from a network share. Re-read only when the file or path changes.
    $path = $s.LogoPath
    if (-not $path) { return $null }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        if ($script:LogoCache.Key -ne "missing:$path") { Write-Log "Logo not found: $path" 'Yellow' }
        $script:LogoCache = @{ Key = "missing:$path"; Uri = $null }
        return $null
    }
    $item = Get-Item -LiteralPath $path
    $key = "$($item.FullName)|$($item.LastWriteTimeUtc.Ticks)|$($item.Length)"
    if ($script:LogoCache.Key -eq $key) { return $script:LogoCache.Uri }
    $types = @{ '.png' = 'image/png'; '.jpg' = 'image/jpeg'; '.jpeg' = 'image/jpeg'; '.gif' = 'image/gif'; '.svg' = 'image/svg+xml'; '.webp' = 'image/webp' }
    $mime = $types[$item.Extension.ToLowerInvariant()]
    $uri = $null
    if (-not $mime) { Write-Log "Logo must be .png, .jpg, .gif, .svg or .webp: $path" 'Yellow' }
    else {
        if ($item.Length -gt 1MB) { Write-Log "Logo is $([int]($item.Length / 1KB)) KB; a smaller image (under ~200 KB) keeps the dashboard quick to load." 'Yellow' }
        $uri = "data:$mime;base64," + [Convert]::ToBase64String([IO.File]::ReadAllBytes($item.FullName))
    }
    $script:LogoCache = @{ Key = $key; Uri = $uri }
    return $uri
}

function Write-Dashboard($results, $config, [string]$templatePath) {
    $s = $config.Settings
    if (-not (Test-Path $s.OutputFolder)) { New-Item -ItemType Directory -Path $s.OutputFolder -Force | Out-Null }
    $data = [pscustomobject]@{
        title           = $s.Title
        logo            = (Get-LogoDataUri $s)
        logoHeight      = $s.LogoHeight
        generatedAt     = (Get-Date).ToUniversalTime().ToString('o')
        intervalSeconds = $s.IntervalSeconds
        host            = $env:COMPUTERNAME
        items           = @($results)
    }
    $json = $data | ConvertTo-Json -Depth 8 -Compress
    if (-not $json) { $json = '{}' }

    # status.json: handy for Power Automate, SharePoint lists, other scripts.
    Write-AtomicFile (Join-Path $s.OutputFolder 'status.json') $json

    $tpl = Get-Content $templatePath -Raw -Encoding UTF8
    # Escape "</" so data can never close the <script> tag early.
    $safe = $json.Replace('</', '<\/')
    $html = $tpl.Replace('/*__STATUS_DATA__*/null', $safe).Replace('__TITLE__', [System.Net.WebUtility]::HtmlEncode($s.Title)).Replace('__THEME__', $s.Theme)
    Write-AtomicFile (Join-Path $s.OutputFolder 'dashboard.html') $html
}

function Write-AtomicFile([string]$path, [string]$content) {
    # Write to a temp file then swap, so a browser refresh never sees a half-written file.
    $tmp = "$path.tmp"
    [IO.File]::WriteAllText($tmp, $content, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -Path $tmp -Destination $path -Force
}

#endregion

function Write-Log([string]$msg, [string]$color = 'Gray') {
    Write-Host ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $msg) -ForegroundColor $color
}

#region ---------- Local web server: dashboard + settings page (localhost only) ---------------

# Runs in its own runspace next to the check loop. It only reads and writes files (config.json,
# the dashboard, status.json); the main loop notices config changes and re-checks right away.
$WebServerScript = {
    param($Shared)

    $ErrorActionPreference = 'Stop'
    $port = [int]$Shared.Port
    $configPath = $Shared.ConfigPath
    $backupDir = Join-Path (Split-Path -Parent $configPath) 'config-backups'
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $allowedHosts = @("localhost:$port", "127.0.0.1:$port")
    $allowedOrigins = @("http://localhost:$port", "http://127.0.0.1:$port")

    function Log([string]$m) { $Shared.Log.Enqueue($m) }

    function Send($ctx, [int]$code, [string]$type, $body, $headers) {
        $res = $ctx.Response
        $res.StatusCode = $code
        $res.ContentType = $type
        $res.AddHeader('Cache-Control', 'no-store')
        $res.AddHeader('X-Content-Type-Options', 'nosniff')
        if ($headers) { foreach ($k in $headers.Keys) { $res.AddHeader($k, [string]$headers[$k]) } }
        $bytes = if ($body -is [byte[]]) { $body } else { $utf8.GetBytes([string]$body) }
        $res.ContentLength64 = $bytes.Length
        $res.OutputStream.Write($bytes, 0, $bytes.Length)
    }
    function Send-Json($ctx, [int]$code, $obj) { Send $ctx $code 'application/json; charset=utf-8' ($obj | ConvertTo-Json -Depth 6 -Compress) $null }

    function Get-ConfigVersion {
        $i = Get-Item -LiteralPath $configPath
        return "$($i.LastWriteTimeUtc.Ticks)-$($i.Length)"
    }

    function Read-Body($req) {
        if ($req.ContentLength64 -gt 2MB) { throw 'That file is too large to be an UpMon config (over 2 MB).' }
        $reader = New-Object System.IO.StreamReader($req.InputStream, $utf8)
        try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
    }

    # Same rules the monitor relies on, so a bad edit or import is refused instead of breaking monitoring.
    function Test-ConfigText([string]$text) {
        $clean = [regex]::Replace($text, '(?m)^\s*//.*$', '')
        try { $cfg = $clean | ConvertFrom-Json } catch { throw "This isn't valid JSON: $($_.Exception.Message)" }
        if (-not ($cfg -is [System.Management.Automation.PSCustomObject])) { throw 'The config must be a JSON object, starting with {.' }
        $names = @($cfg.PSObject.Properties.Name)
        if (-not (@('Settings', 'Alerts', 'StatusPages', 'Websites', 'Servers') | Where-Object { $names -contains $_ })) {
            throw "This doesn't look like an UpMon config: it has no Settings, Alerts, StatusPages, Websites or Servers section."
        }
        $counts = @{}
        foreach ($sec in 'StatusPages', 'Websites', 'Servers') {
            $counts[$sec] = 0
            if ($names -notcontains $sec -or $null -eq $cfg.$sec) { continue }
            $seen = @{}
            $i = 0
            foreach ($it in @($cfg.$sec)) {
                $i++
                if (-not ($it -is [System.Management.Automation.PSCustomObject])) { throw "$sec item $i is not an object." }
                $n = [string]$it.Name
                if (-not $n.Trim()) { throw "$sec item $i has no Name." }
                $key = $n.Trim().ToLowerInvariant()
                if ($seen.ContainsKey($key)) { throw "$sec has two items named '$n'. Names must be unique within a section." }
                $seen[$key] = $true
                if ($sec -eq 'Websites' -and -not ([string]$it.Url -match '^https?://\S+$')) { throw "Website '$n' needs a Url starting with http:// or https://." }
            }
            $counts[$sec] = $i
        }
        return $counts
    }

    function Save-ConfigText([string]$text, [string]$what) {
        if (Test-Path -LiteralPath $configPath) {
            if (-not (Test-Path -LiteralPath $backupDir)) { New-Item -ItemType Directory -Path $backupDir -Force | Out-Null }
            $bk = Join-Path $backupDir ('config-{0}.json' -f (Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
            Copy-Item -LiteralPath $configPath -Destination $bk
            Get-ChildItem -LiteralPath $backupDir -Filter 'config-*.json' | Sort-Object Name -Descending | Select-Object -Skip 20 | Remove-Item -Force
        }
        $tmp = "$configPath.tmp"
        [System.IO.File]::WriteAllText($tmp, $text, $utf8)
        Move-Item -LiteralPath $tmp -Destination $configPath -Force
        $Shared.Wake = $true
        Log "Config $what from the settings page (previous version kept in config-backups)"
    }

    function Handle($ctx) {
        $req = $ctx.Request
        # Only answer requests addressed to localhost (blocks DNS-rebinding tricks from web pages).
        if ($allowedHosts -notcontains ([string]$req.Headers['Host']).ToLowerInvariant()) { Send $ctx 403 'text/plain' 'Forbidden' $null; return }
        $method = $req.HttpMethod.ToUpperInvariant()
        $path = $req.Url.AbsolutePath.TrimEnd('/').ToLowerInvariant()
        if (-not $path) { $path = '/' }

        if ($method -ne 'GET') {
            # Changes must come from the settings page itself. Other web pages can't add this header
            # to a cross-site request, so a malicious site can't rewrite the config through your browser.
            $origin = [string]$req.Headers['Origin']
            if ([string]$req.Headers['X-UpMon'] -ne '1' -or ($origin -and $allowedOrigins -notcontains $origin.ToLowerInvariant())) {
                Send-Json $ctx 403 @{ error = 'Blocked: changes are only accepted from the UpMon settings page.' }
                return
            }
        }

        switch ("$method $path") {
            'GET /' { $ctx.Response.Redirect('/dashboard'); return }
            'GET /dashboard' {
                $f = Join-Path $Shared.OutputFolder 'dashboard.html'
                if (Test-Path -LiteralPath $f) { Send $ctx 200 'text/html; charset=utf-8' ([System.IO.File]::ReadAllBytes($f)) $null }
                else { Send $ctx 200 'text/html; charset=utf-8' '<!DOCTYPE html><meta http-equiv="refresh" content="3"><body style="font-family:Segoe UI,sans-serif;background:#12151b;color:#e6e9ef;padding:40px">UpMon is running its first check&hellip;</body>' $null }
                return
            }
            'GET /settings' {
                $f = Join-Path $Shared.ScriptDir 'settings.html'
                Send $ctx 200 'text/html; charset=utf-8' ([System.IO.File]::ReadAllBytes($f)) @{ 'X-Frame-Options' = 'DENY' }
                return
            }
            'GET /api/config' {
                Send-Json $ctx 200 @{ version = (Get-ConfigVersion); path = $configPath; text = [System.IO.File]::ReadAllText($configPath, $utf8) }
                return
            }
            'PUT /api/config' {
                # Refuse to overwrite edits someone made to the file after this page loaded it.
                if ([string]$req.Headers['X-UpMon-Version'] -ne (Get-ConfigVersion)) {
                    Send-Json $ctx 409 @{ error = 'config.json was changed since this page loaded it.' }
                    return
                }
                $text = Read-Body $req
                try { [void](Test-ConfigText $text) } catch { Send-Json $ctx 400 @{ error = $_.Exception.Message }; return }
                Save-ConfigText $text 'saved'
                Send-Json $ctx 200 @{ ok = $true; version = (Get-ConfigVersion) }
                return
            }
            'POST /api/import' {
                $text = Read-Body $req
                try { $counts = Test-ConfigText $text } catch { Send-Json $ctx 400 @{ error = $_.Exception.Message }; return }
                Save-ConfigText $text 'replaced by an import'
                Send-Json $ctx 200 @{ ok = $true; version = (Get-ConfigVersion); counts = $counts }
                return
            }
            'GET /api/export' {
                $name = 'upmon-config-{0}.json' -f (Get-Date -Format 'yyyyMMdd-HHmm')
                Send $ctx 200 'application/json; charset=utf-8' ([System.IO.File]::ReadAllBytes($configPath)) @{ 'Content-Disposition' = "attachment; filename=""$name""" }
                return
            }
            'GET /api/status' {
                $f = Join-Path $Shared.OutputFolder 'status.json'
                if (Test-Path -LiteralPath $f) { Send $ctx 200 'application/json; charset=utf-8' ([System.IO.File]::ReadAllBytes($f)) $null }
                else { Send $ctx 200 'application/json; charset=utf-8' '{}' $null }
                return
            }
            default { Send $ctx 404 'text/plain' 'Not found' $null }
        }
    }

    try {
        $listener = New-Object System.Net.HttpListener
        $listener.Prefixes.Add("http://localhost:$port/")
        $listener.Start()
        $Shared.WebStarted = $true
    } catch {
        $Shared.WebError = $_.Exception.Message
        return
    }
    while ($listener.IsListening) {
        try { $ctx = $listener.GetContext() } catch { break }
        try { Handle $ctx }
        catch { try { Send-Json $ctx 500 @{ error = $_.Exception.Message } } catch { } }
        finally { try { $ctx.Response.Close() } catch { } }
    }
}

$Shared = [hashtable]::Synchronized(@{
    Wake = $false; WebStarted = $false; WebError = $null
    Log = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
})

function Start-WebServer($config, [string]$configPath) {
    $port = $config.Settings.WebPort
    if ($port -le 0) { return $false }
    $Shared.Port = $port
    $Shared.ConfigPath = (Resolve-Path -LiteralPath $configPath).ProviderPath
    $Shared.ScriptDir = $PSScriptRoot
    $Shared.OutputFolder = $config.Settings.OutputFolder
    $ps = [powershell]::Create()
    [void]$ps.AddScript($WebServerScript).AddArgument($Shared)
    $script:WebServer = @{ PS = $ps; Handle = $ps.BeginInvoke() }
    $until = (Get-Date).AddSeconds(5)
    while (-not $Shared.WebStarted -and -not $Shared.WebError -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 100 }
    if ($Shared.WebStarted) { return $true }
    $why = if ($Shared.WebError) { $Shared.WebError } else { 'it did not start in time' }
    Write-Log "Settings page not available on port ${port}: $why" 'Yellow'
    Write-Log "Monitoring continues. If the port is in use, set Settings.WebPort to another number (or 0 to turn the page off)." 'Yellow'
    return $false
}

function Write-WebLog {
    $m = $null
    while ($Shared.Log.TryDequeue([ref]$m)) { Write-Log $m 'Cyan' }
}

#endregion

#region ---------- Main ------------------------------------------------------------------------

# First run: create config.json from the example so there's something to edit.
if (-not (Test-Path $ConfigPath) -and -not $PSBoundParameters.ContainsKey('ConfigPath')) {
    $example = Join-Path $PSScriptRoot 'config.example.json'
    if (Test-Path $example) {
        Copy-Item $example $ConfigPath
        Write-Host "Created config.json from config.example.json. Edit it to add your vendors, websites and servers." -ForegroundColor Yellow
    }
}
$config = Read-Config $ConfigPath
$template = Join-Path $PSScriptRoot 'dashboard-template.html'
if (-not (Test-Path $template)) { throw "dashboard-template.html is missing (it must sit next to UpMon.ps1)" }

if ($SaveSmtpCredential) {
    $path = Get-CredPath $config.Alerts $config.Settings
    $cred = Get-Credential -Message 'SMTP username and password for alert emails'
    $cred | Export-Clixml -Path $path
    Write-Host "Saved (encrypted for $env:USERNAME on $env:COMPUTERNAME): $path" -ForegroundColor Green
    return
}

if ($TestAlerts) {
    $fake = [pscustomobject]@{ Id = 'test'; Kind = 'website'; Name = 'Test alert'; Status = 'Outage'; Summary = 'This is a test alert from UpMon. No action needed.'; Details = @(); Link = '' }
    Send-Alerts @([pscustomobject]@{ Result = $fake; Previous = 'Operational'; Recovered = $false }) $config
    return
}

$statePath = Join-Path $config.Settings.OutputFolder 'state.json'
try { if (-not (Test-Path $config.Settings.OutputFolder)) { New-Item -ItemType Directory -Path $config.Settings.OutputFolder -Force | Out-Null } }
catch { Write-Log "Output folder not reachable yet ($($config.Settings.OutputFolder)); checks and alerts will run anyway and the dashboard is written once it's back." 'Yellow' }

# Two monitors writing to one shared folder would fight over the dashboard and double-send alerts.
$statusFile = Join-Path $config.Settings.OutputFolder 'status.json'
if (-not $Force -and (Test-Path $statusFile)) {
    try {
        $prev = Get-Content $statusFile -Raw | ConvertFrom-Json
        $age = ((Get-Date).ToUniversalTime() - ([DateTime]$prev.generatedAt).ToUniversalTime()).TotalSeconds
        if ($prev.host -and $prev.host -ne $env:COMPUTERNAME -and $age -lt [math]::Max(180, 3 * $config.Settings.IntervalSeconds)) {
            Write-Log "$($prev.host) updated this dashboard $([int]$age)s ago, so it looks like another copy is already running against $($config.Settings.OutputFolder)." 'Red'
            Write-Log "Only one monitor should run per output folder. Stop the other one, or start this one with -Force." 'Red'
            exit 1
        }
    } catch { }
}
$state = Read-State $statePath
$firstRun = $true
$configStamp = (Get-Item $ConfigPath).LastWriteTimeUtc

Write-Log "UpMon started: $($config.Targets.Count) targets, every $($config.Settings.IntervalSeconds)s. Ctrl+C to stop." 'Cyan'
Write-Log "Dashboard file: $(Join-Path $config.Settings.OutputFolder 'dashboard.html')" 'Cyan'
$webOn = $false
if (-not $Once) {
    $webOn = Start-WebServer $config $ConfigPath
    if ($webOn) { Write-Log "Dashboard: http://localhost:$($Shared.Port)/   Settings: http://localhost:$($Shared.Port)/settings   (this PC only)" 'Cyan' }
}

while ($true) {
    $started = Get-Date
    try {
        # Pick up config edits without restarting.
        $stamp = (Get-Item $ConfigPath).LastWriteTimeUtc
        if ($stamp -ne $configStamp) {
            try { $config = Read-Config $ConfigPath; $configStamp = $stamp; $Shared.OutputFolder = $config.Settings.OutputFolder; Write-Log "Config reloaded ($($config.Targets.Count) targets)" 'Cyan' }
            catch { Write-Log "Config change ignored: $($_.Exception.Message)" 'Red' }
        }

        if (-not (Test-Path $config.Settings.OutputFolder)) { try { New-Item -ItemType Directory -Path $config.Settings.OutputFolder -Force | Out-Null } catch { } }
        $results = Invoke-AllChecks $config.Targets $config.Settings
        $events = Update-State $state $results $config.Settings
        # Writing to the output folder (often a network share) must never stop alerts from going out.
        try { Write-Dashboard $results $config $template }
        catch { Write-Log "Couldn't write dashboard to $($config.Settings.OutputFolder): $($_.Exception.Message)" 'Red' }
        try { Write-AtomicFile $statePath ($state | ConvertTo-Json -Depth 4) }
        catch { Write-Log "Couldn't save state file: $($_.Exception.Message)" 'Red' }

        $bad = @($results | Where-Object { $_.Status -ne 'Operational' })
        $secs = [int]((Get-Date) - $started).TotalSeconds
        if ($bad.Count -eq 0) { Write-Log "All $($results.Count) operational ($secs s)" 'Green' }
        else { Write-Log ("{0} of {1} with issues: {2} ({3} s)" -f $bad.Count, $results.Count, (($bad | ForEach-Object { "$($_.Name)=$($_.Status)" }) -join ', '), $secs) 'Yellow' }

        Send-Alerts $events $config

        if ($firstRun -and -not $Once -and $config.Settings.OpenDashboard -and $env:OS -eq 'Windows_NT') {
            if ($webOn) { Start-Process "http://localhost:$($Shared.Port)/" }
            else { Start-Process (Join-Path $config.Settings.OutputFolder 'dashboard.html') }
        }
        $firstRun = $false
    } catch {
        Write-Log "Error during check cycle: $($_.Exception.Message)" 'Red'
    }

    if ($Once) { break }
    # Wait for the next check, but wake early when the settings page saves a change.
    $next = $started.AddSeconds($config.Settings.IntervalSeconds)
    while ((Get-Date) -lt $next) {
        Write-WebLog
        if ($Shared.Wake) { $Shared.Wake = $false; break }
        Start-Sleep -Milliseconds 500
    }
    Write-WebLog
}

#endregion
