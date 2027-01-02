
param(
    [string]$Prefix,
    [string]$Mode = "auto",
    [string]$BinDir,
    [string]$Channel = "stable",
    [string]$Profile = "auto",
    [string]$FromFile,
    [string]$Version,
    [switch]$Uninstall,
    [switch]$KeepData,
    [switch]$Purge,
    [switch]$Reinstall,
    [switch]$DryRun,
    [switch]$WithMaths,
    [switch]$WithoutMaths,
    [switch]$WithoutTui,
    [switch]$SkipPlugins,
    [switch]$Yes,
    [switch]$Help
)

$ErrorActionPreference = "Stop"

# 本脚本路径：$PSCommandPath 在函数作用域内仍指向脚本本身；而
# $MyInvocation.MyCommand.Path 在函数内为 $null（其 MyCommand 是该函数），
# 曾导致「安装位置固化」一步 Copy-Item 参数绑定失败（Windows 安装烟测实证）。
$ScriptPath = if ($PSCommandPath) { $PSCommandPath } else { $null }
$ScriptRoot = if ($PSScriptRoot) { $PSScriptRoot } else { $null }

function Write-Info  { Write-Host "[INFO] $args" -ForegroundColor Cyan }
function Write-OK    { Write-Host "[ OK ] $args" -ForegroundColor Green }
function Write-Warn  { Write-Host "[WARN] $args" -ForegroundColor Yellow }
function Write-Err   { Write-Host "[FAIL] $args" -ForegroundColor Red }

function Get-OsArch {
    if ($env:PROCESSOR_ARCHITEW6432) { return $env:PROCESSOR_ARCHITEW6432 }
    $arch = $env:PROCESSOR_ARCHITECTURE
    if ($arch -eq 'AMD64') {
        try {
            $osArch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
            if ($osArch -eq 'Arm64') { return 'ARM64' }
        } catch { }
    }
    return $arch
}

if ($Help) {
    Write-Host "AirymaxRT 安装器 (Windows)"
    Write-Host ""
    Write-Host "用法:"
    Write-Host "  一键安装: powershell -ExecutionPolicy Bypass -Command `"irm https://atomgit.com/openairymax/agentrt/releases/download/latest/install.ps1 | iex`""
    Write-Host "  本地执行: powershell -ExecutionPolicy Bypass -File install.ps1 [参数]"
    Write-Host "  更新/重装: 重跑一键安装命令（镜像覆盖最新版，幂等）"
    Write-Host "  卸载:     powershell -ExecutionPolicy Bypass -File install.ps1 -Uninstall [-KeepData|-Purge] [-Yes]"
    Write-Host "  运行管理: airymaxrt start|stop|status [--json]|doctor（安装后）"
    Write-Host ""
    Write-Host "参数:"
    Write-Host "  -Prefix <path>      安装根目录（默认 %LOCALAPPDATA%\airymaxrt）"
    Write-Host "  -Mode <mode>        安装模式: auto|binary|hybrid|source（默认 auto）"
    Write-Host "  -Profile <p>        运行画像: auto|full|minimal（默认 auto，按硬件评估）"
    Write-Host "  -BinDir <path>      可执行文件链接目录（默认 ~\.local\bin）"
    Write-Host "  -Channel <channel>  发布通道: stable|rc|beta（默认 stable）"
    Write-Host "  -FromFile <file>    从本地制品文件安装"
    Write-Host "  -Version <ver>      指定安装版本（如 0.1.20 或 v0.1.20），默认取 VERSION/最新"
    Write-Host "  -Reinstall          强制重装（清理旧 venv/构建目录，保留用户配置与数据）"
    Write-Host "  -DryRun             只打印将执行的动作，不下载/不写盘/不改 PATH"
    Write-Host "  -WithMaths          预装 maths-toolkit 数学后端（与 POSIX --with-maths 同义，默认行为）"
    Write-Host "  -WithoutMaths       跳过 maths-toolkit 预装"
    Write-Host "  -SkipPlugins        跳过内置技能插件构建与部署（默认随安装部署）"
    Write-Host "  -Uninstall          卸载"
    Write-Host "  -KeepData           卸载时保留用户数据"
    Write-Host "  -Purge              卸载时保留 data/ 并清空其余残留（隐含 -KeepData）"
    Write-Host "  -Yes                跳过交互确认"
    Write-Host "  -Help               显示本帮助"
    exit 0
}

$DefaultHome = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA "airymaxrt" }
               else { Join-Path $HOME ".airymaxrt" }
if ($env:AIRY_HOME -and $env:AIRY_HOME.TrimEnd('\') -ne $DefaultHome.TrimEnd('\')) {
    Write-Warn "已忽略环境变量 AIRY_HOME=$env:AIRY_HOME（防残留劫持）；安装位置默认 ${DefaultHome}，非默认位置请用 -Prefix"
}
$AIRY_HOME    = if ($Prefix) { $Prefix } else { $DefaultHome }
$AiryProfile  = if ($env:AIRY_PROFILE) { $env:AIRY_PROFILE } elseif ($Profile) { $Profile } else { "auto" }
if (@('auto', 'full', 'minimal') -notcontains $AiryProfile) {
    Write-Err "非法 -Profile: ${AiryProfile}（支持 auto|full|minimal）"
    exit 1
}
$AiryVersionSpecified = $false
if ($Version) {
    if ($Version -notmatch '^v?[0-9]+\.[0-9]+') {
        Write-Err "非法 -Version: ${Version}（应形如 0.1.21 或 v0.1.21）"
        exit 1
    }
    $Version = if ($Version.StartsWith("v")) { $Version } else { "v$Version" }
    $AiryVersionSpecified = $true
} elseif ($env:AIRY_VERSION) { $AiryVersionSpecified = $true }
$AIRY_VERSION = if ($Version) { $Version }
                elseif ($env:AIRY_VERSION) { $env:AIRY_VERSION }
                elseif ($ScriptRoot -and (Test-Path (Join-Path $ScriptRoot "..\VERSION"))) { "v" + ((Get-Content (Join-Path $ScriptRoot "..\VERSION")).Trim()) }
                else { "v0.1.21" }
$AIRY_REPO_URL = if ($env:AIRY_REPO_URL) { $env:AIRY_REPO_URL } else { "https://atomgit.com/openairymax/airymaxhub.git" }
$AIRY_RELEASE_OWNER = if ($env:AIRY_RELEASE_OWNER) { $env:AIRY_RELEASE_OWNER } else { "openairymax/agentrt" }
$AIRY_RELEASE_BASE  = if ($env:AIRY_RELEASE_BASE)  { $env:AIRY_RELEASE_BASE }  else { "https://atomgit.com/$AIRY_RELEASE_OWNER/releases/download" }
$AIRY_CHANNEL = if ($Channel) { $Channel } elseif ($env:AIRY_CHANNEL) { $env:AIRY_CHANNEL } else { "stable" }
if (@('stable', 'rc', 'beta') -notcontains $AIRY_CHANNEL) {
    Write-Err "非法 -Channel: ${AIRY_CHANNEL}（支持 stable|rc|beta）"
    exit 1
}
if ($Purge -and -not $Uninstall) {
    Write-Err "-Purge 仅用于 -Uninstall（安装态请直接用重跑安装）"
    exit 1
}
if ($WithMaths -and $WithoutMaths) {
    Write-Err "-WithMaths 与 -WithoutMaths 互斥"
    exit 1
}
$AIRY_SRC_DIR = Join-Path $AIRY_HOME "src\airymaxhub"
$MODULES_DIR  = Join-Path $AIRY_HOME "modules"
$BIN_DIR      = if ($BinDir) { $BinDir } elseif ($env:AIRY_BIN_DIR) { $env:AIRY_BIN_DIR } else { Join-Path $HOME ".local\bin" }

function Get-ExpectedDaemons {
    Get-ChildItem (Join-Path $AIRY_HOME "bin\*_d.exe") -ErrorAction SilentlyContinue |
        ForEach-Object { $_.BaseName }
}

function Require-Cmd {
    param([string]$Name)
    if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
        Write-Err "缺少必要工具: $Name"
        if ($Name -eq "git")   { Write-Warn "请安装 Git for Windows: https://git-scm.com/download/win" }
        if ($Name -eq "cmake") { Write-Warn "请安装 CMake ≥3.20: https://cmake.org/download/" }
        if ($Name -eq "curl")  { Write-Warn "Windows 10+ 自带 curl.exe" }
        throw "缺少 $Name"
    }
}

function Check-Toolchain {
    Require-Cmd "git"
    Require-Cmd "cmake"
    $compilers = @("cl","gcc","clang") | Where-Object { Get-Command $_ -ErrorAction SilentlyContinue }
    if (-not $compilers) {
        Write-Err "未找到 C 编译器（MSVC cl / gcc / clang）"
        throw "no C compiler found"
    }
}

function Init-Home {
    foreach ($sub in @("bin","lib","include","share","run","logs","config","data","tmp","cache","modules","scripts",
                       "data\agentrt\logs","data\agentrt\tmp","data\agentrt\cache","data\agentrt\workspaces")) {
        New-Item -ItemType Directory -Force -Path (Join-Path $AIRY_HOME $sub) | Out-Null
    }
    Write-OK "AIRY_HOME 就绪: $AIRY_HOME"
}

function Stop-Daemons {
    foreach ($name in (Get-ExpectedDaemons)) {
        Get-Process -Name $name -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Seconds 1
}

# 卸载根校验：install.env 由磁盘文件提供，可能是陈旧或伪造的 AIRY_HOME。
# 递归删除前必须确认目标"像安装根"且不是用户主目录/盘根——否则一条
# 伪造的 AIRY_HOME=C:\Users\x 就会删掉整个用户目录（0.1.21-R03 加固）。
function Test-InstallRoot {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    $userHome = [System.IO.Path]::GetFullPath($HOME).TrimEnd('\')
    if ($full -eq $userHome) { return $false }
    $root = [System.IO.Path]::GetPathRoot($full)
    if ($full -eq $root.TrimEnd('\')) { return $false }
    if (Test-Path (Join-Path $full "config\install.env")) { return $true }
    if (Test-Path (Join-Path $full "bin")) { return $true }
    return $false
}

function Uninstall-All {
    param([string]$Root, [switch]$KeepData, [switch]$Purge, [switch]$DryRun, [switch]$Yes)
    $envFile = Join-Path $Root "config\install.env"
    if (Test-Path $envFile) {
        $line = (Get-Content $envFile | Where-Object { $_ -like "AIRY_HOME=*" } | Select-Object -First 1)
        if ($line) { $Root = $line.Substring($line.IndexOf("=") + 1) }
    }
    if (-not (Test-Path $Root)) { Write-Warn "未检测到安装（$Root 不存在），无需卸载"; return }
    $link = ""
    if (Test-Path $envFile) {
        $line = (Get-Content $envFile | Where-Object { $_ -like "AIRY_BIN_LINK=*" } | Select-Object -First 1)
        if ($line) { $link = $line.Substring($line.IndexOf("=") + 1) }
    }
    if (-not $link) { $link = Join-Path $BIN_DIR "airymaxrt.cmd" }
    $userPathTouched = $false
    if (Test-Path $envFile) {
        $line = (Get-Content $envFile | Where-Object { $_ -like "AIRY_USER_PATH=*" } | Select-Object -First 1)
        if ($line -and $line.Substring($line.IndexOf("=") + 1) -eq "yes") { $userPathTouched = $true }
    }

    Write-Warn "将卸载 AirymaxRT：$Root"
    if (-not (Test-Path (Join-Path $Root "config\install.env")) -and -not (Test-Path (Join-Path $Root "bin"))) {
        Write-Err "拒绝卸载：$Root 不是 AirymaxRT 安装根（缺 config/install.env 与 bin/）"
        return
    }
    if (-not (Test-InstallRoot $Root)) {
        Write-Err "拒绝卸载：$Root 指向用户主目录或盘根，已中止"
        return
    }
    if ($KeepData -and $Purge) {
        Write-Info "已同时给出 -KeepData 与 -Purge：按 -Purge 处理（保留 data/，清空其余残留）"
    }
    if ($DryRun) {
        $keepHint = if ($KeepData -or $Purge) { "（保留 data/ 记忆数据）" } else { "（含 data/）" }
        Write-Info "dry-run: 将删除 ${Root}${keepHint}，并移除启动器 ${link}"
        if ($userPathTouched) { Write-Info "dry-run: 将从用户 PATH 移除 $(Split-Path -Parent $link)" }
        return
    }
    if (-not $Yes) {
        $ans = Read-Host "确认卸载？[y/N]"
        if ($ans -notin @("y","Y","yes","YES")) { Write-Info "已取消卸载"; return }
    }
    Stop-Daemons
    $keep = (($KeepData -or $Purge) -and (Test-Path (Join-Path $Root "data")))
    $stash = $null
    if ($keep) {
        $stash = Join-Path ([System.IO.Path]::GetTempPath()) ("airymaxrt-data-" + [guid]::NewGuid().ToString("N"))
        Move-Item -LiteralPath (Join-Path $Root "data") -Destination $stash -Force
    }
    Remove-Item -LiteralPath $Root -Recurse -Force
    if ($keep) {
        New-Item -ItemType Directory -Force -Path (Join-Path $Root "data") | Out-Null
        Move-Item -Path (Join-Path $stash "*") -Destination (Join-Path $Root "data") -Force
        Remove-Item -LiteralPath $stash -Recurse -Force
        Write-OK "已删除 ${Root}（保留 data/ 记忆数据）"
    } else {
        Write-OK "已删除 $Root"
    }
    if (Test-Path $link) { Remove-Item -Force $link; Write-OK "已移除启动器 $link" }
    if ($userPathTouched) {
        try {
            $linkDir = Split-Path -Parent $link
            $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
            if ($userPath) {
                $kept = @($userPath -split ';' | Where-Object { $_ -ne '' -and $_.TrimEnd('\') -ine $linkDir.TrimEnd('\') })
                [Environment]::SetEnvironmentVariable('Path', ($kept -join ';'), 'User')
                Write-OK "已从用户 PATH 移除 $linkDir"
            }
        } catch {
            Write-Warn "用户 PATH 清理失败（$($_.Exception.Message)），请手动移除启动器所在目录"
        }
    }
    Write-OK "卸载完成"
}

if ($Uninstall) {
    Uninstall-All -Root $AIRY_HOME -KeepData:$KeepData -Purge:$Purge -DryRun:$DryRun -Yes:$Yes
    exit 0
}

function Fetch-ReleaseAsset {
    param([string]$Asset, [string]$Dest, [string]$Tag = "latest")
    try {
        curl.exe -fsSL --max-time 60 -o $Dest "$AIRY_RELEASE_BASE/$Tag/$Asset" 2>$null
        if ($LASTEXITCODE -ne 0) { return $false }
        return (Test-Path $Dest) -and ((Get-Item $Dest).Length -gt 0)
    } catch { return $false }
}

function Install-Binary {
    param([string]$Url)
    $zip = Join-Path $AIRY_HOME "tmp\agentrt-$AIRY_VERSION.zip"
    $expectSha = ""
    if ($Url -like "*.json") {
        $man = Join-Path $AIRY_HOME "tmp\manifest.json"
        if (Test-Path $Url) {
            Copy-Item $Url $man -Force
            Write-Info "使用已获取的通道 manifest"
        } else {
            Write-Info "下载通道 manifest: $Url"
            curl.exe -fsSL --max-time 60 -o $man $Url
            if ($LASTEXITCODE -ne 0) {
                Write-Warn "通道 manifest 拉取失败：可能是网络/服务异常，也可能该通道暂无制品"
                Write-Warn "当前可用：stable（生产）/ rc（候选），beta 为保留通道；将回退源码构建"
                return $false
            }
        }
        $asc = Join-Path $AIRY_HOME "tmp\manifest.json.asc"
        $ascSrc = "$Url.asc"
        if (Test-Path $ascSrc) { Copy-Item $ascSrc $asc -Force }
        else { curl.exe -fsSL --max-time 30 -o $asc $ascSrc 2>$null }
        if ((Get-Command gpg -ErrorAction SilentlyContinue)) {
            $keyf = Join-Path $AIRY_HOME "tmp\agentrt.asc"
            if (-not (Fetch-ReleaseAsset "agentrt.asc" $keyf)) {
                if (Test-Path (Join-Path $AIRY_HOME "keys\agentrt.asc")) {
                    Copy-Item (Join-Path $AIRY_HOME "keys\agentrt.asc") $keyf -Force
                }
            }
            if (-not (Test-Path $keyf)) {
                Write-Warn "发布公钥拉取失败，拒绝安装（fail-closed）"
                $script:BinaryFatal = $true
                return $false
            }
            gpg --batch --import $keyf 2>$null
            gpg --batch --verify $asc $man 2>$null
            if ($LASTEXITCODE -ne 0) {
                Write-Err "manifest 验签失败（GPG），拒绝安装"
                $script:BinaryFatal = $true
                return $false
            }
            Write-OK "manifest 验签通过（GPG）"
        } elseif (-not (Test-Path $asc)) {
            Write-Err "manifest 签名缺失且无 gpg 环境，拒绝安装（fail-closed）"
            $script:BinaryFatal = $true
            return $false
        }
        $arch = Get-OsArch
        $plat = switch ($arch) {
            'AMD64' { 'windows-x86-64' }
            'ARM64' { 'windows-arm-64' }
            'x86'   { 'windows-x86-32' }
            default { $null }
        }
        if (-not $plat) {
            Write-Err "不支持的处理器架构 ${arch}；请从发布页下载对应制品: https://github.com/openairymax/agentrt/releases"
            $script:BinaryFatal = $true
            return $false
        }
        $json = Get-Content $man -Raw | ConvertFrom-Json
        if ($json.state -eq 'reserved') {
            Write-Err "通道 $AIRY_CHANNEL 为保留通道（state=reserved），官方尚未发布任何制品"
            Write-Err "当前可用：stable（生产）/ rc（候选）——请改用 -Channel stable"
            $script:BinaryFatal = $true
            return $false
        }
        $art = $json.releases.($json.latest).artifacts.$plat
        $aliases = switch ($plat) {
            'windows-x86-64' { @('windows-x64', 'win-x86-64', 'win-x64') }
            'windows-x86-32' { @('windows-x86', 'win-x86', 'win-x86-32') }
            'windows-arm-64' { @('windows-arm64', 'windows-aarch64', 'win-arm64', 'win-aarch64') }
            default { @() }
        }
        if (-not $art) {
            foreach ($alt in $aliases) {
                $art = $json.releases.($json.latest).artifacts.$alt
                if ($art) { Write-Warn "平台键 $plat 未命中，使用同架构兼容键 $alt"; break }
            }
        }
        if (-not $art -or -not $art.url) {
            $relUrl = "https://github.com/openairymax/agentrt/releases/tag/$($json.latest)"
            Write-Err "manifest 缺少当前平台 $plat 的原生制品（禁止跨架构降级）；发布页: $relUrl"
            $script:BinaryFatal = $true
            return $false
        }
        $Url = $art.url
        $expectSha = [string]$art.sha256
        Write-Info "通道 $AIRY_CHANNEL 最新制品（${plat}）: $($Url.Split('/')[-1])"
    }
    Get-ChildItem (Join-Path $AIRY_HOME "tmp") -Directory -Filter "agentrt-*" -ErrorAction SilentlyContinue |
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path $Url) {
        Write-Info "使用本地离线包: $Url"
        $zip = $Url
    } else {
        Write-Info "下载完全体二进制包: $Url"
        curl.exe -fsSL --max-time 600 -o $zip $Url
        if ($LASTEXITCODE -ne 0) {
            Write-Err "release 下载失败，拒绝回退源码构建（fail-closed）"
            $script:BinaryFatal = $true
            return $false
        }
    }
    if (-not $expectSha -and (Test-Path "$zip.sha256")) {
        $expectSha = (Get-Content "$zip.sha256").Split(' ')[0]
    }
    if ($expectSha) {
        $hash = Get-Sha256 $zip
        if ($hash -ne $expectSha.ToLower()) {
            Write-Err "sha256 校验失败，拒绝安装"
            $script:BinaryFatal = $true
            return $false
        }
        Write-OK "sha256 校验通过"
    }
    Expand-Archive -Path $zip -DestinationPath (Join-Path $AIRY_HOME "tmp") -Force
    $pkgDir = Get-ChildItem (Join-Path $AIRY_HOME "tmp") -Directory | Where-Object { $_.Name -like "agentrt-*" } | Select-Object -First 1
    if (-not $pkgDir) {
        Write-Err "release 包结构异常（缺 agentrt-* 顶层目录）"
        $script:BinaryFatal = $true
        return $false
    }
    Stop-Daemons
    $binDst = Join-Path $AIRY_HOME "bin"
    New-Item -ItemType Directory -Force -Path $binDst | Out-Null
    $pkgBinItems = Get-ChildItem (Join-Path $pkgDir.FullName "bin") -ErrorAction SilentlyContinue
    if (-not $pkgBinItems) {
        Write-Err "release 包 bin/ 为空，拒绝安装（制品不完整）"
        $script:BinaryFatal = $true
        return $false
    }
    foreach ($rel in @("bin", "lib", "include", "share")) {
        $pkgSub = Join-Path $pkgDir.FullName $rel
        if (Test-Path $pkgSub) {
            $dstSub = Join-Path $AIRY_HOME $rel
            if (Test-Path $dstSub) {
                Get-ChildItem $dstSub -Force -ErrorAction SilentlyContinue |
                    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
    foreach ($item in $pkgBinItems) {
        try {
            Copy-Item $item.FullName $binDst -Force -ErrorAction Stop
        } catch {
            Write-Err "bin/ 拷贝失败: $($item.Name) — $($_.Exception.Message)"
            $script:BinaryFatal = $true
            return $false
        }
        if (-not (Test-Path (Join-Path $binDst $item.Name))) {
            Write-Err "bin/ 部署校验失败，缺失: $($item.Name)（检查磁盘/权限）"
            $script:BinaryFatal = $true
            return $false
        }
    }
    Get-ChildItem (Join-Path $pkgDir.FullName "lib") -ErrorAction SilentlyContinue | Copy-Item -Destination (Join-Path $AIRY_HOME "lib") -Recurse -Force
    if (Get-ChildItem (Join-Path $pkgDir.FullName "lib") -Filter "*.dll" -ErrorAction SilentlyContinue) {
        if (-not (Get-ChildItem (Join-Path $AIRY_HOME "lib") -Filter "*.dll" -ErrorAction SilentlyContinue)) {
            Write-Err "lib/ 部署失败（.dll 未就位），二进制将无法启动"
            $script:BinaryFatal = $true
            return $false
        }
    }
    Get-ChildItem (Join-Path $pkgDir.FullName "include") -ErrorAction SilentlyContinue | Copy-Item -Destination (Join-Path $AIRY_HOME "include") -Recurse -Force
    Get-ChildItem (Join-Path $pkgDir.FullName "share") -ErrorAction SilentlyContinue | Copy-Item -Destination (Join-Path $AIRY_HOME "share") -Recurse -Force
    if (-not $SkipPlugins) {
        $pkgPlugins = Join-Path $pkgDir.FullName "ecosystem\plugins"
        $manifests = Get-ChildItem (Join-Path $pkgPlugins "*\manifest.yaml") -ErrorAction SilentlyContinue
        if ($manifests) {
            $ecoDst = Join-Path $AIRY_HOME "ecosystem"
            if (Test-Path $ecoDst) { Remove-Item $ecoDst -Recurse -Force -ErrorAction SilentlyContinue }
            New-Item -ItemType Directory -Force -Path $ecoDst | Out-Null
            Copy-Item (Join-Path $pkgDir.FullName "ecosystem\*") $ecoDst -Recurse -Force
        } else {
            Write-Err "release 包缺少内置插件（ecosystem\plugins\*\manifest.yaml）；如确需跳过请传 -SkipPlugins"
            $script:BinaryFatal = $true
            return $false
        }
    } else {
        Write-Warn "已按 -SkipPlugins 跳过内置插件部署"
    }
    Get-ChildItem (Join-Path $pkgDir.FullName "config") -ErrorAction SilentlyContinue | Copy-Item -Destination (Join-Path $AIRY_HOME "config") -Force
    if (Test-Path (Join-Path $pkgDir.FullName "keys\agentrt.asc")) {
        New-Item -ItemType Directory -Force -Path (Join-Path $AIRY_HOME "keys") | Out-Null
        Copy-Item (Join-Path $pkgDir.FullName "keys\agentrt.asc") (Join-Path $AIRY_HOME "keys") -Force
    }
    $verNum = $pkgDir.Name -replace "^agentrt-", ""
    if ($verNum) { $script:AIRY_VERSION = "v$verNum" }
    Write-OK "完全体二进制包安装完成（v${verNum}）"
    return $true
}

function Fetch-PrebuiltModule {
    param([string]$Name, [string]$Url, [string]$DirName)
    if (-not $Url) { Write-Warn "未配置 $Name 预编译包 URL，跳过"; return }
    $dest = Join-Path $MODULES_DIR $DirName
    if (Test-Path $dest) { Write-OK "$Name 预编译模块已就位"; return }
    Write-Info "下载闭源预编译模块 ${Name}…"
    $zip = Join-Path $AIRY_HOME "tmp\$DirName.zip"
    curl.exe -fsSL --max-time 600 -o $zip $Url
    if ($LASTEXITCODE -ne 0) { Write-Warn "$Name 下载失败"; return }
    New-Item -ItemType Directory -Force -Path $dest | Out-Null
    Expand-Archive -Path $zip -DestinationPath $dest -Force
    Write-OK "$Name 预编译模块就位: $dest"
}

function Get-SrcApp {
    # 源码应用根：airymaxhub 布局为 <root>/agent-workload（与 install.sh 的
    # AIRY_SRC_APP 同语义）；扁平布局（仓库根即 agent-workload）回落 root。
    $app = Join-Path $AIRY_SRC_DIR "agent-workload"
    if (Test-Path (Join-Path $app "agentrt\VERSION")) { return $app }
    return $AIRY_SRC_DIR
}

function Stage-PyRt {
    # 源码模式下 cmake 只产出 C/C++ 二进制；守护进程依赖的 Python 运行时
    # 需从源码树镜像到 lib/（与 install.sh 的 install_python_deps 同语义）。
    $srcApp = Get-SrcApp
    $libDir = Join-Path $AIRY_HOME "lib"
    New-Item -ItemType Directory -Force -Path $libDir | Out-Null
    foreach ($p in @("ecosystem\agents\airymax_agents",
                     "ecosystem\agents\airymax_agents_rs",
                     "ecosystem\agents\orchestration",
                     "ecosystem\skills",
                     "sdk\sdk-python\agentrt")) {
        $src = Join-Path $srcApp $p
        if (Test-Path $src) {
            Copy-Item -Path $src -Destination $libDir -Recurse -Force
        } else {
            Write-Warn "跳过源码 python 运行时（缺失）: $p"
        }
    }
    $skillsDefs = Join-Path $libDir "skills\definitions"
    if (Test-Path $skillsDefs) {
        $skillCount = @(Get-ChildItem -Path $skillsDefs -Filter *.md |
            Where-Object { $_.Name -ne "README.md" }).Count
        Write-OK "已安装 $skillCount 个官方 skills 到 $libDir\skills"
    }
}

function Build-Tui {
    $script:TuiState = "absent:no-source"
    $srcTui = Join-Path (Get-SrcApp) "sdk\tui"
    if (-not (Test-Path $srcTui)) { return }
    $cargo = Get-Command cargo -ErrorAction SilentlyContinue
    if (-not $cargo -and (Test-Path (Join-Path $HOME ".cargo\bin\cargo.exe"))) {
        $env:PATH = (Join-Path $HOME ".cargo\bin") + [IO.Path]::PathSeparator + $env:PATH
        $cargo = Get-Command cargo -ErrorAction SilentlyContinue
    }
    if (-not $cargo) {
        $script:TuiState = "absent:cargo-missing"
        Write-Warn "cargo 不可用，跳过 agentrt-tui"
        return
    }
    $env:AIRY_HOME = $AIRY_HOME
    $env:CARGO_TARGET_DIR = Join-Path $AIRY_HOME "target"
    New-Item -ItemType Directory -Force -Path (Join-Path $AIRY_HOME "logs") | Out-Null
    $log = Join-Path $AIRY_HOME "logs\tui-build.log"
    Push-Location $srcTui
    try { cargo build --release *> $log } finally { Pop-Location }
    if ($LASTEXITCODE -ne 0) {
        $script:TuiState = "absent:build-failed"
        Write-Warn "TUI 构建失败（/tui 与 --tui 不可用），日志: $log"
        return
    }
    $exe = Join-Path $env:CARGO_TARGET_DIR "release\agentrt-tui.exe"
    if (Test-Path $exe) {
        Copy-Item $exe (Join-Path $AIRY_HOME "bin\agentrt-tui.exe") -Force
        $script:TuiState = "present"
        Write-OK "agentrt-tui 部署完成"
    } else {
        $script:TuiState = "absent:deploy-failed"
        Write-Warn "TUI 产物未落地: $exe"
    }
}

function Build-FromSource {
    if (-not (Test-Path (Join-Path $AIRY_SRC_DIR ".git"))) {
        Write-Info "git 拉取 airymaxhub（${AIRY_REPO_URL}）…"
        New-Item -ItemType Directory -Force -Path (Split-Path $AIRY_SRC_DIR) | Out-Null
        if ($AiryVersionSpecified) {
            git clone --depth 1 -b $AIRY_VERSION $AIRY_REPO_URL $AIRY_SRC_DIR
        } else {
            git clone --depth 1 $AIRY_REPO_URL $AIRY_SRC_DIR
        }
        if ($LASTEXITCODE -ne 0) { Write-Err "git 拉取失败（子仓私有时请配置 AIRY_RELEASE_URL 走二进制模式）"; throw "git clone failed" }
        git -C $AIRY_SRC_DIR submodule update --init --recursive --depth 1 2>$null
    } else {
        Write-Info "airymaxhub 源码已存在，复用本地源码树"
    }
    $srcApp = Get-SrcApp
    $verFile = Join-Path $srcApp "agentrt\VERSION"
    if (Test-Path $verFile) {
        $realVer = (Get-Content $verFile -Raw).Trim()
        if ($realVer) {
            $AIRY_VERSION = "v$realVer"
            Write-OK "源码版本（SSoT）: $AIRY_VERSION"
        }
    }
    Write-OK "源码就绪: $AIRY_SRC_DIR"

    $buildDir = Join-Path $AIRY_HOME "build"
    if ($Reinstall -and (Test-Path $buildDir)) {
        Remove-Item -LiteralPath $buildDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Info "重装：已清理旧构建目录 $buildDir"
    }
    $cmakeArgs = "-DCMAKE_BUILD_TYPE=Release -DBUILD_TESTS=OFF -DENABLE_SANITIZERS=OFF -DCMAKE_INSTALL_PREFIX=$AIRY_HOME"
    if ($SkipPlugins) { $cmakeArgs += " -DAIRY_BUILD_PLUGINS=OFF" } else { $cmakeArgs += " -DAIRY_BUILD_PLUGINS=ON" }
    if (Test-Path (Join-Path $MODULES_DIR "atoms")) {
        $cmakeArgs += " -DAIRY_ATOMS_PREBUILT_DIR=$(Join-Path $MODULES_DIR 'atoms')"
    }
    $mrLibName = "libagentrt_memoryrovol.lib"
    $mrLibA = Join-Path $MODULES_DIR "memoryrovol\libagentrt_memoryrovol.a"
    $mrLib = Join-Path $MODULES_DIR "memoryrovol\$mrLibName"
    if (-not (Test-Path $mrLib) -and (Test-Path $mrLibA)) {
        $mrLib = $mrLibA
    }
    if (Test-Path $mrLib) { $cmakeArgs += " -DMEMORYROVOL_PRO_LIB=$mrLib" }

    Write-Info "cmake 配置…"
    cmake -S (Join-Path $srcApp "agentrt") -B $buildDir $cmakeArgs
    if ($LASTEXITCODE -ne 0) { Write-Err "cmake 配置失败"; throw "cmake configure failed" }

    Write-Info "构建…"
    cmake --build $buildDir --config Release --parallel
    if ($LASTEXITCODE -ne 0) { Write-Err "构建失败"; throw "build failed" }

    Write-Info "安装到 ${AIRY_HOME}…"
    cmake --install $buildDir --config Release
    $binDir = Join-Path $buildDir "bin\Release"
    if (Test-Path $binDir) { Copy-Item (Join-Path $binDir "*") (Join-Path $AIRY_HOME "bin") -Recurse -Force -ErrorAction SilentlyContinue }
    if (-not $SkipPlugins) {
        $plugRoot = Join-Path $AIRY_HOME "ecosystem\plugins"
        $plugBad = @("text_summarization","code_review","security_audit","data_analysis","web_search") |
            Where-Object { -not (Test-Path (Join-Path $plugRoot "$_\manifest.yaml")) }
        if ($plugBad) {
            Write-Err "内置插件未部署: $($plugBad -join ', ')（检查 ecosystem 源码与 cJSON/vcpkg）"
            throw "built-in plugins missing"
        }
        Write-OK "内置插件部署完成（5 个）"
    } else {
        Write-Warn "已按 -SkipPlugins 跳过内置插件构建与部署"
    }
    Stage-PyRt
    Build-Tui
    Write-OK "源码构建安装完成"
}

function Init-Secrets {
    $secrets = Join-Path $AIRY_HOME "config\secrets.env"
    if (-not (Test-Path $secrets)) {
        $template = Join-Path $AIRY_SRC_DIR "tools\scripts\ops\templates\secrets.env.example"
        if (-not (Test-Path $template)) { $template = Join-Path $AIRY_HOME "config\secrets.env.example" }
        if (Test-Path $template) {
            Copy-Item $template $secrets -Force
            Write-Warn "已生成 ${secrets}，请填写 LLM API key"
        } else {
            Write-Warn "未找到 secrets.env 模板，跳过"
        }
    } else {
        Write-OK "secrets.env 已存在，跳过"
    }
    $srcEco = Join-Path (Get-SrcApp) "ecosystem"
    $srcYaml = Join-Path (Get-SrcApp) "agentrt\configs\agentrt.yaml"
    if (Test-Path $srcYaml) { Copy-Item $srcYaml (Join-Path $AIRY_HOME "config") -Force -ErrorAction SilentlyContinue }
    $srcModel = Join-Path $srcEco "manager\model\model.yaml"
    if (Test-Path $srcModel) { Copy-Item $srcModel (Join-Path $AIRY_HOME "config") -Force -ErrorAction SilentlyContinue }

    # 工具权限规则：与 install.sh 同一份模板与同一回落（源码树 → 已装 config），
    # 目标恒为 config\cupolas\permission_rules.yaml。模板缺失时不造空策略——
    # cupolas 无规则即拒绝，doctor 会把这条列为告警而非静默放行。
    $permDst = Join-Path $AIRY_HOME "config\cupolas\permission_rules.yaml"
    $permTpl = Join-Path $AIRY_SRC_DIR "tools\scripts\ops\templates\permission_rules.yaml"
    if (-not (Test-Path $permTpl)) { $permTpl = Join-Path $AIRY_HOME "config\permission_rules.yaml" }
    if (-not (Test-Path $permDst) -and (Test-Path $permTpl)) {
        New-Item -ItemType Directory -Force -Path (Split-Path $permDst) | Out-Null
        Copy-Item $permTpl $permDst -Force
        # 规则面等价 chmod 600：仅当前用户可读写，其余主体显式拒绝。
        & icacls.exe $permDst /inheritance:r /grant:r "$($env:USERNAME):(R,W)" *> $null
        Write-OK "权限规则已部署: config\cupolas\permission_rules.yaml"
    } elseif (Test-Path $permDst) {
        Write-OK "permission_rules.yaml 已存在，跳过"
    } else {
        Write-Warn "未找到 permission_rules.yaml 模板，工具调用将按策略默认拒绝"
    }
    $envKey = $env:AIRY_LLM_API_KEY
    $cliExe = Join-Path $AIRY_HOME "bin\airy_cli.exe"
    if ($envKey -and (Test-Path $cliExe)) {
        $env:AIRY_HOME = $AIRY_HOME
        $keyOut = (& $cliExe key 2>&1 | Out-String)
        if ($keyOut -match "无法写入|无法解析|未找到|无 models") {
            Write-Warn "AIRY_LLM_API_KEY 写入失败，请运行: airymaxrt setup --key <KEY>"
        } elseif ($keyOut -match "连通验证通过") {
            Write-OK "已从环境变量写入 LLM 密钥并验证通过"
        } else {
            Write-OK "已从环境变量写入 LLM 密钥（首次启动后自动验证）"
        }
    } elseif ($envKey) {
        Write-Warn "已检测到 AIRY_LLM_API_KEY，但 airy_cli.exe 尚未就绪；请运行 airymaxrt setup"
    }
}

function Seed-Plugin-Policy {
    if ($SkipPlugins) { return }
    $pdir = Join-Path $AIRY_HOME "ecosystem\plugins"
    $conf = Join-Path $AIRY_HOME "config\plugin-permissions.conf"
    $manifests = Get-ChildItem (Join-Path $pdir "*\manifest.yaml") -ErrorAction SilentlyContinue
    if (-not $manifests) { return }
    if (Test-Path $conf) {
        $active = Get-Content $conf | Where-Object { $_ -match '^\s*[a-z_]+\s*$' }
        if ($active) { return }
    }
    $perms = @()
    foreach ($m in $manifests) {
        $inP = $false
        foreach ($line in Get-Content $m.FullName) {
            if ($line -match '^permissions:\s*$') { $inP = $true; continue }
            if ($inP -and $line -match '^\s*-\s*([A-Za-z_]+)') { $perms += $Matches[1]; continue }
            if ($inP -and $line -match '^\S') { $inP = $false }
        }
    }
    $perms = $perms | Sort-Object -Unique
    if (-not $perms) { return }
    $content = ""
    if (Test-Path $conf) { $content = (Get-Content $conf -Raw) + "`n" }
    $content += "# 内置插件最小授权（安装器按已部署 manifest 汇总；删除下列行可收紧）`n"
    $content += ($perms -join "`n") + "`n"
    [System.IO.File]::WriteAllText($conf, $content, (New-Object System.Text.UTF8Encoding($false)))
    Write-OK "已按内置插件 manifest 写入最小权限策略（$($perms -join ' ')）"
}

# S-P1-04：Windows 安装腿固化运行画像（与 POSIX install.sh persist_profile 同判据）。
# 只写硬件快照与 full/minimal 判定；AIRYRT_LAUNCH_* 声明由 supervisor 首次启动
# 按内置表 upsert，与本文件无关。探测失败且未显式指定画像时 fail-closed，
# 不静默降级为 minimal。
function Get-Accel {
    if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) { return "cuda" }
    if (Get-Command rocminfo -ErrorAction SilentlyContinue) { return "rocm" }
    if (Get-Command sycl-ls -ErrorAction SilentlyContinue) { return "sycl" }
    return "none"
}

# 数学后端预装：与 install.sh 的 install_maths_toolkit 同语义（默认安装，失败降级
# 纯 C 快速路径）。Windows 无 sh，直接部署 backend 与注册信息；python 可用时用包内
# 离线 wheels 优先建共享 venv 装 sympy，缺失则明确告警而不是静默跳过。
function Install-MathsToolkit {
    if ($WithoutMaths) { Write-Info "已跳过 maths-toolkit（-WithoutMaths）"; return }
    $src = Join-Path (Get-SrcApp) "ecosystem\markets\tools\maths-toolkit"
    if (-not (Test-Path (Join-Path $src "backend\maths_backend.py"))) {
        $src = Join-Path $MODULES_DIR "maths-toolkit"
    }
    if (-not (Test-Path (Join-Path $src "backend\maths_backend.py"))) {
        Write-Warn "maths-toolkit 安装器不存在（源码与二进制模式均未携带），跳过数学后端预装"
        return
    }
    Write-Info "出厂预装数学计算后端（包内离线 wheel 优先，失败降级纯 C 快速路径）…"
    $backendDir = Join-Path $AIRY_HOME "backend"
    $configDir = Join-Path $AIRY_HOME "config"
    New-Item -ItemType Directory -Force -Path $backendDir, $configDir | Out-Null
    Copy-Item (Join-Path $src "backend\maths_backend.py") (Join-Path $backendDir "maths_backend.py") -Force
    $pkgYaml = Join-Path $src "package.yaml"
    $regFile = Join-Path $configDir "maths-toolkit.yaml"
    if (-not (Test-Path $regFile) -and (Test-Path $pkgYaml)) { Copy-Item $pkgYaml $regFile -Force }
    $py = Get-Command python -ErrorAction SilentlyContinue
    if (-not $py) {
        Write-Warn "未找到 python，跳过 maths-toolkit 依赖安装（maths_d 纯 C 快速路径可用）"
        return
    }
    $venv = Join-Path $AIRY_HOME "venv"
    if ($Reinstall -and (Test-Path $venv)) {
        Remove-Item -LiteralPath $venv -Recurse -Force -ErrorAction SilentlyContinue
        Write-Info "重装：已清理旧 venv $venv"
    }
    if (-not (Test-Path $venv)) {
        try { & $py.Source -m venv $venv *> $null } catch { Write-Warn "创建 venv 失败: $($_.Exception.Message)" }
    }
    $pip = Join-Path $venv "Scripts\pip.exe"
    if (-not (Test-Path $pip)) {
        Write-Warn "venv 不可用，已降级：maths_d 纯 C 快速路径可用"
        return
    }
    $pipArgs = @("install", "--disable-pip-version-check", "--quiet")
    $wheels = Join-Path $src "wheels"
    if (Test-Path $wheels) { $pipArgs += @("--no-index", "--find-links", $wheels) }
    $pipArgs += @("sympy", "mpmath")
    & $pip @pipArgs *> $null
    $pyExe = Join-Path $venv "Scripts\python.exe"
    if ($LASTEXITCODE -eq 0 -and (Test-Path $pyExe)) {
        & $pyExe -c "import sympy" *> $null
        if ($LASTEXITCODE -eq 0) {
            Write-OK "maths-toolkit 安装完成（maths_d 符号计算后端已就绪）"
            return
        }
    }
    Write-Warn "maths-toolkit 依赖安装失败（离线 wheel 与在线源均不可用），已降级：maths_d 纯 C 快速路径可用"
    Write-Warn "包内已内置离线 wheel，可重试: install.ps1 -Reinstall"
}

function Save-Profile {
    $memTotal = 0
    $memAvail = 0
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $memTotal = [int64]$os.TotalVisibleMemorySize
        $memAvail = [int64]$os.FreePhysicalMemory
    } catch {
        $memTotal = 0
        $memAvail = 0
    }
    $cores = [Environment]::ProcessorCount
    if ($cores -lt 1) { $cores = 1 }
    $profile = $AiryProfile
    if ($profile -eq "auto") {
        if ($memTotal -eq 0) {
            Write-Err "硬件探测失败，无法自动评估画像；请用 -Profile full|minimal 显式指定后重试"
            exit 1
        }
        # 与 install.sh 同一门槛：总内存 ≥2.5 GiB、可用 ≥1.5 GiB、核数 ≥3
        if ($memTotal -ge 2621440 -and $memAvail -ge 1572864 -and $cores -ge 3) {
            $profile = "full"
        } else {
            $profile = "minimal"
        }
    } elseif ($memTotal -eq 0) {
        Write-Warn "硬件探测失败，按显式画像 $profile 继续（硬件快照置 0）"
    }
    $arch = switch (Get-OsArch) {
        "AMD64" { "x86_64" }
        "ARM64" { "aarch64" }
        "x86"   { "i686" }
        default { "unknown" }
    }
    @(
        "# AgentRT 运行画像（由 install.ps1 生成，airymaxrt 启动器读取）",
        "AIRY_PROFILE=$profile",
        "AIRY_HW_ARCH=$arch",
        "AIRY_HW_MEM_TOTAL_KIB=$memTotal",
        "AIRY_HW_MEM_AVAIL_KIB=$memAvail",
        "AIRY_HW_CPU_CORES=$cores",
        "AIRY_HW_ACCEL=$(Get-Accel)"
    ) | Set-Content -Path (Join-Path $AIRY_HOME "config\profile.env") -Encoding UTF8
    Write-OK "运行画像已固化: ${profile}（详情见 config\profile.env）"
}

# 安装逐件清单：与 POSIX install.sh 的 install-manifest.json 同 schema
# （schema/release/build/entries[path,size,sha256,tag]）。启动器 status 据此
# 逐件对账并给出 bin_drift，是"安装树自证"的跨平台统一事实源；缺此清单时
# status 只能报 version=unknown 且无从发现"清单与磁盘不一致"。摘要一律经
# .NET 计算：不依赖 Get-FileHash 所在模块的自动加载，任意宿主同结果。
function Get-Sha256([string]$Path) {
    $h = [System.Security.Cryptography.SHA256]::Create()
    $s = [System.IO.File]::OpenRead($Path)
    try { return ([System.BitConverter]::ToString($h.ComputeHash($s)) -replace '-', '').ToLower() }
    finally { $s.Dispose(); $h.Dispose() }
}

function Write-InstallManifest {
    $tagVer = ([string]$AIRY_VERSION) -replace '^v', ''
    $items = @()
    foreach ($rel in @('bin', 'config', 'keys', 'modules', 'scripts', 'lib', 'include', 'share', 'ecosystem', 'releases')) {
        $dir = Join-Path $AIRY_HOME $rel
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        $files = @(Get-ChildItem -LiteralPath $dir -Recurse -File -ErrorAction SilentlyContinue | Sort-Object FullName)
        foreach ($f in $files) {
            $r = $f.FullName.Substring($AIRY_HOME.Length + 1).Replace('\', '/')
            $sha = Get-Sha256 $f.FullName
            $items += ('  {{"path": "{0}", "size": {1}, "sha256": "{2}", "tag": "tag:{3}"}}' -f $r, $f.Length, $sha, $tagVer)
        }
    }
    $body = @(
        '{',
        '  "schema": 1,',
        ('  "release": "{0}",' -f $tagVer),
        ('  "build": "v{0} release=unknown",' -f $tagVer),
        '  "entries": [',
        ($items -join ",`n"),
        '  ]',
        '}'
    ) -join "`n"
    # 无 BOM UTF-8 + LF：与 POSIX manifest_write 逐字节同构（PS 5.1 的
    # -Encoding UTF8 会写 BOM，非 PowerShell 消费方解析即失败）。
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText((Join-Path $AIRY_HOME 'install-manifest.json'), $body + "`n", $utf8)
}

function Finalize-Install {
    $envFile = Join-Path $AIRY_HOME "config\install.env"
    $link = Join-Path $BIN_DIR "airymaxrt.cmd"
    $vaultPassword = -join (1..64 | ForEach-Object { '{0:x}' -f (Get-Random -Maximum 16) })
    # TUI 四态：构建腿已给出结论时沿用；二进制模式落地了预置 TUI 则判 present；
    # 否则 absent:not-built。启动器与 doctor 都读这一键，缺省态不得含糊。
    $tuiState = $script:TuiState
    if (Test-Path (Join-Path $AIRY_HOME "bin\agentrt-tui.exe")) {
        $tuiState = "present"
    } elseif (-not $tuiState) {
        $tuiState = "absent:not-built"
    }
    # 0.1.21 r49：TUI 是短命令的默认前端，缺失即安装不可用。旧实现只
    # Write-Warn 后照常报成功，用户敲 airymaxrt 看不到界面。缺 TUI 判失败，
    # 除非显式 -WithoutTui。
    if ($WithoutTui) {
        $tuiState = "absent:disabled"
    } elseif ($tuiState -ne "present") {
        Write-Err "安装失败：缺少交互前端 bin\agentrt-tui.exe（状态 ${tuiState}）。"
        Write-Err "  请重新下载完整发行包；确实不需要 TUI 时用 -WithoutTui 显式跳过。"
        throw "TUI missing: $tuiState"
    }
    @(
        "# AirymaxRT 安装信息（由 install.ps1 生成，勿手改）",
        "AIRY_HOME=$AIRY_HOME",
        "AIRY_VERSION=$AIRY_VERSION",
        "AIRY_CHANNEL=$AIRY_CHANNEL",
        "AIRY_BIN_LINK=$link",
        "AIRY_TUI=$tuiState",
        "INSTALLED_AT=$(Get-Date -Format o)",
        "AIRY_VAULT_PASSWORD=$vaultPassword"
    ) | Set-Content -Path $envFile -Encoding UTF8

    $aclTools = "fs_read,fs_write,fs_list,fs_glob,fs_grep,fs_edit,fs_delete,shell_run,web_search,web_fetch,git_diff,git_exec,git_apply"
    $agents = @("coding_v1","devops_v1","backend_v1","frontend_v1","tester_v1","architect_v1",
                "product_manager_v1","data_engineer_v1","security_v1","reviewer_v1","analyst_v1")
    $aclDefault = ($agents | ForEach-Object { "$_=$aclTools" }) -join ";"
    $envScript = @(
        "# AgentRT 运行环境（由 install.ps1 生成，source 使用）",
        ('$env:AIRY_HOME = "' + $AIRY_HOME + '"'),
        'if (-not $env:AIRY_RUNTIME_DIR) { $env:AIRY_RUNTIME_DIR = Join-Path $env:AIRY_HOME "run" }',
        'if (-not $env:AIRY_DATA_DIR) { $env:AIRY_DATA_DIR = Join-Path $env:AIRY_HOME "data" }',
        'if (-not $env:AIRY_LOG_DIR) { $env:AIRY_LOG_DIR = Join-Path $env:AIRY_HOME "data\agentrt\logs" }',
        'if (-not $env:AIRY_CACHE_DIR) { $env:AIRY_CACHE_DIR = Join-Path $env:AIRY_HOME "data\agentrt\cache" }',
        'if (-not $env:AIRY_TMP_DIR) { $env:AIRY_TMP_DIR = Join-Path $env:AIRY_HOME "data\agentrt\tmp" }',
        'if (-not $env:AIRY_WORKSPACE_DIR) { $env:AIRY_WORKSPACE_DIR = Join-Path $env:AIRY_HOME "data\agentrt\workspaces" }',
        'if (-not $env:AIRY_CONFIG_DIR) { $env:AIRY_CONFIG_DIR = Join-Path $env:AIRY_HOME "config" }',
        'if (-not $env:AIRY_BIN_DIR) { $env:AIRY_BIN_DIR = Join-Path $env:AIRY_HOME "bin" }',
        'if (-not $env:AIRY_LIB_DIR) { $env:AIRY_LIB_DIR = Join-Path $env:AIRY_HOME "lib" }',
        ('if (-not $env:AIRY_AGENT_ACL) { $env:AIRY_AGENT_ACL = "' + $aclDefault + '" }'),
        'if (-not $env:PYTHONPYCACHEPREFIX) { $env:PYTHONPYCACHEPREFIX = Join-Path $env:AIRY_HOME "data\agentrt\cache\pycache" }',
        '$env:PATH = (Join-Path $env:AIRY_HOME "bin") + [IO.Path]::PathSeparator + $env:PATH'
    )
    $envScript | Set-Content -Path (Join-Path $AIRY_HOME "bin\agentrt-env.ps1") -Encoding UTF8

    # cmd 侧同构的环境脚本：启动器是 .cmd，无法 source .ps1，缺了这份就等于
    # 每个会话都没有 AIRY_* 目录变量，日志/配置/工作区全部落到进程默认目录。
    # 与 install.sh 的 launcher 环境段保持同一组键与同一组默认值。
    $envCmd = @(
        "@echo off",
        "rem AgentRT runtime environment (generated by install.ps1, called by the launcher)",
        ('set "AIRY_HOME=' + $AIRY_HOME + '"'),
        'if not defined AIRY_RUNTIME_DIR set "AIRY_RUNTIME_DIR=%AIRY_HOME%\run"',
        'if not defined AIRY_DATA_DIR set "AIRY_DATA_DIR=%AIRY_HOME%\data"',
        'if not defined AIRY_LOG_DIR set "AIRY_LOG_DIR=%AIRY_HOME%\data\agentrt\logs"',
        'if not defined AIRY_CACHE_DIR set "AIRY_CACHE_DIR=%AIRY_HOME%\data\agentrt\cache"',
        'if not defined AIRY_TMP_DIR set "AIRY_TMP_DIR=%AIRY_HOME%\data\agentrt\tmp"',
        'if not defined AIRY_WORKSPACE_DIR set "AIRY_WORKSPACE_DIR=%AIRY_HOME%\data\agentrt\workspaces"',
        'if not defined AIRY_CONFIG_DIR set "AIRY_CONFIG_DIR=%AIRY_HOME%\config"',
        'if not defined AIRY_BIN_DIR set "AIRY_BIN_DIR=%AIRY_HOME%\bin"',
        'if not defined AIRY_LIB_DIR set "AIRY_LIB_DIR=%AIRY_HOME%\lib"',
        ('if not defined AIRY_AGENT_ACL set "AIRY_AGENT_ACL=' + $aclDefault + '"'),
        'if not defined PYTHONPYCACHEPREFIX set "PYTHONPYCACHEPREFIX=%AIRY_HOME%\data\agentrt\cache\pycache"',
        'set "PATH=%AIRY_HOME%\bin;%PATH%"'
    )
    $envCmd | Set-Content -Path (Join-Path $AIRY_HOME "bin\agentrt-env.cmd") -Encoding ASCII

    # Windows 原生引导件：POSIX 侧是 agentrt-bootstrap.sh，Windows 无 bash，
    # 但引导语义相同——supervisor_d 是唯一启动路径，就绪判据是回环网关端口。
    # 与启动器一起生成，二进制模式（无源码树）同样可用；逻辑唯一落点在此，
    # 启动器只透传 start/stop/status/doctor 子命令，不复制判定。
    $bootstrap = @'
# AgentRT bootstrap/status/doctor (generated by install.ps1; do not edit here)
# supervisor_d is the only launch path; readiness is the gateway loopback port.
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
if ($env:AIRY_HOME) { $root = $env:AIRY_HOME }
# supervisor prefers AIRY_HOME (falling back to the OS user profile root);
# export it so status/doctor/start always share one root, even when this
# script is invoked directly.
$env:AIRY_HOME = $root
$bin = Join-Path $root 'bin'
$run = Join-Path $root 'run'
$sup = Join-Path $bin 'supervisor_d.exe'
$portFile = Join-Path $run 'gateway.port'
$cmd = 'start'
if ($args.Count -ge 1 -and "$($args[0])") { $cmd = [string]$args[0] }
$asJson = @($args | Where-Object { $_ -eq '--json' }).Count -gt 0

function Get-GwPort {
    $p = 2027
    if (Test-Path $portFile) {
        $raw = (Get-Content $portFile -Raw).Trim()
        if ($raw -match '^[0-9]+$') { $p = [int]$raw }
    }
    return $p
}

function Test-Port([int]$Port) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $task = $client.ConnectAsync('127.0.0.1', $Port)
        return ($task.Wait(400) -and $client.Connected)
    } catch { return $false } finally { $client.Dispose() }
}

function Test-Sup {
    if (-not (Test-Path $sup)) { return $false }
    & $sup status *> $null
    return ($LASTEXITCODE -eq 0)
}

function Get-EnvValue([string]$Key) {
    $f = Join-Path $root 'config\install.env'
    if (-not (Test-Path $f)) { return '' }
    foreach ($line in Get-Content $f) {
        if ($line -like "$Key=*") { return $line.Substring($Key.Length + 1).Trim() }
    }
    return ''
}

# status 自证要在任意 PowerShell 宿主成立：Get-FileHash 属 Utility 模块，
# 模块自动加载在受限/异构宿主里可能整段缺席（Windows 腿实证），改用 .NET
# 直接算摘要，不依赖任何模块解析。
function Get-Sha256([string]$Path) {
    $h = [System.Security.Cryptography.SHA256]::Create()
    $s = [System.IO.File]::OpenRead($Path)
    try { return ([System.BitConverter]::ToString($h.ComputeHash($s)) -replace '-', '').ToLower() }
    finally { $s.Dispose(); $h.Dispose() }
}

function Invoke-Doctor {
    $fatal = 0
    foreach ($n in @('airy_cli', 'supervisor_d', 'gateway_d', 'agent_d')) {
        if (Test-Path (Join-Path $bin "$n.exe")) { Write-Host "[PASS] $n.exe" }
        else { Write-Host "[FAIL] $n.exe missing"; $fatal++ }
    }
    foreach ($rel in @('config\install.env', 'config\profile.env')) {
        if (Test-Path (Join-Path $root $rel)) { Write-Host "[PASS] $rel" }
        else { Write-Host "[FAIL] $rel missing"; $fatal++ }
    }
    if (Test-Path (Join-Path $root 'config\cupolas\permission_rules.yaml')) {
        Write-Host '[PASS] permission_rules.yaml'
    } else {
        Write-Host '[WARN] permission_rules.yaml missing; tool calls fail closed'
    }
    $tui = Get-EnvValue 'AIRY_TUI'
    if ($tui -eq 'present') { Write-Host '[PASS] TUI: present' }
    else { Write-Host "[WARN] TUI: $tui" }
    if (Test-Sup) { Write-Host '[PASS] supervisor responding' }
    else { Write-Host '[WARN] supervisor not running; start with: airymaxrt start' }
    if ($fatal -gt 0) {
        Write-Host "[FAIL] doctor: $fatal critical check(s) failed"
        return 1
    }
    Write-Host '[PASS] doctor: install tree is complete'
    return 0
}

if ($cmd -eq 'start' -or $cmd -eq 'bootstrap') {
    if (-not (Test-Path $sup)) { Write-Host '[FAIL] supervisor_d.exe missing'; exit 1 }
    New-Item -ItemType Directory -Force -Path $run | Out-Null
    $env:AIRY_HOME = $root
    if (-not $env:AIRY_RUNTIME_DIR) { $env:AIRY_RUNTIME_DIR = $run }
    $port = Get-GwPort
    if (Test-Port $port) { exit 0 }
    Start-Process -FilePath $sup -WorkingDirectory $root -WindowStyle Hidden | Out-Null
    $deadline = (Get-Date).AddSeconds(120)
    while ((Get-Date) -lt $deadline) {
        if (Test-Port $port) { exit 0 }
        Start-Sleep -Milliseconds 500
    }
    Write-Host "[FAIL] gateway 127.0.0.1:$port not ready in 120s (logs: $root\logs)"
    exit 1
}

if ($cmd -eq 'stop') {
    if (-not (Test-Path $sup)) { Write-Host '[FAIL] supervisor_d.exe missing'; exit 1 }
    & $sup stop
    exit $LASTEXITCODE
}

if ($cmd -eq 'doctor') { exit (Invoke-Doctor) }

if ($cmd -eq 'status') {
    $comps = [ordered]@{}
    $fatal = 0
    foreach ($n in @('airy_cli', 'supervisor_d', 'gateway_d', 'agent_d')) {
        $ok = Test-Path (Join-Path $bin "$n.exe")
        $comps[$n] = $ok
        if (-not $ok) { $fatal++ }
    }
    $comps['agentrt-tui'] = Test-Path (Join-Path $bin 'agentrt-tui.exe')
    $port = Get-GwPort
    # 安装树自证：逐件与 install-manifest.json 对账（与 POSIX status_bins 同
    # 契约：name/size/sha256/version/drift；version 取 tag 后缀，不带 v）。
    $bins = @()
    $driftN = 0
    $manPath = Join-Path $root 'install-manifest.json'
    $manIndex = @{}
    if (Test-Path -LiteralPath $manPath) {
        try {
            $man = Get-Content -LiteralPath $manPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($e in @($man.entries)) {
                if ($e -and $e.path) { $manIndex[[string]$e.path] = $e }
            }
        } catch { $manIndex = @{} }
    }
    foreach ($f in @(Get-ChildItem -LiteralPath $bin -File -ErrorAction SilentlyContinue)) {
        $sha = Get-Sha256 $f.FullName
        $e = $manIndex[('bin/' + $f.Name)]
        $bver = 'unknown'
        $drift = $false
        if ($e) {
            if ($e.tag) { $bver = ([string]$e.tag) -replace '^tag:', '' }
            if ($e.sha256 -and ([string]$e.sha256) -ne $sha) { $drift = $true; $driftN = $driftN + 1 }
        }
        $bins += [pscustomobject]@{
            name = $f.Name
            size = $f.Length
            sha256 = $sha
            version = $bver
            drift = $drift
        }
    }
    $st = [ordered]@{
        ok = ($fatal -eq 0)
        home = $root
        version = (Get-EnvValue 'AIRY_VERSION')
        tui = (Get-EnvValue 'AIRY_TUI')
        supervisor = (Test-Sup)
        gateway_port = $port
        gateway_ready = (Test-Port $port)
        components = $comps
        binaries = @($bins)
        bin_drift = $driftN
    }
    if ($asJson) { $st | ConvertTo-Json -Depth 4; exit 0 }
    foreach ($k in $st.Keys) { Write-Host ("{0}: {1}" -f $k, $st[$k]) }
    if (-not $st.ok) { exit 1 }
    exit 0
}

Write-Host "[FAIL] unknown command: $cmd"
Write-Host 'usage: airymaxrt-bootstrap.ps1 start|stop|status [--json]|doctor'
exit 2
'@
    $bootstrap | Set-Content -Path (Join-Path $AIRY_HOME "bin\airymaxrt-bootstrap.ps1") -Encoding UTF8

    # 卸载薄壳：本地安装器优先，缺失时回落发布面附件（§12.12 唯一事实源）。
    # 单一职责——定位 install.ps1 并透传 -Uninstall，不自持任何卸载逻辑。
    $uninstallStub = (@'
$ErrorActionPreference = 'Stop'
$root = '__AIRY_ROOT__'
$installer = Join-Path $root 'scripts\install.ps1'
if (-not (Test-Path $installer)) {
    $installer = Join-Path $env:TEMP ('agentrt-install-' + $PID + '.ps1')
    Remove-Item $installer -Force -ErrorAction SilentlyContinue
    curl.exe -fsSL --max-time 60 -o $installer '__RELEASE_BASE__/latest/install.ps1'
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $installer) -or (Get-Item $installer).Length -eq 0) {
        Remove-Item $installer -Force -ErrorAction SilentlyContinue
        Write-Host "[FAIL] 卸载器不可用：本地缺失且发布面附件拉取失败"
        Write-Host "   请重试：irm __RELEASE_BASE__/latest/install.ps1 | iex"
        exit 1
    }
}
& $installer -Uninstall -Prefix $root
exit $LASTEXITCODE
'@).Replace('__AIRY_ROOT__', $AIRY_HOME.Replace("'", "''")).Replace('__RELEASE_BASE__', $AIRY_RELEASE_BASE)
    $uninstallStub | Set-Content -Path (Join-Path $AIRY_HOME "bin\airymaxrt-uninstall.ps1") -Encoding UTF8

    $launcher = Join-Path $AIRY_HOME "bin\airymaxrt.cmd"
    $escapedHome = $AIRY_HOME.Replace('"','""')
    $cmdContent = @(
        "@echo off",
        "setlocal",
        ("set ""AIRY_HOME={0}""" -f $escapedHome),
        "if exist ""%AIRY_HOME%\config\install.env"" (",
        "  for /f ""tokens=2 delims=="" %%a in ('findstr /b ""AIRY_HOME="" ""%AIRY_HOME%\config\install.env"" 2^>nul') do set ""AIRY_HOME=%%a""",
        ")",
        "if exist ""%AIRY_HOME%\bin\agentrt-env.cmd"" call ""%AIRY_HOME%\bin\agentrt-env.cmd""",
        "if /i ""%~1""==""uninstall"" (",
        '  powershell -NoProfile -ExecutionPolicy Bypass -File "%AIRY_HOME%\bin\airymaxrt-uninstall.ps1"',
        "  exit /b",
        ")",
        "if /i ""%~1""==""start"" goto :boot",
        "if /i ""%~1""==""stop"" goto :boot",
        "if /i ""%~1""==""status"" goto :boot",
        "if /i ""%~1""==""doctor"" goto :boot",
        "if /i ""%~1""==""bootstrap"" goto :boot",
        "if not exist ""%AIRY_HOME%\bin\airy_cli.exe"" goto :notfound",
        "if /i ""%~1""==""setup"" goto :setup",
        "if ""%~1""=="""" (",
        '  powershell -NoProfile -ExecutionPolicy Bypass -File "%AIRY_HOME%\bin\airymaxrt-bootstrap.ps1" start',
        '  powershell -NoProfile -ExecutionPolicy Bypass -Command "if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) { exit 1 }"',
        "  if errorlevel 1 (",
        '    "%AIRY_HOME%\bin\airy_cli.exe" -p',
        "  ) else (",
        '    "%AIRY_HOME%\bin\airy_cli.exe" --tui',
        "  )",
        ") else (",
        "  ""%AIRY_HOME%\bin\airy_cli.exe"" %*",
        ")",
        "exit /b %ERRORLEVEL%",
        ":setup",
        'powershell -NoProfile -ExecutionPolicy Bypass -File "%AIRY_HOME%\bin\airymaxrt-bootstrap.ps1" start',
        '"%AIRY_HOME%\bin\airy_cli.exe" key %2 %3 %4 %5 %6 %7 %8 %9',
        "exit /b %ERRORLEVEL%",
        ":boot",
        'powershell -NoProfile -ExecutionPolicy Bypass -File "%AIRY_HOME%\bin\airymaxrt-bootstrap.ps1" %*',
        "exit /b %ERRORLEVEL%",
        ":notfound",
        "echo [FAIL] airy_cli.exe not found under %AIRY_HOME%\bin",
        ("echo   Reinstall: irm {0}/latest/install.ps1 ^| iex" -f $AIRY_RELEASE_BASE),
        "exit /b 1"
    )
    $cmdContent | Set-Content -Path $launcher -Encoding ASCII

    New-Item -ItemType Directory -Force -Path $BIN_DIR | Out-Null
    Copy-Item $launcher $link -Force
    Write-OK "启动器: $link → $launcher"

    # 新终端可直接输入 airymaxrt：POSIX 侧写 rc 文件，Windows 侧对应写用户 PATH。
    # 只在缺失时追加，标记写进 install.env 供卸载时剔除。
    try {
        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        if ($null -eq $userPath) { $userPath = '' }
        $binNorm = $BIN_DIR.TrimEnd('\')
        $present = @($userPath -split ';' | Where-Object { $_ -ne '' -and $_.TrimEnd('\') -ieq $binNorm }).Count -gt 0
        if ($present) {
            Write-OK "PATH 引导: $BIN_DIR 已在用户 PATH 中"
        } else {
            $joined = if ($userPath -and -not $userPath.EndsWith(';')) { "$userPath;$BIN_DIR" } else { "$userPath$BIN_DIR" }
            [Environment]::SetEnvironmentVariable('Path', $joined, 'User')
            Add-Content -Path $envFile -Value 'AIRY_USER_PATH=yes'
            Write-OK "PATH 引导: 已将 $BIN_DIR 写入用户 PATH（新开终端生效）"
        }
        $procPresent = @($env:PATH -split ';' | Where-Object { $_ -ne '' -and $_.TrimEnd('\') -ieq $binNorm }).Count -gt 0
        if (-not $procPresent) { $env:PATH = "$BIN_DIR;$env:PATH" }
    } catch {
        Write-Warn "PATH 引导: 写入用户 PATH 失败（$($_.Exception.Message)），请手动加入 $BIN_DIR"
    }

    if ($ScriptPath -and (Test-Path -LiteralPath $ScriptPath)) {
        Copy-Item -LiteralPath $ScriptPath (Join-Path $AIRY_HOME "scripts\install.ps1") -Force -ErrorAction SilentlyContinue
    } else {
        Write-Warn "一键安装模式无脚本实体，跳过 scripts\\install.ps1 副本（不影响运行与状态校验）"
    }
    # 清单必须在全部安装件落地之后写（含 scripts\install.ps1 副本），否则清单
    # 天生缺件、status 的 bin_drift 语义失效。
    Write-InstallManifest
    Write-OK "安装位置已固化: install.env + airymaxrt.cmd"
}

function Verify-Daemons {
    param([switch]$Strict)
    $list = @(Get-ExpectedDaemons)
    if ($list.Count -eq 0) {
        if ($Strict) {
            Write-Err "daemon 校验失败：bin\*_d.exe 不存在（制品不完整）"
            exit 1
        }
        Write-Warn "daemon 校验未全通过：bin\*_d.exe 不存在"
        return
    }
    $missing = @()
    foreach ($d in $list) {
        if (-not (Test-Path (Join-Path $AIRY_HOME "bin\$d.exe"))) { $missing += $d }
    }
    if ($missing.Count -gt 0) {
        if ($Strict) {
            Write-Err "daemon 校验失败，缺失: $($missing -join ' ')（二进制包不完整，请检查 release 制品）"
            exit 1
        }
        Write-Warn "daemon 校验未全通过，缺失: $($missing -join ' ')"
    } else {
        Write-OK "$($list.Count) 个 daemon 全部就位"
    }
}

Write-Host ""
Write-Host "  ┌─────────────────────────────────────────────────────┐" -ForegroundColor Cyan
Write-Host "  │         Airymax Agent Platform Engineering          │" -ForegroundColor Cyan
Write-Host "  │=====================================================│" -ForegroundColor Cyan
Write-Host "  │     Runtime · Frame · SpuerAgent · All-in-one       │" -ForegroundColor Cyan
Write-Host "  │=====================================================│" -ForegroundColor Cyan
Write-Host "  │ `"Agents, To the open air. To OpenAirymax. To hope.`" │" -ForegroundColor Cyan
Write-Host "  └─────────────────────────────────────────────────────┘" -ForegroundColor Cyan
Write-Host ""

Write-Info "Airymax AgentRT 安装程序"
Write-Info "AIRY_HOME = $AIRY_HOME | 模式 = $Mode"

if ($DryRun) {
    Write-Info "dry-run: version=$AIRY_VERSION channel=$AIRY_CHANNEL profile=$AiryProfile reinstall=$([bool]$Reinstall)"
    Write-Info "dry-run: tui=$(-not $WithoutTui) maths=$(-not $WithoutMaths) from-file=$FromFile"
    Write-Info "dry-run: 不会执行下载/构建/写盘/修改 PATH；去掉 -DryRun 实际安装"
    exit 0
}

Require-Cmd "curl"
Init-Home

$installed = $false
$script:BinaryFatal = $false
$releaseUrl = $env:AIRY_RELEASE_URL
if (-not $releaseUrl -and $Mode -ne "source") {
    $releaseTag = if ($AiryVersionSpecified) { $AIRY_VERSION } else { "latest" }
    $releaseUrl = "$AIRY_RELEASE_BASE/$releaseTag/manifest.$AIRY_CHANNEL.json"
}
if ($FromFile) {
    if (-not (Install-Binary $FromFile)) {
        Write-Err "离线包安装失败，退出（fail-closed）"
        exit 1
    }
    $installed = $true
}
elseif ($Mode -eq "binary" -or ($Mode -eq "auto" -and $releaseUrl)) {
    $installed = Install-Binary $releaseUrl
}
elseif ($Mode -eq "binary") { Write-Err "模式 binary 需要 AIRY_RELEASE_URL"; exit 1 }

if (-not $installed) {
    if ($Mode -eq "binary" -or $script:BinaryFatal) {
        Write-Err "二进制安装失败，拒绝回退源码构建（fail-closed）"
        exit 1
    }
    Write-Info "进入源码构建模式（${Mode}）"
    Check-Toolchain
    if ($Mode -ne "source") {
        Fetch-PrebuiltModule "atoms" $env:AIRY_ATOMS_PREBUILT_URL "atoms"
        Fetch-PrebuiltModule "memoryrovol" $env:AIRY_MEMORYROVOL_PREBUILT_URL "memoryrovol"
    }
    Build-FromSource
}

Init-Secrets
Seed-Plugin-Policy
Install-MathsToolkit
Finalize-Install
Save-Profile
if ($installed) { Verify-Daemons -Strict } else { Verify-Daemons }

Write-Host ""
Write-Host "安装位置:   $AIRY_HOME" -ForegroundColor Green
Write-Host "可执行文件: $AIRY_HOME\bin\" -ForegroundColor Green
Write-Host "日志目录:   $(if ($env:AIRY_LOG_DIR) { $env:AIRY_LOG_DIR } else { Join-Path $AIRY_HOME 'data\agentrt\logs' })（AIRY_LOG_DIR 可覆盖）" -ForegroundColor Green
Write-Host "启动器:     $BIN_DIR\airymaxrt.cmd（已加入用户 PATH，新开终端后输入 airymaxrt 即启动）" -ForegroundColor Green
Write-Host "配置密钥:   airymaxrt setup（或设置 AIRY_LLM_API_KEY 后运行安装器自动写入）" -ForegroundColor Green
Write-Host "卸载:       install.ps1 -Uninstall 或 airymaxrt.cmd uninstall" -ForegroundColor Green
Write-OK "安装完成"
