# ============================================================
# TSIY 自动更新脚本（GitHub Actions 每 6 小时执行一次）
#
# 纯「在线本地包」仓库：仓库里就是解压好的本地包目录树 + 唯一线路接口 TSIY-line.json
#   1) 读上游 IY-CPU/test 的 本地库【ff】.zip 指纹（API sha+体积，失败退化为 raw ETag）
#   2) 变了就下载 → 校验 zip 完整性 → 整包解压覆盖进仓库同名目录/文件（清理上游已删文件）
#      （可选）同时 gh release upload --clobber 覆盖 ff-latest/ff.zip，留一份 zip 兜底
#   3) 清理遗留文件（TSIY.json / TSIY-线路.json / TSIY-line-pkg.json / 天神小屋-自动修链.json）
#   4) 按解压出来的源，重写唯一接口 TSIY-line.json（{"urls":[{url,name}]}，只输出保留清单内的源）
#
# 设计：壳只认一个地址；内容全部落自己仓库，上游删包不受影响，上游换包自动跟进。
# ============================================================
param([string]$RepoRoot)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
}

$Repo      = if ($env:GITHUB_REPOSITORY) { $env:GITHUB_REPOSITORY } else { 'xueyang1985/TSIY' }
$Token     = $env:GITHUB_TOKEN
if (-not $Token) { throw '缺少 GITHUB_TOKEN' }

$UpRepo    = 'IY-CPU/test'
$UpZipName = '本地库【ff】.zip'
$UpRaw     = "https://raw.githubusercontent.com/$UpRepo/main/$([uri]::EscapeDataString($UpZipName))"
$ReleaseTag = 'ff-latest'
$AssetName  = 'ff.zip'   # 附件名只用 ASCII：gh 上传会把中文/符号洗掉，务必与此处保持一致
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
function Get-FirstHeader($resp, [string]$name) {
    $v = $resp.Headers[$name]
    if ($v -is [array]) { return ($v | Select-Object -First 1) }
    return $v
}

# ---------- GitHub API（带超时与重试，避免单次卡死拖满整轮） ----------
$ApiBase = 'https://api.github.com'
$ApiH = @{ Authorization = "Bearer $Token"; 'User-Agent' = 'TSIY-sync'; Accept = 'application/vnd.github+json' }
function Api-Try([string]$Path, [int]$Tries = 3) {
    for ($i = 1; $i -le $Tries; $i++) {
        try { return Invoke-RestMethod -Uri "$ApiBase/$Path" -Headers $ApiH -TimeoutSec 20 }
        catch {
            Write-Host "[API] $Path 第 $i 次失败：$($_.Exception.Message)"
            Start-Sleep -Seconds (2 * $i)
        }
    }
    return $null
}

# ---------- gh 可执行文件（只用它的 release upload） ----------
$script:Gh = $null
function Get-Gh {
    if ($script:Gh) { return $script:Gh }
    $c = Get-Command gh -ErrorAction SilentlyContinue
    if ($c) { $script:Gh = $c.Source; return $script:Gh }
    if ($env:GH_BIN -and (Test-Path $env:GH_BIN)) { $script:Gh = $env:GH_BIN; return $script:Gh }
    throw '找不到 gh 可执行文件'
}

# ---------- 轻量连通性探测 ----------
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
            if ($code -eq 403 -or $code -eq 405 -or $code -eq 429) { continue }
            return $false
        } catch { }
    }
    return $null
}

# ================= 1. 上游指纹 =================
$upSha = $null; $upSize = $null
$c = Api-Try "repos/$UpRepo/contents/$([uri]::EscapeDataString($UpZipName))"
if ($c -and $c.sha) { $upSha = "$($c.sha)"; $upSize = [int64]$c.size }
if (-not $upSha) {
    Write-Host '[上游] API 取指纹失败，改用 raw ETag'
    for ($i = 1; $i -le 3; $i++) {
        try {
            $h  = Invoke-WebRequest -Uri $UpRaw -Method Head -TimeoutSec 30 -UseBasicParsing
            $et = Get-FirstHeader $h 'ETag'
            $cl = Get-FirstHeader $h 'Content-Length'
            if ($et) { $upSha = ($et -replace 'W/"', '' -replace '"', ''); $upSize = [int64]$cl; break }
        } catch { Start-Sleep -Seconds 3 }
    }
}
if (-not $upSha) { throw '上游指纹读取失败（可能删包或网络异常），本次不改动接口' }
Write-Host "[上游] sha=$($upSha.Substring(0,[Math]::Min(12,$upSha.Length)))… size=$upSize"

$upDate = $null
$cm = Api-Try "repos/$UpRepo/commits?path=$([uri]::EscapeDataString($UpZipName))&per_page=1" 2
if ($cm -and $cm.Count -gt 0) { $upDate = ([datetime]$cm[0].commit.committer.date).ToUniversalTime().AddHours(8) }
$dateTag = if ($upDate) { $upDate.ToString('MM-dd') } else { '未知' }

$prevSha = $null
if (Test-Path $StateFile) {
    $st = [IO.File]::ReadAllText($StateFile, [Text.Encoding]::UTF8)
    if ($st -match 'sha=([0-9a-zA-Z]{6,})') { $prevSha = $Matches[1] }
}

# ================= 2. Release / 附件 =================
$rel = Api-Try "repos/$Repo/releases/tags/$ReleaseTag" 1
$relId = if ($rel -and $rel.id) { "$($rel.id)" } else { $null }
if (-not $relId) {
    Write-Host "[Release] 不存在，创建 tag=$ReleaseTag"
    $body = @{
        tag_name         = $ReleaseTag
        name             = '本地库【ff】·在线更新'
        body             = '由 GitHub Actions 自动同步上游 IY-CPU/test 的 本地库【ff】.zip。tag 与附件名固定不变，上游换包时同名覆盖，下载地址始终是 …/releases/download/ff-latest/本地库【ff】.zip'
        target_commitish = 'main'
    } | ConvertTo-Json -Compress
    try {
        $rel = Invoke-RestMethod -Uri "$ApiBase/repos/$Repo/releases" -Method Post -Headers $ApiH `
            -Body ([Text.Encoding]::UTF8.GetBytes($body)) -ContentType 'application/json; charset=utf-8' -TimeoutSec 30
        $relId = "$($rel.id)"
    } catch { throw "创建 Release 失败：$($_.Exception.Message)" }
}
Write-Host "[Release] id=$relId"

$assets = Api-Try "repos/$Repo/releases/$relId/assets"
$curAsset = $null
foreach ($a in $assets) { if ($a.name -eq $AssetName) { $curAsset = $a } }
Write-Host "[Release] 现有附件: $(if($curAsset){"$($curAsset.size) 字节 / $($curAsset.state)"}else{'无'})"

$needUpload = -not ($curAsset -and $prevSha -eq $upSha -and [int64]$curAsset.size -eq $upSize)

if ($needUpload) {
    # 附件名取文件名，所以先用目标文件名存到临时目录，保证上传后的附件名就是 本地库【ff】.zip
    $tmpDir = Join-Path ([IO.Path]::GetTempPath()) ('ffp_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
    $tmpZip = Join-Path $tmpDir $AssetName
    Write-Host "[下载] 上游 zip（$([math]::Round($upSize/1MB,1)) MiB）…"
    Invoke-WebRequest -Uri $UpRaw -OutFile $tmpZip -TimeoutSec 900
    $gotSize = (Get-Item $tmpZip).Length
    if ($gotSize -ne $upSize) { throw "下载体积不符：期望 $upSize，实际 $gotSize" }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $z = [IO.Compression.ZipFile]::OpenRead($tmpZip)
    $entryCount = $z.Entries.Count
    $z.Dispose()
    if ($entryCount -lt 50) { throw "zip 校验异常：条目只有 $entryCount 个" }
    Write-Host "[校验] zip 完整，条目 $entryCount 个"

    $gh = Get-Gh
    Write-Host "[上传] gh release upload --clobber（同名覆盖，URL 不变）"
    & $gh release upload $ReleaseTag $tmpZip --repo $Repo --clobber 2>&1 | ForEach-Object { Write-Host "  $_" }

    $okSize = $false
    for ($i = 1; $i -le 6; $i++) {
        Start-Sleep -Seconds 5
        $as2 = Api-Try "repos/$Repo/releases/$relId/assets" 2
        $a2 = $null
        foreach ($a in $as2) { if ($a.name -eq $AssetName) { $a2 = $a } }
        if ($a2 -and [int64]$a2.size -eq $upSize -and $a2.state -eq 'uploaded') { $okSize = $true; break }
    }
    if (-not $okSize) { throw '上传后校验失败：附件体积或状态不符' }

    # 临时 zip 先留着，紧接着的解压镜像要复用，别重复下 40MB
    $script:zipReuse   = $tmpZip
    $script:zipTmpDir  = $tmpDir

    $syncedAt = (Get-Date).ToUniversalTime().AddHours(8).ToString('yyyy-MM-dd HH:mm')
    $upDateTxt = if ($upDate) { $upDate.ToString('yyyy-MM-dd HH:mm') } else { 'unknown' }
    Write-Utf8 $StateFile ("sha=$upSha`nsize=$upSize`nupstream_date=$upDateTxt`nsynced_at=$syncedAt`n")
    Write-Host "[同步] 完成，已记录 保活/上游指纹.txt"
} else {
    Write-Host '[同步] 上游未变化，跳过上传'
}

# ================= 2.5 解压镜像：把上游 zip 原样展开进仓库 =================
# 目的：仓库里直接就是解压好的目录树（0本地库【ff】/、TVBoxOSC/、pro/、小虎斑/、f、m），
#       壳可直接远程读取每个源的 api.json，等于"不下载 zip 也能用本地包"，且上游换包自动覆盖。
$ManifestFile = Join-Path $RepoRoot '保活/本地包清单.txt'
$needExtract  = ($upSha -ne $prevSha) -or (-not (Test-Path $ManifestFile))
if ($needExtract) {
    Write-Host '[解压] 开始把上游 zip 展开进仓库…'
    $zipSrc = $script:zipReuse
    if (-not ($zipSrc -and (Test-Path -LiteralPath $zipSrc))) {
        $zipSrc = Join-Path ([IO.Path]::GetTempPath()) ('ffx_' + [guid]::NewGuid().ToString('N') + '.zip')
        Write-Host '[解压] 复用不到临时 zip，重新下载…'
        Invoke-WebRequest -Uri $UpRaw -OutFile $zipSrc -TimeoutSec 900
    }
    $exDir = Join-Path ([IO.Path]::GetTempPath()) ('ffx_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $exDir -Force | Out-Null
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($zipSrc, $exDir, [Text.Encoding]::UTF8)

    $newRel = New-Object System.Collections.Generic.List[string]
    $copied = 0
    foreach ($f in (Get-ChildItem -LiteralPath $exDir -Recurse -File -Force)) {
        $rel = $f.FullName.Substring($exDir.Length).TrimStart('\', '/') -replace '\\', '/'
        $newRel.Add($rel)
        $dst = Join-Path $RepoRoot ($rel -replace '/', '\')
        $parent = Split-Path $dst -Parent
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        Copy-Item -LiteralPath $f.FullName -Destination $dst -Force
        $copied++
    }

    # 只删"上次清单里有、这次没有"的文件，绝不碰 README/sync/.github/保活 等自有文件
    $removed = 0
    if (Test-Path $ManifestFile) {
        foreach ($p in ((Get-Content $ManifestFile -Encoding UTF8) | Where-Object { $_ })) {
            if (-not $newRel.Contains($p)) {
                $full = Join-Path $RepoRoot ($p -replace '/', '\')
                if (Test-Path -LiteralPath $full) { Remove-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue; $removed++ }
            }
        }
    }
    Write-Utf8 $ManifestFile ((($newRel | Sort-Object) -join "`n") + "`n")
    Write-Host "[解压] 完成：展开 $copied 个文件，清理上游已删文件 $removed 个，清单已写入 保活/本地包清单.txt"
    Remove-Item $exDir -Recurse -Force -ErrorAction SilentlyContinue
    if (-not $script:zipReuse -and (Test-Path -LiteralPath $zipSrc)) { Remove-Item -LiteralPath $zipSrc -Force -ErrorAction SilentlyContinue }
} else {
    Write-Host '[解压] 上游未变化且清单齐全，跳过展开'
}
if ($script:zipTmpDir) { Remove-Item $script:zipTmpDir -Recurse -Force -ErrorAction SilentlyContinue }

# ================= 3. 清理遗留文件（仓库只保留「在线本地包 + 唯一线路接口」） =================
# 已废弃并永久移除：
#   TSIY.json              多仓数组格式，本类壳不认（报"接口无效，请更换接口"）
#   TSIY-线路.json          中文名副本，壳不会 URL 编码，用不上
#   TSIY-line-pkg.json      zip 线路，选中即 MalformedJsonException「配置取得失败」
#   天神小屋-自动修链.json   外部源，与"本地包在线更新"无关
$obsolete = @('TSIY.json', 'TSIY-线路.json', 'TSIY-line-pkg.json', '天神小屋-自动修链.json')
foreach ($o in $obsolete) {
    $p = Join-Path $RepoRoot $o
    if (Test-Path -LiteralPath $p) {
        Remove-Item -LiteralPath $p -Force
        Write-Host "[清理] 已删除遗留文件 $o"
    }
}

# ================= 3.1 生成线路文件（天神仓 / 天神IY 系壳认的 {"urls":[{url,name}]} 格式） =================
# 关键经验（2026-12-24 实测）：
#   1) 这类壳的「配置地址」只吃对象形 {"urls":[...]}，喂多仓数组 [{name,list}] 会报「接口无效，请更换接口」
#   2) 线路里**绝不能放 .zip**：壳会把选中的线路当 JSON 配置去解析，zip 直接抛
#      Gson MalformedJsonException → 「配置取得失败」。zip 只能走壳自己的本地包/推送入口。

# 3.1.1 纯 JSON 线路（能直接当点播配置用）——配置地址填这个
function ConvertTo-UrlPath([string]$rel) {
    (($rel -split '/') | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
}
$rawRepo = "https://raw.githubusercontent.com/$Repo/refs/heads/main"

# 3.1.1 源自动发现 —— 上游新增/删除源，线路自动多一条/少一条，不用改脚本
# 判定规则（2026-12-24 依据真实目录结构定）：
#   源入口文件只认 api.json / tvbox.json / demo.json 三个名字，
#   且必须是 顶层目录/文件 或 顶层目录/子目录/文件（深度 2~3），
#   且父目录不能叫 json/lib/js/XBPQ/XYQHiker/html/xb/vox_webhome（那些是单站碎片清单，不是源），
#   且能被严格 JSON 解析出非空 sites 数组（≥5 条才算源）。
#   同一显示名只保留站点数最多的那个文件。
$badDirs = @('json', 'lib', 'js', 'XBPQ', 'XYQHiker', 'html', 'xb', 'vox_webhome', '.github', 'sync', '保活')
# 故意不自动收编的文件：上游 缘起【天神IY】/api.json 前面挂 197KB 防扒注释，壳的 Gson 可能解析失败，
# 统一改用本仓留存的干净版 天神IY-单仓-1219.json
$skipPaths = @('0本地库【ff】/缘起【天神IY】/api.json')
$srcNames = @('api.json', 'tvbox.json', 'demo.json')
$aliasMap = @{ 'TVBoxOSC' = '本地【潇洒】'; 'pro' = '本地【vox】'; '小虎斑' = '本地【小虎斑】' }

function Get-SiteCount([string]$full) {
    try {
        $j = [IO.File]::ReadAllText($full, [Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
    } catch { return -1 }
    if ($null -eq $j) { return -1 }
    if ($j -is [array]) { return -1 }
    if (-not ($j.PSObject.Properties.Name -contains 'sites')) { return -1 }
    $n = 0
    foreach ($s in @($j.sites)) { if ($s -and $s.api) { $n++ } }
    return $n
}

$discovered = @{}   # 相对路径 → @{n=显示名; sites=站点数}
foreach ($f in (Get-ChildItem -LiteralPath $RepoRoot -Recurse -File -Filter '*.json' -ErrorAction SilentlyContinue)) {
    $rel = $f.FullName.Substring($RepoRoot.Length + 1).Replace('\', '/')
    $leaf = $f.Name
    if ($srcNames -notcontains $leaf) { continue }
    if ($skipPaths -contains $rel) { continue }
    $seg = $rel -split '/'
    if ($seg.Count -lt 2 -or $seg.Count -gt 3) { continue }
    $hitBad = $false
    for ($k = 0; $k -lt $seg.Count - 1; $k++) { if ($badDirs -contains $seg[$k]) { $hitBad = $true; break } }
    if ($hitBad) { continue }
    $sites = Get-SiteCount $f.FullName
    if ($sites -lt 5) { continue }
    if ($seg.Count -eq 3 -and $seg[0] -eq '0本地库【ff】') { $label = $seg[1] }
    elseif ($aliasMap.ContainsKey($seg[0])) { $label = $aliasMap[$seg[0]] }
    else { $label = $seg[0] }
    if ($discovered.ContainsKey($rel)) { continue }
    # 同显示名去重：留站点数大的
    $dup = $discovered.Keys | Where-Object { $discovered[$_].n -eq $label } | Select-Object -First 1
    if ($dup -and $discovered[$dup].sites -ge $sites) { continue }
    if ($dup) { $discovered.Remove($dup) }
    $discovered[$rel] = @{ n = $label; sites = $sites }
}
Write-Host "[扫描] 自动发现 $($discovered.Count) 个源：$(($discovered.Keys | Sort-Object) -join ' | ')"

# 已知顺序（保持原有编号稳定；文件不在就自动跳过 = 自动下线）
$order = @(
    '天神IY-单仓-1219.json',
    '0本地库【ff】/本地【拾光】/api.json',
    '小虎斑/tvbox/tvbox.json',
    '0本地库【ff】/本地【欧歌】/api.json',
    'TVBoxOSC/tvbox/api.json',
    '0本地库【ff】/本地【摸鱼儿】/api.json',
    '0本地库【ff】/本地【王二小】/api.json',
    'pro/demo.json',
    '0本地库【ff】/本地【天微】/api.json',
    '0本地库【ff】/本地【饭太硬】/api.json',
    '0本地库【ff】/本地【小米】/api.json',
    '0本地库【ff】/本地【肥猫】/api.json',
    '0本地库【ff】/本地【少儿教育】/api.json',
    '0本地库【ff】/本地【戏曲音乐】/api.json'
)

$ordered = @()
foreach ($p in $order) {
    if ($p -eq '天神IY-单仓-1219.json') {
        # 上游那份 api.json 带 197KB 防扒注释，用本仓留存的干净版
        $sites = Get-SiteCount (Join-Path $RepoRoot $p)
        if ($sites -ge 5) { $ordered += @{ p = $p; n = '缘起【天神IY】'; sites = $sites } }
        else { Write-Host "[警告] $p 不可用（解析失败或站点不足），该源已从线路剔除" }
        continue
    }
    if ($discovered.ContainsKey($p)) { $ordered += @{ p = $p; n = $discovered[$p].n; sites = $discovered[$p].sites } }
}
# 新增源（不在已知顺序里的）只记录，不自动进线路（用户 2026-12-28 指定只保留 6 条）
$extra = $discovered.Keys | Where-Object { $order -notcontains $_ } | Sort-Object
foreach ($p in $extra) {
    Write-Host "[未启用] 发现新源但不在保留清单，未加入线路：$p（$($discovered[$p].sites) 站）"
}

# 保留清单：只把这几个源输出到接口（改这里就能增减线路，其它一律不进接口）
$keepSet = @(
    '天神IY-单仓-1219.json',                        # 缘起【天神IY】
    '0本地库【ff】/本地【拾光】/api.json',
    '小虎斑/tvbox/tvbox.json',
    '0本地库【ff】/本地【欧歌】/api.json',
    '0本地库【ff】/本地【天微】/api.json',
    '0本地库【ff】/本地【肥猫】/api.json'
)
$ordered = @($ordered | Where-Object { $keepSet -contains $_.p })

$lineItems = @()
$i = 0
foreach ($s in $ordered) {
    $i++
    $u = "https://gh-proxy.com/$rawRepo/" + (ConvertTo-UrlPath $s.p)
    $lineItems += [ordered]@{ url = $u; name = ('{0:D2}. 📀 {1}·{2}站' -f $i, $s.n, $s.sites) }
}

$lineJson = (([ordered]@{ urls = $lineItems }) | ConvertTo-Json -Depth 20 -EscapeHandling Default) + "`n"
$full = Join-Path $RepoRoot 'TSIY-line.json'
$old  = if (Test-Path $full) { [IO.File]::ReadAllText($full, [Text.Encoding]::UTF8) } else { '' }
if ($old) {
    try {
        $oldNames = @((($old | ConvertFrom-Json)).urls) | ForEach-Object { $_.url }
        $newNames = @($lineItems) | ForEach-Object { $_.url }
        $gone = @($oldNames | Where-Object { $newNames -notcontains $_ })
        if ($gone.Count -gt 0) { Write-Host "[下线] 已从线路移除：$($gone -join ' | ')" }
    } catch { }
}
if ($lineJson -cne $old) { Write-Utf8 $full $lineJson; Write-Host "[写入] TSIY-line.json 已更新（$($lineItems.Count) 条线路，唯一接口）" }
else { Write-Host "[跳过] TSIY-line.json 无变化（$($lineItems.Count) 条）" }

Write-Host '[完成]'
