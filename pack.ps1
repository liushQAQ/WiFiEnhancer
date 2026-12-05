#requires -Version 7.0
<#
.SYNOPSIS
  WiFi增强 / SVPFix 一键打包发版（走 GitHub Actions，两个 workflow 都覆盖）。

.DESCRIPTION
  1) 用 E:\desktop\所有skill\.secrets\github-tokens.json 里 liushQAQ 通道的 token 认证（缺失时回落仓库内 .secrets\）
  2) 可选自动提交 + push（CI 会按 run_number 自动递增版本号）
  3) 触发/等待 Build WiFiEnhancer 与 Build SVPFix
  4) 可选下载产物并按 control 校验版本、架构、载荷
  全程无窗口、无交互；任何一步失败即以非 0 退出并打印原因。

.EXAMPLE
  pwsh pack.ps1 -PlanOnly
  pwsh pack.ps1 -What both -Wait -Download
  pwsh pack.ps1 -What main -NoPush -Wait -Download
#>
[CmdletBinding()]
param(
    [ValidateSet('both', 'main', 'svpfix')]
    [string]$What = 'both',
    [switch]$NoPush,
    [switch]$Wait,
    [switch]$Download,
    [switch]$PlanOnly,
    [string]$Message = '',
    [int]$TimeoutMin = 45
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Root = $PSScriptRoot
$Repo = 'liushQAQ/WiFiEnhancer'
$SecretsFile = 'E:\desktop\所有skill\.secrets\github-tokens.json'
if (-not (Test-Path -LiteralPath $SecretsFile)) { $SecretsFile = Join-Path $Root '.secrets\github-tokens.json' }
$Python = 'C:\Program Files\Python313\python.exe'
if (-not (Test-Path -LiteralPath $Python)) { $Python = (Get-Command python.exe).Source }

function Find-Gh {
    $candidates = @(
        'C:\Program Files\GitHub CLI\gh.exe',
        "$env:LOCALAPPDATA\Programs\GitHub CLI\gh.exe"
    )
    foreach ($c in $candidates) { if (Test-Path -LiteralPath $c) { return $c } }
    $cmd = Get-Command gh.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw 'gh.exe not found'
}

$Gh = Find-Gh

function Get-Token {
    if (-not (Test-Path -LiteralPath $SecretsFile)) {
        throw "缺少 $SecretsFile（先运行 tools\import_keys_from_credman.ps1 从凭据管理器导入）"
    }
    $rows = Get-Content -LiteralPath $SecretsFile -Raw | ConvertFrom-Json
    $row = $rows | Where-Object { $_.target -eq 'gh:github.com:liushQAQ' } | Select-Object -First 1
    if (-not $row) { throw 'secrets 中没有 liushQAQ 通道' }
    $row.secret
}

$env:GH_TOKEN = Get-Token
$env:GH_PROMPT_DISABLED = '1'
$env:GIT_TERMINAL_PROMPT = '0'

function GhJson([string[]]$GhArgs) {
    $out = & $Gh @GhArgs 2>&1
    if ($LASTEXITCODE -ne 0) { throw ("gh 失败: gh " + ($GhArgs -join ' ') + "`n" + ($out -join "`n")) }
    ($out -join "`n") | ConvertFrom-Json
}

# ---------- 预检 ----------
$me = (& $Gh api user --jq '.login' 2>&1 | Out-String).Trim()
if ($me -ne 'liushQAQ') { throw "token 身份异常: $me" }
$repoInfo = GhJson @('repo', 'view', $Repo, '--json', 'nameWithOwner,defaultBranchRef,viewerPermission')
$branch = (git -C $Root rev-parse --abbrev-ref HEAD).Trim()
$head = (git -C $Root rev-parse HEAD).Trim()
$dirty = @(git -C $Root status --porcelain=v1)

if ($PlanOnly) {
    Write-Host "token 身份   : $me"
    Write-Host "仓库         : $($repoInfo.nameWithOwner)  权限=$($repoInfo.viewerPermission)  默认分支=$($repoInfo.defaultBranchRef.name)"
    Write-Host "当前分支     : $branch  HEAD=$($head.Substring(0,7))"
    Write-Host "工作区改动   : $($dirty.Count) 项"
    $wf = GhJson @('workflow', 'list', '--repo', $Repo, '--json', 'name,path,state')
    $wf | ForEach-Object { Write-Host ("workflow     : {0}  {1}  [{2}]" -f $_.name, $_.path, $_.state) }
    Write-Host "Python       : $Python"
    exit 0
}

if ($dirty.Count -gt 0 -and -not $NoPush) {
    $msg = if ($Message) { $Message } else { 'build: 打包发版 ' + (Get-Date -Format 'yyyy-MM-dd HH:mm') }
    git -C $Root add -A
    git -C $Root commit -m $msg | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'git commit 失败' }
    Write-Host "已提交: $msg"
}

$startedAt = (Get-Date).ToUniversalTime()

if (-not $NoPush) {
    git -C $Root push origin HEAD 2>&1 | ForEach-Object { Write-Host $_ }
    if ($LASTEXITCODE -ne 0) { throw 'git push 失败' }
    Write-Host '已推送，等待 CI 接单'
    Start-Sleep -Seconds 8
}

# ---------- 触发（push 没带起 workflow 时补一次 dispatch） ----------
$targets = switch ($What) {
    'main' { @('Build WiFiEnhancer') }
    'svpfix' { @('Build SVPFix') }
    default { @('Build WiFiEnhancer', 'Build SVPFix') }
}

function Get-Runs {
    GhJson @('run', 'list', '--repo', $Repo, '--limit', '30', '--json',
        'databaseId,name,workflowName,status,conclusion,headSha,createdAt,url')
}

$runs = @(Get-Runs | Where-Object {
        $_.workflowName -in $targets -and
        $_.headSha -eq $head -and
        ([datetime]$_.createdAt).ToUniversalTime() -ge $startedAt.AddMinutes(-2)
    })

foreach ($name in $targets) {
    if (-not ($runs | Where-Object { $_.workflowName -eq $name })) {
        $path = if ($name -eq 'Build WiFiEnhancer') { 'build.yml' } else { 'svpfix.yml' }
        & $Gh workflow run $path --repo $Repo --ref $branch 2>&1 | ForEach-Object { Write-Host $_ }
        Write-Host "已手动触发: $path"
    }
}

Start-Sleep -Seconds 6
$runs = @(Get-Runs | Where-Object {
        $_.workflowName -in $targets -and
        $_.headSha -eq $head -and
        ([datetime]$_.createdAt).ToUniversalTime() -ge $startedAt.AddMinutes(-2)
    })

if ($runs.Count -eq 0) { throw '没有找到本次触发的 run' }
$runs | ForEach-Object { Write-Host ("run: {0}  {1}  {2}" -f $_.workflowName, $_.status, $_.url) }

if (-not $Wait) {
    Write-Host '已触发，未等待（加 -Wait 可等到产出）'
    exit 0
}

# ---------- 等待 ----------
$deadline = (Get-Date).AddMinutes($TimeoutMin)
do {
    Start-Sleep -Seconds 15
    $runs = @(Get-Runs | Where-Object { $_.databaseId -in ($runs.databaseId) })
    $pending = @($runs | Where-Object { $_.status -ne 'completed' })
    Write-Host ("[{0}] 进行中 {1}/{2}" -f (Get-Date -Format 'HH:mm:ss'), $pending.Count, $runs.Count)
} while ($pending.Count -gt 0 -and (Get-Date) -lt $deadline)

$failed = @($runs | Where-Object { $_.conclusion -ne 'success' })
foreach ($r in $runs) {
    Write-Host ("结果: {0}  {1}  {2}" -f $r.workflowName, $r.conclusion, $r.url)
}
if ($failed.Count -gt 0) { throw ("有 {0} 个 run 未成功" -f $failed.Count) }

# ---------- 下载与校验 ----------
$summary = [ordered]@{
    time      = (Get-Date -Format 's')
    repo      = $Repo
    head      = $head
    branch    = $branch
    runs      = $runs | ForEach-Object { [ordered]@{ workflow = $_.workflowName; id = $_.databaseId; url = $_.url } }
    packages  = @()
}

if ($Download) {
    $dest = Join-Path $Root ('packages\' + (Get-Date -Format 'yyyyMMdd-HHmm'))
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    foreach ($r in $runs) {
        & $Gh run download $r.databaseId --repo $Repo --dir (Join-Path $dest $r.workflowName.Replace(' ', '_')) 2>&1 |
            ForEach-Object { Write-Host $_ }
    }
    Get-ChildItem -LiteralPath $dest -Recurse -Filter *.deb | ForEach-Object {
        $json = & $Python (Join-Path $Root 'tools\verify_deb.py') $_.FullName --json
        if ($LASTEXITCODE -ne 0) { throw ("校验失败: " + $_.Name) }
        $info = $json | ConvertFrom-Json
        Write-Host ("包: {0}  {1} v{2}  {3}  {4} B" -f $info.package, $info.name, $info.version, $info.architecture, $info.bytes)
        if ($info.warnings.Count -gt 0) { Write-Host ("  警告: " + ($info.warnings -join '; ')) }
        $summary.packages += $info
    }
    $summary | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $dest 'pack.json') -Encoding utf8NoBOM
    Write-Host "产物目录: $dest"
} else {
    $summary | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $Root 'packages\last-pack.json') -Encoding utf8NoBOM
}
