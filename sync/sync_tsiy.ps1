# ============================================================
# TSIY 自动更新脚本（GitHub Actions 每 6 小时执行一次）
#   1) 探测上游 本地库【ff】.zip 三条线路的健康度与体积，写回 TSIY.json 对应条目
#   2) 拉取 IY-CPU/IY 的 天神小屋.json，把已失效的 ghfast.top 线路换成 gh-proxy.com，
#      输出 天神小屋-自动修链.json
# 设计要点：上游 zip 地址固定不变，作者一换包，用户重新下载即为最新 —— 这才是真正的
#          "在线更新"；本脚本只负责让版本标签、线路状态、天神小屋镜像保持新鲜。
# ============================================================
param([string]$RepoRoot)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
}

$UpZip = 'https://raw.githubusercontent.com/IY-CPU/test/main/本地库【ff】.zip'
$UpXw  = 'https://raw.githubusercontent.com/IY-CPU/IY/main/天神小屋.json'
$UpZipName = '本地库【ff】.zip'

$Mirrors = [ordered]@{
    'gh-proxy.com' = "https://gh-proxy.com/$UpZip"
    'gh-proxy.org' = "https://gh-proxy.org/$UpZip"
    'wget.la'      = "https://wget.la/$UpZip"
}

$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-Utf8([string]$Path, [string]$Text) {
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [IO.File]::WriteAllText($Path, $Text, $Utf8NoBom)
}

function Get-FirstHeader($resp, [string]$name) {
    $v = $resp.Headers[$name]
    if ($v -is [array]) { return ($v | Select-Object -First 1) }
    return $v
}

# 用 Range 请求只取 1KB，既能判断线路死活，又能从 Content-Range 读到真实体积
function Test-Mirror {
    param([string]$Url)
    try {
        $r  = Invoke-WebRequest -Uri $Url -Headers @{ Range = 'bytes=0-1023' } -TimeoutSec 60 -UseBasicParsing
        $cr = Get-FirstHeader $r 'Content-Range'
        $size = $null
        if ($cr -and ("$cr" -match '/(\d+)\s*$')) { $size = [int64]$Matches[1] }
        if (-not $size) {
            $cl = Get-FirstHeader $r 'Content-Length'
            if ($cl) { $size = [int64]$cl }
        }
        return [pscustomobject]@{ Ok = $true; Size = $size }
    } catch {
        return [pscustomobject]@{ Ok = $false; Size = $null }
    }
}

# 轻量连通性探测：只读响应头不下载正文，HEAD 被拒时回落 GET
$script:HttpClient = $null
function Test-Link {
    param([string]$Url)
    if (-not $script:HttpClient) {
        $script:HttpClient = [System.Net.Http.HttpClient]::new()
        $script:HttpClient.Timeout = [TimeSpan]::FromSeconds(20)
        $script:HttpClient.DefaultRequestHeaders.UserAgent.ParseAdd('Mozilla/5.0 TSIY-sync')
    }
    foreach ($m in @([System.Net.Http.HttpMethod]::Head, [System.Net.Http.HttpMethod]::Get)) {
        try {
            $req  = [System.Net.Http.HttpRequestMessage]::new($m, $Url)
            $resp = $script:HttpClient.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
            $code = [int]$resp.StatusCode
            $resp.Dispose()
            if ($code -ge 200 -and $code -lt 300) { return $true }
            if ($code -eq 403 -or $code -eq 405 -or $code -eq 429) { continue }  # 换一种方法再试
            return $false
        } catch { }
    }
    return $null   # 无法判定，不写状态
}

# 上游最后一次改动时间（优先走 API，失败退化为 zip 的 Last-Modified）
function Get-UpstreamDate {
    $headers = @{ 'User-Agent' = 'TSIY-sync' }
    if ($env:GITHUB_TOKEN) { $headers['Authorization'] = "Bearer $($env:GITHUB_TOKEN)" }
    try {
        $api = 'https://api.github.com/repos/IY-CPU/test/commits?path=' + [uri]::EscapeDataString($UpZipName) + '&per_page=1'
        $res = Invoke-RestMethod -Uri $api -Headers $headers -TimeoutSec 60
        if ($res -and $res.Count -gt 0) {
            $utc = [datetime]$res[0].commit.committer.date
            return $utc.ToUniversalTime().AddHours(8)
        }
    } catch { }
    try {
        $r = Invoke-WebRequest -Uri ($Mirrors['gh-proxy.com']) -Method Head -TimeoutSec 45 -UseBasicParsing
        $lm = Get-FirstHeader $r 'Last-Modified'
        if ($lm) { return ([datetime]$lm).AddHours(8) }
    } catch { }
    return $null
}

# ---------------- 1. 探测三条线路 ----------------
$probe = @{}
foreach ($name in $Mirrors.Keys) {
    $probe[$name] = Test-Mirror -Url $Mirrors[$name]
    $st = if ($probe[$name].Ok) { 'OK' } else { 'FAIL' }
    $sz = if ($probe[$name].Size) { $probe[$name].Size } else { '-' }
    Write-Host "[探测] $name -> $st ($sz bytes)"
}

$anyOk = ($probe.Values | Where-Object { $_.Ok }).Count -gt 0
$size  = ($probe.Values | Where-Object { $_.Ok -and $_.Size } | ForEach-Object { $_.Size } | Sort-Object -Descending | Select-Object -First 1)
$sizeMb = if ($size) { [math]::Round($size / 1e6, 2) } else { $null }

$upDate = Get-UpstreamDate
$dateTag = if ($upDate) { $upDate.ToString('MM-dd') } else { '未知' }

# ---------------- 2. 写回 TSIY.json 的版本标签 ----------------
$tsiyPath = Join-Path $RepoRoot 'TSIY.json'
if (Test-Path $tsiyPath) {
    $raw  = [IO.File]::ReadAllText($tsiyPath, [Text.Encoding]::UTF8)
    $obj  = $raw | ConvertFrom-Json
    $changed = $false

    if ($obj -is [array]) {
        foreach ($group in $obj) {
            foreach ($item in $group.list) {
                if ($item.url -and $item.url -match '本地库【ff】\.zip$') {
                    $host_ = ([uri]$item.url).Host
                    $p = $probe[$host_]
                    if ($null -eq $p) { $p = [pscustomobject]@{ Ok = $false; Size = $null } }
                    $ver = if ($p.Ok) {
                        "$sizeMb MB · 上游 $dateTag · 线路正常"
                    } else {
                        "$sizeMb MB · 上游 $dateTag · 本线路不通"
                    }
                    if ($item.version -ne $ver) { $item.version = $ver; $changed = $true }
                    Write-Host "[标签] $($item.name) -> $ver"
                }
            }
        }
    }

    if ($changed) {
        $out = $obj | ConvertTo-Json -Depth 20 -EscapeHandling Default
        Write-Utf8 $tsiyPath ($out + "`n")
        Write-Host '[写入] TSIY.json 已更新'
    } else {
        Write-Host '[跳过] TSIY.json 无变化'
    }
    if (-not $anyOk) { Write-Warning '三条线路全部探测失败：请检查上游是否删包或网络是否异常' }
} else {
    Write-Warning "找不到 $tsiyPath"
}

# ---------------- 3. 天神小屋：拉取 + 修链 ----------------
try {
    $xwText = (Invoke-WebRequest -Uri $UpXw -TimeoutSec 60 -UseBasicParsing).Content
    if ($xwText -is [byte[]]) { $xwText = [Text.Encoding]::UTF8.GetString($xwText) }
    $xw = $xwText | ConvertFrom-Json

    $fixCount = 0
    $alive = 0
    $dead  = 0
    foreach ($group in $xw) {
        foreach ($item in $group.list) {
            # 修链：url 与 icon 都改成 gh-proxy.com
            foreach ($field in @('url', 'icon')) {
                $v = $item.$field
                if ($v -and $v -match '^https?://ghfast\.top') {
                    $item.$field = $v -replace '^https?://ghfast\.top', 'https://gh-proxy.com'
                    $fixCount++
                }
            }
            # 标记可用状态（去掉上一轮留下的标记，保证幂等）
            $base = "$($item.version)" -replace '\s*·\s*(✔ 可用|✖ 已失效)\s*$', ''
            $base = $base.Trim()
            $r = Test-Link -Url $item.url
            if ($r -eq $true) {
                $newVer = if ($base) { "$base · ✔ 可用" } else { '✔ 可用' }
                $item | Add-Member -NotePropertyName version -NotePropertyValue $newVer -Force
                $alive++
            } elseif ($r -eq $false) {
                $newVer = if ($base) { "$base · ✖ 已失效" } else { '✖ 已失效' }
                $item | Add-Member -NotePropertyName version -NotePropertyValue $newVer -Force
                $dead++
            } elseif ($base) {
                $item | Add-Member -NotePropertyName version -NotePropertyValue $base -Force
            }
        }
    }
    # 备注：ghfast.top 已失效，统一改走 gh-proxy.com；wget.la 作为备用线路保持不变
    $outPath = Join-Path $RepoRoot '天神小屋-自动修链.json'
    $xwOut = $xw | ConvertTo-Json -Depth 20 -EscapeHandling Default
    Write-Utf8 $outPath ($xwOut + "`n")
    Write-Host "[修链] 天神小屋 分类 $($xw.Count) 个，替换 ghfast.top 链接 $fixCount 处；探测结果：可用 $alive 条 / 失效 $dead 条"
} catch {
    Write-Warning "天神小屋 拉取/处理失败：$($_.Exception.Message)"
}

Write-Host '[完成]'
