<#
.SYNOPSIS
  Renders Claude Code conversation history (.jsonl transcripts) into a single
  self-refreshing, fully detailed HTML page. Build once, or watch-loop overwriting
  the same file every N seconds until the Claude Code CLI process exits.

  Captures EVERYTHING: human prompts, assistant text, the model's thinking,
  every tool call with its full input, and every tool result.

.NOTES
  PowerShell only, stdlib only. No external assets in the output (works over file://).
  UI ported from a Google Stitch design into self-contained CSS (no CDN / web fonts).
#>
[CmdletBinding()]
param(
    [ValidateSet('build', 'watch')]
    [string] $Mode = 'watch',

    [ValidateSet('All', 'Current')]
    [string] $Scope = 'All',

    [string] $ProjectsDir = (Join-Path $env:USERPROFILE '.claude\projects'),

    # e.g. D--Git-Projects-Claude-Skills  (required only when -Scope Current)
    [string] $CurrentProjectSlug,

    # Defaults to <skill>\output\index.html
    [string] $OutFile,

    # Loop exits when this PID dies. 0 = run until manually stopped.
    [int] $ClaudePid = 0,

    [int] $IntervalSeconds = 300,

    # Max content blocks rendered per session (keeps very long sessions responsive).
    [int] $MaxEntries = 2000
)

$ErrorActionPreference = 'Stop'

if (-not $OutFile) {
    # Write to a stable, writable location independent of where the plugin is installed.
    $OutFile = Join-Path $env:USERPROFILE '.claude\amnesia\index.html'
}

# ---------------------------------------------------------------------------
# HTML escaping. Preserves every character; newlines kept (rendered via pre-wrap CSS).
# ---------------------------------------------------------------------------
function ConvertTo-HtmlText {
    param([string] $Text)
    if ($null -eq $Text) { return '' }
    return ($Text -replace '&', '&amp;' -replace '<', '&lt;' -replace '>', '&gt;' -replace '"', '&quot;')
}

# ---------------------------------------------------------------------------
# Pull readable text out of a tool_result content payload (string or block array).
# ---------------------------------------------------------------------------
function Get-ToolResultText {
    param($Content)
    if ($null -eq $Content) { return '' }
    if ($Content -is [string]) { return $Content }
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($b in $Content) {
        if ($b -is [string]) { $parts.Add($b); continue }
        if ($b.type -eq 'text' -and $b.text) { $parts.Add([string]$b.text) }
        elseif ($b.type -eq 'image') { $parts.Add('[image]') }
        elseif ($b.text) { $parts.Add([string]$b.text) }
    }
    return ($parts -join "`n")
}

# ---------------------------------------------------------------------------
# Convert a message's content into a flat list of typed blocks.
# Kinds: human | assistant | thinking | tool_use | tool_result | image
# ---------------------------------------------------------------------------
function Get-Blocks {
    param($Content, [string] $Role)

    $out = New-Object System.Collections.Generic.List[object]
    if ($null -eq $Content) { return $out }

    if ($Content -is [string]) {
        $kind = if ($Role -eq 'user') { 'human' } else { 'assistant' }
        if (-not [string]::IsNullOrWhiteSpace($Content)) {
            $out.Add([pscustomobject]@{ Kind = $kind; Text = [string]$Content })
        }
        return $out
    }

    foreach ($block in $Content) {
        if ($block -is [string]) {
            $kind = if ($Role -eq 'user') { 'human' } else { 'assistant' }
            $out.Add([pscustomobject]@{ Kind = $kind; Text = [string]$block })
            continue
        }
        switch ($block.type) {
            'text' {
                if (-not [string]::IsNullOrWhiteSpace([string]$block.text)) {
                    $kind = if ($Role -eq 'user') { 'human' } else { 'assistant' }
                    $out.Add([pscustomobject]@{ Kind = $kind; Text = [string]$block.text })
                }
            }
            'thinking' {
                # Claude Code strips thinking text from on-disk transcripts (keeps only a
                # signature), so $block.thinking is usually empty. Emit a marker either way.
                $out.Add([pscustomobject]@{ Kind = 'thinking'; Text = [string]$block.thinking })
            }
            'tool_use' {
                $json = ''
                try { $json = ($block.input | ConvertTo-Json -Depth 20) } catch { $json = [string]$block.input }
                $out.Add([pscustomobject]@{ Kind = 'tool_use'; Name = [string]$block.name; Text = $json })
            }
            'tool_result' {
                $isErr = [bool]$block.is_error
                $out.Add([pscustomobject]@{ Kind = 'tool_result'; Text = (Get-ToolResultText $block.content); IsError = $isErr })
            }
            'image' { $out.Add([pscustomobject]@{ Kind = 'image'; Text = '[image]' }) }
            default {
                if ($block.text) {
                    $kind = if ($Role -eq 'user') { 'human' } else { 'assistant' }
                    $out.Add([pscustomobject]@{ Kind = $kind; Text = [string]$block.text })
                }
            }
        }
    }
    return $out
}

# ---------------------------------------------------------------------------
# Read one transcript file -> session object with a flat, ordered entry list.
# Returns $null if the file has no usable conversation records.
# ---------------------------------------------------------------------------
function Read-Transcript {
    param([System.IO.FileInfo] $File, [ref] $SkippedRef, [int] $MaxEntries)

    $title = $null
    $sessionId = [System.IO.Path]::GetFileNameWithoutExtension($File.Name)
    $cwd = $null
    $lastTs = $null
    $firstPrompt = $null
    $model = $null
    $entries = New-Object System.Collections.Generic.List[object]

    foreach ($line in [System.IO.File]::ReadLines($File.FullName)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $rec = $null
        try { $rec = $line | ConvertFrom-Json }
        catch { $SkippedRef.Value++; continue }

        if ($rec.type -eq 'ai-title' -and $rec.aiTitle) { $title = [string]$rec.aiTitle; continue }
        if ($rec.type -ne 'user' -and $rec.type -ne 'assistant') { continue }

        if ($rec.cwd) { $cwd = [string]$rec.cwd }
        if ($rec.timestamp) { $lastTs = [string]$rec.timestamp }
        if ($rec.type -eq 'assistant' -and $rec.message.model) { $model = [string]$rec.message.model }

        $blocks = Get-Blocks -Content $rec.message.content -Role $rec.type
        foreach ($b in $blocks) {
            $b | Add-Member -NotePropertyName Ts -NotePropertyValue ([string]$rec.timestamp) -Force
            if ($b.Kind -eq 'assistant' -and $model) { $b | Add-Member -NotePropertyName Model -NotePropertyValue $model -Force }
            if ($b.Kind -eq 'human' -and -not $firstPrompt) { $firstPrompt = $b.Text }
            $entries.Add($b)
        }
    }

    if ($entries.Count -eq 0) { return $null }

    $truncated = $false
    if ($entries.Count -gt $MaxEntries) {
        $entries = $entries[($entries.Count - $MaxEntries)..($entries.Count - 1)]
        $truncated = $true
    }

    if (-not $title) {
        if ($firstPrompt) { $title = ($firstPrompt -replace '\s+', ' ').Trim(); $title = $title.Substring(0, [Math]::Min(70, $title.Length)) }
        else { $title = $sessionId }
    }

    # Count just the human/assistant turns for the badge.
    $msgCount = ($entries | Where-Object { $_.Kind -eq 'human' -or $_.Kind -eq 'assistant' }).Count

    return [pscustomobject]@{
        SessionId = $sessionId
        Title     = $title
        Cwd       = $cwd
        LastTs    = $lastTs
        Model     = $model
        Entries   = $entries
        MsgCount  = $msgCount
        Truncated = $truncated
        Project   = $File.Directory.Name
    }
}

# ---------------------------------------------------------------------------
# Enumerate transcripts in scope.
# ---------------------------------------------------------------------------
function Get-SessionFiles {
    param([string] $ProjectsDir, [string] $Scope, [string] $CurrentProjectSlug)
    if ($Scope -eq 'Current') {
        if (-not $CurrentProjectSlug) { throw 'Scope=Current requires -CurrentProjectSlug.' }
        $dir = Join-Path $ProjectsDir $CurrentProjectSlug
        if (-not (Test-Path $dir)) { return @() }
        return Get-ChildItem -Path $dir -Filter '*.jsonl' -File
    }
    return Get-ChildItem -Path $ProjectsDir -Filter '*.jsonl' -File -Recurse |
        Where-Object { $_.Directory.Name -notin @('subagents', 'tool-results') }
}

function Format-Ts {
    param([string] $Ts)
    if (-not $Ts) { return '' }
    try { return ([datetimeoffset]$Ts).LocalDateTime.ToString('yyyy-MM-dd HH:mm') } catch { return $Ts }
}

# ---------------------------------------------------------------------------
# Render a single content block to HTML (avatar + body timeline row).
# ---------------------------------------------------------------------------
function Render-Entry {
    param($E)
    $ts = Format-Ts $E.Ts
    switch ($E.Kind) {
        'human' {
            return @"
<div class="entry e-human"><div class="av">&#128100;</div><div class="ebody"><div class="ehead"><span class="who">You</span><span class="ts">$ts</span></div><div class="bubble">$(ConvertTo-HtmlText $E.Text)</div></div></div>
"@
        }
        'assistant' {
            $m = if ($E.Model) { "<span class=`"mbadge`">$(ConvertTo-HtmlText $E.Model)</span>" } else { '' }
            return @"
<div class="entry e-asst"><div class="av">&#129302;</div><div class="ebody"><div class="ehead"><span class="who">Claude</span>$m<span class="ts">$ts</span></div><div class="bubble">$(ConvertTo-HtmlText $E.Text)</div></div></div>
"@
        }
        'thinking' {
            if ([string]::IsNullOrWhiteSpace($E.Text)) {
                return '<div class="entry e-think"><div class="av">&#128173;</div><div class="ebody"><div class="ehead"><span class="who">Thinking</span><span class="ts">reasoning not saved to transcript by Claude Code</span></div></div></div>'
            }
            return @"
<div class="entry e-think"><div class="av">&#128173;</div><div class="ebody"><div class="ehead"><span class="who">Thinking</span><span class="ts">$ts</span></div><div class="bubble think">$(ConvertTo-HtmlText $E.Text)</div></div></div>
"@
        }
        'tool_use' {
            return @"
<div class="entry e-tool"><div class="av">&#128295;</div><div class="ebody"><div class="ehead"><span class="who">Tool call</span><span class="tname">$(ConvertTo-HtmlText $E.Name)</span></div><details class="codebox" open><summary><span class="clabel">INPUT</span></summary><pre class="code">$(ConvertTo-HtmlText $E.Text)</pre></details></div></div>
"@
        }
        'tool_result' {
            $errcls = if ($E.IsError) { ' err' } else { '' }
            $lbl = if ($E.IsError) { 'OUTPUT &middot; ERROR' } else { 'OUTPUT' }
            return @"
<div class="entry e-res$errcls"><div class="av">&#128228;</div><div class="ebody"><div class="ehead"><span class="who">Tool result</span></div><details class="codebox" open><summary><span class="clabel">$lbl</span></summary><pre class="code">$(ConvertTo-HtmlText $E.Text)</pre></details></div></div>
"@
        }
        default {
            return "<div class=`"entry`"><div class=`"ebody`"><div class=`"bubble`">$(ConvertTo-HtmlText $E.Text)</div></div></div>"
        }
    }
}

# ---------------------------------------------------------------------------
# Build the full HTML document.
# ---------------------------------------------------------------------------
function Build-Html {
    param([object[]] $Sessions, [int] $Skipped, [string] $Scope, [int] $IntervalSeconds)

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('<!doctype html><html lang="en"><head><meta charset="utf-8">')
    [void]$sb.AppendLine("<meta http-equiv=`"refresh`" content=`"$IntervalSeconds`">")
    [void]$sb.AppendLine('<meta name="viewport" content="width=device-width, initial-scale=1">')
    [void]$sb.AppendLine('<title>Claude Code History</title>')
    [void]$sb.AppendLine(@'
<style>
:root{
  --lowest:#0b0e14;--surface:#10131a;--c-low:#191c22;--c:#1d2026;--c-high:#272a31;--c-highest:#32353c;
  --line:#2a2e37;--line2:#414753;--txt:#e1e2eb;--mut:#c1c6d5;--mut2:#8b919e;
  --blue:#a7c8ff;--blueC:#4493f8;--green:#67df70;--purple:#d5bbff;--red:#ffb4ab;
}
*{box-sizing:border-box}
html{scroll-behavior:smooth}
body{margin:0;background:var(--lowest);color:var(--txt);
  font:14px/1.55 "Segoe UI Variable Text","Segoe UI",-apple-system,Roboto,Helvetica,Arial,sans-serif}
.glow{position:fixed;inset:0;pointer-events:none;z-index:0;
  background:radial-gradient(circle at top right,rgba(68,147,248,.08),transparent 50%)}
a{color:inherit}

.sidebar{position:fixed;left:0;top:0;height:100%;width:256px;background:var(--c-low);
  border-right:1px solid var(--line2);display:flex;flex-direction:column;padding:18px 0;z-index:40}
.brand{display:flex;gap:12px;align-items:center;padding:0 22px 20px}
.brand .ico{width:34px;height:34px;border-radius:9px;background:var(--blueC);color:#002b58;
  display:flex;align-items:center;justify-content:center;font-size:17px}
.brand h1{margin:0;font-size:17px;font-weight:700;color:var(--blue);line-height:1.1}
.brand .sub{font-size:10px;letter-spacing:.18em;text-transform:uppercase;color:var(--mut2);margin-top:2px}
.navhead{padding:8px 22px 6px;font-size:10px;letter-spacing:.14em;text-transform:uppercase;color:var(--mut2)}
.nav{flex:1;overflow:auto;padding:0 12px}
.nav a{display:flex;justify-content:space-between;gap:8px;align-items:center;
  padding:9px 12px;border-radius:8px;color:var(--mut);text-decoration:none;font-size:13px}
.nav a .nm{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.nav a:hover{background:var(--c-highest);color:var(--txt)}
.nav a .n{font-size:11px;color:var(--mut2);background:var(--c-high);border-radius:20px;padding:1px 8px;flex-shrink:0}
.side-foot{padding:14px 22px 0;border-top:1px solid var(--line2);margin-top:8px;
  font-size:11px;color:var(--mut2);line-height:1.8}

.main{margin-left:256px;position:relative;z-index:1}
.topbar{position:sticky;top:0;z-index:30;height:60px;padding:0 32px;
  background:rgba(16,19,26,.82);backdrop-filter:blur(10px);border-bottom:1px solid var(--line2);
  display:flex;align-items:center;justify-content:space-between}
.tb-left{display:flex;align-items:center;gap:12px}
.dot{width:9px;height:9px;border-radius:50%;background:var(--green);animation:pulse 2s infinite}
@keyframes pulse{0%{box-shadow:0 0 0 0 #67df7066}70%{box-shadow:0 0 0 8px #67df7000}100%{box-shadow:0 0 0 0 #67df7000}}
.topbar h2{margin:0;font-size:18px;font-weight:700}
.tb-right{font-size:13px;color:var(--mut)}
.content{max-width:1080px;margin:0 auto;padding:26px 32px 80px}

.stats{display:flex;gap:10px;flex-wrap:wrap;align-items:center;margin-bottom:18px}
.pill{display:flex;gap:7px;align-items:center;padding:6px 13px;border-radius:999px;
  background:var(--c);border:1px solid var(--line2);font-size:11px;letter-spacing:.05em;
  text-transform:uppercase;color:var(--mut2)}
.pill b{font-size:13px;font-weight:700;letter-spacing:0;text-transform:none}
.pill.b1 b{color:var(--blue)}.pill.b2 b{color:var(--purple)}.pill.b3 b{color:var(--green)}.pill.b4 b{color:var(--red)}
.range{margin-left:auto;font-family:ui-monospace,Consolas,monospace;font-size:12px;
  color:var(--mut2);border-left:1px solid var(--line2);padding-left:16px}

.toolbar{display:flex;gap:12px;flex-wrap:wrap;margin-bottom:22px}
.searchw{position:relative;flex:1;min-width:240px}
.searchw .si{position:absolute;left:13px;top:50%;transform:translateY(-50%);color:var(--mut2);font-size:15px}
#q{width:100%;background:var(--lowest);border:1px solid var(--line2);color:var(--txt);
  border-radius:10px;padding:12px 100px 12px 40px;font-size:14px;outline:none}
#q:focus{border-color:var(--blueC);box-shadow:0 0 0 3px rgba(68,147,248,.15)}
#cnt{position:absolute;right:10px;top:50%;transform:translateY(-50%);font-size:11px;font-weight:700;
  color:var(--blue);background:rgba(68,147,248,.1);border:1px solid rgba(68,147,248,.3);
  border-radius:6px;padding:3px 8px}
#cnt:empty{display:none}
.btn{display:flex;align-items:center;gap:6px;padding:11px 15px;border-radius:10px;
  border:1px solid var(--line2);background:var(--c-low);color:var(--mut);font-size:13px;
  font-weight:600;cursor:pointer;transition:.15s}
.btn:hover{background:var(--c-high);color:var(--txt)}

.group-h{font-size:11px;letter-spacing:.14em;text-transform:uppercase;color:var(--mut2);
  padding:0 4px;margin:24px 0 10px}
.session{background:var(--c);border:1px solid var(--line2);border-radius:14px;
  margin:12px 0;overflow:hidden;transition:border-color .15s}
.session:hover{border-color:rgba(167,200,255,.4)}
.session>summary{cursor:pointer;list-style:none;padding:15px 20px;display:flex;gap:14px;align-items:center}
.session>summary::-webkit-details-marker{display:none}
.session>summary:hover{background:var(--c-high)}
.sico{width:40px;height:40px;border-radius:9px;background:var(--c-highest);
  display:flex;align-items:center;justify-content:center;font-size:18px;flex-shrink:0}
.smain{flex:1;min-width:0}
.stitle{font-size:15px;font-weight:700;color:var(--txt);overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.smeta{display:flex;gap:8px;align-items:center;flex-wrap:wrap;margin-top:4px;font-size:12px;color:var(--mut2)}
.smeta .mono{font-family:ui-monospace,Consolas,monospace}
.smeta .sep{width:3px;height:3px;border-radius:50%;background:var(--line2)}
.chev{color:var(--mut2);font-size:20px;transition:transform .15s;flex-shrink:0}
.session[open] .chev{transform:rotate(90deg)}
.convo{padding:8px 22px 22px;border-top:1px solid var(--line2)}

.entry{display:flex;gap:14px;margin:18px 0}
.av{width:32px;height:32px;border-radius:50%;display:flex;align-items:center;justify-content:center;
  font-size:15px;flex-shrink:0;border:1px solid var(--line2);background:var(--c-high)}
.ebody{flex:1;min-width:0}
.ehead{display:flex;gap:8px;align-items:center;margin-bottom:6px;flex-wrap:wrap}
.who{font-size:13px;font-weight:700}
.ts{font-size:11px;color:var(--mut2)}
.mbadge{font-size:10px;font-weight:700;text-transform:uppercase;border-radius:5px;padding:1px 7px}
.bubble{padding:13px 15px;border-radius:12px;border-top-left-radius:3px;
  white-space:pre-wrap;word-wrap:break-word;overflow-wrap:anywhere;line-height:1.6}
.bubble.think{font-style:italic;color:var(--mut)}
.e-human .who{color:var(--blue)}
.e-human .av{color:var(--blue);background:rgba(167,200,255,.1);border-color:rgba(167,200,255,.25)}
.e-human .bubble{background:rgba(167,200,255,.06);border-left:2px solid var(--blue)}
.e-asst .who{color:var(--green)}
.e-asst .av{color:var(--green);background:rgba(103,223,112,.1);border-color:rgba(103,223,112,.25)}
.e-asst .bubble{background:rgba(103,223,112,.06);border-left:2px solid var(--green)}
.e-asst .mbadge{color:var(--green);background:rgba(103,223,112,.12);border:1px solid rgba(103,223,112,.25)}
.e-think .who{color:var(--purple)}
.e-think .av{color:var(--purple);background:rgba(213,187,255,.1);border-color:rgba(213,187,255,.25)}
.e-think .bubble{background:rgba(213,187,255,.05);border-left:2px solid var(--purple)}
.e-tool .who{color:var(--purple)}
.e-tool .av{color:var(--purple);background:rgba(213,187,255,.1);border-color:rgba(213,187,255,.25)}
.e-res .who{color:var(--mut)}
.e-res.err .who{color:var(--red)}
.e-res.err .av{color:var(--red);background:rgba(255,180,171,.1);border-color:rgba(255,180,171,.3)}
.tname{font-family:ui-monospace,Consolas,monospace;font-size:11px;color:var(--purple);
  background:rgba(213,187,255,.1);border:1px solid rgba(213,187,255,.25);border-radius:5px;padding:1px 7px}

.codebox{background:var(--lowest);border:1px solid var(--line2);border-radius:10px;overflow:hidden}
.codebox>summary{cursor:pointer;list-style:none;padding:7px 14px;background:var(--c-high);
  font-size:10px;letter-spacing:.1em;color:var(--mut2);display:flex;align-items:center;gap:8px}
.codebox>summary::-webkit-details-marker{display:none}
.codebox>summary::before{content:"\25B8";font-size:9px}
.codebox[open]>summary::before{content:"\25BE"}
.e-res.err .codebox{border-left:2px solid var(--red)}
.e-tool .codebox{border-left:2px solid var(--purple)}
pre.code{margin:0;padding:13px 15px;font-family:ui-monospace,Consolas,monospace;font-size:12.5px;
  line-height:1.6;white-space:pre-wrap;word-wrap:break-word;overflow-wrap:anywhere;
  max-height:460px;overflow:auto;color:var(--mut)}
.e-tool pre.code{color:var(--purple)}

.note{color:var(--purple);font-size:12px;margin:10px 0;padding:8px 12px;
  background:rgba(213,187,255,.06);border-radius:8px}
.empty{color:var(--mut2);text-align:center;padding:80px 0}
footer{color:var(--mut2);font-size:12px;text-align:center;padding:30px 0}
::-webkit-scrollbar{width:8px;height:8px}
::-webkit-scrollbar-track{background:transparent}
::-webkit-scrollbar-thumb{background:var(--line2);border-radius:8px}
@media(max-width:860px){.sidebar{display:none}.main{margin-left:0}.content,.topbar{padding-left:18px;padding-right:18px}}
</style>
'@)
    [void]$sb.AppendLine('</head><body>')
    [void]$sb.AppendLine('<div class="glow"></div>')

    $now = Get-Date -Format 'yyyy-MM-dd HH:mm'
    $total = $Sessions.Count
    $projCount = ($Sessions | Select-Object -ExpandProperty Project -Unique).Count
    $msgTotal = ($Sessions | Measure-Object -Property MsgCount -Sum).Sum
    $toolTotal = 0
    foreach ($s in $Sessions) { $toolTotal += ($s.Entries | Where-Object { $_.Kind -eq 'tool_use' }).Count }
    $allTs = $Sessions | Where-Object { $_.LastTs } | ForEach-Object { $_.LastTs } | Sort-Object
    $oldest = if ($allTs) { Format-Ts $allTs[0] } else { '' }
    $newest = if ($allTs) { Format-Ts $allTs[-1] } else { '' }

    $groups = @($Sessions | Group-Object Project | Sort-Object Name)

    # ---- Sidebar -------------------------------------------------------------
    [void]$sb.AppendLine('<aside class="sidebar">')
    [void]$sb.AppendLine('<div class="brand"><div class="ico">&#128421;</div><div><h1>Claude Code</h1><div class="sub">History</div></div></div>')
    [void]$sb.AppendLine('<div class="navhead">Jump to</div><nav class="nav">')
    if ($Scope -eq 'Current') {
        $cur = @($Sessions | Sort-Object { $_.LastTs } -Descending)
        foreach ($s in $cur) {
            [void]$sb.AppendLine("<a href=`"#sess-$($s.SessionId)`" class=`"jump`"><span class=`"nm`">$(ConvertTo-HtmlText $s.Title)</span></a>")
        }
    }
    else {
        $gi = 0
        foreach ($g in $groups) {
            [void]$sb.AppendLine("<a href=`"#proj-$gi`"><span class=`"nm`">$(ConvertTo-HtmlText $g.Name)</span><span class=`"n`">$($g.Count)</span></a>")
            $gi++
        }
    }
    [void]$sb.AppendLine('</nav>')
    [void]$sb.AppendLine("<div class=`"side-foot`">Scope: <b>$Scope</b><br>$total session(s)<br>Generated $now<br>Auto-refresh ${IntervalSeconds}s</div>")
    [void]$sb.AppendLine('</aside>')

    # ---- Main ---------------------------------------------------------------
    [void]$sb.AppendLine('<main class="main">')
    [void]$sb.AppendLine('<header class="topbar"><div class="tb-left"><span class="dot"></span><h2>Claude Code History</h2></div>')
    [void]$sb.AppendLine("<div class=`"tb-right`">auto-refreshes every $([math]::Round($IntervalSeconds/60)) min</div></header>")
    [void]$sb.AppendLine('<div class="content">')

    # stats
    [void]$sb.AppendLine('<section class="stats">')
    [void]$sb.AppendLine("<span class=`"pill b1`"><b>$total</b> sessions</span>")
    if ($Scope -eq 'All') { [void]$sb.AppendLine("<span class=`"pill b2`"><b>$projCount</b> projects</span>") }
    [void]$sb.AppendLine("<span class=`"pill b3`"><b>$msgTotal</b> messages</span>")
    [void]$sb.AppendLine("<span class=`"pill b4`"><b>$toolTotal</b> tool calls</span>")
    if ($oldest) { [void]$sb.AppendLine("<span class=`"range`">$oldest &rarr; $newest</span>") }
    [void]$sb.AppendLine('</section>')

    # toolbar
    [void]$sb.AppendLine('<section class="toolbar"><div class="searchw"><span class="si">&#128269;</span>')
    [void]$sb.AppendLine('<input id="q" type="search" placeholder="Search everything — prompts, replies, tool calls, results…" oninput="filt()"><span id="cnt"></span></div>')
    [void]$sb.AppendLine('<button class="btn" onclick="allDet(true)">Expand all</button><button class="btn" onclick="allDet(false)">Collapse all</button></section>')

    if ($total -eq 0) {
        [void]$sb.AppendLine('<div class="empty">No sessions found for this scope.</div>')
    }

    $gi = 0
    foreach ($g in $groups) {
        if ($Scope -eq 'All') {
            [void]$sb.AppendLine("<h3 class=`"group-h`" id=`"proj-$gi`">$(ConvertTo-HtmlText $g.Name)</h3>")
        }
        foreach ($s in ($g.Group | Sort-Object { $_.LastTs } -Descending)) {
            $ts = Format-Ts $s.LastTs
            $modelMeta = if ($s.Model) { "<span class=`"mono`">$(ConvertTo-HtmlText $s.Model)</span><span class=`"sep`"></span>" } else { '' }
            [void]$sb.AppendLine("<details class=`"session`" id=`"sess-$($s.SessionId)`"><summary><div class=`"sico`">&#128172;</div>")
            [void]$sb.AppendLine("<div class=`"smain`"><div class=`"stitle`">$(ConvertTo-HtmlText $s.Title)</div>")
            [void]$sb.AppendLine("<div class=`"smeta`">$modelMeta<span>$($s.MsgCount) msgs</span><span class=`"sep`"></span><span>$($s.Entries.Count) blocks</span><span class=`"sep`"></span><span>$ts</span></div></div>")
            [void]$sb.AppendLine('<span class="chev">&#8250;</span></summary><div class="convo">')
            if ($s.Truncated) {
                [void]$sb.AppendLine("<div class=`"note`">Showing the most recent $($s.Entries.Count) blocks (older content omitted).</div>")
            }
            foreach ($e in $s.Entries) { [void]$sb.AppendLine((Render-Entry $e)) }
            [void]$sb.AppendLine('</div></details>')
        }
        $gi++
    }

    [void]$sb.AppendLine('</div></main>')
    $skipNote = if ($Skipped -gt 0) { " &middot; $Skipped malformed line(s) skipped" } else { '' }
    [void]$sb.AppendLine("<footer>Claude Code History Dashboard$skipNote</footer>")
    [void]$sb.AppendLine(@'
<script>
var T;
function filt(){clearTimeout(T);T=setTimeout(doFilt,140);}
function doFilt(){
  var q=document.getElementById("q").value.toLowerCase().trim();
  var shown=0;
  document.querySelectorAll(".session").forEach(function(s){
    var hit=!q||s.textContent.toLowerCase().indexOf(q)>-1;   // full-text across all blocks
    s.style.display=hit?"":"none";
    if(hit)shown++;
    if(q){s.open=hit;}else{s.open=false;}
  });
  document.querySelectorAll(".group-h").forEach(function(p){
    var n=p.nextElementSibling,any=false;
    while(n&&n.classList.contains("session")){if(n.style.display!=="none")any=true;n=n.nextElementSibling;}
    p.style.display=any?"":"none";});
  var c=document.getElementById("cnt");
  c.textContent=q?(shown+" match"+(shown===1?"":"es")):"";
}
function allDet(o){document.querySelectorAll("details.session").forEach(function(d){d.open=o;});}
function openHash(){var id=decodeURIComponent(location.hash.slice(1));if(!id)return;
  var el=document.getElementById(id);
  if(el&&el.tagName==="DETAILS"){el.open=true;el.scrollIntoView({block:"start"});}}
window.addEventListener("hashchange",openHash);openHash();
</script>
'@)
    [void]$sb.AppendLine('</body></html>')
    return $sb.ToString()
}

# ---------------------------------------------------------------------------
# Generate the page and overwrite $OutFile atomically (temp-then-move).
# ---------------------------------------------------------------------------
function Write-Once {
    $files = Get-SessionFiles -ProjectsDir $ProjectsDir -Scope $Scope -CurrentProjectSlug $CurrentProjectSlug
    $skipped = 0
    $sessions = New-Object System.Collections.Generic.List[object]
    foreach ($f in $files) {
        $skRef = [ref]$skipped
        $s = Read-Transcript -File $f -SkippedRef $skRef -MaxEntries $MaxEntries
        $skipped = $skRef.Value
        if ($s) { $sessions.Add($s) }
    }

    $html = Build-Html -Sessions $sessions.ToArray() -Skipped $skipped -Scope $Scope -IntervalSeconds $IntervalSeconds

    $outDir = Split-Path -Parent $OutFile
    if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }

    $tmp = "$OutFile.$PID.tmp"
    [System.IO.File]::WriteAllText($tmp, $html, [System.Text.UTF8Encoding]::new($false))
    Move-Item -Path $tmp -Destination $OutFile -Force
    return $sessions.Count
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
$count = Write-Once
Write-Host "Wrote $OutFile ($count session(s), scope=$Scope)."

if ($Mode -eq 'build') { return }

try { Start-Process $OutFile | Out-Null } catch {}

while ($true) {
    if ($ClaudePid -ne 0 -and -not (Get-Process -Id $ClaudePid -ErrorAction SilentlyContinue)) {
        Write-Host "Claude Code (PID $ClaudePid) gone. Stopping."
        break
    }
    Start-Sleep -Seconds $IntervalSeconds
    try { Write-Once | Out-Null } catch { Write-Warning "Regen failed: $_" }
}
