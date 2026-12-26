param(
    [string]$PlanPath,
    [string]$DestinationRoot = 'D:\C-Drive-Offload',
    [switch]$Execute,
    [string]$ResultPath = (Join-Path (Get-Location).Path 'relocation-result.json')
)

# Relocate explicitly listed, INACTIVE directories to another local NTFS drive.
# v1.2.0: walk-error collection, timestamp tolerance, backup verification before
# deletion, cmd shell metacharacter guard, and current-working-directory redline.
#
# Safety model:
#   preview by default; -Execute performs the move;
#   copy -> verify every relative path, size and mtime -> optional full SHA-256
#   -> rename original -> create NTFS directory junction -> delete original.
# If any check fails, the original path is not left missing. Destination copies
# made before a failure are left for inspection and are never silently deleted.
#
# The plan is a UTF-8 JSON array of { "name": "...", "path": "C:\\...", "fullHash": false }.
# Only directory contents the caller has explicitly listed are handled.

$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($PlanPath)) { throw '-PlanPath is required (UTF-8 JSON array).' }
if (-not [System.IO.Path]::IsPathRooted($PlanPath)) { $PlanPath = Join-Path (Get-Location).Path $PlanPath }
if (-not (Test-Path -LiteralPath $PlanPath -PathType Leaf)) { throw "Plan file not found: $PlanPath" }
if ([string]::IsNullOrWhiteSpace($ResultPath)) { $ResultPath = Join-Path (Get-Location).Path 'relocation-result.json' }
if (-not [System.IO.Path]::IsPathRooted($ResultPath)) { $ResultPath = Join-Path (Get-Location).Path $ResultPath }

$started = Get-Date
$sysDrive = $env:SystemDrive.TrimEnd(':')
$DestinationRoot = [System.IO.Path]::GetFullPath($DestinationRoot).TrimEnd('\')
$destVolume = [System.IO.DriveInfo]::new([System.IO.Path]::GetPathRoot($DestinationRoot))
if ($destVolume.DriveType -ne [System.IO.DriveType]::Fixed) { throw 'DestinationRoot must be on a local fixed drive.' }
if ($destVolume.DriveFormat -ne 'NTFS') { throw 'DestinationRoot must be on an NTFS volume (required for junctions).' }
if ($DestinationRoot.Length -le [System.IO.Path]::GetPathRoot($DestinationRoot).Length) { throw 'DestinationRoot must be a dedicated subdirectory, not a drive root.' }

$rawPlan = Get-Content -LiteralPath $PlanPath -Raw -Encoding UTF8 | ConvertFrom-Json
if ($rawPlan -and $rawPlan.PSObject.Properties.Name -contains 'targets') { $targets = @($rawPlan.targets) } else { $targets = @($rawPlan) }
if ($targets.Count -eq 0) { throw 'Plan contains no targets.' }
$seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
foreach ($t in $targets) {
    if ([string]::IsNullOrWhiteSpace($t.path) -or -not [System.IO.Path]::IsPathRooted([string]$t.path)) { throw 'Every plan target needs an absolute path.' }
    $norm = [System.IO.Path]::GetFullPath([string]$t.path).TrimEnd('\')
    if (-not $seen.Add($norm)) { throw "Duplicate target path in plan: $norm" }
}

$script:logDir = Join-Path (Split-Path -Path $ResultPath -Parent) 'relocation-logs'
$script:results = [System.Collections.Generic.List[object]]::new()

# Robocopy / NTFS timestamp precision can differ by up to ~2 seconds across
# volumes; size and relative path are still compared exactly, and fullHash
# still verifies SHA-256 for every file.
$MtimeToleranceTicks = 20000000L

function Get-Manifest {
    param([string]$Root)
    $files = [System.Collections.Generic.Dictionary[string,string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $reparse = 0
    $bytes = 0L
    $walkErrors = [System.Collections.Generic.List[string]]::new()
    $stack = [System.Collections.Generic.Stack[string]]::new()
    $stack.Push($Root)
    $prefixLen = $Root.TrimEnd('\').Length + 1
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        try { $entries = [System.IO.Directory]::GetFileSystemEntries($dir) }
        catch { $walkErrors.Add("$dir :: $($_.Exception.GetType().Name)"); continue }
        foreach ($entry in $entries) {
            try {
                $attr = [System.IO.File]::GetAttributes($entry)
                if ($attr -band [System.IO.FileAttributes]::ReparsePoint) { $reparse++; continue }
                if ($attr -band [System.IO.FileAttributes]::Directory) { $stack.Push($entry); continue }
                $fi = [System.IO.FileInfo]::new($entry)
                $rel = $entry.Substring($prefixLen)
                $files[$rel] = ('{0}|{1}' -f $fi.Length, $fi.LastWriteTimeUtc.Ticks)
                $bytes += $fi.Length
            } catch { $walkErrors.Add("$entry :: $($_.Exception.GetType().Name)") }
        }
    }
    [pscustomobject]@{ Files = $files; Count = $files.Count; Bytes = $bytes; Reparse = $reparse; WalkErrors = @($walkErrors) }
}

function Compare-Manifests {
    param($Source, $Destination)
    $result = [ordered]@{ Ok = $false; Missing = 0; Extra = 0; Different = 0; Samples = @() }
    if ($Source.Count -ne $Destination.Count) { $result.Different++ }
    foreach ($kv in $Source.Files.GetEnumerator()) {
        if (-not $Destination.Files.ContainsKey($kv.Key)) {
            $result.Missing++
            if ($result.Samples.Count -lt 5) { $result.Samples += ('missing: ' + $kv.Key) }
        } else {
            $s = [string]$kv.Value -split '\|'
            $d = [string]$Destination.Files[$kv.Key] -split '\|'
            $sizeDiff = ([long]$s[0] -ne [long]$d[0])
            $tickDiff = [Math]::Abs(([long]$s[1]) - ([long]$d[1]))
            if ($sizeDiff -or $tickDiff -gt $MtimeToleranceTicks) {
                $result.Different++
                if ($result.Samples.Count -lt 5) { $result.Samples += ('different: ' + $kv.Key) }
            }
        }
    }
    foreach ($kv in $Destination.Files.GetEnumerator()) {
        if (-not $Source.Files.ContainsKey($kv.Key)) {
            $result.Extra++
            if ($result.Samples.Count -lt 5) { $result.Samples += ('extra: ' + $kv.Key) }
        }
    }
    $result.Ok = ($result.Missing -eq 0 -and $result.Extra -eq 0 -and $result.Different -eq 0 -and $Source.Count -eq $Destination.Count)
    [pscustomobject]$result
}

function Test-CmdSafePath {
    param([string]$Path)
    return ($Path -notmatch '["%&^|<>\r\n]')
}

function Get-Sha256 {
    param([string]$Path)
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Save-Results {
    $summary = [ordered]@{
        StartedAt = $started.ToString('yyyy-MM-dd HH:mm:ss')
        UpdatedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        Mode = $(if ($Execute) { 'execute' } else { 'preview' })
        DestinationRoot = $DestinationRoot
        Targets = $script:results
    }
    $dir = Split-Path -Path $ResultPath -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $summary | ConvertTo-Json -Depth 7 | Set-Content -LiteralPath $ResultPath -Encoding UTF8
}

# ---------------------------------------------------------------------------
# Permission redlines (v1.1.0). These checks are intentionally hard-coded:
# a plan cannot opt out, and a model cannot widen them through plan metadata.
# ---------------------------------------------------------------------------
$userHome = [System.IO.Path]::GetFullPath($env:USERPROFILE).TrimEnd('\')
$usersRoot = [System.IO.Path]::GetDirectoryName($userHome)
$publicRoot = [System.IO.Path]::GetFullPath((Join-Path $usersRoot 'Public')).TrimEnd('\')

function Test-WithinRoot {
    param([string]$Candidate, [string]$Root)
    if ($Candidate.Equals($Root, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    return $Candidate.StartsWith($Root + '\', [System.StringComparison]::OrdinalIgnoreCase)
}

function Assert-RelocationRedlines {
    param([string]$Source, [bool]$FullHash)

    $srcRoot = [System.IO.Path]::GetPathRoot($Source)
    if (-not $srcRoot.Equals($sysDrive + ':\', [System.StringComparison]::OrdinalIgnoreCase)) { throw 'REDLINE: source must be on the Windows system drive (C:).' }
    $srcVolume = [System.IO.DriveInfo]::new($srcRoot)
    if ($srcVolume.DriveType -ne [System.IO.DriveType]::Fixed) { throw 'REDLINE: source must be on a local fixed drive.' }
    if ($srcVolume.Name.Equals($destVolume.Name, [System.StringComparison]::OrdinalIgnoreCase)) { throw 'REDLINE: destination must be on a different drive from the source.' }

    $inHome = Test-WithinRoot -Candidate $Source -Root $userHome
    $inPublic = Test-WithinRoot -Candidate $Source -Root $publicRoot
    if (-not $inHome -and -not $inPublic) { throw 'REDLINE: source must be under the current user profile or the Public app-data root.' }
    if ($Source.Equals($userHome, [System.StringComparison]::OrdinalIgnoreCase) -or $Source.Equals($publicRoot, [System.StringComparison]::OrdinalIgnoreCase)) { throw 'REDLINE: refusing to relocate an entire root directory.' }

    if ($inPublic) {
        $relPublic = $Source.Substring($publicRoot.Length + 1)
        $firstPublic = @($relPublic -split '\\')[0]
        $deniedPublic = @('Documents', 'Desktop', 'Downloads', 'Pictures', 'Music', 'Videos')
        if ($deniedPublic -contains $firstPublic) { throw "REDLINE: personal Public directory is protected: $Source" }
    } else {
        $relHome = $Source.Substring($userHome.Length + 1)
        $segments = @($relHome -split '\\')
        $top = $segments[0]
        $allowedTop = @('Videos', 'Pictures', '.gradle', '.vscode', '.lingma', '.qoder-cn', '.p2', 'AppData')
        if ($allowedTop -notcontains $top) { throw "REDLINE: top-level user folder is not on the relocation allowlist: $top" }
        if (($top -ieq 'Videos' -or $top -ieq 'Pictures') -and -not $FullHash) { throw "REDLINE: $top requires fullHash=true (SHA-256) before relocation." }
        if ($top -ieq 'AppData') {
            if ($segments.Count -lt 3) { throw 'REDLINE: refusing to relocate a broad AppData directory; name a specific app subfolder.' }
            $area = $segments[1]
            $app = $segments[2]
            if ($area -notin @('Local', 'Roaming')) { throw "REDLINE: only AppData\Local and AppData\Roaming app caches may be relocated." }
            if ($area -eq 'Local') {
                $deniedLocal = @('Temp', 'Microsoft', 'Packages', 'Tencent', 'NVIDIA', 'OpenAI', 'Doubao', 'Feishu', 'DingTalk_91', 'Lenovo', 'CrashDumps', 'ConnectedDevicesPlatform', 'Comms', 'Publishers', 'VirtualStore')
                if ($deniedLocal -contains $app) { throw "REDLINE: protected Local app-data directory: $app" }
                if ($app -ieq 'Google') {
                    if ($segments.Count -lt 4 -or $segments[3] -notmatch '^AndroidStudio') { throw 'REDLINE: under Local\Google only AndroidStudio* cache directories are allowed.' }
                }
                if ($app -ieq 'Programs') {
                    if ($segments.Count -lt 4 -or @('Python', 'qq-play') -notcontains $segments[3]) { throw 'REDLINE: under Local\Programs only Python and qq-play may be relocated.' }
                }
            }
            if ($area -eq 'Roaming') {
                $deniedRoaming = @('Microsoft', 'Tencent', 'DingTalk', 'LarkShell', 'Feishu', 'QQEX', 'baidu', 'wps', 'kingsoft', 'Google', 'Mozilla', 'Code', 'Cursor', 'OpenAI', 'WorkBuddy', 'Seewo')
                if ($deniedRoaming -contains $app) { throw "REDLINE: protected Roaming app-data directory or communication data: $app" }
            }
        }
    }

    # Never operate beneath an existing junction/symlink ancestor.
    $parent = [System.IO.Path]::GetDirectoryName($Source)
    while (-not [string]::IsNullOrEmpty($parent)) {
        $attr = [System.IO.File]::GetAttributes($parent)
        if ($attr -band [System.IO.FileAttributes]::ReparsePoint) { throw "REDLINE: a source ancestor is a reparse point: $parent" }
        $up = [System.IO.Path]::GetDirectoryName($parent)
        if ([string]::IsNullOrEmpty($up) -or $up -eq $parent) { break }
        $parent = $up
    }

    # A directory containing the image of a currently running process is active; refuse it.
    $needle = $Source.TrimEnd('\') + '\'
    $processes = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue
    foreach ($process in $processes) {
        if ($process.ExecutablePath) {
            $exe = [string]$process.ExecutablePath
            if ($exe.StartsWith($needle, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "REDLINE: source contains a running process executable ($($process.Name), PID $($process.ProcessId)): $exe"
            }
        }
    }

    # Never relocate the directory the caller is currently working in.
    $cwd = [System.IO.Path]::GetFullPath((Get-Location).Path).TrimEnd('\')
    if (Test-WithinRoot -Candidate $cwd -Root $Source) {
        throw "REDLINE: source contains the current working directory: $cwd"
    }
}

$freeBeforeAll = [System.IO.DriveInfo]::new($sysDrive).AvailableFreeSpace
$dFreeBeforeAll = $destVolume.AvailableFreeSpace

if (-not (Test-Path -LiteralPath $script:logDir)) { New-Item -ItemType Directory -Path $script:logDir -Force | Out-Null }
if (-not (Test-Path -LiteralPath $DestinationRoot)) {
    New-Item -ItemType Directory -Path $DestinationRoot | Out-Null
    $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    & icacls.exe $DestinationRoot '/inheritance:r' '/grant:r' ("*{0}:(OI)(CI)F" -f $sid) '/grant:r' '*S-1-5-18:(OI)(CI)F' '/grant:r' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Failed to restrict ACL on the new destination root.' }
}

$idx = 0
foreach ($target in $targets) {
    $idx++
    $src = [System.IO.Path]::GetFullPath([string]$target.path).TrimEnd('\')
    $rel = $src.Substring([System.IO.Path]::GetPathRoot($src).Length)
    if ([string]::IsNullOrWhiteSpace($rel)) { throw "Refusing to relocate a drive root: $src" }
    $dest = Join-Path $DestinationRoot $rel
    $backup = $src + '.__dsh_moving__'
    $label = if ($target.name) { [string]$target.name } else { Split-Path -Path $src -Leaf }
    $wantHash = [bool]$target.fullHash
    $rec = [ordered]@{
        Index = $idx; Name = $label; Source = $src; Destination = $dest
        Bytes = 0L; Files = 0; Reparse = 0; RobocopyExit = $null
        MetadataVerified = $false; HashChecked = 0; HashMismatch = 0
        JunctionCreated = $false; BackupRemoved = $false; BackupBytesRemaining = 0L
        Status = 'pending'; Error = $null; Started = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); Seconds = 0.0
        FreeBeforeBytes = [System.IO.DriveInfo]::new($sysDrive).AvailableFreeSpace
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $srcRenamed = $false
    try {
        Write-Output ("[{0}/{1}] {2}: {3}" -f $idx, $targets.Count, $label, $src)
        if (-not [System.IO.Directory]::Exists($src)) { throw 'source directory not found' }
        $srcAttr = [System.IO.File]::GetAttributes($src)
        if ($srcAttr -band [System.IO.FileAttributes]::ReparsePoint) {
            $jt = @((Get-Item -LiteralPath $src -Force).Target)
            if ($jt.Count -gt 0 -and $jt[0].TrimEnd('\') -eq $dest.TrimEnd('\') -and (Test-Path -LiteralPath $dest -PathType Container)) {
                $existing = Get-Manifest -Root $dest
                $rec.Bytes = $existing.Bytes; $rec.Files = $existing.Count; $rec.MetadataVerified = $true; $rec.JunctionCreated = $true; $rec.BackupRemoved = $true
                $rec.Status = 'already_moved'
                if ($existing.WalkErrors.Count -gt 0) { $rec.Error = "already_moved; destination has $($existing.WalkErrors.Count) unreadable entries" }
                Write-Output ("  already a junction to this destination; skipped ({0} files, {1:N3} GB)" -f $rec.Files,($rec.Bytes/1GB))
                $sw.Stop(); $rec.Seconds = [math]::Round($sw.Elapsed.TotalSeconds,1); $rec.FreeAfterBytes = [System.IO.DriveInfo]::new($sysDrive).AvailableFreeSpace
                $script:results.Add([pscustomobject]$rec); Save-Results
                continue
            }
            throw 'source is a reparse point to another location; refusing to touch it'
        }
        Assert-RelocationRedlines -Source $src -FullHash $wantHash
        if (Test-Path -LiteralPath $dest) { throw "destination already exists (partial copy from an interrupted run?): $dest" }
        if (Test-Path -LiteralPath $backup) { throw "backup path already exists (interrupted move?): $backup" }

        $srcMan = Get-Manifest -Root $src
        if ($srcMan.WalkErrors.Count -gt 0) { throw "source manifest has $($srcMan.WalkErrors.Count) unreadable entries; refusing to move" }
        $rec.Bytes = $srcMan.Bytes; $rec.Files = $srcMan.Count; $rec.Reparse = $srcMan.Reparse
        if ($srcMan.Reparse -ne 0) { throw "source contains $($srcMan.Reparse) reparse point(s); refusing to move it wholesale" }
        if (-not $Execute) {
            $rec.Status = 'preview'
            Write-Output ("  PREVIEW {0:N3} GB / {1} files -> {2}" -f ($rec.Bytes/1GB),$rec.Files,$dest)
            $sw.Stop(); $rec.Seconds = [math]::Round($sw.Elapsed.TotalSeconds,1); $rec.FreeAfterBytes = [System.IO.DriveInfo]::new($sysDrive).AvailableFreeSpace
            $script:results.Add([pscustomobject]$rec); Save-Results
            continue
        }
        $destFree = [System.IO.DriveInfo]::new([System.IO.Path]::GetPathRoot($DestinationRoot)).AvailableFreeSpace
        if ($destFree -lt ($srcMan.Bytes * 1.05 + 5GB)) { throw 'not enough free space on destination for a safe copy' }

        $parent = Split-Path -Path $dest -Parent
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        $log = Join-Path $script:logDir ("{0:00}-{1}.log" -f $idx, ($label -replace '[^A-Za-z0-9]+','_'))
        $roboArgs = @($src, $dest, '/E', '/COPY:DATS', '/DCOPY:DAT', '/XJ', '/R:1', '/W:1', '/MT:16', '/NP', '/NFL', '/NDL', '/NJH', ('/LOG:' + $log))
        & robocopy.exe @roboArgs | Out-Null
        $rec.RobocopyExit = $LASTEXITCODE
        if ($LASTEXITCODE -ge 8) { throw "robocopy failed with exit code $LASTEXITCODE (see $log)" }
        Write-Output ("  copied: robocopy exit {0}, {1:N3} GB" -f $rec.RobocopyExit,($srcMan.Bytes/1GB))

        $dstMan = Get-Manifest -Root $dest
        if ($dstMan.WalkErrors.Count -gt 0) { throw "destination manifest has $($dstMan.WalkErrors.Count) unreadable entries; refusing to proceed" }
        $cmp = Compare-Manifests -Source $srcMan -Destination $dstMan
        if (-not $cmp.Ok) { throw ("metadata verification failed: missing={0} extra={1} different={2} samples={3}" -f $cmp.Missing,$cmp.Extra,$cmp.Different,($cmp.Samples -join '; ')) }
        $rec.MetadataVerified = $true
        Write-Output ("  metadata verified: {0} files, {1:N3} GB, sizes and timestamps match" -f $dstMan.Count,($dstMan.Bytes/1GB))

        if ($wantHash) {
            $hm = 0; $hc = 0
            foreach ($kv in $srcMan.Files.GetEnumerator()) {
                $h1 = Get-Sha256 -Path (Join-Path $src $kv.Key)
                $h2 = Get-Sha256 -Path (Join-Path $dest $kv.Key)
                $hc++
                if ($h1 -ne $h2) { $hm++; Write-Output ("  HASH MISMATCH: {0}" -f $kv.Key) }
                if (($hc % 50) -eq 0) { Write-Output ("  SHA-256 checked {0}/{1} files" -f $hc,$srcMan.Count) }
            }
            $rec.HashChecked = $hc; $rec.HashMismatch = $hm
            if ($hm -ne 0) { throw "SHA-256 mismatch in $hm file(s)" }
            Write-Output ("  SHA-256 verified for all {0} files" -f $hc)
        }

        [System.IO.Directory]::Move($src, $backup)
        $srcRenamed = $true
        try {
            New-Item -ItemType Junction -Path $src -Target $dest -ErrorAction Stop | Out-Null
            $ji = Get-Item -LiteralPath $src -Force
            $jt = @($ji.Target)
            if (-not ($ji.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { throw 'junction was not created' }
            if ($jt.Count -eq 0 -or ($jt[0].TrimEnd('\') -ne $dest.TrimEnd('\'))) { throw "junction target mismatch: $($jt -join ',')" }
            $rec.JunctionCreated = $true
        } catch {
            if ($srcRenamed -and -not (Test-Path -LiteralPath $src)) { [System.IO.Directory]::Move($backup, $src); $srcRenamed = $false }
            throw
        }

        $through = Get-Manifest -Root $src
        if ($through.WalkErrors.Count -gt 0 -or $through.Count -ne $srcMan.Count -or $through.Bytes -ne $srcMan.Bytes) { throw 'post-junction verification failed' }
        Write-Output ("  junction active: {0} -> {1}" -f $src,$dest)

        # Verify the backup itself before deleting: the junction view is not
        # sufficient evidence that the original backup directory is intact.
        $backupMan = Get-Manifest -Root $backup
        $backupIntact = ($backupMan.WalkErrors.Count -eq 0 -and $backupMan.Count -eq $srcMan.Count -and $backupMan.Bytes -eq $srcMan.Bytes)
        if (-not $backupIntact) {
            $rec.BackupBytesRemaining = $backupMan.Bytes
            $rec.Status = 'moved_with_residue'
            $rec.Error = "Backup manifest differs from source; keeping backup untouched for inspection: $backup"
        } else {
            $cmdSafe = Test-CmdSafePath -Path $backup
            try { [System.IO.Directory]::Delete($backup, $true) } catch { if ($cmdSafe) { & cmd.exe /c rd /s /q "$backup" | Out-Null } }
            if (Test-Path -LiteralPath $backup) { Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction SilentlyContinue }
            if ((Test-Path -LiteralPath $backup) -and $cmdSafe) { & attrib.exe -R -S -H "$backup\*" /S /D | Out-Null; & cmd.exe /c rd /s /q "$backup" | Out-Null }
            if (Test-Path -LiteralPath $backup) {
                $left = [long](Get-ChildItem -LiteralPath $backup -Recurse -Force -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
                $rec.BackupBytesRemaining = $left
                $rec.Status = 'moved_with_residue'
                $rec.Error = "Junction is active, but a locked backup residue remains on source drive: $backup ($left bytes)"
            } else {
                $rec.BackupRemoved = $true; $rec.Status = 'moved'
            }
        }
        $srcRenamed = $false
    } catch {
        $rec.Error = "$($_.Exception.GetType().Name): $($_.Exception.Message)"
        if ($rec.Status -eq 'pending') { $rec.Status = 'failed' }
    } finally {
        $sw.Stop(); $rec.Seconds = [math]::Round($sw.Elapsed.TotalSeconds,1)
        $rec.FreeAfterBytes = [System.IO.DriveInfo]::new($sysDrive).AvailableFreeSpace
    }
    $script:results.Add([pscustomobject]$rec)
    Save-Results
    Write-Output ("  => {0} | {1:N3} GB, {2} files, {3}s | {4} free={5:N3} GB | {6}" -f $rec.Status,($rec.Bytes/1GB),$rec.Files,$rec.Seconds,$sysDrive,($rec.FreeAfterBytes/1GB),$rec.Error)
}

$relocated = @($script:results | Where-Object { $_.Status -in @('moved','moved_with_residue','already_moved') })
$isPreview = -not [bool]$Execute
if ($isPreview) { $relocated = @($script:results | Where-Object { $_.Status -in @('preview','already_moved') }) }
$failed = @($script:results | Where-Object { $_.Status -eq 'failed' })
$freeAfter = [System.IO.DriveInfo]::new($sysDrive).AvailableFreeSpace
$final = [ordered]@{
    StartedAt = $started.ToString('yyyy-MM-dd HH:mm:ss')
    FinishedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    Mode = $(if ($Execute) { 'execute' } else { 'preview' })
    DestinationRoot = $DestinationRoot
    FreeBeforeBytes = $freeBeforeAll; FreeAfterBytes = $freeAfter; ActualFreedBytes = $freeAfter - $freeBeforeAll
    DFreedBytes = $dFreeBeforeAll - [System.IO.DriveInfo]::new([System.IO.Path]::GetPathRoot($DestinationRoot)).AvailableFreeSpace
    PlannedOrRelocatedTargets = $relocated.Count; PlannedOrRelocatedBytes = [long](($relocated | Measure-Object Bytes -Sum).Sum); PlannedOrRelocatedFiles = [int](($relocated | Measure-Object Files -Sum).Sum)
    FailedTargets = $failed.Count
    Targets = $script:results
}
$final | ConvertTo-Json -Depth 7 | Set-Content -LiteralPath $ResultPath -Encoding UTF8
Write-Output ''
Write-Output ("SUMMARY: mode={0} | targets={1}/{2} | {3:N3} GB | failed={4}" -f $final.Mode,$relocated.Count,$targets.Count,($final.PlannedOrRelocatedBytes/1GB),$failed.Count)
Write-Output ("{0} FREE: {1:N3} GB -> {2:N3} GB (delta {3:N3} GB)" -f $sysDrive,($freeBeforeAll/1GB),($freeAfter/1GB),($final.ActualFreedBytes/1GB))
foreach ($f in $failed) { Write-Output ("FAILED: {0} | {1}" -f $f.Name,$f.Error) }
Write-Output ("RESULT_FILE={0}" -f $ResultPath)
