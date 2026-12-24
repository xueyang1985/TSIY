# ============================================================
# TSIY 自动更新脚本（GitHub Actions 每 6 小时执行一次）
#
# A 方案：整包自托管
#   1) 检查上游 IY-CPU/test 的 本地库【ff】.zip 指纹（sha + 体积）
#   2) 与上次同步记录对比：变了 / 本地 Release 还没有这个包 → 下载 → 校验 zip 完整性
#      → 删旧附件 → 以同名重传（URL 固定在 …/releases/download/ff-latest/本地库【ff】.zip）
#   3) 按 3 条代理线路探测结果，重新生成 TSIY.json（多仓：本地库【ff】× 3 线路 + 2 个在线接口）
#   4) 拉取 天神小屋.json，ghfast.top 全部换成 gh-proxy.com，逐条标可用状态
#
# 这样接口内容完全在自己仓库，上游删包也不影响；上游换包时又会被自动跟进。
# ============================================================
param([string]$RepoRoot)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
}

$Repo = if ($env:GITHUB_REPOSITORY) { $env:GITHUB_REPOSITORY } else { 'xueyang1985/TSIY' }
$UpRepo    = 'IY-CPU/test'
$UpZipName = '本地库【ff】.zip'
$UpRaw     = "https://raw.githubusercontent.com/$UpRepo/main/$UpZipName"
$UpXw      = 'https://raw.githubusercontent.com/IY-CPU/IY/main/天神小屋.json'

$ReleaseTag = 'ff-latest'
$AssetName  = $UpZipName
$AssetUrl   = "https://github.com/$Repo/releases/download/$ReleaseTag/$AssetName"
$StateFile  = Join-Path $RepoRoot '保活/上游指纹.txt'

$Mirrors = [ordered]@{
    'gh-proxy.com' = "https://gh-proxy.com/$AssetUrl"
    'gh-proxy.org' = "https://gh-proxy.org/$AssetUrl"
    'wget.la'      = "https://wget.la/$AssetUrl"
}

$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
function Write-Utf8([string]$Path, [string]$Text) {
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [IO.File]::WriteAllText($Path, $Text, $Utf8NoBom)
}

# ---------- gh 可执行文件定位 ----------
$script:Gh = $null
function Get-Gh {
    if ($script:Gh) { return $script:Gh }
    $c = Get-Command gh -ErrorAction SilentlyContinue
    if ($c) { $script:Gh = $c.Source; return $script:Gh }
    if ($env:GH_BIN -and (Test-Path $env:GH_BIN)) { $script:Gh = $env:GH_BIN; return $script:Gh }
    throw '找不到 gh 可执行文件（Actions 自带，本地请设置 GH_BIN）'
}

function Get-FirstHeader($resp, [string]$name) {
    $v = $resp.Headers[$name]
    if ($v -is [array]) { return ($v | Select-Object -First 1) }
    return $v
}

# 轻量连通性探测：只读响应头，不下载正文
$script:HttpClient = $null
function Test-Link {
    param([string]$Url)
    if (-not $script:HttpClient) {
        $script:HttpClient = [System.Net.Http.HttpClient]::new()
        $script:HttpClient.Timeout = [TimeSpan]::FromSeconds(25)
        $script:HttpClient.DefaultRequestHeaders.UserAgent.ParseAdd('Mozilla/5.0 TSIY-sync')
    }
    foreach ($m in @([System.Net.Http.HttpMethod]::Head, [System.Net.Http.HttpMethod]::Get)) {
        try {
            $req  = [System.Net.Http.HttpRequestMessage]::new($m, $Url)
            $resp = $script:HttpClient.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
            $code = [int]$resp.StatusCode
            $len  = $resp.Content.Headers.ContentRange
            $resp.Dispose()
            if ($code -ge 200 -and $code -lt 300) { return $true }
            if ($code -eq 403 -or $code -eq 405 -or $code -eq 429) { continue }
            return $false
        } catch { }
    }
    return $null
}

# ================= 1. 上游指纹 =================
$gh = Get-Gh
$upSha = $null; $upSize = $null
try {
    $info = & $gh api "repos/$UpRepo/contents/$([uri]::EscapeDataString($UpZipName))" --jq '"\(.sha) \(.size)"' 2>$null
    if ($info -match '^(\S+)\s+(\d+)$') { $upSha = $Matches[1]; $upSize = [int64]$Matches[2] }
} catch { }
if (-not $upSha) { throw '无法读取上游 zip 指纹（可能已删包或网络异常）' }
Write-Host "[上游] sha=$($upSha.Substring(0,10))… size=$upSize"

$upDate = $null
try {
    $d = & $gh api "repos/$UpRepo/commits?path=$([uri]::EscapeDataString($UpZipName))&per_page=1" --jq '.[0].commit.committer.date' 2>$null
    if ($d) { $upDate = ([datetime]$d).ToUniversalTime().AddHours(8) }
} catch { }
$dateTag = if ($upDate) { $upDate.ToString('MM-dd') } else { '未知' }

$prevSha = $null
if (Test-Path $StateFile) {
    $st = [IO.File]::ReadAllText($StateFile, [Text.Encoding]::UTF8)
    if ($st -match 'sha=([0-9a-f]{6,})') { $prevSha = $Matches[1] }
}

# ================= 2. Release / 附件 =================
$relId = $null
try {
    $r = & $gh api "repos/$Repo/releases/tags/$ReleaseTag" --jq '.id' 2>$null
    if ("$r" -match '^\d+$') { $relId = "$r".Trim() }
} catch { $relId = $null }
if (-not $relId) {
    Write-Host "[Release] 不存在，创建 tag=$ReleaseTag"
    $body = '{"tag_name":"' + $ReleaseTag + '","name":"本地库【ff】·在线更新","body":"由 GitHub Actions 自动同步上游 IY-CPU/test 的 本地库【ff】.zip。附件名与 tag 固定不变，上游换包时自动覆盖，下载地址始终是 …/releases/download/ff-latest/本地库【ff】.zip","target_commitish":"main"}'
    $tmpBody = Join-Path ([IO.Path]::GetTempPath()) 'rel.json'
    [IO.File]::WriteAllText($tmpBody, $body, $Utf8NoBom)
    $created = & $gh api --method POST "repos/$Repo/releases" --input $tmpBody --jq '.id' 2>&1
    Remove-Item $tmpBody -Force -ErrorAction SilentlyContinue
    if ("$created" -match '(\d+)') {
        $relId = $Matches[1]
    } else {
        throw "创建 Release 失败：$created"
    }
}

$relId = "$relId".Trim()
$assets = @()
try {
    $assets = & $gh api "repos/$Repo/releases/$relId/assets" --jq '.[] | "\(.id)|\(.name)|\(.size)"' 2>$null
} catch { }
$curAsset = $null
foreach ($a in $assets) {
    $p = "$a" -split '\|'
    if ($p.Count -eq 3 -and $p[1] -eq $AssetName) { $curAsset = [pscustomobject]@{ Id = $p[0]; Size = [int64]$p[2] } }
}
Write-Host "[Release] id=$relId  现有附件: $(if($curAsset){"$($curAsset.Size) 字节"}else{'无'})"

$needUpload = $true
if ($curAsset -and $prevSha -eq $upSha -and $curAsset.Size -eq $upSize) { $needUpload = $false }

if ($needUpload) {
    $tmpZip = Join-Path ([IO.Path]::GetTempPath()) 'ff_localpack.zip'
    Write-Host "[下载] 上游 zip（约 $([math]::Round($upSize/1MB,1)) MB）…"
    Invoke-WebRequest -Uri $UpRaw -OutFile $tmpZip -TimeoutSec 900

    $gotSize = (Get-Item $tmpZip).Length
    if ($gotSize -ne $upSize) { throw "下载体积不符：期望 $upSize，实际 $gotSize" }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $z = [IO.Compression.ZipFile]::OpenRead($tmpZip)
    $entryCount = $z.Entries.Count
    $z.Dispose()
    if ($entryCount -lt 50) { throw "zip 校验异常：条目只有 $entryCount 个" }
    Write-Host "[校验] zip 完整，条目 $entryCount 个"

    if ($curAsset) {
        Write-Host "[附件] 删除旧附件 id=$($curAsset.Id)"
        & $gh api --method DELETE "repos/$Repo/releases/assets/$($curAsset.Id)" | Out-Null
    }
    Write-Host "[上传] 以同名重传，URL 保持 $AssetUrl"
    $uploaded = & $gh api --method POST -H "Content-Type: application/zip" --input $tmpZip "repos/$Repo/releases/$relId/assets?name=$([uri]::EscapeDataString($AssetName))" --jq '.size' 2>&1
    if ("$uploaded".Trim() -ne "$upSize") { throw "上传失败或体积不符：$uploaded" }
    Remove-Item $tmpZip -Force -ErrorAction SilentlyContinue

    Write-Utf8 $StateFile ("sha=$upSha`nsize=$upSize`nupstream_date=" + ($(if($upDate){$upDate.ToString('yyyy-MM-dd HH:mm')}else{'unknown'})) + "`nsynced_at=" + (Get-Date).ToUniversalTime().AddHours(8).ToString('yyyy-MM-dd HH:mm') + "`n")
    Write-Host "[同步] 已完成，记录写入 保活/上游指纹.txt"
} else {
    Write-Host "[同步] 上游未变化，跳过上传"
}

# ================= 3. 生成 TSIY.json（多仓） =================
$sizeMb = [math]::Round($upSize / 1e6, 2)
$iconUrl = "https://gh-proxy.com/https://raw.githubusercontent.com/$Repo/refs/heads/main/logo.png"

$list1 = @()
foreach ($name in $Mirrors.Keys) {
    $ok = Test-Link -Url $Mirrors[$name]
    $stateTxt = if ($ok -eq $true) { '线路正常' } elseif ($ok -eq $false) { '本线路不通' } else { '状态未知' }
    $list1 += [ordered]@{
        name    = "本地库【ff】·$name"
        url     = $Mirrors[$name]
        icon    = $iconUrl
        version = "$sizeMb MB · 上游 $dateTag · $stateTxt"
    }
    Write-Host "[探测] $name -> $stateTxt"
}

$tsiy = @(
    [ordered]@{ name = '📦 在线更新本地包（已自托管，不依赖上游）'; list = $list1 },
    [ordered]@{
        name = '🌐 在线接口（无需下载，直接加载）'
        list = @(
            [ordered]@{
                name    = '天神IY·1219 单仓（本仓留存版）'
                url     = "https://gh-proxy.com/https://raw.githubusercontent.com/$Repo/refs/heads/main/天神IY-单仓-1219.json"
                icon    = $iconUrl
                version = '98 站点 · 静态快照'
            },
            [ordered]@{
                name    = '天神小屋·多仓（自动修链版）'
                url     = "https://gh-proxy.com/https://raw.githubusercontent.com/$Repo/refs/heads/main/天神小屋-自动修链.json"
                icon    = $iconUrl
                version = '4 分类 · 每 6 小时同步'
            }
        )
    }
)

$tsiyPath = Join-Path $RepoRoot 'TSIY.json'
$newJson  = ($tsiy | ConvertTo-Json -Depth 20 -EscapeHandling Default) + "`n"
$oldJson  = if (Test-Path $tsiyPath) { [IO.File]::ReadAllText($tsiyPath, [Text.Encoding]::UTF8) } else { '' }
if ($newJson -cne $oldJson) {
    Write-Utf8 $tsiyPath $newJson
    Write-Host '[写入] TSIY.json 已更新'
} else {
    Write-Host '[跳过] TSIY.json 无变化'
}

# ================= 4. 天神小屋 修链 + 状态 =================
try {
    $xwText = (Invoke-WebRequest -Uri $UpXw -TimeoutSec 60 -UseBasicParsing).Content
    if ($xwText -is [byte[]]) { $xwText = [Text.Encoding]::UTF8.GetString($xwText) }
    $xw = $xwText | ConvertFrom-Json

    $fixCount = 0; $alive = 0; $dead = 0
    foreach ($group in $xw) {
        foreach ($item in $group.list) {
            foreach ($field in @('url', 'icon')) {
                $v = $item.$field
                if ($v -and $v -match '^https?://ghfast\.top') {
                    $item.$field = $v -replace '^https?://ghfast\.top', 'https://gh-proxy.com'
                    $fixCount++
                }
            }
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
    $outPath = Join-Path $RepoRoot '天神小屋-自动修链.json'
    $xwOut = ($xw | ConvertTo-Json -Depth 20 -EscapeHandling Default) + "`n"
    if (-not (Test-Path $outPath) -or ([IO.File]::ReadAllText($outPath, [Text.Encoding]::UTF8) -cne $xwOut)) {
        Write-Utf8 $outPath $xwOut
        Write-Host "[修链] 已更新；替换 ghfast 链接 $fixCount 处，可用 $alive 条 / 失效 $dead 条"
    } else {
        Write-Host "[修链] 无变化（可用 $alive / 失效 $dead）"
    }
} catch {
    Write-Warning "天神小屋 拉取/处理失败：$($_.Exception.Message)"
}

Write-Host '[完成]'
