#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('menu', 'all', 'core', 'scripts', 'check')]
    [string]$Mode = 'menu',
    [switch]$Force,
    [switch]$NonInteractive
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {}

# ================= 路径初始化 =================
$InstallerDir   = $PSScriptRoot
$TargetDir      = (Resolve-Path (Join-Path $InstallerDir '..')).Path
$ManifestPath   = Join-Path $InstallerDir 'update-manifest.json'
$LocalCfgPath   = Join-Path $InstallerDir 'updater.local.json'
$StatePath      = Join-Path $InstallerDir 'update-state.json'
$LogPath        = Join-Path $InstallerDir 'update.log'
$StagingRoot    = Join-Path $InstallerDir '_staging'
$BackupRoot     = Join-Path $InstallerDir '_backup'
$Fallback7zPath = Join-Path $InstallerDir '7z\7zr.exe'
$UserAgent      = 'mpv-config-robust-updater/2.0'

$script:GitHubToken    = $env:GITHUB_TOKEN
$script:GitHubProxy    = ''
$script:HttpProxy      = ''
$script:ApiRateLimited = $false
$script:Summary        = New-Object System.Collections.ArrayList

# ================= 日志与输出 =================
function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO', 'OK', 'WARN', 'ERR', 'STEP')]
        [string]$Level = 'INFO'
    )
    $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $line = "[$ts][$Level] $Message"
    try {
        [System.IO.File]::AppendAllText($LogPath, $line + [Environment]::NewLine, [System.Text.Encoding]::UTF8)
    } catch {}

    $color = switch ($Level) {
        'OK'   { 'Green' }
        'WARN' { 'Yellow' }
        'ERR'  { 'Red' }
        'STEP' { 'Cyan' }
        default { 'Gray' }
    }
    Write-Host "[$Level] $Message" -ForegroundColor $color
}

function Add-SummaryItem {
    param([string]$Component, [string]$Status, [string]$Detail)
    $null = $script:Summary.Add([PSCustomObject]@{
        Component = $Component
        Status    = $Status
        Detail    = $Detail
    })
}

function Read-JsonFile {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return $null }
    $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    return ($raw | ConvertFrom-Json)
}

function Write-JsonFile {
    param([string]$Path, $Object)
    $json = $Object | ConvertTo-Json -Depth 10
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $json + "`n", $utf8NoBom)
}

function ConvertTo-Hashtable {
    param($Obj)
    $ht = @{}
    if ($null -eq $Obj) { return $ht }
    foreach ($p in $Obj.PSObject.Properties) {
        if ($p.Value -is [PSCustomObject]) {
            $ht[$p.Name] = ConvertTo-Hashtable $p.Value
        } else {
            $ht[$p.Name] = $p.Value
        }
    }
    return $ht
}

# ================= 网络工具 (重试/代理/防限流) =================
function Resolve-DownloadUrl {
    param([string]$Url)
    if (-not [string]::IsNullOrWhiteSpace($script:GitHubProxy)) {
        if ($Url -match '^https://(github\.com|raw\.githubusercontent\.com)/') {
            $prefix = $script:GitHubProxy.TrimEnd('/') + '/'
            return $prefix + $Url
        }
    }
    return $Url
}

function Get-RequestHeaders {
    param([string]$Url)
    $h = @{ 'User-Agent' = $UserAgent }
    if ($Url -like 'https://api.github.com/*') {
        $h['Accept'] = 'application/vnd.github+json'
        if (-not [string]::IsNullOrWhiteSpace($script:GitHubToken)) {
            $h['Authorization'] = "Bearer $($script:GitHubToken)"
        }
    }
    return $h
}

function Invoke-WithRetry {
    param(
        [scriptblock]$Action,
        [string]$Label,
        [int]$MaxAttempts = 3
    )
    $delay = 2
    for ($i = 1; $i -le $MaxAttempts; $i++) {
        try {
            return (& $Action)
        } catch {
            $msg = $_.Exception.Message
            if ($msg -match '403' -and $Label -like '*api.github.com*') {
                Write-Log "GitHub API 可能触发限流 (403)。可在 installer\updater.local.json 中配置 githubToken 解除限制。" 'WARN'
            }
            if ($i -ge $MaxAttempts) {
                throw "[$Label] 重试 $MaxAttempts 次后仍失败: $msg"
            }
            Write-Log "[$Label] 第 $i 次失败 ($msg)，${delay}s 后重试..." 'WARN'
            Start-Sleep -Seconds $delay
            $delay = $delay * 2
        }
    }
}

function Invoke-ApiJson {
    param([string]$Url)
    if ($script:ApiRateLimited) {
        throw 'GitHub API 本轮已触发限流，跳过重试直接降级'
    }
    try {
        return Invoke-WithRetry -Label $Url -MaxAttempts 1 -Action {
            $params = @{
                Uri             = $Url
                Headers         = (Get-RequestHeaders $Url)
                TimeoutSec      = 20
                UseBasicParsing = $true
            }
            if (-not [string]::IsNullOrWhiteSpace($script:HttpProxy)) {
                $params['Proxy'] = $script:HttpProxy
            }
            $resp = Invoke-WebRequest @params
            return ($resp.Content | ConvertFrom-Json)
        }
    } catch {
        if ($_.Exception.Message -match '403') {
            $script:ApiRateLimited = $true
        }
        throw
    }
}

function Invoke-WebText {
    param([string]$Url)
    return Invoke-WithRetry -Label $Url -MaxAttempts 3 -Action {
        $params = @{
            Uri             = $Url
            Headers         = @{ 'User-Agent' = $UserAgent }
            TimeoutSec      = 25
            UseBasicParsing = $true
        }
        if (-not [string]::IsNullOrWhiteSpace($script:HttpProxy)) {
            $params['Proxy'] = $script:HttpProxy
        }
        return (Invoke-WebRequest @params)
    }
}

# 抗限流获取 Release 信息: 优先 GitHub API，触发 403 限流时自动降级到无限制网页通道
function Get-LatestReleaseInfo {
    param([string]$Repo)
    try {
        $api = Invoke-ApiJson "https://api.github.com/repos/$Repo/releases/latest"
        return [PSCustomObject]@{
            tag_name = $api.tag_name
            assets   = @($api.assets | ForEach-Object {
                [PSCustomObject]@{
                    name                 = $_.name
                    id                   = $_.id
                    size                 = $_.size
                    browser_download_url = $_.browser_download_url
                }
            })
        }
    } catch {
        Write-Log "GitHub API 不可用 ($Repo)，自动切换到无 API 限流降级通道..." 'WARN'
        $latestResp = Invoke-WebText "https://github.com/$Repo/releases/latest"
        $finalUri = $latestResp.BaseResponse.ResponseUri.AbsoluteUri
        if ($finalUri -notmatch '/releases/tag/([^/?#]+)') {
            throw "降级通道无法解析 $Repo 最新 Release 标签 (URI=$finalUri)"
        }
        $tag = [System.Uri]::UnescapeDataString($matches[1])
        $expResp = Invoke-WebText "https://github.com/$Repo/releases/expanded_assets/$tag"
        $assets = @()
        $seen = @{}
        $rx = [regex]("href=`"(/" + [regex]::Escape($Repo) + "/releases/download/[^`"]+)`"")
        foreach ($m in $rx.Matches($expResp.Content)) {
            $href = $m.Groups[1].Value
            $fname = [System.Uri]::UnescapeDataString(($href -split '/')[-1])
            if (-not $seen.ContainsKey($fname)) {
                $seen[$fname] = $true
                $assets += [PSCustomObject]@{
                    name                 = $fname
                    id                   = $tag
                    size                 = 0
                    browser_download_url = "https://github.com$href"
                }
            }
        }
        return [PSCustomObject]@{ tag_name = $tag; assets = $assets }
    }
}

# 抗限流获取分支最新 Commit SHA: 优先 GitHub API，触发 403 限流时自动降级到 Atom 订阅
function Get-LatestCommitSha {
    param([string]$Repo, [string]$Branch)
    try {
        $api = Invoke-ApiJson "https://api.github.com/repos/$Repo/commits/$Branch"
        return $api.sha
    } catch {
        Write-Log "GitHub API 不可用 ($Repo/$Branch)，自动切换到无 API 限流 Atom 通道..." 'WARN'
        $atom = Invoke-WebText "https://github.com/$Repo/commits/$Branch.atom"
        if ($atom.Content -match 'Grit::Commit/([0-9a-f]{40})') {
            return $matches[1]
        }
        throw "Atom 降级通道无法解析 $Repo/$Branch 最新 commit"
    }
}

function Invoke-DownloadFile {
    param([string]$Url, [string]$OutFile)
    $parent = Split-Path $OutFile -Parent
    if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    $finalUrl = Resolve-DownloadUrl $Url
    $partFile = "$OutFile.part"

    Invoke-WithRetry -Label (Split-Path $OutFile -Leaf) -Action {
        if (Test-Path $partFile) { Remove-Item -Force $partFile }
        $params = @{
            Uri             = $finalUrl
            OutFile         = $partFile
            Headers         = (Get-RequestHeaders $finalUrl)
            TimeoutSec      = 180
            UseBasicParsing = $true
        }
        if (-not [string]::IsNullOrWhiteSpace($script:HttpProxy)) {
            $params['Proxy'] = $script:HttpProxy
        }
        Invoke-WebRequest @params | Out-Null
        if (-not (Test-Path $partFile) -or (Get-Item $partFile).Length -le 0) {
            throw '下载文件为空'
        }
        Move-Item -Force $partFile $OutFile
    }
}

# ================= 工具检查 (进程锁 / 7z / LuaJIT) =================
function Assert-NoLockedProcesses {
    $names = @('mpv', 'mpv-stream-cache')
    while ($true) {
        $running = @()
        foreach ($n in $names) {
            $procs = Get-Process -Name $n -ErrorAction SilentlyContinue
            if ($procs) { $running += $procs }
        }
        if ($running.Count -eq 0) { return }

        $list = ($running | Select-Object -ExpandProperty ProcessName -Unique) -join ', '
        Write-Log "检测到以下进程正在运行，可能锁定待更新文件: $list" 'WARN'
        if ($NonInteractive) {
            throw "存在运行中的进程 ($list)，为防文件损坏已中止更新。"
        }
        Write-Host '请先关闭 mpv 播放器后按 [R] 重新检测，按 [K] 自动结束上述进程，或按 [Q] 退出: ' -ForegroundColor Yellow -NoNewline
        $key = ([System.Console]::ReadKey($true)).KeyChar.ToString().ToUpper()
        Write-Host $key
        if ($key -eq 'K') {
            $running | Stop-Process -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 1
        } elseif ($key -eq 'Q') {
            throw '用户取消更新。'
        }
    }
}

function Get-7zExe {
    $cmd = Get-Command -CommandType Application -Name '7z.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    foreach ($regPath in @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\7-Zip',
        'HKLM:\SOFTWARE\7-Zip',
        'HKCU:\SOFTWARE\7-Zip'
    )) {
        $loc = Get-ItemPropertyValue -Path $regPath -Name 'InstallLocation' -ErrorAction SilentlyContinue
        if (-not $loc) { $loc = Get-ItemPropertyValue -Path $regPath -Name 'Path' -ErrorAction SilentlyContinue }
        if ($loc -and (Test-Path (Join-Path $loc '7z.exe'))) { return (Join-Path $loc '7z.exe') }
    }
    if (Test-Path $Fallback7zPath) { return $Fallback7zPath }

    Write-Log '未找到系统 7-Zip，正在下载官方精简版 7zr.exe...' 'STEP'
    Invoke-DownloadFile -Url 'https://www.7-zip.org/a/7zr.exe' -OutFile $Fallback7zPath
    return $Fallback7zPath
}

function Test-LuaSyntaxBatch {
    param([string[]]$LuaFiles)
    $luajit = Join-Path $TargetDir 'luajit.exe'
    if (-not (Test-Path $luajit)) {
        Write-Log '未找到根目录 luajit.exe，跳过 Lua 语法预检。' 'WARN'
        return
    }
    $validFiles = @($LuaFiles | Where-Object { $_ -and (Test-Path $_) -and $_.EndsWith('.lua', [StringComparison]::OrdinalIgnoreCase) })
    if ($validFiles.Count -eq 0) { return }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $luajit
    $psi.Arguments = '-e "for p in io.lines() do p=p:gsub(''^\239\187\191'',''''):gsub(''\r$'',''''); if p~='''' then local f,e=loadfile(p); if not f then io.stderr:write(e..''\n''); os.exit(1) end end end"'
    $psi.WorkingDirectory = $TargetDir
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding  = [System.Text.Encoding]::UTF8

    $proc = [System.Diagnostics.Process]::Start($psi)
    $sw = New-Object System.IO.StreamWriter($proc.StandardInput.BaseStream, (New-Object System.Text.UTF8Encoding($false)))
    foreach ($f in $validFiles) { $sw.WriteLine($f) }
    $sw.Close()

    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    if ($proc.ExitCode -ne 0) {
        throw "LuaJIT 语法校验失败:`n$stderr"
    }
    Write-Log "LuaJIT 语法校验通过 ($($validFiles.Count) 个脚本)。" 'OK'
}

# ================= 备份与原子回滚 =================
function New-BackupSession {
    param([string]$Label)
    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss') + "-$Label"
    $dir = Join-Path $BackupRoot $stamp
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    return $dir
}

function Backup-RelativePath {
    param([string]$BackupDir, [string]$RelPath)
    $src = Join-Path $TargetDir $RelPath
    if (-not (Test-Path $src)) { return $false }
    $dst = Join-Path $BackupDir $RelPath
    $parent = Split-Path $dst -Parent
    if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    Copy-Item -Path $src -Destination $dst -Recurse -Force
    return $true
}

function Restore-FromBackup {
    param([string]$BackupDir, [string[]]$RelPaths)
    Write-Log "发生异常，正在从快照自动回滚: $BackupDir" 'WARN'
    foreach ($rel in $RelPaths) {
        $bak = Join-Path $BackupDir $rel
        $dst = Join-Path $TargetDir $rel
        try {
            if (Test-Path $bak) {
                $parent = Split-Path $dst -Parent
                if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
                if (Test-Path $dst) { Remove-Item -Path $dst -Recurse -Force }
                Copy-Item -Path $bak -Destination $dst -Recurse -Force
            }
        } catch {
            Write-Log "回滚 $rel 失败: $($_.Exception.Message)" 'ERR'
        }
    }
    Write-Log '自动回滚完成。' 'OK'
}

function Prune-OldBackups {
    param([int]$Keep = 3)
    if (-not (Test-Path $BackupRoot)) { return }
    $dirs = Get-ChildItem -Path $BackupRoot -Directory | Sort-Object LastWriteTime -Descending
    if ($dirs.Count -gt $Keep) {
        $dirs | Select-Object -Skip $Keep | ForEach-Object {
            Remove-Item -Path $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# ================= 1. 更新 MPV 主程序 =================
function Get-LocalMpvInfo {
    $mpvCom = Join-Path $TargetDir 'mpv.com'
    $mpvExe = Join-Path $TargetDir 'mpv.exe'
    $info = @{ Exists = (Test-Path $mpvExe); Git = $null; Date = $null; Raw = '' }
    if (-not $info.Exists) { return $info }
    $info.Date = (Get-Item $mpvExe).LastWriteTimeUtc.ToString('yyyyMMdd')
    $bin = if (Test-Path $mpvCom) { $mpvCom } else { $mpvExe }
    try {
        $rawLines = & $bin --version 2>&1
        $out = (@($rawLines) | Select-Object -First 2) -join ' '
        $info.Raw = $out
        if ($out -match '-g([a-z0-9]{7,10})') {
            $info.Git = $matches[1].Substring(0, 7)
        }
    } catch {}
    return $info
}

function Update-MpvCore {
    param($Manifest, [hashtable]$State, [bool]$CheckOnly, [string]$RunStage)
    $cfg = $Manifest.mpv
    $repo = $cfg.repo
    $arch = $cfg.arch
    Write-Log "正在检查 MPV 主程序 ($repo / $arch)..." 'STEP'

    $rel = Get-LatestReleaseInfo $repo
    $pattern = $cfg.assetRegex.Replace('{arch}', [regex]::Escape($arch))
    $asset = $rel.assets | Where-Object { $_.name -match $pattern } | Select-Object -First 1
    if (-not $asset) {
        throw "未在 $repo 最新 Release ($($rel.tag_name)) 中找到匹配 $pattern 的压缩包"
    }

    $remoteName = $asset.name
    $remoteGit = if ($remoteName -match '-git-([a-z0-9]{7,10})') { $matches[1].Substring(0, 7) } else { $rel.tag_name }
    $local = Get-LocalMpvInfo

    $missingReq = @($cfg.requiredFiles | Where-Object { -not (Test-Path (Join-Path $TargetDir $_)) })
    $missingExt = @($cfg.extractFiles | Where-Object { ($_ -ne 'mpv/fonts.conf') -and (-not (Test-Path (Join-Path $TargetDir $_))) })

    $upToDate = (-not $Force) -and $local.Exists -and ($missingReq.Count -eq 0) -and ($missingExt.Count -eq 0) -and (
        ($local.Git -and $local.Git -eq $remoteGit) -or ($State['mpv_asset'] -eq $remoteName)
    )

    if ($upToDate) {
        Write-Log "MPV 已是最新: $remoteName" 'OK'
        Add-SummaryItem 'MPV 主程序' '已是最新' $remoteName
        return
    }

    Write-Log "发现 MPV 可更新版本: $remoteName (本地 commit: $($local.Git))" 'INFO'
    if ($CheckOnly) {
        Add-SummaryItem 'MPV 主程序' '有新版本' $remoteName
        return
    }

    $7z = Get-7zExe
    $mpvStage = Join-Path $RunStage 'mpv'
    $archivePath = Join-Path $mpvStage $remoteName
    $extractDir = Join-Path $mpvStage 'extracted'
    New-Item -ItemType Directory -Force -Path $extractDir | Out-Null

    Write-Log "正在下载 $remoteName ($([math]::Round($asset.size / 1MB, 1)) MB)..." 'STEP'
    Invoke-DownloadFile -Url $asset.browser_download_url -OutFile $archivePath

    Write-Log '正在校验 7z 压缩包完整性...' 'INFO'
    & $7z t $archivePath | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "压缩包完整性校验失败: $remoteName" }

    Write-Log '正在解压核心组件到暂存区...' 'INFO'
    & $7z x -y $archivePath "-o$extractDir" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "解压 $remoteName 失败 (7z exit=$LASTEXITCODE)" }

    $stagedFiles = @()
    foreach ($relFile in $cfg.extractFiles) {
        $src = Join-Path $extractDir ($relFile -replace '/', '\')
        if (Test-Path $src) {
            $stagedFiles += $relFile
        } elseif ($cfg.requiredFiles -contains $relFile) {
            throw "压缩包中缺少必需文件: $relFile"
        }
    }

    $backupDir = New-BackupSession 'mpv'
    $touched = @()
    try {
        foreach ($relFile in $stagedFiles) {
            $winRel = $relFile -replace '/', '\'
            $null = Backup-RelativePath -BackupDir $backupDir -RelPath $winRel
            $touched += $winRel
            $dst = Join-Path $TargetDir $winRel
            $parent = Split-Path $dst -Parent
            if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
            Copy-Item -Path (Join-Path $extractDir $winRel) -Destination $dst -Force
        }

        # 冒烟验证
        $mpvOut = & (Join-Path $TargetDir 'mpv.com') --version 2>&1
        $mpvExit = $LASTEXITCODE
        $verLine = if ($mpvOut) { (@($mpvOut)[0]).ToString().Trim() } else { '' }
        if ($mpvExit -ne 0 -or -not ($verLine -match 'mpv')) {
            throw "新版本 mpv.com 冒烟测试失败 (exit=$mpvExit): $verLine"
        }
        $State['mpv_asset'] = $remoteName
        $State['mpv_repo']  = $repo
        Write-Log "MPV 更新成功: $verLine" 'OK'
        Add-SummaryItem 'MPV 主程序' '已更新' $remoteName
    } catch {
        Restore-FromBackup -BackupDir $backupDir -RelPaths $touched
        throw
    }
}

# ================= 2. 更新 yt-dlp (含 SHA256 校验) =================
function Update-YtDlp {
    param($Manifest, [hashtable]$State, [bool]$CheckOnly, [string]$RunStage)
    $cfg = $Manifest.ytDlp
    $ytPath = Join-Path $TargetDir $cfg.targetPath
    Write-Log "正在检查 yt-dlp ($($cfg.repo))..." 'STEP'

    $rel = Get-LatestReleaseInfo $cfg.repo
    $remoteVer = $rel.tag_name
    $binAsset = $rel.assets | Where-Object { $_.name -eq $cfg.asset } | Select-Object -First 1
    $sumAsset = $rel.assets | Where-Object { $_.name -eq $cfg.checksumAsset } | Select-Object -First 1
    if (-not $binAsset) { throw "未在 yt-dlp Release ($remoteVer) 中找到 $($cfg.asset)" }

    $localVer = $null
    if (Test-Path $ytPath) {
        try {
            $lvOut = & $ytPath --version 2>&1
            if ($lvOut) { $localVer = (@($lvOut)[0]).ToString().Trim() }
        } catch {}
    }

    if ((-not $Force) -and $localVer -and ($localVer -eq $remoteVer)) {
        Write-Log "yt-dlp 已是最新: $localVer" 'OK'
        Add-SummaryItem 'yt-dlp' '已是最新' $localVer
        return
    }

    Write-Log "发现 yt-dlp 新版本: $remoteVer (本地: $(if ($localVer) { $localVer } else { '无' }))" 'INFO'
    if ($CheckOnly) {
        Add-SummaryItem 'yt-dlp' '有新版本' "$localVer -> $remoteVer"
        return
    }

    $ytStage = Join-Path $RunStage 'yt-dlp'
    $stagedExe = Join-Path $ytStage $cfg.asset
    Write-Log "正在下载 $($cfg.asset) ($remoteVer)..." 'STEP'
    Invoke-DownloadFile -Url $binAsset.browser_download_url -OutFile $stagedExe

    if ($sumAsset) {
        $sumFile = Join-Path $ytStage $cfg.checksumAsset
        Invoke-DownloadFile -Url $sumAsset.browser_download_url -OutFile $sumFile
        $expectedLine = Get-Content -Path $sumFile -Encoding UTF8 | Where-Object { $_ -match "\s+\*?$([regex]::Escape($cfg.asset))$" } | Select-Object -First 1
        if ($expectedLine -match '^([0-9a-fA-F]{64})\s+') {
            $expectedHash = $matches[1].ToLower()
            $actualHash = (Get-FileHash -Path $stagedExe -Algorithm SHA256).Hash.ToLower()
            if ($actualHash -ne $expectedHash) {
                throw "yt-dlp SHA256 校验失败! 期望=$expectedHash, 实际=$actualHash"
            }
            Write-Log "yt-dlp SHA256 校验通过 ($($actualHash.Substring(0,12))...)" 'OK'
        } else {
            Write-Log 'SHA2-256SUMS 中未匹配到 yt-dlp.exe 行，跳过哈希比对。' 'WARN'
        }
    }

    # 先在暂存区对新 yt-dlp.exe 执行冒烟测试，通过后再替换正式文件
    $ytTestOut = & $stagedExe --version 2>&1
    $ytTestExit = $LASTEXITCODE
    $testedVer = if ($ytTestOut) { (@($ytTestOut)[0]).ToString().Trim() } else { '' }
    if ($ytTestExit -ne 0 -or [string]::IsNullOrWhiteSpace($testedVer)) {
        throw "暂存区新版 yt-dlp.exe 冒烟测试失败 (exit=$ytTestExit, out=$testedVer)"
    }

    $backupDir = New-BackupSession 'ytdlp'
    $null = Backup-RelativePath -BackupDir $backupDir -RelPath $cfg.targetPath
    try {
        Copy-Item -Path $stagedExe -Destination $ytPath -Force
        $ytOut = & $ytPath --version 2>&1
        $ytExit = $LASTEXITCODE
        $newVer = if ($ytOut) { (@($ytOut)[0]).ToString().Trim() } else { '' }
        if ($ytExit -ne 0 -or [string]::IsNullOrWhiteSpace($newVer)) {
            throw "新版 yt-dlp.exe 冒烟测试失败 (exit=$ytExit, out=$newVer)"
        }
        $State['ytdlp_version'] = $newVer
        Write-Log "yt-dlp 更新成功: $newVer" 'OK'
        Add-SummaryItem 'yt-dlp' '已更新' "$localVer -> $newVer"
    } catch {
        Restore-FromBackup -BackupDir $backupDir -RelPaths @($cfg.targetPath)
        throw
    }
}

# ================= 3. 更新整包类脚本/插件 =================
function Copy-FilteredDirectory {
    param([string]$SrcDir, [string]$DstDir, [string[]]$ExcludePatterns)
    New-Item -ItemType Directory -Force -Path $DstDir | Out-Null
    Get-ChildItem -Path $SrcDir -Recurse -File | ForEach-Object {
        $rel = $_.FullName.Substring($SrcDir.Length).TrimStart('\', '/')
        $relSlash = $rel -replace '\\', '/'
        $skip = $false
        foreach ($pat in $ExcludePatterns) {
            if ($relSlash -match $pat) { $skip = $true; break }
        }
        if (-not $skip) {
            $destFile = Join-Path $DstDir $rel
            $parent = Split-Path $destFile -Parent
            if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
            Copy-Item -Path $_.FullName -Destination $destFile -Force
        }
    }
}

function Update-PackageComponent {
    param($Pkg, [hashtable]$State, [bool]$CheckOnly, [string]$RunStage)
    $stateKey = "pkg_$($Pkg.id)"
    Write-Log "正在检查 $($Pkg.name) ($($Pkg.repo))..." 'STEP'

    $remoteId = $null
    $downloadUrl = $null
    if ($Pkg.kind -eq 'release-zip') {
        $rel = Get-LatestReleaseInfo $Pkg.repo
        $asset = $rel.assets | Where-Object { $_.name -eq $Pkg.asset } | Select-Object -First 1
        if (-not $asset) { throw "未在 $($Pkg.repo) Release ($($rel.tag_name)) 找到 $($Pkg.asset)" }
        $remoteId = "$($rel.tag_name)"
        $downloadUrl = $asset.browser_download_url
    } elseif ($Pkg.kind -eq 'branch-zip') {
        $fullSha = Get-LatestCommitSha -Repo $Pkg.repo -Branch $Pkg.branch
        $remoteId = $fullSha.Substring(0, 12)
        $downloadUrl = "https://github.com/$($Pkg.repo)/archive/refs/heads/$($Pkg.branch).zip"
    } else {
        throw "不支持的包类型: $($Pkg.kind)"
    }

    $allPresent = $true
    foreach ($m in $Pkg.mappings) {
        if (-not (Test-Path (Join-Path $TargetDir ($m.to -replace '/', '\')))) {
            $allPresent = $false; break
        }
    }

    if ((-not $Force) -and $allPresent -and ($State[$stateKey] -eq $remoteId)) {
        Write-Log "$($Pkg.name) 已是最新 ($remoteId)" 'OK'
        Add-SummaryItem $Pkg.name '已是最新' $remoteId
        return
    }

    Write-Log "发现 $($Pkg.name) 可更新: $($State[$stateKey]) -> $remoteId" 'INFO'
    if ($CheckOnly) {
        Add-SummaryItem $Pkg.name '有新版本' $remoteId
        return
    }

    $pkgStage = Join-Path $RunStage "pkg_$($Pkg.id)"
    $zipPath  = Join-Path $pkgStage 'archive.zip'
    $extDir   = Join-Path $pkgStage 'extracted'
    $prepDir  = Join-Path $pkgStage 'prepared'
    New-Item -ItemType Directory -Force -Path $extDir, $prepDir | Out-Null

    Invoke-DownloadFile -Url $downloadUrl -OutFile $zipPath
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $extDir)

    $contentRoot = $extDir
    if ($Pkg.kind -eq 'branch-zip') {
        $sub = Get-ChildItem -Path $extDir -Directory | Select-Object -First 1
        if ($sub) { $contentRoot = $sub.FullName }
    }

    $luaToCheck = @()
    $targetRelPaths = @()
    foreach ($m in $Pkg.mappings) {
        $src = Join-Path $contentRoot ($m.from -replace '/', '\')
        if (-not (Test-Path $src)) { throw "归档中缺少路径: $($m.from)" }
        $winTo = $m.to -replace '/', '\'
        $prepTarget = Join-Path $prepDir $winTo
        $targetRelPaths += $winTo

        if (Test-Path $src -PathType Container) {
            $excludes = if ($m.excludePatterns) { @($m.excludePatterns) } else { @() }
            Copy-FilteredDirectory -SrcDir $src -DstDir $prepTarget -ExcludePatterns $excludes
            $luaToCheck += (Get-ChildItem -Path $prepTarget -Recurse -File -Filter '*.lua' | Select-Object -ExpandProperty FullName)
        } else {
            $parent = Split-Path $prepTarget -Parent
            if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
            Copy-Item -Path $src -Destination $prepTarget -Force
            if ($prepTarget.EndsWith('.lua', [StringComparison]::OrdinalIgnoreCase)) { $luaToCheck += $prepTarget }
        }
    }

    # 替换前先做 Lua 语法校验
    Test-LuaSyntaxBatch -LuaFiles $luaToCheck

    $backupDir = New-BackupSession "pkg_$($Pkg.id)"
    $backupTargets = @()
    if ($Pkg.cleanTargetDirs) {
        foreach ($d in $Pkg.cleanTargetDirs) { $backupTargets += ($d -replace '/', '\') }
    }
    foreach ($p in $targetRelPaths) {
        if ($backupTargets -notcontains $p) { $backupTargets += $p }
    }
    foreach ($bt in $backupTargets) { $null = Backup-RelativePath -BackupDir $backupDir -RelPath $bt }

    try {
        if ($Pkg.cleanTargetDirs) {
            foreach ($d in $Pkg.cleanTargetDirs) {
                $full = Join-Path $TargetDir ($d -replace '/', '\')
                if (Test-Path $full) { Remove-Item -Path $full -Recurse -Force }
            }
        }
        foreach ($m in $Pkg.mappings) {
            $winTo = $m.to -replace '/', '\'
            $srcPrep = Join-Path $prepDir $winTo
            $dstReal = Join-Path $TargetDir $winTo
            if (Test-Path $srcPrep -PathType Container) {
                Copy-FilteredDirectory -SrcDir $srcPrep -DstDir $dstReal -ExcludePatterns @()
            } else {
                $parent = Split-Path $dstReal -Parent
                if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
                Copy-Item -Path $srcPrep -Destination $dstReal -Force
            }
        }
        $State[$stateKey] = $remoteId
        Write-Log "$($Pkg.name) 更新成功 ($remoteId)" 'OK'
        Add-SummaryItem $Pkg.name '已更新' $remoteId
    } catch {
        Restore-FromBackup -BackupDir $backupDir -RelPaths $backupTargets
        throw
    }
}

# ================= 4. 更新单文件脚本组 =================
function Update-RawGroup {
    param($Grp, [hashtable]$State, [bool]$CheckOnly, [string]$RunStage)
    $stateKey = "raw_$($Grp.id)"
    Write-Log "正在检查 $($Grp.name) ($($Grp.repo))..." 'STEP'

    $fullSha = Get-LatestCommitSha -Repo $Grp.repo -Branch $Grp.branch
    $remoteSha = $fullSha.Substring(0, 12)

    $allPresent = $true
    foreach ($f in $Grp.files) {
        if (-not (Test-Path (Join-Path $TargetDir ($f.to -replace '/', '\')))) {
            $allPresent = $false; break
        }
    }

    if ((-not $Force) -and $allPresent -and ($State[$stateKey] -eq $remoteSha)) {
        Write-Log "$($Grp.name) 已是最新 ($remoteSha)" 'OK'
        Add-SummaryItem $Grp.name '已是最新' $remoteSha
        return
    }

    Write-Log "发现 $($Grp.name) 有更新: $($State[$stateKey]) -> $remoteSha" 'INFO'
    if ($CheckOnly) {
        Add-SummaryItem $Grp.name '有新版本' $remoteSha
        return
    }

    $grpStage = Join-Path $RunStage "raw_$($Grp.id)"
    New-Item -ItemType Directory -Force -Path $grpStage | Out-Null

    $luaToCheck = @()
    $stagedList = @()
    foreach ($f in $Grp.files) {
        $rawUrl = "https://raw.githubusercontent.com/$($Grp.repo)/$fullSha/$($f.from)"
        $winTo = $f.to -replace '/', '\'
        $stagedFile = Join-Path $grpStage $winTo
        Invoke-DownloadFile -Url $rawUrl -OutFile $stagedFile

        if ($f.postPatches) {
            $txt = [System.IO.File]::ReadAllText($stagedFile, [System.Text.Encoding]::UTF8)
            $patched = $false
            foreach ($patch in $f.postPatches) {
                if ($txt.Contains($patch.find)) {
                    $txt = $txt.Replace($patch.find, $patch.replace)
                    $patched = $true
                    Write-Log "已自动应用兼容修补 [$($f.to)]: $($patch.note)" 'INFO'
                }
            }
            if ($patched) {
                $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
                [System.IO.File]::WriteAllText($stagedFile, $txt, $utf8NoBom)
            }
        }

        if ($stagedFile.EndsWith('.lua', [StringComparison]::OrdinalIgnoreCase)) { $luaToCheck += $stagedFile }
        $stagedList += [PSCustomObject]@{ Staged = $stagedFile; Rel = $winTo }
    }

    Test-LuaSyntaxBatch -LuaFiles $luaToCheck

    $changedFiles = @()
    foreach ($item in $stagedList) {
        $dst = Join-Path $TargetDir $item.Rel
        $same = $false
        if (Test-Path $dst) {
            $h1 = (Get-FileHash -Path $item.Staged -Algorithm SHA256).Hash
            $h2 = (Get-FileHash -Path $dst -Algorithm SHA256).Hash
            if ($h1 -eq $h2) { $same = $true }
        }
        if (-not $same) { $changedFiles += $item }
    }

    if ($changedFiles.Count -eq 0) {
        $State[$stateKey] = $remoteSha
        Write-Log "$($Grp.name) 内容无实际变动，已同步版本号 ($remoteSha)。" 'OK'
        Add-SummaryItem $Grp.name '无文件变动' $remoteSha
        return
    }

    $backupDir = New-BackupSession "raw_$($Grp.id)"
    $touched = @($changedFiles | ForEach-Object { $_.Rel })
    foreach ($rel in $touched) { $null = Backup-RelativePath -BackupDir $backupDir -RelPath $rel }

    try {
        foreach ($item in $changedFiles) {
            $dst = Join-Path $TargetDir $item.Rel
            $parent = Split-Path $dst -Parent
            if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
            Copy-Item -Path $item.Staged -Destination $dst -Force
        }
        $State[$stateKey] = $remoteSha
        $names = ($changedFiles | ForEach-Object { Split-Path $_.Rel -Leaf }) -join ', '
        Write-Log "$($Grp.name) 已更新 $($changedFiles.Count) 个文件: $names" 'OK'
        Add-SummaryItem $Grp.name "更新 $($changedFiles.Count) 文件" $names
    } catch {
        Restore-FromBackup -BackupDir $backupDir -RelPaths $touched
        throw
    }
}

# ================= 交互菜单 =================
function Show-Menu {
    Write-Host ''
    Write-Host '请选择操作 (5 秒无按键自动执行 [1]):' -ForegroundColor Cyan
    Write-Host '  [1] 全部更新 (MPV 主程序 + yt-dlp + 上游脚本)' -ForegroundColor White
    Write-Host '  [2] 仅更新主程序与 yt-dlp' -ForegroundColor White
    Write-Host '  [3] 仅更新上游脚本与插件' -ForegroundColor White
    Write-Host '  [4] 仅检查版本 (不修改任何本地文件)' -ForegroundColor White
    Write-Host '  [Q] 退出' -ForegroundColor DarkGray
    Write-Host '请输入选项 [1/2/3/4/Q]: ' -ForegroundColor Cyan -NoNewline

    $deadline = (Get-Date).AddSeconds(5)
    while ([System.Console]::KeyAvailable) { $null = [System.Console]::ReadKey($true) }
    while (-not [System.Console]::KeyAvailable) {
        if ((Get-Date) -ge $deadline) {
            Write-Host '1 (自动)' -ForegroundColor Gray
            return 'all'
        }
        Start-Sleep -Milliseconds 100
    }
    $k = ([System.Console]::ReadKey($true)).KeyChar.ToString().ToUpper()
    Write-Host $k -ForegroundColor Gray
    switch ($k) {
        '1' { return 'all' }
        '2' { return 'core' }
        '3' { return 'scripts' }
        '4' { return 'check' }
        'Q' { return 'quit' }
        default { return 'all' }
    }
}

# ================= 主流程 =================
Write-Host '================================================' -ForegroundColor Magenta
Write-Host '       MPV 高鲁棒性一键更新工具 v2.0            ' -ForegroundColor Magenta
Write-Host '================================================' -ForegroundColor Magenta
Write-Log "目标目录: $TargetDir" 'INFO'

if (-not (Test-Path $ManifestPath)) {
    throw "未找到更新清单文件: $ManifestPath"
}

$manifest = Read-JsonFile $ManifestPath
$localCfg = Read-JsonFile $LocalCfgPath
if ($localCfg) {
    if ($localCfg.mpvRepo)     { $manifest.mpv.repo = $localCfg.mpvRepo }
    if ($localCfg.mpvArch)     { $manifest.mpv.arch = $localCfg.mpvArch }
    if ($localCfg.githubToken) { $script:GitHubToken = $localCfg.githubToken }
    if ($localCfg.githubProxy) { $script:GitHubProxy = $localCfg.githubProxy }
    if ($localCfg.httpProxy)   { $script:HttpProxy = $localCfg.httpProxy }
}

if ($Mode -eq 'menu') {
    if ($NonInteractive) { $Mode = 'all' }
    else { $Mode = Show-Menu }
}
if ($Mode -eq 'quit') {
    Write-Log '用户退出。' 'INFO'
    exit 0
}

$checkOnly = ($Mode -eq 'check')
$state = ConvertTo-Hashtable (Read-JsonFile $StatePath)
$runStage = Join-Path $StagingRoot ((Get-Date).ToString('yyyyMMdd-HHmmss'))
$hasErrors = $false

try {
    if (-not $checkOnly) {
        Assert-NoLockedProcesses
        New-Item -ItemType Directory -Force -Path $runStage | Out-Null
    }

    if ($Mode -in @('all', 'core', 'check')) {
        try { Update-MpvCore -Manifest $manifest -State $state -CheckOnly $checkOnly -RunStage $runStage }
        catch {
            $hasErrors = $true
            Write-Log "MPV 更新失败: $($_.Exception.Message)" 'ERR'
            Add-SummaryItem 'MPV 主程序' '失败' $_.Exception.Message
        }

        try { Update-YtDlp -Manifest $manifest -State $state -CheckOnly $checkOnly -RunStage $runStage }
        catch {
            $hasErrors = $true
            Write-Log "yt-dlp 更新失败: $($_.Exception.Message)" 'ERR'
            Add-SummaryItem 'yt-dlp' '失败' $_.Exception.Message
        }
    }

    if ($Mode -in @('all', 'scripts', 'check')) {
        foreach ($pkg in $manifest.packages) {
            try { Update-PackageComponent -Pkg $pkg -State $state -CheckOnly $checkOnly -RunStage $runStage }
            catch {
                $hasErrors = $true
                Write-Log "$($pkg.name) 更新失败: $($_.Exception.Message)" 'ERR'
                Add-SummaryItem $pkg.name '失败' $_.Exception.Message
            }
        }
        foreach ($grp in $manifest.rawGroups) {
            try { Update-RawGroup -Grp $grp -State $state -CheckOnly $checkOnly -RunStage $runStage }
            catch {
                $hasErrors = $true
                Write-Log "$($grp.name) 更新失败: $($_.Exception.Message)" 'ERR'
                Add-SummaryItem $grp.name '失败' $_.Exception.Message
            }
        }
    }

    if (-not $checkOnly) {
        $state['last_run'] = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
        Write-JsonFile -Path $StatePath -Object $state
        Prune-OldBackups -Keep ([int]$manifest.keepBackups)
    }
} finally {
    if (Test-Path $runStage) {
        Remove-Item -Path $runStage -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ''
Write-Host '================== 更新结果汇总 ==================' -ForegroundColor Magenta
$script:Summary | Format-Table -AutoSize
Write-Host "详细日志: $LogPath" -ForegroundColor DarkGray
Write-Host '锁定未动: speed-monitor.lua, auto_loudnorm.lua, set_proxy.lua, sub-fonts-dir-auto.lua 及所有 *.conf 配置' -ForegroundColor DarkGray

if ($hasErrors) {
    exit 1
}
if (-not $NonInteractive) {
    Start-Sleep -Seconds 3
}
exit 0
