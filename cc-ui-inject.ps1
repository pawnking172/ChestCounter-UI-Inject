# Adds to ChestCounter's generated report.html:
#  1) last match line: "Last: <chests> chests @ <time> | Team: <team>"
#  2) "All treasure prizes" table: every prize of every week (not only the current week)
#     with its odds and what the player already got (own find, team find, or manual).
# Also adds the last-match line to overlay.html. Re-injects after each program rewrite.
# Only one watcher per PC: every program restart used to add another one, and they rewrote
# the pages at the same time (flicker). The extra copies simply exit here.
$createdNew = $false
try { $single = New-Object System.Threading.Mutex($true, 'Local\ChestCounterUiInject', [ref]$createdNew) } catch { $createdNew = $true }
if (-not $createdNew) { exit }

$dir = "$env:APPDATA\ChestCounter"
$reportPath = Join-Path $dir 'report.html'
$overlayPath = Join-Path $dir 'overlay.html'
$dataFile = Join-Path $dir 'data.json'
$cfgFile = Join-Path $dir 'config.json'
$contentFile = Join-Path $dir 'content.json'
$manualFile = Join-Path $PSScriptRoot 'cc-prize-manual.json'
$countsFile = Join-Path $PSScriptRoot 'cc-counts.json'
$marker = 'data-cc-last'
$prizeMarker = 'data-cc-prizes'
$openedMarker = 'data-cc-opened'
$replayMarker = 'data-cc-replay'
$lastMatchMarker = 'data-cc-lastmatch'
$friendMarker = 'data-cc-friends'
$heroLastMarker = 'data-cc-hero-last'

$kindNames = @{
    'outfit' = 'Gold Outfit'
    'pirate-shop' = 'Pirate Shop Access'
    'car' = 'Vehicle &amp; Decal'
    'pickaxe' = 'Pickaxe / Back Bling'
    'jam' = 'Jam Track'
    'loading' = 'Loading Screen'
    'gizmo' = 'Gizmo'
}

# Windows PowerShell 5.1's Get-Content defaults to the ANSI code page. Reading UTF-8 HTML/JSON
# with it mangles every accented or non-Latin character (Coffre enterré -> Coffre enterrÃ©, etc.)
# and the mangled text is then written back permanently. Always read/write explicitly as UTF-8.
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
function Read-Text([string]$path) {
    $txt = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
    if ($txt.Length -gt 0 -and $txt[0] -eq [char]0xFEFF) { $txt = $txt.Substring(1) }
    return $txt
}

function Write-Atomic([string]$path, [string]$content) {
    $tmp = "$path.cc-tmp"
    [System.IO.File]::WriteAllText($tmp, $content, $Utf8NoBom)
    Move-Item $tmp $path -Force
}

function Html([string]$s) {
    if ($null -eq $s) { return '' }
    return ([string]$s).Replace('&','&amp;').Replace('<','&lt;').Replace('>','&gt;').Replace('"','&quot;')
}
function UtcTime([string]$s) { [datetimeoffset]::Parse($s).UtcDateTime }

# Simple checklist file the user can edit manually: set "got": true for owned items.
$myPrizesFile = Join-Path $PSScriptRoot 'cc-my-prizes.json'
function Load-Manual([string]$manualPath, [string]$minePath) {
    $m = @{}
    if (Test-Path $manualPath) {
        try {
            $parsed = Read-Text $manualPath | ConvertFrom-Json -ErrorAction Stop
            foreach ($e in @($parsed)) {
                if ($null -eq $e) { continue }
                if ($e -is [string]) {
                    $m[[string]$e] = @{ By = 'you'; Note = 'you confirmed' }
                } elseif ($e.id) {
                    $by = if ($e.by) { [string]$e.by } else { 'you' }
                    $note = if ($e.note) { [string]$e.note } else { if ($by -eq 'squad') { 'teammate got it' } else { 'you confirmed' } }
                    $m[[string]$e.id] = @{ By = $by; Note = $note }
                }
            }
        } catch { $m = @{} }
    }
    if (Test-Path $minePath) {
        try {
            $mine = Read-Text $minePath | ConvertFrom-Json -ErrorAction Stop
            foreach ($e in @($mine)) {
                if ($null -eq $e -or -not $e.id) { continue }
                $id = [string]$e.id
                if ($e.got -eq $true -and -not $m.ContainsKey($id)) {
                    $by = if ($e.by) { [string]$e.by } else { 'you' }
                    $note = if ($e.note) { [string]$e.note } else { 'you confirmed (my list)' }
                    $m[$id] = @{ By = $by; Note = $note }
                }
            }
        } catch { }
    }
    return $m
}
$manual = Load-Manual $manualFile $myPrizesFile

# Chest counts the player confirmed from Fortnite (treasure / rare / sprite).
$counts = @{ treasure = 0; rare = 0; sprite = 0 }
if (Test-Path $countsFile) {
    try {
        $parsedCounts = Read-Text $countsFile | ConvertFrom-Json -ErrorAction Stop
        foreach ($k in @('treasure', 'rare', 'sprite')) {
            if ($null -ne $parsedCounts.$k) { $counts[$k] = [int]$parsedCounts.$k }
        }
    } catch { }
}
$confirmedTotal = [int]$counts.treasure + [int]$counts.rare + [int]$counts.sprite
$confirmedText = [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0:N0}', $confirmedTotal)

# Stay idle while nothing on disk changes: parsing data.json every second
# is wasted CPU/RAM on a weak machine. Only wake on a real file change.
if (-not ('Native.Mem' -as [type])) {
    Add-Type -MemberDefinition '[System.Runtime.InteropServices.DllImport("psapi.dll")] public static extern bool EmptyWorkingSet(System.IntPtr hProcess);' -Name Mem -Namespace Native -ErrorAction SilentlyContinue
}
$passes = 0
$lastStamp = ''
$goneSince = 0
while ($true) {
    # The watcher belongs to the counter: when the counter is really closed, this process
    # leaves too (8 s of grace covers an update restart). ChestCounter starts a fresh watcher
    # the next time it opens, so nothing is left running in the background.
    if (@(Get-Process -Name ChestCounter -ErrorAction SilentlyContinue).Count -eq 0) {
        if ($goneSince -eq 0) { $goneSince = [Environment]::TickCount }
        elseif ([Environment]::TickCount - $goneSince -gt 8000) { exit }
    } else {
        $goneSince = 0
    }
    # Count *every* loop, including the idle ones that `continue` below. The old counter
    # lived at the bottom of the loop, so a watcher with nothing to do never trimmed itself
    # and stayed at ~150 MB in Task Manager.
    $passes++
    if ($passes % 20 -eq 0) {
        # PowerShell 5.1 has no 4-argument Collect and no Aggressive mode: both throw and
        # kill the loop before EmptyWorkingSet ever runs.
        try { [System.GC]::Collect([System.GC]::MaxGeneration, [System.GCCollectionMode]::Forced, $true) } catch { }
        try { [void][Native.Mem]::EmptyWorkingSet((Get-Process -Id $PID).Handle) } catch { }
    }
    try {
        $stamp = @($dataFile, $cfgFile, $contentFile, $reportPath, $overlayPath, $manualFile, $myPrizesFile) | ForEach-Object {
            $f = Get-Item $_ -ErrorAction SilentlyContinue
            if ($f) { "$($f.LastWriteTimeUtc.Ticks)-$($f.Length)" } else { 'none' }
        }
        $stamp = $stamp -join '|'
        if ($stamp -eq $lastStamp) {
            Start-Sleep -Milliseconds 1500
            continue
        }
        $lastStamp = $stamp

        $d = Read-Text $dataFile | ConvertFrom-Json -ErrorAction Stop
        $cfg = Read-Text $cfgFile | ConvertFrom-Json -ErrorAction Stop
        $content = Read-Text $contentFile | ConvertFrom-Json -ErrorAction Stop

        $profile = $cfg.Profile
        $mine = @($d.Matches | Where-Object { $_.EpicId -eq $profile })
        $last = $mine | Sort-Object MatchStartUtc | Select-Object -Last 1
        if (-not $last) { $last = $d.Matches | Sort-Object MatchStartUtc | Select-Object -Last 1 }

        # The program counts opened AND broken (shot/destroyed) chests together.
        # Show the exact opened count separately, without guessing.
        $openedCount = 0; $brokenCount = 0
        foreach ($mm in $mine) {
            foreach ($c in @($mm.Chests)) {
                if ($c.Destroyed) { $brokenCount++ } else { $openedCount++ }
            }
        }
        $openedText = [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0:N0}', $openedCount)
        $brokenText = [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0:N0}', $brokenCount)

        # The program rewrites overlay.html on every live update but only rewrites report.html
        # after a full replay pass. Keep both pages in sync with data.json so the total really
        # moves when a chest is counted. Changes only when data changes, never on a timer: no flicker.
        $countedLive = 0; $teamLive = 0
        foreach ($mm in $mine) {
            $countedLive += [int]$mm.ChestsOpened
            $teamLive += [int]$mm.TeamChestsOpened
        }
        $manualAdj = 0
        if ($d.ManualChests -and $d.ManualChests.PSObject.Properties.Name -contains $profile) {
            $manualAdj = [int]$d.ManualChests.$profile
        }
        # Confirmed starting point (ChestBaselines): replays already there when it was read are
        # not added twice; only chests counted afterwards grow the counter.
        $baseTotal = $countedLive
        if ($d.ChestBaselines -and $d.ChestBaselines.PSObject.Properties.Name -contains $profile) {
            $b = $d.ChestBaselines.$profile
            $baseTotal = [int]$b.Total + [math]::Max(0, $countedLive - [int]$b.Counted)
        }
        $liveTotal = [math]::Max(0, $baseTotal + $manualAdj)
        $fmtNum = { param($x) [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0:N0}', $x) }
        $liveTotalText = & $fmtNum $liveTotal
        $liveSquadText = & $fmtNum ($liveTotal + $teamLive)

        # Last match: opened / broken / total. The program counts opened and broken
        # (shot/destroyed) chests together, so both are shown separately here.
        $lastOpened = 0; $lastBroken = 0
        if ($last) {
            foreach ($c in @($last.Chests)) {
                if ($c.Destroyed) { $lastBroken++ } else { $lastOpened++ }
            }
        }
        $lastTotal = $lastOpened + $lastBroken
        $friendRows = New-Object System.Text.StringBuilder
        $friendBits = New-Object System.Collections.Generic.List[string]
        foreach ($tm in @($last.TeamChests)) {
            $tmName = Html ([string]$tm.Name)
            # A replay only records players near the recorder. No recorded action means "unknown", never zero.
            $tmSeen = [bool]$tm.Observed -or [int]$tm.Chests -gt 0
            if ($tmSeen) {
                [void]$friendRows.AppendLine("<tr><td>$tmName</td><td class=`"muted`">&mdash;</td><td class=`"muted`">&mdash;</td><td><b>$($tm.Chests)</b></td></tr>")
                [void]$friendBits.Add("$tmName $($tm.Chests)")
            } else {
                [void]$friendRows.AppendLine("<tr><td>$tmName</td><td colspan=`"3`" class=`"muted`" title=`"That teammate was too far away: the replay cannot see their chests.`">not in range</td></tr>")
                [void]$friendBits.Add("$tmName not in range")
            }
        }
        if ($friendRows.Length -eq 0) {
            [void]$friendRows.AppendLine('<tr><td colspan="4" class="muted">No teammates in this replay</td></tr>')
            $friendText = 'no teammates'
        } else {
            $friendText = $friendBits -join ' &middot; '
        }

        # ---- Treasure Hour: live / next window and the boosted odds ----
        $nowUtc = [datetime]::UtcNow
        $oddsByKind = @{}
        foreach ($o in @($content.odds)) { $oddsByKind[[string]$o.kind] = [double]$o.oneIn }
        $hoursSorted = @($content.treasureHours | Sort-Object { UtcTime ([string]$_.start) })
        $liveHour = $hoursSorted | Where-Object { $nowUtc -ge (UtcTime ([string]$_.start)) -and $nowUtc -lt (UtcTime ([string]$_.end)) } | Select-Object -First 1
        $nextHour = $hoursSorted | Where-Object { $nowUtc -lt (UtcTime ([string]$_.start)) } | Select-Object -First 1
        $showHour = if ($liveHour) { $liveHour } else { $nextHour }
        $boostByKind = @{}
        $boostBits = New-Object System.Collections.Generic.List[string]
        # Golden Week is a whole week of boosts for the gold outfit only; the token and a specific
        # vehicle only move during a Treasure Hour (x1.5 token; x10 in the final hours of Dec 5).
        $goldenStart = [datetimeoffset]::Parse('2026-11-28T14:00:00Z').UtcDateTime
        $goldenEnd = [datetimeoffset]::Parse('2026-12-05T19:00:00Z').UtcDateTime
        $goldenLive = $nowUtc -ge $goldenStart -and $nowUtc -lt $goldenEnd
        $goldenBoosts = @{ outfit = 2 }
        foreach ($k in @('car', 'outfit', 'pirate-shop')) {
            $b = 1.0
            if ($showHour -and $showHour.boosts.PSObject.Properties.Name -contains $k) {
                $b = [double]$showHour.boosts.PSObject.Properties[$k].Value
            }
            if ($goldenLive -and $goldenBoosts.ContainsKey($k)) {
                # Epic counts them together: the final x10 Treasure Hour with the x2 Golden Week = x20.
                $b = $b * [double]$goldenBoosts[$k]
            }
            if ($b -gt 1 -and $oddsByKind.ContainsKey($k)) {
                $boostByKind[$k] = $b
                $newOdds = [math]::Round($oddsByKind[$k] / $b)
                $label = if ($k -eq 'car') { 'Vehicle' } elseif ($k -eq 'outfit') { 'Gold outfit' } else { 'Pirate token' }
                [void]$boostBits.Add("$label &times;$([string]::Format([Globalization.CultureInfo]::InvariantCulture,'{0:0.#}',$b)) &rarr; 1 in $([string]::Format([Globalization.CultureInfo]::InvariantCulture,'{0:N0}',$newOdds))")
            }
        }
        # The report's own "Your chances" banner draws the live time/countdown itself.
        # Never write a ticking value into the HTML: it changes every second and makes the
        # watcher rewrite the file (and the browser reload it) over and over -> flicker.

        # prizeId -> own/team counts + last date (own finds first, then team finds)
        $got = @{}
        function Add-Find([string]$id, [bool]$team, $match) {
            if (-not $id) { return }
            if (-not $got.ContainsKey($id)) { $got[$id] = @{ Own = 0; Team = 0; Last = $null } }
            if ($team) { $got[$id].Team++ } else { $got[$id].Own++ }
            $ts = [datetime]::Parse($match.MatchStartUtc)
            if (-not $got[$id].Last -or $ts -gt $got[$id].Last) { $got[$id].Last = $ts }
        }
        foreach ($m in $d.Matches) {
            foreach ($f in @($m.TreasureFinds)) {
                if ($f.PrizeId -like 'DelilahPrize:*') { Add-Find $f.PrizeId $false $m }
            }
            foreach ($f in @($m.TeamTreasureFinds)) {
                if ($f.PrizeId -like 'DelilahPrize:*') { Add-Find $f.PrizeId $true $m }
            }
        }

        # Prizes ticked as obtained in the report ("Got it" checkbox). The program saves them in
        # data.json -> Obtained, for this profile (and "" for ticks made before a profile existed).
        # Without this the all-prizes table showed "—" for prizes the report itself already marks.
        $ticked = @{}
        if ($d.Obtained) {
            foreach ($op in $d.Obtained.PSObject.Properties) {
                if ($op.Name -ne '' -and $op.Name -ne [string]$profile) { continue }
                foreach ($id in @($op.Value)) { if ($id) { $ticked[[string]$id] = $true } }
            }
        }

        # ---- report.html: last line + all-prizes table ----
        if (Test-Path $reportPath) {
            $h = Read-Text $reportPath
            $originalReport = $h
            $changed = $false

            # Self-heal an older broken pass: prize rows and a run of <br> tags
            # could end up inside the hero tile and make the page grow forever.
            $tilesMatch = [regex]::Match($h, '<section class="tiles[\s\S]*?</section>')
            if ($tilesMatch.Success) {
                $brCount = [regex]::Matches($tilesMatch.Value, '<br>').Count
                if ($brCount -gt 8 -or $tilesMatch.Value -match '<tr>|<table') {
                    $pencil = [regex]::Match($tilesMatch.Value, '<button[^>]*class="editbtn"[\s\S]*?</button>').Value
                    $sessionTxt = [regex]::Match($tilesMatch.Value, '([\d,]+)\s+since the tool started').Groups[1].Value
                    if (-not $sessionTxt) { $sessionTxt = '0' }
                    $teamChests = 0; $ownFinds = 0; $teamFinds = 0; $bestMatch = 0
                    foreach ($mm in $mine) {
                        $teamChests += [int]$mm.TeamChestsOpened
                        $ownFinds += @($mm.TreasureFinds).Count
                        $teamFinds += @($mm.TeamTreasureFinds).Count
                        $n = @($mm.Chests | Where-Object { -not $_.Destroyed }).Count
                        if ($n -gt $bestMatch) { $bestMatch = $n }
                    }
                    $matchCount = @($mine).Count
                    $heroNum = $liveTotalText
                    $squadText = $liveSquadText
                    $teamText = & $fmtNum $teamChests
                    $bestText = & $fmtNum $bestMatch
                    $findText = & $fmtNum $ownFinds
                    $teamFindText = & $fmtNum $teamFinds
                    $avgText = if ($matchCount -gt 0) { [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0:0.0}', ($liveTotal / $matchCount)) } else { '0.0' }
                    $teamFindLine = if ($teamFinds -gt 0) { "<br>+$teamFindText by the team (estimate)" } else { '' }
                    $cleanTiles = @"
<section class="tiles hassquad">
  <div class="tile hero">$pencil<div class="k">Chests in total</div><div class="v num">$heroNum</div><div class="l">opened or destroyed by you &middot; $sessionTxt since the tool started<span style="display:block" $heroLastMarker>Last: Opened <b>$lastOpened</b> &middot; Broken <b>$lastBroken</b> &middot; Total <b>$lastTotal</b> &middot; Team <b>$($last.TeamChestsOpened)</b> &mdash; $friendText</span><span style="display:block" $openedMarker>Confirmed base: Treasure $($counts.treasure) &middot; Rare $($counts.rare) &middot; Sprite $($counts.sprite) = <b>$confirmedText</b></span><span style="display:block" $replayMarker>Replays: $openedText opened &middot; $brokenText broken/destroyed</span></div></div>
  <div class="tile squadtile"><div class="v num">$squadText</div><div class="l">squad total<br>you + $teamText by your teammates</div></div>
  <div class="tile"><div class="v num">$(& $fmtNum $matchCount)</div><div class="l">matches analyzed</div></div>
  <div class="tile"><div class="v num">$avgText</div><div class="l">chests per match</div></div>
  <div class="tile"><div class="v num">$bestText</div><div class="l">best match</div></div>
  <div class="tile"><div class="v num">$findText</div><div class="l">treasures found$teamFindLine</div></div>
</section>
"@
                    $h = $h.Remove($tilesMatch.Index, $tilesMatch.Length).Insert($tilesMatch.Index, $cleanTiles)
                    $changed = $true
                }
            }

            # Only one "Last" line: the detailed hero span below (data-cc-hero-last).
            # An earlier build also added a short data-cc-last line here, so the report
            # showed the same information twice. Remove any leftover from that build.
            $h = $h -replace '(?:(?:<br>|\s)*)<span[^>]*data-cc-last[^>]*>Last:[\s\S]*?</span>', ''

            # Confirmed total from Fortnite (cc-counts.json) + replay breakdown.
            if ($mine) {
                $stripOpenedSpan = '(?:(?:<br>|\s)*)<span[^>]*' + $openedMarker + '[^>]*>[\s\S]*?</span>'
                $stripReplaySpan = '(?:(?:<br>|\s)*)<span[^>]*' + $replayMarker + '[^>]*>[\s\S]*?</span>'
                $stripHeroLast = '(?:(?:<br>|\s)*)<span[^>]*' + $heroLastMarker + '[^>]*>[\s\S]*?</span>'
                $stripThour = '(?:(?:<br>|\s)*)<span[^>]*data-cc-thour[^>]*>[\s\S]*?</span>'
                $h = $h -replace $stripHeroLast, ''
                $h = $h -replace $stripThour, ''
                $h = $h -replace $stripOpenedSpan, ''
                $h = $h -replace $stripReplaySpan, ''

# Prizes you confirmed by hand must leave "Your chances" too, exactly like the ones the replays recognize.
if (-not $h.Contains('id="cc-manualhide"')) {
    $hideRules = ''
    foreach ($mid in $manual.Keys) { if ($mid) { $hideRules += "[data-items=`"$mid`"]{display:none!important}" } }
    if ($hideRules) { $h = $h.Replace('</head>', "<style id=`"cc-manualhide`">$hideRules</style></head>") }
}
                $numPattern = '(<div class="k">Chests in total</div><div class="v num">)[\d,]+(</div>)'
                if ($h -match $numPattern) {
                    # report.html can lag behind a live update. Refresh it from data.json only
                    # when the number differs, so the page is written once per real change.
                    if ($Matches[1] + $liveTotalText + $Matches[2] -ne [regex]::Match($h, $numPattern).Value) {
                        $h = $h -replace $numPattern, ('${1}' + $liveTotalText + '${2}')
                        $changed = $true
                    }
                    $squadPattern = '(<div class="v num">)[\d,]+(</div><div class="l">squad total)'
                    if ($h -match $squadPattern) {
                        if ($Matches[1] + $liveSquadText + $Matches[2] -ne [regex]::Match($h, $squadPattern).Value) {
                            $h = $h -replace $squadPattern, ('${1}' + $liveSquadText + '${2}')
                            $changed = $true
                        }
                    }
                    $lblPattern = '(<div class="k">Chests in total</div><div class="v num">[\d,]+</div><div class="l">)([^<]*)'
                    if ($h -match $lblPattern) {
                        $heroLastLine = "<span style=`"display:block`" $heroLastMarker>Last: Opened <b>$lastOpened</b> &middot; Broken <b>$lastBroken</b> &middot; Total <b>$lastTotal</b> &middot; Team <b>$($last.TeamChestsOpened)</b> &mdash; $friendText</span>"
                        $confirmedLine = "<span style=`"display:block`" $openedMarker>Confirmed base: Treasure $($counts.treasure) &middot; Rare $($counts.rare) &middot; Sprite $($counts.sprite) = <b>$confirmedText</b> (grows with new chests)</span>"
                        $replayLine = "<span style=`"display:block`" $replayMarker>Replays: $openedText opened &middot; $brokenText broken/destroyed</span>"
                        $h = $h -replace $lblPattern, ('${1}${2}' + $heroLastLine + $confirmedLine + $replayLine)
                    }
                    $changed = $true
                }
            }

            # Self-heal pages written by earlier builds: drop the injected ticker script.
            $oldThourScript = '<script[^>]*data-cc-thour-script[^>]*>[\s\S]*?</script>'
            $h = $h -replace $oldThourScript, ''

            # Last match: you vs squad, with every teammate's username and count.
            if ($last) {
                $lastSection = @"
<section class="card" $lastMatchMarker style="padding:16px 18px;margin-top:18px">
<h2>Last match &mdash; you &amp; squad</h2>
<p class="muted">Opened <b>$lastOpened</b> &middot; Broken <b>$lastBroken</b> &middot; Total <b>$lastTotal</b> &middot; Team <b>$($last.TeamChestsOpened)</b></p>
<table class="ctable" style="width:100%;table-layout:auto">
<thead><tr><th>Player</th><th>Opened</th><th>Broken</th><th>Total</th></tr></thead>
<tbody>
<tr><td><b>$(Html $last.PlayerName) (you)</b></td><td><b>$lastOpened</b></td><td><b>$lastBroken</b></td><td><b>$lastTotal</b></td></tr>
$($friendRows.ToString())
</tbody></table>
</section>
"@
                $oldLast = [regex]::Match($h, '<section class="card" ' + $lastMatchMarker + '[\s\S]*?</section>')
                if ($oldLast.Success) { $h = $h.Remove($oldLast.Index, $oldLast.Length) }
                $tilesClose = $h.IndexOf('</section>')
                if ($tilesClose -ge 0) {
                    $h = $h.Insert($tilesClose + '</section>'.Length, $lastSection)
                } elseif ($h -match '</main>') {
                    $h = $h -replace '</main>', "$lastSection</main>"
                }
            }

            # build the section fresh (status changes as new finds arrive)
            $oddsMap = @{}
            foreach ($o in $content.odds) { $oddsMap[$o.kind] = $o.oneIn }
            $rows = New-Object System.Text.StringBuilder
            $total = 0; $owned = 0
            $weekList = @($content.weeks | Sort-Object number)
            $weekList += [pscustomobject]@{ number = 0; title = 'Season'; prizes = @($content.pirateShop) }
            foreach ($w in $weekList) {
                $label = if ($w.number -gt 0) { "Week $($w.number)" } else { 'All season' }
                $labelTitle = if ($w.number -gt 0) { " title=`"$(Html $w.title)`"" } else { " title=`"All season`"" }
                foreach ($p in $w.prizes) {
                    $total++
                    $oneIn = if ($oddsMap.ContainsKey($p.kind)) { $oddsMap[$p.kind] } else { $null }
                    $oddsTxt = if ($oneIn) { "1 in {0:N0}" -f $oneIn } else { '&mdash;' }
                    $ownCnt = 0; $teamCnt = 0; $when = $null
                    foreach ($prizeId in @($p.prizeIds)) {
                        if ($prizeId -and $got.ContainsKey($prizeId)) {
                            $ownCnt += $got[$prizeId].Own
                            $teamCnt += $got[$prizeId].Team
                            if ($got[$prizeId].Last) { $when = $got[$prizeId].Last }
                        }
                    }
                    $isManual = $manual.ContainsKey([string]$p.id)
                    $kindName = if ($kindNames.ContainsKey($p.kind)) { $kindNames[$p.kind] } else { Html $p.kind }
                    $thumb = ''
                    if ($p.image) {
                        try {
                            $uri = [uri]$p.image
                            $base = [System.IO.Path]::GetFileNameWithoutExtension($uri.AbsolutePath)
                            $suffix = ''
                            if ($uri.Query) { $suffix = '-' + ($uri.Query.TrimStart('?') -replace '[^A-Za-z0-9]', '') }
                            $rel = "images/$base$suffix.webp"
                            if (Test-Path (Join-Path $dir $rel)) { $thumb = "<img class=`"thumb`" src=`"$rel`" alt=`"`" loading=`"lazy`" decoding=`"async`" onerror=`"this.remove()`">" }
                        } catch { }
                    }
                    if ($ownCnt -gt 0) {
                        $owned++
                        $src = "&times;$ownCnt"
                        if ($teamCnt -gt 0) { $src += " +team" }
                        if ($when) { $src += " &middot; " + $when.ToLocalTime().ToString('d MMM HH:mm') }
                        $status = "<span style=`"color:#1f8a4c;font-weight:700`">&#10003; Got it</span> <span class=`"muted`">$src</span>"
                    } elseif ($teamCnt -gt 0) {
                        $owned++
                        $src = "&times;$teamCnt"
                        if ($when) { $src += " &middot; " + $when.ToLocalTime().ToString('d MMM HH:mm') }
                        $status = "<span style=`"color:#2c5d8a;font-weight:700`">&#10003; Squad got it</span> <span class=`"muted`">$src</span>"
                    } elseif ($isManual) {
                        $owned++
                        $m = $manual[[string]$p.id]
                        $note = Html $m.Note
                        if ($m.By -eq 'squad') {
                            $status = "<span style=`"color:#2c5d8a;font-weight:700`">&#10003; Squad got it</span> <span class=`"muted`">$note</span>"
                        } else {
                            $status = "<span style=`"color:#b9821c;font-weight:700`">&#10003; Got it</span> <span class=`"muted`">$note</span>"
                        }
                    } elseif ($ticked.ContainsKey([string]$p.id)) {
                        $owned++
                        $status = "<span style=`"color:#b9821c;font-weight:700`">&#10003; Got it</span> <span class=`"muted`">you ticked it</span>"
                    } else {
                        $status = '<span class="muted">&mdash;</span>'
                    }
                    $boostCell = '<span class="muted">&mdash;</span>'
                    if ($boostByKind.ContainsKey([string]$p.kind) -and $oddsMap.ContainsKey([string]$p.kind)) {
                        $b = [double]$boostByKind[[string]$p.kind]
                        $boostOdds = [math]::Round([double]$oddsMap[[string]$p.kind] / $b)
                        $boostCell = "<span class=`"boostv`">1 in $([string]::Format([Globalization.CultureInfo]::InvariantCulture,'{0:N0}',$boostOdds))</span>"
                    }
                    $nameCell = if ($thumb) { "<div class=`"tflex`">$thumb<div><b>$(Html $p.name)</b></div></div>" } else { "<b>$(Html $p.name)</b>" }
                    [void]$rows.AppendLine("<tr><td$labelTitle>$label</td><td>$nameCell</td><td>$kindName</td><td>$oddsTxt</td><td>$boostCell</td><td>$status</td></tr>")
                }
            }

            $newSection = @"
<section class="card" $prizeMarker style="padding:16px 18px;margin-top:18px">
<h2>All treasure prizes &mdash; every week</h2>
<p class="muted">The whole season, not just this week. Got <b>$owned</b> of <b>$total</b>. Event odds = Golden Week boosts (or the live / next Treasure Hour).</p>
<p class="muted">Your own prize list: <b>$(Html $myPrizesFile)</b> &mdash; open it in Notepad, change <code>"got": false</code> to <code>true</code> for each prize you have, save, and this page updates on its own.</p>
<table class="ctable" style="width:100%;table-layout:auto">
<thead><tr><th style="width:72px">Week</th><th>Prize</th><th style="width:126px">Type</th><th style="width:92px">Each chest</th><th style="width:160px">Event odds</th><th style="width:176px">Status</th></tr></thead>
<tbody>
$($rows.ToString())
</tbody></table>
</section>
"@

            # Put the standalone prize list back at the bottom of the report,
            # with the prizes the player actually got marked. Rebuild it each pass
            # so new finds show up, but never stack duplicates.
            $existing = [regex]::Match($h, '<section class="card" ' + $prizeMarker + '[\s\S]*?</section>')
            if ($existing.Success) { $h = $h.Remove($existing.Index, $existing.Length) }
            # Right under the "Your chances" card (not at the very bottom of the page).
            $chances = [regex]::Match($h, '<section class="fold[^>]*data-fold="chances"[\s\S]*?</section>')
            if ($chances.Success) {
                $h = $h.Insert($chances.Index + $chances.Length, $newSection)
                $changed = $true
            } else {
                $mainClose = $h.LastIndexOf('</main>')
                if ($mainClose -ge 0) {
                    $h = $h.Insert($mainClose, $newSection)
                    $changed = $true
                }
            }
            # Write only when the bytes really changed. Rewriting an identical
            # page every pass makes ChestCounter's WebView reload and flicker.
            if ($h -cne $originalReport) { $changed = $true } else { $changed = $false }

            if ($changed) { Write-Atomic $reportPath $h }
        }

        # ---- overlay.html: last match line + exact opened count ----
        if ((Test-Path $overlayPath) -and ($last -or $mine)) {
            $o = Read-Text $overlayPath
            $originalOverlay = $o
            $oChanged = $false
            # Strip the previous tag first: it changes when another chest is opened/broken.
            $stripLastTag = '(?:(?:<br>|\s)*)<span[^>]*' + $marker + '[^>]*>[\s\S]*?</span>'
            $o = $o -replace $stripLastTag, ''
            if ($last -and $o -match '(<div class="r "><span>Last</span>.*?<b>[\d,]+</b>)(</div>)') {
                $overlayTag = "O $lastOpened | B $lastBroken | T $lastTotal | Team $($last.TeamChestsOpened)"
                $o = $o -replace '(<div class="r "><span>Last</span>.*?<b>[\d,]+</b>)(</div>)', "`${1}<span class=`"sep`" $marker>$overlayTag</span>`${2}"
                $oChanged = $true
            }
            if ($mine) {
                # Strip every old injected row first. The pattern must be built in a
                # variable: inline `+` concatenation makes -replace miss the match,
                # which stacks duplicate rows on every watcher pass.
                $stripOpened = '<div class="r" ' + $openedMarker + '[^>]*>[\s\S]*?</div>'
                $stripReplay = '<div class="r" ' + $replayMarker + '[^>]*>[\s\S]*?</div>'
                $stripFriends = '<div class="r" ' + $friendMarker + '[^>]*>[\s\S]*?</div>'
                $stripLast = '<div class="r" ' + $lastMatchMarker + '[^>]*>[\s\S]*?</div>'
                $stripThourOverlay = '(?:(?:<br>|\s)*)<span[^>]*data-cc-thour[^>]*>[\s\S]*?</span>'
                $o = $o -replace $stripOpened, ''
                $o = $o -replace $stripReplay, ''
                $o = $o -replace $stripFriends, ''
                $o = $o -replace $stripLast, ''
                $o = $o -replace $stripThourOverlay, ''
                $numPattern = '(<div class="total"[^>]*>.*?</svg>)[\d,]+(</div>)'
                if ($o -match $numPattern) {
                    # Leave the number alone: the program refreshes overlay.html with the live
                    # match included. Only the report (rewritten less often) is synced above.
                    $divPattern = '(<div class="total"[^>]*>.*?</div>)'
                    if ($o -match $divPattern) {
                        # Only the compact "Last: ... @ time | Team: ..." line from above.
                        # Older builds also appended a verbose row here; strip it so the
                        # overlay does not repeat the same numbers twice.
                        $o = $o -replace $divPattern, '${1}'
                    }
                    # Self-heal: drop the injected ticker script from earlier builds.
                    $o = $o -replace '<script[^>]*data-cc-thour-script[^>]*>[\s\S]*?</script>', ''
                    $oChanged = $true
                }
            }
            if ($o -cne $originalOverlay) { $oChanged = $true } else { $oChanged = $false }
            if ($oChanged) { Write-Atomic $overlayPath $o }
        }
    } catch {
        # ignore transient read/write races with ChestCounter
    }
    # Top-level loop variables keep the last parsed report and JSON alive until the next
    # pass, which is why the watcher's private bytes kept climbing. Drop them so the
    # collection every 20 passes can actually reclaim them.
    $h = $null; $originalReport = $null; $o = $null; $originalOverlay = $null
    $d = $null; $cfg = $null; $content = $null; $mine = $null; $last = $null
    $rows = $null; $newSection = $null; $friendRows = $null; $friendBits = $null
    $boostBits = $null; $boostByKind = $null; $oddsByKind = $null; $hoursSorted = $null
    $got = $null; $ticked = $null; $stamp = $null
    Start-Sleep -Milliseconds 900
}
