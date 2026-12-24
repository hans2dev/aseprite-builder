<#
.SYNOPSIS
  이 저장소의 GitHub Release에서 Aseprite(Windows x64)를 받아 버전별로 설치하고 갱신합니다.

.DESCRIPTION
  <Root>\current\    사용 중인 버전을 가리키는 정션. 실행 경로는 항상 current\aseprite.exe
  <Root>\versions\   버전별 프로그램 폴더 (예: v1.3.18.7)
  <Root>\user\       설정(aseprite.ini), 확장 등 사용자 데이터

  처음 실행하면 기존 포터블 폴더의 사용자 데이터를 user\로 복사합니다.
  기존 폴더는 수정하거나 지우지 않습니다. 관리자 권한은 필요 없습니다.

.PARAMETER Root
  관리 폴더.
.PARAMETER Version
  설치할 버전 태그(예: v1.3.18.6). 생략하면 최신 릴리스. 이전 버전으로 되돌릴 때도 사용합니다.
.PARAMETER LegacyDir
  처음 한 번 사용자 데이터를 가져올 기존 포터블 폴더.
  생략하면 Root와 같은 위치의 Aseprite-v*-Windows* 중 버전이 가장 높은 폴더.
.PARAMETER Keep
  versions\에 남길 버전 수(기본 2). 사용 중인 버전은 항상 남깁니다.
.PARAMETER NoEnvironment
  사용자 환경 변수 ASEPRITE_USER_FOLDER를 등록하지 않고, 대신 <Root>\aseprite.cmd를 만듭니다.
  Steam판 등 다른 Aseprite를 함께 쓸 때 사용합니다.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\update-aseprite.ps1
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\update-aseprite.ps1 -Version v1.3.18.6
#>
[CmdletBinding()]
param(
    [string]$Root = 'D:\ImageGenTools\_Tools\Aseprite',
    [ValidatePattern('^(v\d+(\.\d+)+)?$')]
    [string]$Version = '',
    [string]$LegacyDir = '',
    [ValidateRange(1, 100)]
    [int]$Keep = 2,
    [switch]$NoEnvironment,
    [string]$Repository = 'hans2dev/aseprite-builder'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # Windows PowerShell 5.1의 다운로드 속도 저하 방지
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$VersionPattern = '^v\d+(\.\d+)+$'
$EnvName = 'ASEPRITE_USER_FOLDER'

function Write-Step([string]$Message) { Write-Host "[+] $Message" }

function Get-CurrentTarget([string]$Path) {
    # 정션이면 대상 경로, 없으면 $null. 일반 폴더면 건드리지 않고 중단합니다.
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $item) { return $null }
    if ($item.LinkType -ne 'Junction') { throw "'$Path'가 정션이 아닌 일반 폴더입니다. 확인 후 이름을 바꾸고 다시 실행하세요." }
    return [string](@($item.Target)[0])
}

function Assert-NotRunning([string[]]$Folders) {
    foreach ($p in @(Get-Process -Name aseprite -ErrorAction SilentlyContinue)) {
        foreach ($f in $Folders) {
            if (-not $p.Path -or $p.Path.StartsWith($f.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
                throw "Aseprite가 실행 중입니다(PID $($p.Id)). 작업을 저장하고 종료한 뒤 다시 실행하세요."
            }
        }
    }
}

function Test-Aseprite([string]$Dir, [string]$Tag) {
    # DLL 누락이나 손상된 파일은 여기서 걸러 current를 바꾸기 전에 중단합니다.
    $out = [IO.Path]::GetTempFileName()
    try {
        $p = Start-Process -FilePath (Join-Path $Dir 'aseprite.exe') -ArgumentList '--batch', '--version' `
            -RedirectStandardOutput $out -NoNewWindow -PassThru
        $null = $p.Handle   # 5.1에서 ExitCode를 읽으려면 필요
        if (-not $p.WaitForExit(60000)) { $p.Kill(); throw 'aseprite.exe가 60초 안에 응답하지 않습니다.' }
        $p.WaitForExit()
        $text = [string](Get-Content -LiteralPath $out -Raw)
        if ($p.ExitCode -ne 0) { throw ('aseprite.exe 실행 실패 (0x{0:X8})' -f $p.ExitCode) }
        if (-not $text.Contains($Tag.TrimStart('v'))) { throw "예상한 버전($Tag)이 아닙니다: $text" }
    }
    finally { Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue }
}

function Install-Version($Release, [string]$Tag, [string]$VersionsDir) {
    $asset = $Release.assets | Where-Object { $_.name -match '-Windows(-x64)?\.zip$' } | Select-Object -First 1
    if (-not $asset) { throw "릴리스 $Tag 에 Windows ZIP이 없습니다." }
    if ($asset.digest -notmatch '^sha256:([0-9a-fA-F]{64})$') { throw "릴리스 $Tag 에 SHA-256 정보가 없어 검증할 수 없습니다." }
    $expected = $Matches[1]

    # 이름이 버전 형식이 아니므로 도중에 실패해도 설치된 버전으로 취급되지 않습니다.
    $staging = Join-Path $VersionsDir ".staging-$Tag"
    $zip = "$staging.zip"
    try {
        if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
        Write-Step "다운로드: $($asset.name)"
        Invoke-WebRequest -UseBasicParsing -Uri $asset.browser_download_url -OutFile $zip
        if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $expected) { throw '다운로드한 파일의 SHA-256이 릴리스와 다릅니다.' }
        Expand-Archive -LiteralPath $zip -DestinationPath $staging
        # 포터블 표시 파일을 없애 설정이 버전 폴더에 다시 저장되지 않게 합니다.
        Remove-Item -LiteralPath (Join-Path $staging 'aseprite.ini') -Force -ErrorAction SilentlyContinue
        Test-Aseprite $staging $Tag
        Move-Item -LiteralPath $staging -Destination (Join-Path $VersionsDir $Tag)
        Write-Step "검증 및 설치 완료: versions\$Tag"
    }
    finally {
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Copy-LegacyUserData([string]$Source, [string]$Destination) {
    # 프로그램 파일을 뺀 나머지(설정, 확장, 직접 넣은 파일)를 복사합니다.
    $partial = "$Destination.partial"
    if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Recurse -Force }
    $null = New-Item -ItemType Directory -Path $partial
    Get-ChildItem -LiteralPath $Source -Force |
        Where-Object { $_.Name -notin 'data', 'icudtl.dat' -and $_.Extension -notin '.exe', '.dll' } |
        ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $partial -Recurse -Force }
    Move-Item -LiteralPath $partial -Destination $Destination
}

function Set-Current([string]$Link, [string]$Target) {
    $old = Get-CurrentTarget $Link
    if ($old -and $old.TrimEnd('\') -eq $Target) { return }
    if ($old) { [IO.Directory]::Delete($Link, $false) }   # 정션만 삭제되고 대상 폴더는 남습니다.
    try { $null = New-Item -ItemType Junction -Path $Link -Target $Target }
    catch {
        if ($old) { $null = New-Item -ItemType Junction -Path $Link -Target $old }
        throw
    }
}

# --- 준비 ---------------------------------------------------------------
$Root = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Root).TrimEnd('\')
$versions = Join-Path $Root 'versions'
$user = Join-Path $Root 'user'
$current = Join-Path $Root 'current'
$null = Get-CurrentTarget $current

$needUser = -not (Test-Path -LiteralPath $user)
if ($LegacyDir) {
    $LegacyDir = (Resolve-Path -LiteralPath $LegacyDir).ProviderPath.TrimEnd('\')
    if (-not (Test-Path -LiteralPath (Join-Path $LegacyDir 'aseprite.exe'))) { throw "aseprite.exe가 없는 폴더입니다: $LegacyDir" }
}
elseif ($needUser) {
    $parent = Split-Path $Root -Parent
    if (Test-Path -LiteralPath $parent) {
        $LegacyDir = Get-ChildItem -LiteralPath $parent -Directory |
            Where-Object { $_.Name -match '^Aseprite-v(\d+(?:\.\d+){1,3})-Windows' -and (Test-Path -LiteralPath (Join-Path $_.FullName 'aseprite.exe')) } |
            Sort-Object { $null = $_.Name -match '^Aseprite-v(\d+(?:\.\d+){1,3})-Windows'; [version]$Matches[1] } -Descending |
            Select-Object -First 1 -ExpandProperty FullName
    }
}

$existingEnv = [Environment]::GetEnvironmentVariable($EnvName, 'User')
if (-not $NoEnvironment -and $existingEnv -and $existingEnv.TrimEnd('\') -ne $user) {
    throw "$EnvName 이 이미 다른 경로('$existingEnv')로 설정돼 있습니다. 값을 확인하거나 -NoEnvironment를 사용하세요."
}
Assert-NotRunning @(@($Root, $LegacyDir) | Where-Object { $_ })

# --- 버전 확인과 설치 ---------------------------------------------------
$headers = @{ 'User-Agent' = 'update-aseprite'; 'Accept' = 'application/vnd.github+json' }
if ($env:GITHUB_TOKEN) { $headers['Authorization'] = "Bearer $env:GITHUB_TOKEN" }
$path = if ($Version) { "tags/$Version" } else { 'latest' }
$release = Invoke-RestMethod -UseBasicParsing -Headers $headers -Uri "https://api.github.com/repos/$Repository/releases/$path"
$tag = [string]$release.tag_name
if ($tag -notmatch $VersionPattern) { throw "예상하지 못한 버전 태그입니다: '$tag'" }
Write-Step "대상 버전: $tag"

$null = New-Item -ItemType Directory -Path $versions -Force
$target = Join-Path $versions $tag
if (Test-Path -LiteralPath $target) { Write-Step "이미 설치됨: versions\$tag" }
else { Install-Version $release $tag $versions }

# --- 사용자 데이터 ------------------------------------------------------
Assert-NotRunning @(@($Root, $LegacyDir) | Where-Object { $_ })   # 다운로드하는 동안 실행했을 수 있음
if ($needUser) {
    if ($LegacyDir) {
        Copy-LegacyUserData $LegacyDir $user
        Write-Step "사용자 데이터 복사: $LegacyDir -> $user"
    }
    else {
        $null = New-Item -ItemType Directory -Path $user
        Write-Step '가져올 기존 폴더가 없어 빈 user 폴더를 만들었습니다.'
    }
}

# --- 전환 ---------------------------------------------------------------
Set-Current $current $target
if ($NoEnvironment) {
    $cmd = "@echo off`r`nset `"$EnvName=%~dp0user`"`r`nstart `"`" /wait `"%~dp0current\aseprite.exe`" %*`r`n"
    [IO.File]::WriteAllText((Join-Path $Root 'aseprite.cmd'), $cmd, [Text.Encoding]::ASCII)
}
elseif (-not $existingEnv) {
    [Environment]::SetEnvironmentVariable($EnvName, $user, 'User')
    Write-Step "환경 변수 등록: $EnvName=$user (이미 열린 터미널과 프로그램은 다시 시작해야 적용됩니다)"
}

# --- 오래된 버전 정리 ---------------------------------------------------
Get-ChildItem -LiteralPath $versions -Directory |
    Where-Object { $_.Name -match $VersionPattern -and $_.Name -ne $tag } |
    Sort-Object { [version]$_.Name.TrimStart('v') } -Descending |
    Select-Object -Skip ($Keep - 1) |
    ForEach-Object {
        Remove-Item -LiteralPath $_.FullName -Recurse -Force
        Write-Step "오래된 버전 삭제: versions\$($_.Name)"
    }

$launch = if ($NoEnvironment) { Join-Path $Root 'aseprite.cmd' } else { Join-Path $current 'aseprite.exe' }
Write-Step "완료: Aseprite $tag"
Write-Host "    실행 경로: $launch"
if ($needUser -and $LegacyDir) {
    Write-Host "    기존 폴더는 그대로 두었습니다. 새 버전을 확인한 뒤 직접 삭제하세요: $LegacyDir"
}
