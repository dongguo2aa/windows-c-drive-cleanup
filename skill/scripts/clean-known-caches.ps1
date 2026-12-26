param(
    [switch]$Execute,
    [ValidateRange(1, 7200)]
    [int]$TempAgeHours = 24,
    [string]$ResultPath = (Join-Path (Get-Location).Path 'c-drive-cleanup-result.json')
)

# Safe, allow-listed cleanup for Windows 10/11.
# v1.2.0: verify LOCALAPPDATA / ProgramData reside on the system drive.
# Default is preview only. Pass -Execute to delete the unlocked, eligible files.
# It never touches personal media/documents, chat databases, Recycle Bin,
# installed programs, the page file, hibernation file, WinSxS or Windows Installer.

$ErrorActionPreference = 'Stop'
$started = Get-Date
$cutoff = $started.AddHours(-$TempAgeHours)
$L = $env:LOCALAPPDATA
$P = $env:ProgramData
$sysDrive = $env:SystemDrive.TrimEnd(':')
if ([string]::IsNullOrWhiteSpace($L) -or [string]::IsNullOrWhiteSpace($P)) { throw 'LOCALAPPDATA / ProgramData is not available.' }
$sysRoot = $env:SystemDrive.TrimEnd(':') + ':\'
foreach ($base in @($L, $P)) {
    $fullBase = [System.IO.Path]::GetFullPath($base)
    if (-not $fullBase.StartsWith($sysRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Cache root must reside on the system drive ($sysRoot): $fullBase"
    }
}
if ([string]::IsNullOrWhiteSpace($ResultPath)) { $ResultPath = Join-Path (Get-Location).Path 'c-drive-cleanup-result.json' }
if (-not [System.IO.Path]::IsPathRooted($ResultPath)) { $ResultPath = Join-Path (Get-Location).Path $ResultPath }

$script:walkErrors = [System.Collections.Generic.List[string]]::new()
$script:reparseSkipped = 0

function Get-Snapshot {
    param([string]$Root)
    $files = [System.Collections.Generic.List[object]]::new()
    $dirs = [System.Collections.Generic.List[string]]::new()
    $stack = [System.Collections.Generic.Stack[string]]::new()
    $stack.Push($Root)
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        try { $entries = [System.IO.Directory]::GetFileSystemEntries($dir) }
        catch { $script:walkErrors.Add("$dir :: $($_.Exception.GetType().Name)"); continue }
        foreach ($entry in $entries) {
            try {
                $attr = [System.IO.File]::GetAttributes($entry)
                if ($attr -band [System.IO.FileAttributes]::ReparsePoint) { $script:reparseSkipped++; continue }
                if ($attr -band [System.IO.FileAttributes]::Directory) { $dirs.Add($entry); $stack.Push($entry) }
                else {
                    $fi = [System.IO.FileInfo]::new($entry)
                    $files.Add([pscustomobject]@{ Path = $entry; Length = $fi.Length; LastWriteTime = $fi.LastWriteTime; Attributes = $attr })
                }
            } catch { $script:walkErrors.Add("$entry :: $($_.Exception.GetType().Name)") }
        }
    }
    [pscustomobject]@{ Files = $files; Dirs = $dirs }
}

# All entries are regenerable caches / temporary data. Directories are kept;
# only their contents are deleted. Reparse points are never followed or removed.
# Active browser profiles (cookies, history, logins) are deliberately not targeted.
$targets = @(
    [pscustomobject]@{ Key = 'user_temp';         Name = 'User temp files older than cutoff'; Path = (Join-Path $L 'Temp');             Mode = 'Stale' }
    [pscustomobject]@{ Key = 'd3d_shader_cache';   Name = 'DirectX shader cache';              Path = (Join-Path $L 'D3DSCache');        Mode = 'All' }
    [pscustomobject]@{ Key = 'nvidia_dx_cache';    Name = 'NVIDIA DXCache';                    Path = (Join-Path $L 'NVIDIA\DXCache');   Mode = 'All' }
    [pscustomobject]@{ Key = 'nvidia_gl_cache';    Name = 'NVIDIA GLCache';                    Path = (Join-Path $L 'NVIDIA\GLCache');   Mode = 'All' }
    [pscustomobject]@{ Key = 'nvidia_optix_cache'; Name = 'NVIDIA OptixCache';                 Path = (Join-Path $L 'NVIDIA\OptixCache'); Mode = 'All' }
    [pscustomobject]@{ Key = 'npm_cache';          Name = 'npm download cache';                Path = (Join-Path $L 'npm-cache');        Mode = 'All' }
    [pscustomobject]@{ Key = 'pip_cache';          Name = 'pip download cache';                Path = (Join-Path $L 'pip\cache');        Mode = 'All' }
    [pscustomobject]@{ Key = 'crash_dumps';        Name = 'Application crash dumps';           Path = (Join-Path $L 'CrashDumps');       Mode = 'All' }
    [pscustomobject]@{ Key = 'google_crx_cache';   Name = 'Google updater package cache';      Path = (Join-Path $L 'Google\GoogleUpdater\crx_cache'); Mode = 'All' }
    [pscustomobject]@{ Key = 'nvidia_ota_cache';   Name = 'NVIDIA driver/app OTA artifacts';   Path = (Join-Path $P 'NVIDIA Corporation\NVIDIA app\UpdateFramework\ota-artifacts'); Mode = 'All' }
    [pscustomobject]@{ Key = 'nvidia_downloader';  Name = 'NVIDIA old installer downloader';    Path = (Join-Path $P 'NVIDIA Corporation\Downloader'); Mode = 'All' }
)

$freeBefore = [System.IO.DriveInfo]::new($sysDrive).AvailableFreeSpace
$results = [System.Collections.Generic.List[object]]::new()
$targetIndex = 0
foreach ($target in $targets) {
    $targetIndex++
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $script:walkErrors.Clear()
    $script:reparseSkipped = 0
    $record = [ordered]@{
        Key = $target.Key; Name = $target.Name; Path = $target.Path; Mode = $target.Mode
        Exists = $false; BeforeBytes = 0L; DeletedBytes = 0L; DeletedFiles = 0
        FailedFiles = 0; FailedBytes = 0L; RemainingBytes = 0L; RemainingFiles = 0
        RecentSkipped = 0; ReparseSkipped = 0; WalkErrors = 0
        FailedSamples = @(); Error = $null; Seconds = 0.0
    }
    try {
        if ([System.IO.Directory]::Exists($target.Path)) {
            $rootAttr = [System.IO.File]::GetAttributes($target.Path)
            if ($rootAttr -band [System.IO.FileAttributes]::ReparsePoint) { throw 'target itself is a reparse point' }
            $record.Exists = $true
            $snap = Get-Snapshot -Root $target.Path
            $record.BeforeBytes = [long](($snap.Files | Measure-Object -Property Length -Sum).Sum)
            if ($target.Mode -eq 'Stale') {
                $eligible = @($snap.Files | Where-Object { $_.LastWriteTime -lt $cutoff })
                $record.RecentSkipped = $snap.Files.Count - $eligible.Count
            } else { $eligible = @($snap.Files) }
            $record.RemainingFiles = $snap.Files.Count
            if ($Execute) {
                foreach ($f in $eligible) {
                    try {
                        if ($f.Attributes -band [System.IO.FileAttributes]::ReadOnly) { [System.IO.File]::SetAttributes($f.Path, [System.IO.FileAttributes]::Normal) }
                        [System.IO.File]::Delete($f.Path)
                        $record.DeletedFiles++
                        $record.DeletedBytes += [long]$f.Length
                    } catch {
                        $record.FailedFiles++
                        $record.FailedBytes += [long]$f.Length
                        if ($record.FailedSamples.Count -lt 5) { $record.FailedSamples += [pscustomobject]@{ File = [System.IO.Path]::GetFileName($f.Path); Error = $_.Exception.GetType().Name } }
                    }
                }
                foreach ($d in ($snap.Dirs | Sort-Object -Property Length -Descending)) {
                    if ($d.Length -le $target.Path.Length) { continue }
                    try { [System.IO.Directory]::Delete($d, $false) } catch { }
                }
                $after = Get-Snapshot -Root $target.Path
                $record.RemainingBytes = [long](($after.Files | Measure-Object -Property Length -Sum).Sum)
                $record.RemainingFiles = $after.Files.Count
            } else {
                $record.DeletedFiles = $eligible.Count
                $record.DeletedBytes = [long](($eligible | Measure-Object -Property Length -Sum).Sum)
            }
            $record.ReparseSkipped = $script:reparseSkipped
            $record.WalkErrors = $script:walkErrors.Count
            Write-Output ('[{0}/{1}] {2}: {3} eligible file(s), {4:N3} GB' -f $targetIndex,$targets.Count,$target.Name,$record.DeletedFiles,($record.DeletedBytes/1GB))
        } else {
            Write-Output ('[{0}/{1}] {2}: not present, skipped' -f $targetIndex,$targets.Count,$target.Name)
        }
    } catch {
        $record.Error = "$($_.Exception.GetType().Name): $($_.Exception.Message)"
        Write-Output ('[{0}/{1}] {2}: ERROR {3}' -f $targetIndex,$targets.Count,$target.Name,$record.Error)
    }
    $sw.Stop(); $record.Seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    $results.Add([pscustomobject]$record)
}

$freeAfter = [System.IO.DriveInfo]::new($sysDrive).AvailableFreeSpace
$summary = [ordered]@{
    Mode = $(if ($Execute) { 'execute' } else { 'preview' })
    StartedAt = $started.ToString('yyyy-MM-dd HH:mm:ss')
    FinishedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    TempCutoff = $cutoff.ToString('yyyy-MM-dd HH:mm:ss')
    FreeBeforeBytes = $freeBefore
    FreeAfterBytes = $freeAfter
    ActualFreedBytes = $freeAfter - $freeBefore
    EligibleFilesTotal = [int](($results | Measure-Object -Property DeletedFiles -Sum).Sum)
    EligibleOrDeletedBytesTotal = [long](($results | Measure-Object -Property DeletedBytes -Sum).Sum)
    FailedFilesTotal = [int](($results | Measure-Object -Property FailedFiles -Sum).Sum)
    Targets = $results
}
$dir = Split-Path -Path $ResultPath -Parent
if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
$summary | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ResultPath -Encoding UTF8
Write-Output ''
Write-Output ('MODE={0}  candidates={1} files / {2:N3} GB  failed={3}' -f $summary.Mode,$summary.EligibleFilesTotal,($summary.EligibleOrDeletedBytesTotal/1GB),$summary.FailedFilesTotal)
Write-Output ('{0} FREE: {1:N3} GB -> {2:N3} GB (delta {3:N3} GB)' -f $sysDrive,($freeBefore/1GB),($freeAfter/1GB),($summary.ActualFreedBytes/1GB))
Write-Output ('RESULT_FILE={0}' -f $ResultPath)
