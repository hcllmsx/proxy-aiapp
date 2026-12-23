param(
    [switch]$Web,
    [switch]$Status,
    [switch]$CheckUpdate,
    [switch]$InstallAll,
    [switch]$UninstallAll,
    # 开发工具复用：只处理 Antigravity CLI 代理，不触碰任何目标应用
    [switch]$CliInstall,
    [switch]$CliUninstall,
    [string[]]$CliSlotKeys = @(),
    # 开发工具复用：按槽位键安装 / 卸载（含 WhatsApp 这类启动器型目标）
    [switch]$SlotInstall,
    [switch]$SlotUninstall,
    [string[]]$SlotKeys = @()
)

# Proxy-AiApp 安装工具 · 基于 GPL-3.0 协议开源
# 作者：莫莫先生 (hcllmsx) · B站：https://space.bilibili.com/255947051

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$CoreDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$AppRoot = Split-Path -Parent $CoreDir
Set-Location $AppRoot

$ConfigFile = Join-Path $CoreDir "config.json"
$WebFile    = Join-Path $AppRoot "index.html"
$GithubRepo = "hcllmsx/proxy-aiapp"
$CurrentVer = "26.12.23"

# ---------------------------------------------------------------------------
# 微软商店（MSIX / UWP）应用目标
# 包目录名带版本号且随更新变化，运行时通过 Get-AppxPackage 动态发现，
# 应用自更新后重新执行一次安装即等于重新注入。
# ---------------------------------------------------------------------------
$MsixApps = @(
    [PSCustomObject]@{
        Key          = "claude"
        Name         = "Claude Desktop"
        ExeName      = "Claude.exe"
        PackageNames = @("Claude")
        SubDir       = "app"
        ProcessNames = @("Claude")
    }
)

# ---------------------------------------------------------------------------
# 启动器型目标（包目录写不进去，只能运行时注入）
#
# 微软商店应用的包目录在 C:\Program Files\WindowsApps 下，对普通进程只读，
# 投放 version.dll 必然失败。因此改用「运行时注入」：把 ProxyLauncher.exe
# 放到 core\ 目录并创建开始菜单 / 桌面快捷方式，由启动器激活应用并在进程
# 刚起来的一瞬注入代理 DLL。
#
# 这里用一张表描述所有启动器型目标，新增商店应用只需加一段：
#   StartAppNamePattern / StartAppIdPattern —— 开始菜单里识别这个应用
#   PackageNamePattern                      —— 商店包名匹配规则
#   RootProcess                             —— 宿主进程名（不含 .exe）
#   ChildProcesses                          —— 需要注入的子进程（含 .exe）
#   TargetProcesses                         —— target_processes 里同步增删的条目
# ---------------------------------------------------------------------------
$LauncherName = "ProxyLauncher.exe"

$LauncherApps = @(
    [PSCustomObject]@{
        Key                = "whatsapp"
        Name               = "WhatsApp"
        ShortcutName       = "WhatsApp（代理）"
        IconName           = "WhatsApp.ico"
        StartAppNamePattern = "WhatsApp"
        StartAppIdPattern   = "WhatsApp"
        PackageNamePattern  = "WhatsApp"
        RootProcess        = "WhatsApp.Root"
        ChildProcesses     = @("msedgewebview2.exe")
        TargetProcesses    = @("WhatsApp.Root.exe", "msedgewebview2.exe")
        # 本地登录/授权回调端口（OAuth 本地服务器）。为空表示该目标不涉及。
        LoginCallbackPorts = @()
    },
    [PSCustomObject]@{
        # 微软商店版 ChatGPT 的包名是 OpenAI.Codex，但开始菜单里显示名是 ChatGPT
        Key                = "chatgpt"
        Name               = "ChatGPT"
        ShortcutName       = "ChatGPT（代理）"
        IconName           = "ChatGPT.ico"
        StartAppNamePattern = "^ChatGPT$"
        StartAppIdPattern   = "OpenAI\.Codex|ChatGPT"
        PackageNamePattern  = "OpenAI\.Codex|ChatGPT"
        RootProcess        = "ChatGPT"
        # Electron 应用：界面与网络栈都在 ChatGPT.exe 的 utility 子进程里，
        # 另外 codex.exe（Rust CLI）负责真正的 API 通信，三者都要注入。
        ChildProcesses     = @("ChatGPT.exe", "codex.exe")
        TargetProcesses    = @("ChatGPT.exe", "codex.exe")
        # ChatGPT 登录时会在本机起一个 OAuth 回调服务器，候选端口写死在
        # app.asar 里（app_EMoamEEZ73f0CkXaXp7hrann 的端口列表 [1455,1457]）。
        # 若这些端口被系统排除（Hyper-V / 容器 / 虚拟化会预留大批端口），
        # 登录会直接失败并报 os error 10013，与代理注入无关。
        LoginCallbackPorts = @(1455, 1457)
    }
)

# ---------------------------------------------------------------------------
# 环境变量启动型目标（Unsloth Studio 等）
#
# 与上面的商店应用不同，这类目标不需要注入 version.dll：更新器（Python
# urllib / httpx）只读 HTTPS_PROXY / HTTP_PROXY / NO_PROXY 环境变量，
# 不读系统代理设置。因此由 ProxyLauncher.exe 在启动瞬间注入这些变量，
# 让 GitHub 引擎更新走本地代理，同时用 NO_PROXY 把 ModelScope 模型下载
# 保持直连（用户已配置 ModelScope 且速度很快，不做改动）。
# ---------------------------------------------------------------------------
$EnvLauncherApps = @(
    [PSCustomObject]@{
        Key                = "unsloth"
        Name               = "Unsloth Studio"
        ShortcutName       = "Unsloth（代理）"
        IconName           = "Unsloth.ico"
        ExeName            = "unsloth-studio.exe"
        DisplayNamePattern = "Unsloth"
        DefaultNoProxy     = "127.0.0.1,localhost,::1,modelscope.cn,.modelscope.cn"
    }
)

# 快捷方式图标：优先用发布包里的 assets\img\<IconName>。
# 复制到 core\ 与启动器同目录，快捷方式指向这份绝对路径，避免包目录被移动后图标失效。
function Install-LauncherIcon {
    param([PSCustomObject]$App)
    $src = Join-Path $AppRoot "assets\img\$($App.IconName)"
    if (-not (Test-Path $src)) { return $null }
    $dst = Join-Path $CoreDir $App.IconName
    try {
        Copy-Item $src $dst -Force -ErrorAction Stop
        return $dst
    } catch {
        Write-Host "  [!] 复制快捷方式图标失败：$($_.Exception.Message)" -ForegroundColor Yellow
        return $null
    }
}

function Get-LauncherAumid {
    param([PSCustomObject]$App)
    # 首选 Get-StartApps：它直接给出 AUMID（<包家族名>!<应用 ID>）
    try {
        foreach ($a in @(Get-StartApps -ErrorAction Stop)) {
            if (-not $a.AppID -or -not $a.AppID.Contains("!")) { continue }
            if (($a.Name -match $App.StartAppNamePattern) -or ($a.AppID -match $App.StartAppIdPattern)) {
                return [string]$a.AppID
            }
        }
    } catch {}

    # 兜底：读包清单里的 Application Id 自行拼装
    try {
        $pkg = @(Get-AppxPackage -ErrorAction Stop | Where-Object { $_.Name -match $App.PackageNamePattern }) | Select-Object -First 1
        if ($pkg -and $pkg.InstallLocation -and $pkg.PackageFamilyName) {
            $manifest = Join-Path $pkg.InstallLocation "AppxManifest.xml"
            if (Test-Path $manifest) {
                $xml = [xml](Get-Content $manifest -Raw -Encoding UTF8)
                $apps = @($xml.Package.Applications.Application)
                # 清单里除了主应用还可能有扩展宿主等其它 Application，优先取 Id="App"
                $app = @($apps | Where-Object { $_.Id -eq "App" }) | Select-Object -First 1
                if (-not $app) { $app = $apps | Select-Object -First 1 }
                if ($app -and $app.Id) {
                    return "$($pkg.PackageFamilyName)!$($app.Id)"
                }
            }
        }
    } catch {}
    return $null
}

# 快捷方式落点：开始菜单（主）+ 桌面（便捷），目录不存在就跳过
function Get-LauncherShortcutPaths {
    param([PSCustomObject]$App)
    $paths = @()
    try {
        $programs = [Environment]::GetFolderPath("Programs")
        if ($programs) { $paths += (Join-Path $programs "$($App.ShortcutName).lnk") }
    } catch {}
    try {
        $desktop = [Environment]::GetFolderPath("Desktop")
        if ($desktop) { $paths += (Join-Path $desktop "$($App.ShortcutName).lnk") }
    } catch {}
    return @($paths)
}

function Get-LauncherSlotStatus {
    param([PSCustomObject]$App)
    $aumid = Get-LauncherAumid $App
    $launcher = Join-Path $CoreDir $LauncherName
    $shortcut = @(Get-LauncherShortcutPaths $App | Where-Object { Test-Path $_ })
    # 登录回调端口被系统排除时，登录必失败（os error 10013），与代理无关。
    # 状态里带上这个信息，网页端可以给出提示。
    $conflicts = Get-LoginCallbackPortConflicts -App $App
    return [PSCustomObject]@{
        Key          = $App.Key
        Name         = $App.Name
        ExeName      = "$($App.RootProcess).exe"
        Kind         = "launcher"
        ProcessNames = @($App.RootProcess)
        Found        = ($null -ne $aumid)
        Directory    = if ($aumid) { $aumid } else { "" }
        Installed    = ((Test-Path $launcher) -and ($shortcut.Count -gt 0))
        Aumid        = if ($aumid) { $aumid } else { "" }
        LauncherApp  = $App
        PortConflict = ($conflicts.Count -gt 0)
        PortConflicts = @($conflicts | ForEach-Object { $_.Port })
    }
}

# 探测环境变量启动型目标的可执行文件路径。
# 优先级：网页端/配置里手动指定 > 桌面与开始菜单快捷方式 > 卸载注册表 > 常见安装位置。
# 探测不到时返回 $null，由网页端引导用户点「选择路径」手动指定。
function Get-EnvLauncherExePath {
    param([PSCustomObject]$App)
    $exeName = $App.ExeName

    # 1) 用户在网页端指定的路径（最高优先级）
    try {
        if (Test-Path $ConfigFile) {
            $cfg = Get-Content $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $configured = [string]$cfg.($App.Key).exe_path
            if ($configured -and (Test-Path $configured -PathType Leaf) -and
                ([System.IO.Path]::GetFileName($configured) -ieq $exeName)) {
                return [System.IO.Path]::GetFullPath($configured)
            }
        }
    } catch {}

    # 2) 官方安装器创建的桌面 / 开始菜单快捷方式
    try {
        $shell = New-Object -ComObject WScript.Shell
        $lnkCandidates = @()
        foreach ($dir in @(
            [Environment]::GetFolderPath("Desktop"),
            [Environment]::GetFolderPath("Programs"),
            (Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs"),
            (Join-Path $env:ProgramData "Microsoft\Windows\Start Menu\Programs")
        )) {
            if (-not $dir -or -not (Test-Path $dir)) { continue }
            $lnkCandidates += @(Get-ChildItem -Path $dir -Filter "*$($App.DisplayNamePattern)*.lnk" -File -ErrorAction SilentlyContinue)
        }
        foreach ($lnk in ($lnkCandidates | Select-Object -Unique)) {
            $target = [string]$shell.CreateShortcut($lnk.FullName).TargetPath
            if ($target -and (Test-Path $target -PathType Leaf) -and
                ([System.IO.Path]::GetFileName($target) -ieq $exeName)) {
                return [System.IO.Path]::GetFullPath($target)
            }
        }
    } catch {}

    # 3) 卸载注册表里的 DisplayIcon
    foreach ($hive in @(
        "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
    )) {
        try {
            $entries = @(Get-ItemProperty $hive -ErrorAction Stop | Where-Object {
                $_.DisplayName -match $App.DisplayNamePattern -and $_.DisplayIcon
            })
            foreach ($e in $entries) {
                $icon = ([string]$e.DisplayIcon) -replace ',\d+\s*$', ''
                $icon = $icon.Trim('"')
                if ($icon -and (Test-Path $icon -PathType Leaf) -and
                    ([System.IO.Path]::GetFileName($icon) -ieq $exeName)) {
                    return [System.IO.Path]::GetFullPath($icon)
                }
                $dir = Split-Path -Parent $icon
                if ($dir) {
                    $cand = Join-Path $dir $exeName
                    if (Test-Path $cand -PathType Leaf) { return [System.IO.Path]::GetFullPath($cand) }
                }
            }
        } catch {}
    }

    # 4) 常见安装位置（含自定义安装在盘符根目录的 Unsloth 目录）
    $candidates = @()
    foreach ($drive in @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue)) {
        $candidates += Join-Path ($drive.Root + $App.DisplayNamePattern) $exeName
    }
    $candidates += (Join-Path $env:LOCALAPPDATA "Programs\$($App.DisplayNamePattern)\$exeName")
    $candidates += (Join-Path $env:USERPROFILE ".unsloth\studio\$exeName")
    if ($env:ProgramFiles) {
        $candidates += (Join-Path $env:ProgramFiles "$($App.DisplayNamePattern)\$exeName")
    }
    if (${env:ProgramFiles(x86)}) {
        $candidates += (Join-Path ${env:ProgramFiles(x86)} "$($App.DisplayNamePattern)\$exeName")
    }
    foreach ($c in $candidates) {
        if ($c -and (Test-Path $c -PathType Leaf)) { return [System.IO.Path]::GetFullPath($c) }
    }
    return $null
}

function Get-EnvLauncherSlotStatus {
    param([PSCustomObject]$App)
    $exePath = Get-EnvLauncherExePath $App
    $launcher = Join-Path $CoreDir $LauncherName
    $shortcuts = @(Get-LauncherShortcutPaths $App | Where-Object { Test-Path $_ })
    return [PSCustomObject]@{
        Key            = $App.Key
        Name           = $App.Name
        ExeName        = $App.ExeName
        ExePath        = if ($exePath) { $exePath } else { "" }
        Kind           = "env_launcher"
        ProcessNames   = @()
        Found          = ($null -ne $exePath)
        PathMissing    = ($null -eq $exePath)
        Directory      = if ($exePath) { Split-Path -Parent $exePath } else { "" }
        Installed      = ((Test-Path $launcher) -and ($shortcuts.Count -gt 0))
        EnvLauncherApp = $App
    }
}

# 回写环境变量启动型目标的配置；不碰 target_processes（这类目标不走 DLL 注入）
function Set-EnvLauncherConfigInConfig {
    param(
        [PSCustomObject]$App,
        [string]$ExePath,
        [bool]$Enabled = $true
    )
    if (-not (Test-Path $ConfigFile)) { return $false }
    try {
        $cfg = Get-Content $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $cfg.PSObject.Properties[$App.Key]) {
            $cfg | Add-Member -NotePropertyName $App.Key -NotePropertyValue ([PSCustomObject]@{}) -Force
        }
        $section = $cfg.($App.Key)
        $section | Add-Member -NotePropertyName "enabled" -NotePropertyValue $Enabled -Force
        if (-not [string]::IsNullOrWhiteSpace($ExePath)) {
            $section | Add-Member -NotePropertyName "exe_path" -NotePropertyValue $ExePath -Force
        }
        if (-not $section.PSObject.Properties["no_proxy"]) {
            $section | Add-Member -NotePropertyName "no_proxy" -NotePropertyValue $App.DefaultNoProxy -Force
        }
        $jsonOut = $cfg | ConvertTo-Json -Depth 10
        $jsonOut = ($jsonOut -replace "`r`n", "`n") -replace "`n", "`r`n"
        [System.IO.File]::WriteAllText($ConfigFile, $jsonOut + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
        return $true
    } catch {
        Write-Host "  [!] 回写 config.json 失败：$($_.Exception.Message)" -ForegroundColor Yellow
        return $false
    }
}

# 以前这里有 Test-OtherLauncherInstalled：判断「是否还有别的商店应用共用启动器」，
# 用来决定卸载时能不能删掉 core\ProxyLauncher.exe。
# 现在卸载一律不删发布包自带文件（那属于安装介质，不属于安装痕迹），
# 这个判断已经没有意义，故移除。

# ---------------------------------------------------------------------------
# 本地登录回调端口冲突检测
#
# 商店版 ChatGPT 登录时会在本机起一个 OAuth 回调服务器（http://localhost:1455），
# 端口候选写死在 app.asar 里。如果这些端口被系统排除（Hyper-V / WSL / 容器
# 之类的虚拟化组件会预留大批端口），bind 就会失败，应用报
#   登录失败: failed to start login server: ... (os error 10013)
# 这个故障发生在 bind 阶段，与代理注入完全无关——不注入也照样失败。
#
# 这里做两件事：
#   1. 读出系统当前的 TCP 排除端口范围
#   2. 检查目标需要的回调端口是否落在其中
# ---------------------------------------------------------------------------
function Get-ExcludedTcpPortRanges {
    $ranges = @()
    try {
        $out = & netsh int ipv4 show excludedportrange protocol=tcp 2>$null
        if (-not $out) { return $ranges }
        foreach ($line in @($out)) {
            # 形如：  1414        1513
            if ($line -match '^\s*(\d+)\s+(\d+)\s*\*?\s*$') {
                $ranges += [PSCustomObject]@{
                    Start = [int]$matches[1]
                    End   = [int]$matches[2]
                }
            }
        }
    } catch {}
    return @($ranges)
}

# 返回被排除端口与目标回调端口的冲突列表
function Get-LoginCallbackPortConflicts {
    param([PSCustomObject]$App)
    $conflicts = @()
    $ports = @()
    if ($App.PSObject.Properties.Name -contains "LoginCallbackPorts") {
        $ports = @($App.LoginCallbackPorts)
    }
    if ($ports.Count -eq 0) { return $conflicts }

    $ranges = Get-ExcludedTcpPortRanges
    if ($ranges.Count -eq 0) { return $conflicts }

    foreach ($p in $ports) {
        foreach ($r in $ranges) {
            if ($p -ge $r.Start -and $p -le $r.End) {
                $conflicts += [PSCustomObject]@{
                    Port  = $p
                    Start = $r.Start
                    End   = $r.End
                }
            }
        }
    }
    return @($conflicts)
}

# 有冲突时给出可执行的修复指引。
#
# 关键点：这些排除段大多不带 '*'（非管理型），是 HNS / Hyper-V 在运行时
# 动态预留的，用 `netsh delete excludedportrange` 会直接报「Access is denied」，
# 删不掉。真正有效的做法是把动态端口范围调回 Windows 默认值
# （49152 起、16384 个），HNS 就会把预留段重新分配到高端口区，
# 低端口区（1455 / 1457 所在段）自然释放。改完需要重启电脑。
function Write-LoginCallbackConflictHint {
    param(
        [PSCustomObject]$App,
        [object[]]$Conflicts
    )
    if (-not $Conflicts -or $Conflicts.Count -eq 0) { return }

    Write-Host "  [!] $($App.Name) 的登录回调端口被系统排除，登录会失败（os error 10013）" -ForegroundColor Red
    Write-Host "      冲突端口: $(($Conflicts | ForEach-Object { $_.Port }) -join ', ')" -ForegroundColor Yellow

    # 按排除段去重，逐段说明
    $seen = @{}
    foreach ($c in $Conflicts) {
        $key = "$($c.Start)-$($c.End)"
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $count = $c.End - $c.Start + 1
        Write-Host "      落在排除段: $($c.Start)-$($c.End)  ($count 个端口)" -ForegroundColor DarkGray
    }
    Write-Host ""
    Write-Host "      原因：这些低端口段多由 Hyper-V / WSL / 容器等虚拟化组件动态预留，" -ForegroundColor Cyan
    Write-Host "      它们不带 '*' 标记，无法用 netsh delete excludedportrange 删除。" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "      修复方法（需管理员身份打开 PowerShell 执行，执行后需重启电脑）:" -ForegroundColor White
    Write-Host "        netsh int ipv4 set dynamicport tcp start=49152 num=16384" -ForegroundColor White
    Write-Host "        netsh int ipv6 set dynamicport tcp start=49152 num=16384" -ForegroundColor White
    Write-Host ""
    Write-Host "      改完后虚拟化组件会把预留段挪到高端口区，冲突端口即恢复可用。" -ForegroundColor DarkGray
    Write-Host "      若提示「请求的操作需要提升」，请右键以管理员身份运行 PowerShell。" -ForegroundColor DarkGray
    Write-Host ""
}

# 把检测到的 AUMID 回写进 config.json，启动器按它激活应用。
# 同时同步 <key>.enabled 与 target_processes 里的相关进程名，
# 保证「装上 = 生效、卸掉 = 彻底不生效」，重装时也能自动加回来。
# -Enabled $false 时从 target_processes 摘除该目标的进程，
# 否则像 msedgewebview2.exe 这种全局匹配项会继续把别的应用误注入。
function Set-LauncherConfigInConfig {
    param(
        [PSCustomObject]$App,
        [string]$Aumid,
        [bool]$Enabled = $true
    )
    if (-not (Test-Path $ConfigFile)) { return $false }
    try {
        $cfg = Get-Content $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $cfg.PSObject.Properties[$App.Key]) {
            $cfg | Add-Member -NotePropertyName $App.Key -NotePropertyValue ([PSCustomObject]@{}) -Force
        }
        $section = $cfg.($App.Key)
        if (-not [string]::IsNullOrWhiteSpace($Aumid)) {
            $section | Add-Member -NotePropertyName "aumid" -NotePropertyValue $Aumid -Force
        }
        $section | Add-Member -NotePropertyName "enabled" -NotePropertyValue $Enabled -Force
        $section | Add-Member -NotePropertyName "root_process" -NotePropertyValue "$($App.RootProcess).exe" -Force
        $section | Add-Member -NotePropertyName "child_processes" -NotePropertyValue @($App.ChildProcesses) -Force
        # 旧版配置里的单值写法，避免与 child_processes 并存造成歧义
        if ($section.PSObject.Properties["webview_process"]) {
            $section.PSObject.Properties.Remove("webview_process")
        }
        if (-not $section.PSObject.Properties["watch_seconds"]) {
            $section | Add-Member -NotePropertyName "watch_seconds" -NotePropertyValue 45 -Force
        }
        if (-not $section.PSObject.Properties["force_restart"]) {
            $section | Add-Member -NotePropertyName "force_restart" -NotePropertyValue $true -Force
        }

        # target_processes 同步增删该目标相关的进程名
        $procs = @()
        if ($cfg.target_processes) { $procs = @($cfg.target_processes) }
        if ($Enabled) {
            foreach ($p in $App.TargetProcesses) {
                if (-not ($procs | Where-Object { $_ -ieq $p })) { $procs += $p }
            }
        } else {
            $procs = @($procs | Where-Object { $App.TargetProcesses -notcontains $_ })
        }
        $cfg | Add-Member -NotePropertyName "target_processes" -NotePropertyValue $procs -Force

        $jsonOut = $cfg | ConvertTo-Json -Depth 10
        # 统一成 CRLF 再落盘：项目 .editorconfig 要求 CRLF。
        # 之前直接写 LF，安装一次就会让整个 config.json 在 git 里显示为全量改动。
        $jsonOut = ($jsonOut -replace "`r`n", "`n") -replace "`n", "`r`n"
        [System.IO.File]::WriteAllText($ConfigFile, $jsonOut + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
        return $true
    } catch {
        Write-Host "  [!] 回写 config.json 失败：$($_.Exception.Message)" -ForegroundColor Yellow
        return $false
    }
}

function New-LauncherShortcut {
    param([PSCustomObject]$App, [string]$LauncherPath, [string]$IconPath)
    $created = 0
    try {
        $shell = New-Object -ComObject WScript.Shell
    } catch {
        Write-Host "  [!] 无法创建快捷方式（WScript.Shell 不可用）：$($_.Exception.Message)" -ForegroundColor Yellow
        return 0
    }
    foreach ($path in @(Get-LauncherShortcutPaths $App)) {
        try {
            $sc = $shell.CreateShortcut($path)
            $sc.TargetPath = $LauncherPath
            # 同一个启动器服务多个商店应用，用 --target 指定本次要拉起谁
            $sc.Arguments = "--target $($App.Key)"
            $sc.WorkingDirectory = (Split-Path -Parent $LauncherPath)
            $sc.Description = "通过 Proxy-AiApp 启动 $($App.Name)（自动走本地代理）"
            if ($IconPath -and (Test-Path $IconPath)) {
                # IconLocation 需要 "绝对路径,图标序号" 格式
                $sc.IconLocation = "$IconPath,0"
            }
            $sc.Save()
            $created++
        } catch {
            Write-Host "  [!] 创建快捷方式失败：$path — $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
    return $created
}

function Remove-LauncherShortcut {
    param([PSCustomObject]$App)
    $removed = 0
    foreach ($path in @(Get-LauncherShortcutPaths $App)) {
        if (-not (Test-Path $path)) { continue }
        try {
            Remove-Item $path -Force -ErrorAction Stop
            $removed++
        } catch {}
    }
    return $removed
}

function Get-DllSourcePath {
    $coreDll = Join-Path $CoreDir "version.dll"
    if (Test-Path $coreDll) { return $coreDll }
    $buildDll = Join-Path $AppRoot "_temp\build-x64\Release\version.dll"
    if (Test-Path $buildDll) { return $buildDll }
    $rootDll = Join-Path $AppRoot "version.dll"
    if (Test-Path $rootDll) { return $rootDll }
    return $null
}

# 取商店包的应用目录（多版本并存时取版本最高者）
function Get-MsixSlotDirectory {
    param(
        [string[]]$PackageNames,
        [string]$SubDir
    )
    $best = $null
    foreach ($name in $PackageNames) {
        $pkgs = @()
        try { $pkgs = @(Get-AppxPackage -Name $name -ErrorAction Stop) } catch { $pkgs = @() }
        if ($pkgs.Count -eq 0) {
            # 个别环境 -Name 精确匹配失败，退回全量列举后自行过滤
            try { $pkgs = @(Get-AppxPackage -ErrorAction Stop | Where-Object { $_.Name -eq $name }) } catch { $pkgs = @() }
        }
        foreach ($p in $pkgs) {
            if ([string]::IsNullOrWhiteSpace($p.InstallLocation)) { continue }
            $dir = if ($SubDir) { Join-Path $p.InstallLocation $SubDir } else { $p.InstallLocation }
            if (-not (Test-Path $dir)) { continue }
            $ver = [version]"0.0"
            if ($p.Version) { [void][version]::TryParse([string]$p.Version, [ref]$ver) }
            if (-not $best -or $ver -gt $best.Version) {
                $best = [PSCustomObject]@{ Directory = $dir; Version = $ver }
            }
        }
    }
    if ($best) { return $best.Directory }

    # 兜底：Get-AppxPackage 不可用（如被裁剪的 Appx 模块）时直接扫描 WindowsApps
    $root = Join-Path $env:SystemRoot "Program Files\WindowsApps"
    foreach ($name in $PackageNames) {
        $cands = @(Get-ChildItem -Path $root -Directory -Filter "$name*" -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
        foreach ($c in $cands) {
            $dir = if ($SubDir) { Join-Path $c.FullName $SubDir } else { $c.FullName }
            if (Test-Path $dir) { return $dir }
        }
    }
    return $null
}

# 关闭某个启动器型目标及其子进程。
# msedgewebview2.exe 是全系统共用名（Windows 搜索、小游戏、Teams 等都在用），
# 按名字一刀切会误杀别的应用，因此这里按父子链定位：只结束挂在
# 宿主进程之下、且属于本目标的那批子进程。
function Stop-LauncherProcesses {
    param([PSCustomObject]$App)
    $roots = @(Get-Process -Name $App.RootProcess -ErrorAction SilentlyContinue)
    if ($roots.Count -eq 0) { return $false }

    # 采集宿主进程的全部后代 PID
    $descendants = @()
    try {
        $all = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
        $rootPids = @($roots | ForEach-Object { $_.Id })
        $childMap = @{}
        foreach ($p in $all) {
            $ppid = [int]$p.ParentProcessId
            if (-not $childMap.ContainsKey($ppid)) { $childMap[$ppid] = @() }
            $childMap[$ppid] += $p
        }
        $queue = New-Object System.Collections.Queue
        foreach ($r in $rootPids) { $queue.Enqueue($r) }
        $seen = @{}
        while ($queue.Count -gt 0) {
            $cur = [int]$queue.Dequeue()
            if (-not $childMap.ContainsKey($cur)) { continue }
            foreach ($c in $childMap[$cur]) {
                $cid = [int]$c.ProcessId
                if ($seen.ContainsKey($cid)) { continue }
                $seen[$cid] = $true
                $descendants += $c
                $queue.Enqueue($cid)
            }
        }
    } catch {}

    Write-Host ("  [*] 关闭 {0}：{1} 个主进程 + {2} 个子进程（先优雅关闭窗口，未保存的内容请先自行保存）" -f `
        $App.Name, $roots.Count, $descendants.Count) -ForegroundColor DarkGray

    foreach ($p in $roots) {
        try { $null = $p.CloseMainWindow() } catch {}
    }
    Start-Sleep -Seconds 3
    foreach ($p in $roots) {
        try { if (-not $p.HasExited) { $null = $p.Kill() } } catch {}
    }
    Start-Sleep -Seconds 1
    # 父进程已退出，子进程若还残留（可能已成孤儿）一并结束
    foreach ($c in $descendants) {
        try {
            $proc = Get-Process -Id ([int]$c.ProcessId) -ErrorAction SilentlyContinue
            if ($proc) { $null = $proc.Kill() }
        } catch {}
    }
    Start-Sleep -Seconds 1
    return $true
}

# 关闭该应用正在运行的进程：投放 version.dll 前必须释放文件占用。
# 返回 $true 表示确实关掉了进程（调用方据此决定是否重新拉起）。
function Stop-SlotProcesses {
    param([PSCustomObject]$Slot)
    $names = @($Slot.ProcessNames)
    if ($names.Count -eq 0) { return $false }
    $targets = @()
    foreach ($n in $names) {
        foreach ($p in @(Get-Process -Name $n -ErrorAction SilentlyContinue)) {
            $src = ""
            try { $src = [string]$p.Path } catch { $src = "" }
            # 能取到路径时只处理本应用目录内的进程，避免误杀同名程序（例如 claude CLI、codex CLI）
            # 启动器型目标（WhatsApp）没有可投放的目录，按进程名处理即可
            if ($src -and $Slot.Directory -and $Slot.Kind -ne "launcher") {
                if (-not $src.StartsWith(($Slot.Directory + "\"), [System.StringComparison]::OrdinalIgnoreCase)) { continue }
            }
            $targets += $p
        }
    }
    if ($targets.Count -eq 0) { return $false }
    Write-Host ("  [*] 关闭 {0}：{1} 个进程（先优雅关闭窗口，未保存的内容请先自行保存）" -f $Slot.Name, $targets.Count) -ForegroundColor DarkGray
    foreach ($p in $targets) {
        try { $null = $p.CloseMainWindow() } catch {}
    }
    Start-Sleep -Seconds 3
    foreach ($p in $targets) {
        try { if (-not $p.HasExited) { $null = $p.Kill() } } catch {}
    }
    Start-Sleep -Seconds 2
    return $true
}

# 菜单里所有「按回车继续」统一走这里：先空行 + 分隔线，避免提示被
# 刚刚重新拉起的应用日志挤在同一行，让用户误以为脚本卡死。
function Wait-ForReturn {
    param([string]$Message = "按回车返回...")
    Write-Host ""
    Write-Host "  ----------------------------------------------------------" -ForegroundColor DarkGray
    Read-Host "  $Message" | Out-Null
}

function Start-SlotApp {
    param([PSCustomObject]$Slot)
    $exe = Join-Path $Slot.Directory $Slot.ExeName
    if (-not (Test-Path $exe)) {
        Write-Host "  [!] 未找到可执行文件，已跳过自动启动：$exe" -ForegroundColor Yellow
        return $false
    }
    Write-Host "  [*] 重新启动 $($Slot.Name)..." -ForegroundColor DarkGray
    try {
        if ($Slot.Kind -eq "msix") {
            # 商店包必须走 ShellExecute 才能正常激活，保持原有启动方式
            $null = Start-Process -FilePath $exe -WorkingDirectory $Slot.Directory
        } else {
            # Electron 桌面版会继承控制台句柄，把 DevTools / AutoUpdater 等
            # 自身日志 dumped 到安装终端，看起来像「卸载要联网」。
            # 这里重定向到临时文件：菜单输出干净，日志仍可查。
            $logDir = Join-Path $env:TEMP "ProxyAiApp"
            if (-not (Test-Path $logDir)) {
                $null = New-Item -ItemType Directory -Path $logDir -Force
            }
            # 每次启动用独立文件名，避免上个进程仍持有写句柄导致本次启动失败
            Get-ChildItem -Path $logDir -Filter "*.log" -File -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-3) } |
                Remove-Item -Force -ErrorAction SilentlyContinue
            $tag = $Slot.Key -replace '[^a-zA-Z0-9_-]', '_'
            $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
            $outLog = Join-Path $logDir "$tag-$stamp.out.log"
            $errLog = Join-Path $logDir "$tag-$stamp.err.log"
            try {
                $null = Start-Process -FilePath $exe -WorkingDirectory $Slot.Directory `
                            -RedirectStandardOutput $outLog -RedirectStandardError $errLog
                Write-Host "      应用日志已重定向到: $logDir" -ForegroundColor DarkGray
            } catch {
                # 个别启动器不接受输出重定向，退回原方式，保证应用仍能拉起
                $null = Start-Process -FilePath $exe -WorkingDirectory $Slot.Directory
                Write-Host "      [!] 日志重定向不可用，已按原方式启动（应用日志可能出现在终端）" -ForegroundColor Yellow
            }
        }
        Start-Sleep -Seconds 1
        return $true
    } catch {
        Write-Host "  [!] 自动启动失败，请手动打开 $($Slot.Name)：$($_.Exception.Message)" -ForegroundColor Yellow
        return $false
    }
}

# 统一构造接口/界面所需的槽位摘要
function Convert-SlotToApiObject {
    param([PSCustomObject]$Slot)
    $portConflict = $false
    $portConflicts = @()
    if ($Slot.PSObject.Properties.Name -contains "PortConflict") {
        $portConflict = [bool]$Slot.PortConflict
        $portConflicts = @($Slot.PortConflicts)
    }
    return @{
        key       = $Slot.Key
        name      = $Slot.Name
        kind      = $Slot.Kind
        found     = $Slot.Found
        directory = $Slot.Directory
        installed = $Slot.Installed
        aumid     = if ($Slot.PSObject.Properties.Name -contains "Aumid") { $Slot.Aumid } else { "" }
        exe_path  = if ($Slot.PSObject.Properties.Name -contains "ExePath") { $Slot.ExePath } else { "" }
        path_missing = if ($Slot.PSObject.Properties.Name -contains "PathMissing") { [bool]$Slot.PathMissing } else { $false }
        # 登录回调端口被系统排除 → 登录必失败（os error 10013），与代理无关
        port_conflict  = $portConflict
        port_conflicts = $portConflicts
    }
}

# Gemini 采用 Squirrel 式布局：升级后旧版本 app-* 目录常因注入文件被占用而残留。
# 目录名必须按版本号解析比较，字符串排序会把 app-1.9.0 排在 app-1.10.0 前面。
function Get-GeminiAppDirectories {
    $geminiRoot = Join-Path $env:LOCALAPPDATA "Google\Gemini"
    if (-not (Test-Path $geminiRoot)) { return @() }
    $result = @()
    foreach ($dir in @(Get-ChildItem -Path $geminiRoot -Directory -Filter "app-*" -ErrorAction SilentlyContinue)) {
        if (-not (Test-Path (Join-Path $dir.FullName "Gemini.exe"))) { continue }
        $verText = $dir.Name -replace '^app-', ''
        $ver = [version]"0.0"
        [void][version]::TryParse($verText, [ref]$ver)
        $result += [PSCustomObject]@{
            Directory = $dir.FullName
            Version   = $ver
            Name      = $dir.Name
        }
    }
    return @($result | Sort-Object -Property @{ Expression = "Version"; Descending = $true }, @{ Expression = "Name"; Descending = $true })
}

function Get-AppSlotStatus {
    $geminiDirs = @(Get-GeminiAppDirectories)
    $geminiDir = if ($geminiDirs.Count -gt 0) { $geminiDirs[0].Directory } else { $null }

    $agDir = Join-Path $env:LOCALAPPDATA "Programs\Antigravity"
    if (-not (Test-Path (Join-Path $agDir "Antigravity.exe"))) {
        $agDir = $null
    }

    $agIdeDir = Join-Path $env:LOCALAPPDATA "Programs\Antigravity IDE"
    if (-not (Test-Path (Join-Path $agIdeDir "Antigravity IDE.exe"))) {
        $agIdeDir = $null
    }

    return @(
        [PSCustomObject]@{
            Key          = "gemini"
            Name         = "Google Gemini"
            ExeName      = "Gemini.exe"
            Kind         = "dir"
            ProcessNames = @("Gemini")
            Found        = ($null -ne $geminiDir)
            Directory    = if ($geminiDir) { $geminiDir } else { "" }
            Installed    = if ($geminiDir) { Test-Path (Join-Path $geminiDir "version.dll") } else { $false }
        },
        [PSCustomObject]@{
            Key          = "antigravity"
            Name         = "Antigravity"
            ExeName      = "Antigravity.exe"
            Kind         = "dir"
            ProcessNames = @("Antigravity")
            Found        = ($null -ne $agDir)
            Directory    = if ($agDir) { $agDir } else { "" }
            Installed    = if ($agDir) { Test-Path (Join-Path $agDir "version.dll") } else { $false }
        },
        [PSCustomObject]@{
            Key          = "antigravity_ide"
            Name         = "Antigravity IDE"
            ExeName      = "Antigravity IDE.exe"
            Kind         = "dir"
            ProcessNames = @("Antigravity IDE")
            Found        = ($null -ne $agIdeDir)
            Directory    = if ($agIdeDir) { $agIdeDir } else { "" }
            Installed    = if ($agIdeDir) { Test-Path (Join-Path $agIdeDir "version.dll") } else { $false }
        }
    ) + (Get-MsixSlotStatus) + @($LauncherApps | ForEach-Object { Get-LauncherSlotStatus $_ }) +
        @($EnvLauncherApps | ForEach-Object { Get-EnvLauncherSlotStatus $_ })
}

# 商店包槽位：目录随版本变化，只按包名动态定位，再判断是否已投放
function Get-MsixSlotStatus {
    $result = @()
    foreach ($m in $MsixApps) {
        $dir = Get-MsixSlotDirectory -PackageNames $m.PackageNames -SubDir $m.SubDir
        $injected = if ($dir) { Test-Path (Join-Path $dir "version.dll") } else { $false }
        $result += [PSCustomObject]@{
            Key          = $m.Key
            Name         = $m.Name
            ExeName      = $m.ExeName
            Kind         = "msix"
            ProcessNames = $m.ProcessNames
            PackageNames = $m.PackageNames
            Found        = ($null -ne $dir)
            Directory    = if ($dir) { $dir } else { "" }
            Installed    = $injected
        }
    }
    return $result
}

function Install-ProxyToSlot {
    param([PSCustomObject]$Slot)
    if ($Slot.Kind -eq "launcher") {
        return Install-LauncherProxy $Slot
    }
    if ($Slot.Kind -eq "env_launcher") {
        return Install-EnvLauncherProxy $Slot
    }
    if (-not $Slot.Found -or [string]::IsNullOrWhiteSpace($Slot.Directory)) {
        Write-Host "  [!] 本机未检测到 $($Slot.Name) 安装路径，已跳过。" -ForegroundColor Yellow
        return $false
    }
    $dllPath = Get-DllSourcePath
    if (-not $dllPath) {
        Write-Host "  [!] 未找到 version.dll 文件。" -ForegroundColor Red
        return $false
    }
    if (-not (Test-Path $ConfigFile)) {
        Write-Host "  [!] 未找到 core\config.json 配置文件。" -ForegroundColor Red
        return $false
    }

    # 投放前先关闭应用（会先尝试优雅关闭窗口），等 2s 让文件句柄与子进程全部释放
    $wasRunning = Stop-SlotProcesses $Slot

    $dstDll = Join-Path $Slot.Directory "version.dll"
    $dstCfg = Join-Path $Slot.Directory "config.json"
    $hadDll = Test-Path $dstDll
    $hadCfg = Test-Path $dstCfg
    try {
        Copy-Item $dllPath $dstDll -Force -ErrorAction Stop
        Copy-Item $ConfigFile $dstCfg -Force -ErrorAction Stop
    } catch {
        $errMsg = $_.Exception.Message
        # 只回滚本次新建的半截文件；原先已在的旧版本文件保持不动
        foreach ($p in @($dstDll, $dstCfg)) {
            $preexisting = ($p -eq $dstDll -and $hadDll) -or ($p -eq $dstCfg -and $hadCfg)
            if (-not $preexisting -and (Test-Path $p)) {
                try { Remove-Item $p -Force -ErrorAction Stop } catch {}
            }
        }
        if ($Slot.Kind -eq "msix") {
            # 部分商店包目录受系统写保护（提权与备份特权同样被拒），这类应用无法注入，直接说明原因
            Write-Host "  [!] 安装到 $($Slot.Name) 失败：商店包目录禁止写入。$errMsg" -ForegroundColor Red
            Write-Host "      该应用无法通过注入方式代理，已跳过。" -ForegroundColor Yellow
            return $false
        }
        Write-Host "  [!] 安装到 $($Slot.Name) 失败（请先关闭正在运行的 $($Slot.ExeName) 后重试）：$errMsg" -ForegroundColor Red
        return $false
    }

    # 清掉旧的「已提示过」标记，让新版本重新提示一次加载成功
    $marker = Join-Path $Slot.Directory "logs\load-notify-success.marker"
    if (Test-Path $marker) {
        Remove-Item $marker -Force -ErrorAction SilentlyContinue
    }
    Write-Host "  [OK] 已成功安装到 $($Slot.Name): $($Slot.Directory)" -ForegroundColor Green

    # 本来在跑的，装完直接重新拉起；商店应用更新后重复本动作即等于重新注入
    if ($wasRunning) {
        Start-SlotApp $Slot | Out-Null
    } else {
        Write-Host "      下次启动 $($Slot.Name) 时代理即生效。" -ForegroundColor DarkGray
    }
    return $true
}

# 本工具投放过的文件清单；卸载只按此清理，绝不删除应用自身文件。
$ProxyPayloadFiles = @("version.dll", "dbghelp.dll", "antigravity_proxy.dll", "config.json", "index.html", "config-web.html")

# 确保 core\ProxyLauncher.exe 可用：发布包自带；开发态从构建目录补一份。
# 两个启动器分支（注入型 / 环境变量型）共用这一份检查。
function Ensure-LauncherExecutable {
    $launcher = Join-Path $CoreDir $LauncherName
    $built = Join-Path $AppRoot "_temp\build-x64\Release\$LauncherName"

    # 开发态编译后，构建产物比 core\ 里的启动器新时同步过去，避免快捷方式
    # 指向旧版 ProxyLauncher.exe（旧版不认识 --target unsloth）。
    # 发布包里没有 _temp 目录，这一段不会触发。
    if (Test-Path $built) {
        $needCopy = -not (Test-Path $launcher)
        if (-not $needCopy) {
            try {
                $needCopy = (Get-Item $built).LastWriteTimeUtc -gt (Get-Item $launcher).LastWriteTimeUtc
            } catch {}
        }
        if ($needCopy) {
            try {
                Copy-Item $built $launcher -Force -ErrorAction Stop
                return $launcher
            } catch {
                Write-Host "  [!] 同步启动器失败（可能被占用）：$($_.Exception.Message)" -ForegroundColor Red
                if (-not (Test-Path $launcher)) { return $null }
            }
        }
    }
    if (Test-Path $launcher) { return $launcher }
    # 包根有 index.html + assets，说明这是一份解压完整的发布包目录，
    # core\ 里却少了启动器 —— 多半是之前执行「全部卸载」时把包内文件删掉了。
    # 这种情况下在当前目录重装补不回来，必须重新解压一份完整的发布包。
    $isUnpackedPackage = (Test-Path (Join-Path $AppRoot "index.html")) -and (Test-Path (Join-Path $AppRoot "assets"))
    if ($isUnpackedPackage) {
        Write-Host "  [!] 缺少 $LauncherName：当前目录里的发布包已不完整（多半是之前执行「全部卸载」时误删了包内文件）。" -ForegroundColor Red
        Write-Host "      请重新解压一份完整的发布包后再安装，在当前目录直接重装无法恢复。" -ForegroundColor Yellow
    } else {
        Write-Host "  [!] 未找到启动器 $LauncherName，发布包可能不完整，请重新下载最新发布版。" -ForegroundColor Red
    }
    return $null
}

# ---------------------------------------------------------------------------
# 启动器型目标（WhatsApp / ChatGPT 等）：包目录写不进去，改为部署
# ProxyLauncher.exe + 快捷方式 + 回写 AUMID，由启动器在运行时注入。
# ---------------------------------------------------------------------------
function Install-LauncherProxy {
    param([PSCustomObject]$Slot)
    $App = $Slot.LauncherApp
    if (-not $App) {
        Write-Host "  [!] 启动器目标缺少描述信息，已跳过。" -ForegroundColor Yellow
        return $false
    }
    if (-not $Slot.Found -or [string]::IsNullOrWhiteSpace($Slot.Aumid)) {
        Write-Host "  [!] 本机未检测到 $($App.Name)（微软商店版），已跳过。" -ForegroundColor Yellow
        return $false
    }

    $launcher = Ensure-LauncherExecutable
    if (-not $launcher) { return $false }

    # 投放前先关掉目标应用：注入的 version.dll 会被进程占用，
    # 不先结束进程就复制，文件占用会导致覆盖失败。
    $wasRunning = Stop-LauncherProcesses $App

    # 代理主体必须与启动器同目录，启动器注入的也是这一份
    if (-not (Test-Path (Join-Path $CoreDir "version.dll"))) {
        $dllPath = Get-DllSourcePath
        if (-not $dllPath) {
            Write-Host "  [!] 未找到 version.dll 文件。" -ForegroundColor Red
            return $false
        }
        try {
            Copy-Item $dllPath (Join-Path $CoreDir "version.dll") -Force -ErrorAction Stop
        } catch {
            Write-Host "  [!] 复制 version.dll 失败：$($_.Exception.Message)" -ForegroundColor Red
            return $false
        }
    }

    if (-not (Set-LauncherConfigInConfig -App $App -Aumid $Slot.Aumid -Enabled $true)) {
        Write-Host "  [!] 写入 config.json 失败，已中止安装。" -ForegroundColor Red
        return $false
    }

    $iconPath = Install-LauncherIcon $App
    $shortcutCount = New-LauncherShortcut -App $App -LauncherPath $launcher -IconPath $iconPath
    if ($shortcutCount -le 0) {
        Write-Host "  [!] 快捷方式创建失败，可手动运行 $launcher --target $($App.Key) 启动。" -ForegroundColor Yellow
        return $false
    }

    Write-Host "  [OK] 已为 $($App.Name) 配置启动器代理：$launcher" -ForegroundColor Green
    Write-Host "      已创建快捷方式「$($App.ShortcutName)」（开始菜单 + 桌面），请用该快捷方式启动 $($App.Name)。" -ForegroundColor DarkGray
    if ($iconPath) {
        Write-Host "      快捷方式图标：$iconPath" -ForegroundColor DarkGray
    }

    # 登录回调端口被系统排除的话，代理本身能装上，但登录一定会失败。
    # 这时把修复方法直接打出来，免得用户以为是代理坏了。
    $conflicts = Get-LoginCallbackPortConflicts -App $App
    if ($conflicts.Count -gt 0) {
        Write-LoginCallbackConflictHint -App $App -Conflicts $conflicts
    }

    if ($wasRunning) {
        Write-Host "  [*] 正在通过启动器重新拉起 $($App.Name)..." -ForegroundColor DarkGray
        try {
            Start-Process -FilePath $launcher -ArgumentList "--target $($App.Key)" -WorkingDirectory $CoreDir | Out-Null
        } catch {
            Write-Host "  [!] 自动启动失败：$($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
    return $true
}

# ---------------------------------------------------------------------------
# 环境变量启动型目标（Unsloth Studio）：不投放 version.dll，不结束进程，
# 只写 config.json 的 exe_path + 创建指向 ProxyLauncher.exe 的快捷方式。
# ---------------------------------------------------------------------------
function Install-EnvLauncherProxy {
    param([PSCustomObject]$Slot)
    $App = $Slot.EnvLauncherApp
    if (-not $App) {
        Write-Host "  [!] 启动器目标缺少描述信息，已跳过。" -ForegroundColor Yellow
        return $false
    }
    if (-not $Slot.Found -or [string]::IsNullOrWhiteSpace($Slot.ExePath)) {
        Write-Host "  [!] 未检测到 $($App.Name) 的安装路径，请打开网页配置端点击「选择路径」指定 $($App.ExeName)。" -ForegroundColor Yellow
        return $false
    }

    $launcher = Ensure-LauncherExecutable
    if (-not $launcher) { return $false }

    if (-not (Set-EnvLauncherConfigInConfig -App $App -ExePath $Slot.ExePath -Enabled $true)) {
        Write-Host "  [!] 写入 config.json 失败，已中止安装。" -ForegroundColor Red
        return $false
    }

    $iconPath = Install-LauncherIcon $App
    $shortcutCount = New-LauncherShortcut -App $App -LauncherPath $launcher -IconPath $iconPath
    if ($shortcutCount -le 0) {
        Write-Host "  [!] 快捷方式创建失败，可手动运行 $launcher --target $($App.Key) 启动。" -ForegroundColor Yellow
        return $false
    }

    Write-Host "  [OK] 已为 $($App.Name) 配置环境变量启动器：$launcher" -ForegroundColor Green
    Write-Host "      已创建快捷方式「$($App.ShortcutName)」（开始菜单 + 桌面），请用该快捷方式启动 $($App.Name)。" -ForegroundColor DarkGray
    Write-Host "      GitHub 引擎更新自动走代理；ModelScope 模型下载保持直连。" -ForegroundColor DarkGray
    return $true
}

function Remove-ProxyFiles {
    param([string]$Directory)
    foreach ($f in $ProxyPayloadFiles) {
        $p = Join-Path $Directory $f
        if (Test-Path $p) { Remove-Item $p -Force -ErrorAction Stop }
    }
    # 日志目录随安装动作产生，卸载时一并清干净，不在应用目录留残留
    $logsDir = Join-Path $Directory "logs"
    if (Test-Path $logsDir) {
        Remove-Item $logsDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# 判断某目录是否留有本工具的注入痕迹，避免误删干净的应用目录
function Test-ProxyPayloadPresent {
    param([string]$Directory)
    foreach ($mark in @("version.dll", "dbghelp.dll", "antigravity_proxy.dll")) {
        if (Test-Path (Join-Path $Directory $mark)) { return $true }
    }
    $proxyLogs = @(Get-ChildItem -Path (Join-Path $Directory "logs") -Filter "proxy-*.log" -File -ErrorAction SilentlyContinue)
    return ($proxyLogs.Count -gt 0)
}

# Gemini 升级后旧版本 app-* 目录不会被 updater 清掉，里面的注入会一直留存。
# 卸载主目录时顺带把残留目录一起清干净（此时进程已关闭，DLL 文件锁已释放）。
function Remove-GeminiStaleProxy {
    param([string]$PrimaryDirectory)
    foreach ($item in @(Get-GeminiAppDirectories)) {
        if ($item.Directory -ieq $PrimaryDirectory) { continue }
        if (-not (Test-ProxyPayloadPresent -Directory $item.Directory)) { continue }
        try {
            Remove-ProxyFiles -Directory $item.Directory | Out-Null
            Write-Host "  [OK] 已清理旧版本目录残留代理: $($item.Directory)" -ForegroundColor Green
        } catch {
            Write-Host "  [!] 清理旧版本目录失败（请先关闭 Gemini）：$($item.Directory) — $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
}

function Uninstall-ProxyFromSlot {
    param([PSCustomObject]$Slot)
    if ($Slot.Kind -eq "env_launcher") {
        # 环境变量启动型目标：不注入 DLL，卸载只删快捷方式与图标副本，
        # 保留 config.json 里的 exe_path 方便同目录重装（仅关掉 enabled）。
        $App = $Slot.EnvLauncherApp
        $removed = Remove-LauncherShortcut $App
        $icon = Join-Path $CoreDir $App.IconName
        $iconSrc = Join-Path $AppRoot "assets\img\$($App.IconName)"
        if ((Test-Path $icon) -and (Test-Path $iconSrc)) {
            try { Remove-Item $icon -Force -ErrorAction Stop } catch {}
        }
        $cfgOk = Set-EnvLauncherConfigInConfig -App $App -Enabled $false
        Write-Host "  [OK] 已移除 $($App.Name) 的启动器代理与快捷方式（清理 $removed 个快捷方式）。" -ForegroundColor Green
        if (-not $cfgOk) {
            Write-Host "  [!] config.json 中的 $($App.Name) 配置未能清除，可在配置网页里手动关闭。" -ForegroundColor Yellow
        }
        return
    }
    if ($Slot.Kind -eq "launcher") {
        # 启动器型目标：注入的 DLL 已被目标进程加载，文件被占用期间删不干净，
        # 且 Hook 仍留在进程里继续生效（看着像卸载了其实还在走代理）。
        # 必须先结束进程，卸载才算真正生效。
        $App = $Slot.LauncherApp
        $wasRunning = Stop-LauncherProcesses $App
        $removed = Remove-LauncherShortcut $App
        # 注意：core\ProxyLauncher.exe 是发布包自带的文件，不是投放出去的东西。
        # 卸载只清「安装痕迹」（快捷方式、注入、配置），绝不动安装介质 ——
        # 以前这里会删掉它，导致「卸载 → 在同一目录重装」直接失败，
        # 报"未找到启动器 ProxyLauncher.exe，发布包可能不完整"。
        $icon = Join-Path $CoreDir $App.IconName
        $iconSrc = Join-Path $AppRoot "assets\img\$($App.IconName)"
        if ((Test-Path $icon) -and (Test-Path $iconSrc)) {
            # 图标是安装时从 assets\img\ 复制来的副本：
            # 只有包里的原件还在时才删这份副本，否则保留（保证重装后图标仍可用）。
            try {
                Remove-Item $icon -Force -ErrorAction Stop
            } catch {}
        }
        # 关闭该目标的开关并摘掉 target_processes 里的相关进程名，
        # 否则 msedgewebview2.exe 会继续匹配到别的 WebView2 应用
        $cfgOk = Set-LauncherConfigInConfig -App $App -Enabled $false
        Write-Host "  [OK] 已移除 $($App.Name) 的启动器代理与快捷方式（清理 $removed 个快捷方式）。" -ForegroundColor Green
        if ($wasRunning) {
            Write-Host "      已结束正在运行的 $($App.Name)（注入的代理已随进程退出失效）。" -ForegroundColor DarkGray
        }
        if (-not $cfgOk) {
            Write-Host "  [!] config.json 中的 $($App.Name) 配置未能清除，可在配置网页里手动关闭。" -ForegroundColor Yellow
        }
        return
    }
    if (-not $Slot.Found -or [string]::IsNullOrWhiteSpace($Slot.Directory)) {
        Write-Host "  [!] 本机未检测到 $($Slot.Name) 安装路径，已跳过。" -ForegroundColor Yellow
        return
    }
    $wasRunning = Stop-SlotProcesses $Slot
    try {
        Remove-ProxyFiles -Directory $Slot.Directory | Out-Null
        Write-Host "  [OK] 已从 $($Slot.Name) 卸载代理: $($Slot.Directory)" -ForegroundColor Green
    } catch {
        Write-Host "  [!] 从 $($Slot.Name) 卸载失败（请先关闭正在运行的 $($Slot.ExeName)）：$($_.Exception.Message)" -ForegroundColor Red
    }
    # 进程已关闭，正好清理 Gemini 其它版本目录里的历史注入
    if ($Slot.Key -eq "gemini") {
        Remove-GeminiStaleProxy -PrimaryDirectory $Slot.Directory
    }
    if ($wasRunning) {
        Start-SlotApp $Slot | Out-Null
    }
}

# CLI 进程里系统真 version.dll 往往已被加载，同名劫持取不到代理模块，
# 因此改投 dbghelp.dll 转发壳 + 唯一名主体 antigravity_proxy.dll，并按主体所在目录补一份 config.json。
$CliExeNames = @("agy.exe", "antigravity-cli.exe")

function Get-CliProxySourcePaths {
    # CLI 代理靠 dbghelp.dll 转发壳 + 唯一名主体 antigravity_proxy.dll，
    # 两者必须与代理主体同目录。发布包里它们就在 core\ 下；
    # 开发态 core\ 里可能没有（编译产物在构建目录），故按候选目录依次回退。
    $candidates = @()
    $dllPath = Get-DllSourcePath
    if ($dllPath) { $candidates += (Split-Path -Parent $dllPath) }
    $candidates += (Join-Path $AppRoot "_temp\build-x64\Release")
    $candidates += $CoreDir
    foreach ($dir in $candidates) {
        $shim = Join-Path $dir "dbghelp.dll"
        $body = Join-Path $dir "antigravity_proxy.dll"
        if ((Test-Path $shim) -and (Test-Path $body)) {
            return [PSCustomObject]@{ Shim = $shim; Body = $body }
        }
    }
    return $null
}

# 从 PATH 与 Antigravity 安装目录里收集 CLI 相关目录。
# -Filter 让文件系统层直接过滤文件名，避免把整个 Electron 目录（数万文件）
# 全部枚举进内存再筛选，卸载时这一步曾明显拖慢菜单。
function Get-CliSearchRoots {
    param([PSCustomObject[]]$Slots)
    $roots = @()
    foreach ($slot in $Slots) {
        if ($slot.Found -and $slot.Kind -eq "dir" -and $slot.Name -match "Antigravity") {
            $roots += $slot.Directory
        }
    }
    return @($roots | Sort-Object -Unique)
}

function Get-CliPathDirectories {
    $dirs = @()
    foreach ($exe in $CliExeNames) {
        $cmd = Get-Command ($exe -replace '\.exe$', '') -ErrorAction SilentlyContinue
        if ($cmd -and $cmd.Source) { $dirs += (Split-Path -Parent $cmd.Source) }
    }
    return @($dirs | Sort-Object -Unique | Where-Object { $_ -and (Test-Path $_) })
}

# 安装：定位 CLI 可执行文件所在目录
function Find-CliProxyDirectories {
    param([PSCustomObject[]]$Slots)
    $dirs = @(Get-CliPathDirectories)
    foreach ($root in @(Get-CliSearchRoots -Slots $Slots)) {
        foreach ($exe in $CliExeNames) {
            $dirs += @(Get-ChildItem -Path $root -Recurse -File -Filter $exe -ErrorAction SilentlyContinue |
                       ForEach-Object { $_.DirectoryName })
        }
    }
    return @($dirs | Sort-Object -Unique | Where-Object { $_ -and (Test-Path $_) })
}

# 卸载：直接定位带代理主体的目录，一次扫描即可，不必先找 CLI 再逐个试探
function Find-CliProxyPayloadDirectories {
    param([PSCustomObject[]]$Slots)
    $dirs = @(Get-CliPathDirectories)
    foreach ($root in @(Get-CliSearchRoots -Slots $Slots)) {
        $dirs += @(Get-ChildItem -Path $root -Recurse -File -Filter "antigravity_proxy.dll" -ErrorAction SilentlyContinue |
                   ForEach-Object { $_.DirectoryName })
    }
    return @($dirs | Sort-Object -Unique | Where-Object { $_ -and (Test-Path $_) })
}

# 仅当本轮确实安装/卸载了 Antigravity 相关目标时才处理 CLI
function Get-CliRelevantSlots {
    param([PSCustomObject[]]$Slots)
    return @($Slots | Where-Object { $_.Name -match "Antigravity" })
}

function Install-CliProxy {
    param([PSCustomObject[]]$Slots)
    $relevant = Get-CliRelevantSlots -Slots $Slots
    if ($relevant.Count -eq 0) { return }
    $src = Get-CliProxySourcePaths
    if (-not $src) {
        Write-Host "  [!] 包内缺少 dbghelp.dll / antigravity_proxy.dll，跳过 Antigravity CLI 代理投放。" -ForegroundColor Yellow
        return
    }
    foreach ($dir in (Find-CliProxyDirectories -Slots $relevant)) {
        $body = Join-Path $dir "antigravity_proxy.dll"
        $cfg = Join-Path $dir "config.json"
        # config.json 是通用文件名：目录里既没有我们的代理主体、又已存在该文件时不动它
        if (-not (Test-Path $body) -and (Test-Path $cfg)) {
            Write-Host "  [!] $dir 已有 config.json 且非本工具投放，已跳过 CLI 代理。" -ForegroundColor Yellow
            continue
        }
        try {
            Copy-Item $src.Shim (Join-Path $dir "dbghelp.dll") -Force -ErrorAction Stop
            Copy-Item $src.Body $body -Force -ErrorAction Stop
            Copy-Item $ConfigFile $cfg -Force -ErrorAction Stop
            Write-Host "  [OK] 已为 Antigravity CLI 投放代理: $dir" -ForegroundColor Green
        } catch {
            Write-Host "  [!] Antigravity CLI 代理投放失败（CLI 正在运行时请先退出）：$dir — $($_.Exception.Message)" -ForegroundColor Red
        }
    }
}

function Uninstall-CliProxy {
    param([PSCustomObject[]]$Slots)
    $relevant = Get-CliRelevantSlots -Slots $Slots
    if ($relevant.Count -eq 0) { return }
    foreach ($dir in (Find-CliProxyPayloadDirectories -Slots $relevant)) {
        if (-not (Test-Path (Join-Path $dir "antigravity_proxy.dll"))) { continue }
        try {
            foreach ($f in @("dbghelp.dll", "antigravity_proxy.dll", "config.json")) {
                $p = Join-Path $dir $f
                if (Test-Path $p) { Remove-Item $p -Force }
            }
            Write-Host "  [OK] 已清理 Antigravity CLI 代理: $dir" -ForegroundColor Green
        } catch {
            Write-Host "  [!] Antigravity CLI 代理清理失败：$dir — $($_.Exception.Message)" -ForegroundColor Red
        }
    }
}

function Get-SlotStatusLabel {
    param([PSCustomObject]$Slot)
    if (-not $Slot.Found) { return "[未检测到]" }
    if (-not $Slot.Installed) { return "[未安装]" }
    if ($Slot.Kind -eq "msix") { return "[已注入]" }
    if ($Slot.Kind -eq "launcher" -or $Slot.Kind -eq "env_launcher") { return "[已配置启动器]" }
    return "[已安装]"
}

# 各菜单共用的状态配色：未检测到灰、未安装黄、已安装/已注入绿。
# 未安装用黄色高亮，方便一眼看出还有哪些软件可以注入代理。
function Get-SlotStatusColor {
    param([PSCustomObject]$Slot)
    if (-not $Slot.Found) { return "DarkGray" }
    if (-not $Slot.Installed) { return "Yellow" }
    return "Green"
}

function Invoke-InstallUninstalledSlots {
    param([PSCustomObject[]]$Slots)
    Write-Host ""
    $foundSlots = @($Slots | Where-Object { $_.Found })
    if ($foundSlots.Count -eq 0) {
        Write-Host "  [!] 未检测到任何已安装的软件。" -ForegroundColor Yellow
        return
    }
    $uninstalled = @($foundSlots | Where-Object { -not $_.Installed })
    if ($uninstalled.Count -eq 0) {
        Write-Host "  [OK] 所有已检测到的软件均已安装代理，无需重复安装。" -ForegroundColor Green
        return
    }
    $installedSlots = @()
    foreach ($s in $uninstalled) {
        if (Install-ProxyToSlot $s) {
            $installedSlots += $s
        }
    }
    if ($installedSlots.Count -gt 0) {
        Install-CliProxy -Slots $installedSlots
    }
}

function Invoke-UninstallSubMenu {
    while ($true) {
        $slots = Get-AppSlotStatus
        Write-Host ""
        Write-Host "  --- 卸载代理 ---" -ForegroundColor Cyan
        Write-Host "  [1] 全部卸载 (卸载所有已检测软件的代理)"
        for ($i = 0; $i -lt $slots.Count; $i++) {
            $s = $slots[$i]
            Write-Host ("  [{0}] 卸载 {1,-18} {2}" -f ($i + 2), $s.Name, (Get-SlotStatusLabel $s)) -ForegroundColor (Get-SlotStatusColor $s)
        }
        $maxOpt = $slots.Count + 1
        Write-Host "  [0] 返回主菜单"

        while ($true) {
            $sub = (Read-Host "  请选择 (0~$maxOpt)").Trim()
            if ($sub -eq "0") {
                return
            }
            if ($sub -match '^\d+$') {
                $num = [int]$sub
                if ($num -eq 1) {
                    Write-Host ""
                    foreach ($s in $slots) {
                        if ($s.Found) {
                            Uninstall-ProxyFromSlot $s
                        }
                    }
                    Uninstall-CliProxy -Slots $slots
                    Wait-ForReturn "操作完成，按回车返回..."
                    break
                } elseif ($num -ge 2 -and $num -le $maxOpt) {
                    Write-Host ""
                    $target = $slots[$num - 2]
                    Uninstall-ProxyFromSlot $target
                    Uninstall-CliProxy -Slots @($target)
                    Wait-ForReturn "操作完成，按回车返回..."
                    break
                }
            }
            Write-Host "  [!] 输入有误，请输入 0 ~ $maxOpt 之间的编号。" -ForegroundColor Yellow
        }
    }
}

# 版本号以「.」切分后逐级按整数比较，禁止按字符串字典序比较
function Test-CalVerFormat {
    param([string]$Value)
    return $Value -match '^\d+(\.\d+)+$'
}

function Compare-CalVer {
    param([string]$Left, [string]$Right)
    $a = @($Left -split '\.')
    $b = @($Right -split '\.')
    $count = [Math]::Max($a.Count, $b.Count)
    for ($i = 0; $i -lt $count; $i++) {
        $x = 0
        $y = 0
        if ($i -lt $a.Count) { [void][int]::TryParse($a[$i], [ref]$x) }
        if ($i -lt $b.Count) { [void][int]::TryParse($b[$i], [ref]$y) }
        if ($x -ne $y) { return $(if ($x -gt $y) { 1 } else { -1 }) }
    }
    return 0
}

# 本地版本优先取随包发布的 config.json，读取失败时退回脚本内置版本
function Get-LocalVersion {
    if (Test-Path $ConfigFile) {
        try {
            $c = Get-Content $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $v = ($c._version -replace '^v', '').Trim()
            if (Test-CalVerFormat $v) { return $v }
        } catch {}
    }
    return $CurrentVer
}

# 以正式 Release 的 tag 为唯一版本依据；镜像仅用于取数，返回值一律为 GitHub 官方链接
function Get-LatestRelease {
    param([int]$TimeoutSec = 6)

    $apiUrl = "https://api.github.com/repos/$GithubRepo/releases/latest"
    $sources = @(
        "https://gh-proxy.org/",
        "https://hk.gh-proxy.org/",
        "https://cdn.gh-proxy.org/",
        "https://edgeone.gh-proxy.org/",
        ""
    )
    $oldProgress = $global:ProgressPreference
    $global:ProgressPreference = "SilentlyContinue"
    try {
        foreach ($prefix in $sources) {
            $resp = $null
            try {
                $resp = Invoke-RestMethod -Uri "${prefix}${apiUrl}" -Method Get -TimeoutSec $TimeoutSec `
                    -Headers @{ "User-Agent" = "ProxyAiApp-Updater" }
            } catch {
                continue
            }
            $tag = ""
            if ($resp -and $resp.tag_name) { $tag = ("$($resp.tag_name)" -replace '^v', '').Trim() }
            if (-not (Test-CalVerFormat $tag)) { continue }

            $page = "https://github.com/$GithubRepo/releases"
            if ($resp.html_url -and "$($resp.html_url)" -match "^https://github\.com/") {
                $page = "$($resp.html_url)"
            }
            return [PSCustomObject]@{ Version = $tag; Page = $page; Body = "$($resp.body)" }
        }
        return $null
    } finally {
        $global:ProgressPreference = $oldProgress
    }
}

function Invoke-CheckUpdate {
    $ver = Get-LocalVersion
    Write-Host ""
    Write-Host "  [*] 当前版本: v$ver，正在检查更新 ($GithubRepo)..." -ForegroundColor Cyan
    $latest = Get-LatestRelease
    if (-not $latest) {
        Write-Host "  [!] 检查更新失败，请前往 Releases 页面查看最新版本：" -ForegroundColor Yellow
        Write-Host "      https://github.com/$GithubRepo/releases" -ForegroundColor Cyan
        return
    }
    Write-Host "  [OK] 最新已发布版本: v$($latest.Version)" -ForegroundColor Green
    if ((Compare-CalVer $latest.Version $ver) -gt 0) {
        Write-Host "  [!] 发现新版本 v$($latest.Version)，请前往 Releases 页面下载更新：" -ForegroundColor Red
        Write-Host "      $($latest.Page)" -ForegroundColor Cyan
    } else {
        Write-Host "  [OK] 当前已是最新版本。" -ForegroundColor Green
    }
}

# 从 Release 正文中挑出适合终端显示的条目。
# 正文含网盘二维码等 HTML 区块，整段输出会挤满屏幕，因此只取 `- ` 条目、遇到 `---` 截止。
function Get-ReleaseHighlights {
    param([string]$Body, [int]$MaxItems = 6)

    if ([string]::IsNullOrWhiteSpace($Body)) { return @() }
    $items = @()
    foreach ($line in ($Body -split "\r?\n")) {
        $t = $line.Trim()
        if ($t -match '^-{3,}$') { break }
        if ($t -match '^[-*]\s+(.+)$') {
            # 去掉 Markdown 加粗与行内代码标记（\x60 即反引号），终端不需要这些符号
            $item = ($Matches[1] -replace '\*\*', '' -replace '\x60', '').Trim()
            if ($item) { $items += $item }
            if ($items.Count -ge $MaxItems) { break }
        }
    }
    return $items
}

# 检测到新版本时先单独提示，可选择打开下载页面或取消更新直接进入主界面。
# 主界面标题下只有一行提示，很容易被后续输出刷走，故给一段不会被淹没的独立画面。
function Show-UpdateNotice {
    param([PSCustomObject]$Latest)

    $localVer = Get-LocalVersion
    $url = "https://github.com/$GithubRepo/releases/latest"

    Clear-Host
    Write-Host "==========================================================" -ForegroundColor Red
    Write-Host "  [!] 发现新版本" -ForegroundColor Red
    Write-Host "==========================================================" -ForegroundColor Red
    Write-Host ""
    Write-Host ("  当前版本：v{0}" -f $localVer) -ForegroundColor DarkGray
    Write-Host ("  最新版本：v{0}" -f $Latest.Version) -ForegroundColor Red
    Write-Host ""

    $highlights = @(Get-ReleaseHighlights -Body $Latest.Body)
    if ($highlights.Count -gt 0) {
        Write-Host "  更新内容：" -ForegroundColor Cyan
        foreach ($h in $highlights) {
            Write-Host "    - $h"
        }
        Write-Host ""
    }

    Write-Host "----------------------------------------------------------" -ForegroundColor DarkGray
    Write-Host "  按 [Enter] 打开下载页面，按 [Esc] 或 [N] 取消并进入安装工具..." -ForegroundColor Red
    Write-Host "==========================================================" -ForegroundColor Red

    $shouldOpen = $true
    try {
        $key = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
        if ($key.VirtualKeyCode -eq 27 -or ([string]$key.Character -match '^[nN]$')) {
            $shouldOpen = $false
        }
    } catch {
        # 个别宿主不支持 RawUI 按键读取，退回按回车输入
        $ans = (Read-Host "  直接回车打开下载页面，输入 N 取消").Trim()
        if ($ans -match '^[nN]$') {
            $shouldOpen = $false
        }
    }

    if (-not $shouldOpen) {
        return
    }

    try {
        Start-Process $url
    } catch {
        Write-Host ""
        Write-Host "  [!] 未能自动打开浏览器，请手动访问：" -ForegroundColor Yellow
        Write-Host "      $url" -ForegroundColor Cyan
        # 留出看清提示的时间，否则主界面刷新会立刻把它清掉
        Start-Sleep -Seconds 3
    }
}

function Start-LocalConfigServer {
    if (-not (Test-Path $WebFile)) {
        Write-Host "  [!] 未找到 index.html" -ForegroundColor Red
        return
    }

    $port = 18960
    $listener = $null
    for ($tryPort = 18960; $tryPort -le 18975; $tryPort++) {
        try {
            $endpoint = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Loopback, $tryPort)
            $candidate = New-Object System.Net.Sockets.TcpListener($endpoint)
            $candidate.Start()
            $listener = $candidate
            $port = $tryPort
            break
        } catch {
            continue
        }
    }

    if (-not $listener) {
        Write-Host "  [!] 本地端口占用，直接打开静态网页..." -ForegroundColor Yellow
        Start-Process $WebFile
        return
    }

    $url = "http://127.0.0.1:${port}/"
    Write-Host ""
    Write-Host "  [OK] 本地配置服务已启动: $url" -ForegroundColor Green
    Write-Host "  [*] 已在浏览器中打开配置页面。在网页内点击「直接保存」或「保存并一键安装」将直接生效。" -ForegroundColor Cyan
    Write-Host "  [*] 配置完成后，按 [Q] 或 [Enter] 键即可关闭此服务并返回菜单..." -ForegroundColor Yellow
    Start-Process $url

    try {
        while ($true) {
            if ([Console]::KeyAvailable) {
                $key = [Console]::ReadKey($true)
                if ($key.Key -eq [ConsoleKey]::Enter -or $key.Key -eq [ConsoleKey]::Q -or $key.Key -eq [ConsoleKey]::Escape) {
                    break
                }
            }
            if (-not $listener.Pending()) {
                Start-Sleep -Milliseconds 60
                continue
            }

            $client = $listener.AcceptTcpClient()
            try {
                $stream = $client.GetStream()
                $stream.ReadTimeout = 3000
                $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8, $false, 4096, $true)

                $requestLine = $reader.ReadLine()
                if ([string]::IsNullOrWhiteSpace($requestLine)) {
                    $client.Close()
                    continue
                }
                $parts = $requestLine.Split(' ')
                $method = $parts[0]
                $path = if ($parts.Length -ge 2) { $parts[1].Split('?')[0] } else { "/" }

                $contentLength = 0
                while ($true) {
                    $headerLine = $reader.ReadLine()
                    if ([string]::IsNullOrEmpty($headerLine)) { break }
                    if ($headerLine -match '^Content-Length:\s*(\d+)') {
                        $contentLength = [int]$Matches[1]
                    }
                }

                $bodyText = ""
                if ($contentLength -gt 0) {
                    $buf = New-Object char[] $contentLength
                    $readTotal = 0
                    while ($readTotal -lt $contentLength) {
                        $n = $reader.Read($buf, $readTotal, $contentLength - $readTotal)
                        if ($n -le 0) { break }
                        $readTotal += $n
                    }
                    $bodyText = New-Object string($buf, 0, $readTotal)
                }

                $statusCode = "200 OK"
                $contentType = "application/json; charset=utf-8"
                $respBytes = [byte[]]@()

                if ($method -eq "GET" -and ($path -eq "/" -or $path -eq "/index.html" -or $path -eq "/config-web.html")) {
                    $contentType = "text/html; charset=utf-8"
                    $respBytes = [System.IO.File]::ReadAllBytes($WebFile)
                } elseif ($method -eq "GET" -and ($path -eq "/favicon.ico" -or $path -like "/assets/*")) {
                    $relPath = if ($path -eq "/favicon.ico") { "assets\favicon.ico" } else { ([System.Uri]::UnescapeDataString($path)).TrimStart('/').Replace('/', '\') }
                    $assetsRoot = [System.IO.Path]::GetFullPath((Join-Path $AppRoot "assets"))
                    $assetFile = [System.IO.Path]::GetFullPath((Join-Path $AppRoot $relPath))
                    if ($assetFile.StartsWith($assetsRoot, [System.StringComparison]::OrdinalIgnoreCase) -and (Test-Path $assetFile -PathType Leaf)) {
                        $contentType = switch ([System.IO.Path]::GetExtension($assetFile).ToLowerInvariant()) {
                            ".css"  { "text/css; charset=utf-8" }
                            ".js"   { "application/javascript; charset=utf-8" }
                            ".ico"  { "image/x-icon" }
                            ".png"  { "image/png" }
                            ".svg"  { "image/svg+xml" }
                            default { "application/octet-stream" }
                        }
                        $respBytes = [System.IO.File]::ReadAllBytes($assetFile)
                    } else {
                        $statusCode = "404 Not Found"
                    }
                } elseif ($method -eq "GET" -and $path -eq "/api/status") {
                    $cfgObj = $null
                    if (Test-Path $ConfigFile) {
                        $cfgObj = Get-Content $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
                    }
                    $slots = Get-AppSlotStatus | ForEach-Object { Convert-SlotToApiObject $_ }
                    $payload = @{
                        ok      = $true
                        config  = $cfgObj
                        targets = $slots
                    } | ConvertTo-Json -Depth 10
                    $respBytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
                } elseif ($method -eq "GET" -and $path -eq "/api/pick-path") {
                    # 网页端 <input type="file"> 拿不到完整绝对路径，交由本地服务弹原生文件选择框
                    try {
                        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
                        $dlg = New-Object System.Windows.Forms.OpenFileDialog
                        $dlg.Title = "选择 Unsloth Studio 主程序 (unsloth-studio.exe)"
                        $dlg.Filter = "Unsloth Studio (unsloth-studio.exe)|unsloth-studio.exe|所有可执行文件 (*.exe)|*.exe"
                        $dlg.CheckFileExists = $true
                        $dlg.Multiselect = $false
                        if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
                            $payload = @{ ok = $true; path = $dlg.FileName } | ConvertTo-Json
                        } else {
                            $payload = @{ ok = $false; cancelled = $true } | ConvertTo-Json
                        }
                    } catch {
                        $payload = @{ ok = $false; error = $_.Exception.Message } | ConvertTo-Json
                    }
                    $respBytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
                } elseif ($method -eq "POST" -and $path -eq "/api/save") {
                    try {
                        $parsed = $bodyText | ConvertFrom-Json
                        $formatted = $parsed | ConvertTo-Json -Depth 10
                        [System.IO.File]::WriteAllText($ConfigFile, $formatted + "`n", (New-Object System.Text.UTF8Encoding($false)))
                        Write-Host "  [网页同步] 已保存 core\config.json" -ForegroundColor Green
                        $payload = @{ ok = $true } | ConvertTo-Json
                        $respBytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
                    } catch {
                        $payload = @{ ok = $false; error = $_.Exception.Message } | ConvertTo-Json
                        $respBytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
                    }
                } elseif ($method -eq "POST" -and $path -eq "/api/install") {
                    try {
                        $req = $bodyText | ConvertFrom-Json
                        if ($req.config) {
                            $formatted = $req.config | ConvertTo-Json -Depth 10
                            [System.IO.File]::WriteAllText($ConfigFile, $formatted + "`n", (New-Object System.Text.UTF8Encoding($false)))
                        }
                        $selected = @($req.targets)
                        $slots = Get-AppSlotStatus
                        $installedSlots = @()
                        $installedNames = @()
                        $failedNames = @()
                        foreach ($s in $slots) {
                            if ($selected -contains $s.Key -and $s.Found) {
                                if (Install-ProxyToSlot $s) {
                                    $installedSlots += $s
                                    $installedNames += $s.Name
                                } else {
                                    $failedNames += $s.Name
                                }
                            }
                        }
                        Install-CliProxy -Slots $installedSlots
                        $updatedSlots = Get-AppSlotStatus | ForEach-Object { Convert-SlotToApiObject $_ }
                        $okFlag = ($failedNames.Count -eq 0)
                        $msg = if ($installedNames.Count -gt 0 -and $failedNames.Count -eq 0) {
                            "已保存配置并成功安装到: " + ($installedNames -join "、")
                        } elseif ($failedNames.Count -gt 0) {
                            "安装失败: " + ($failedNames -join "、") + "（请先关闭对应软件后重试，安装日志见终端输出）"
                        } else {
                            "已保存 core\config.json（所选软件未在本机检测到安装路径）"
                        }
                        $payload = @{
                            ok      = $okFlag
                            message = $msg
                            targets = $updatedSlots
                        } | ConvertTo-Json -Depth 10
                        $respBytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
                    } catch {
                        $payload = @{ ok = $false; message = $_.Exception.Message } | ConvertTo-Json
                        $respBytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
                    }
                } else {
                    $statusCode = "404 Not Found"
                    $respBytes = [System.Text.Encoding]::UTF8.GetBytes('{"ok":false}')
                }

                $headerStr = "HTTP/1.1 $statusCode`r`nContent-Type: $contentType`r`nContent-Length: $($respBytes.Length)`r`nConnection: close`r`nCache-Control: no-store`r`n`r`n"
                $headerBytes = [System.Text.Encoding]::ASCII.GetBytes($headerStr)
                $stream.Write($headerBytes, 0, $headerBytes.Length)
                if ($respBytes.Length -gt 0) {
                    $stream.Write($respBytes, 0, $respBytes.Length)
                }
                $stream.Flush()
            } catch {
            } finally {
                $client.Close()
            }
        }
    } finally {
        $listener.Stop()
    }
}

if ($CheckUpdate) {
    Invoke-CheckUpdate
    exit 0
}

if ($Status) {
    Get-AppSlotStatus | ForEach-Object { Convert-SlotToApiObject $_ } | ConvertTo-Json -Depth 4
    exit 0
}

# 只跑 CLI 代理的投放 / 清理，供开发工具调用，避免两边各维护一套定位规则。
# -CliSlotKeys 与菜单里的单项操作保持一致：只把对应槽位交给 CLI 逻辑。
if ($CliInstall -or $CliUninstall) {
    if ($CliInstall -and $CliUninstall) {
        throw "-CliInstall 与 -CliUninstall 不能同时使用。"
    }
    $cliSlots = @(Get-AppSlotStatus)
    if ($CliSlotKeys.Count -gt 0) {
        $cliSlots = @($cliSlots | Where-Object { $CliSlotKeys -contains $_.Key })
    }
    if ($CliInstall) {
        Install-CliProxy -Slots $cliSlots
    } else {
        Uninstall-CliProxy -Slots $cliSlots
    }
    exit 0
}

if ($SlotInstall -or $SlotUninstall) {
    if ($SlotInstall -and $SlotUninstall) {
        throw "-SlotInstall 与 -SlotUninstall 不能同时使用。"
    }
    $targetSlots = @(Get-AppSlotStatus)
    if ($SlotKeys.Count -gt 0) {
        $targetSlots = @($targetSlots | Where-Object { $SlotKeys -contains $_.Key })
    }
    foreach ($s in $targetSlots) {
        if (-not $s.Found) { continue }
        if ($SlotInstall) {
            Install-ProxyToSlot $s | Out-Null
        } else {
            Uninstall-ProxyFromSlot $s
        }
    }
    exit 0
}

if ($InstallAll) {
    $okCount = 0
    $failCount = 0
    $allSlots = @(Get-AppSlotStatus)
    foreach ($s in $allSlots) {
        if (-not $s.Found) { continue }
        if (Install-ProxyToSlot $s) { $okCount++ } else { $failCount++ }
    }
    Install-CliProxy -Slots $allSlots
    Write-Host ""
    Write-Host "  完成：成功 $okCount 项，失败 $failCount 项。" -ForegroundColor $(if ($failCount -eq 0) { "Green" } else { "Yellow" })
    exit $(if ($failCount -eq 0) { 0 } else { 1 })
}

if ($UninstallAll) {
    $allSlots = @(Get-AppSlotStatus)
    foreach ($s in $allSlots) {
        if ($s.Found) {
            Uninstall-ProxyFromSlot $s
        }
    }
    Uninstall-CliProxy -Slots $allSlots
    exit 0
}

if ($Web) {
    Start-LocalConfigServer
    exit 0
}

# 打开脚本即检查一次更新：取数可走镜像，提示只给 GitHub 官方链接
Write-Host ""
Write-Host "  [*] 正在检查更新..." -ForegroundColor DarkGray
$LatestRelease = Get-LatestRelease
$UpdateHint = $null
if ($LatestRelease -and ((Compare-CalVer $LatestRelease.Version (Get-LocalVersion)) -gt 0)) {
    $UpdateHint = "发现新版本 v$($LatestRelease.Version)：$($LatestRelease.Page)"
    # 先给出独立提示画面并引导到下载页，之后照常进入主界面
    Show-UpdateNotice -Latest $LatestRelease
}

while ($true) {
    Clear-Host
    $slots = Get-AppSlotStatus
    $proxyDisplay = "未读取"
    if (Test-Path $ConfigFile) {
        try {
            $c = Get-Content $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $proxyDisplay = "$($c.proxy.type)://$($c.proxy.host):$($c.proxy.port)"
        } catch {}
    }

    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host "  Proxy-AiApp 安装工具 v$CurrentVer" -ForegroundColor Cyan
    Write-Host "  作者：莫莫先生 · B站：https://space.bilibili.com/255947051" -ForegroundColor Cyan
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host "  当前代理 : $proxyDisplay" -ForegroundColor Yellow
    if ($UpdateHint) {
        Write-Host "  [!] $UpdateHint" -ForegroundColor Red
    }
    Write-Host "----------------------------------------------------------" -ForegroundColor DarkGray

    foreach ($s in $slots) {
        if ($s.Found) {
            $st = Get-SlotStatusLabel $s
            Write-Host ("  - {0,-16} {1,-14} {2}" -f $s.Name, $st, $s.Directory) -ForegroundColor (Get-SlotStatusColor $s)
        } else {
            Write-Host ("  - {0,-16} [未检测到]" -f $s.Name) -ForegroundColor DarkGray
        }
    }

    # 登录回调端口被系统排除 → 登录必失败，但代理本身是好的。
    # 在菜单顶部显眼位置提示，免得用户误判成代理坏了。
    $conflictSlots = @($slots | Where-Object { $_.PSObject.Properties.Name -contains "PortConflict" -and $_.PortConflict })
    if ($conflictSlots.Count -gt 0) {
        foreach ($cs in $conflictSlots) {
            Write-Host ("  [!] {0} 登录端口 {1} 被系统排除，登录会失败（os error 10013）" -f $cs.Name, ($cs.PortConflicts -join ', ')) -ForegroundColor Red
        }
        Write-Host "      与代理无关；修复方法见下方「安装该目标」时的提示。" -ForegroundColor DarkGray
    }

    Write-Host "----------------------------------------------------------" -ForegroundColor DarkGray
    Write-Host "  安装前会自动关闭对应软件，投放完成后自动重新拉起。" -ForegroundColor DarkGray
    Write-Host "  [1] 打开网页配置 (默认回车)" -ForegroundColor Green
    Write-Host "  [2] 一键安装全部"
    Write-Host "  [3] 仅安装未安装软件"
    Write-Host "  [4] 卸载已安装代理"
    Write-Host "  [5] 检查更新"
    Write-Host ""
    Write-Host "  [0] 退出"
    Write-Host "==========================================================" -ForegroundColor Cyan

    while ($true) {
        $choice = Read-Host "请选择 (默认 1)"
        if ([string]::IsNullOrWhiteSpace($choice)) {
            $choice = "1"
        }
        $choice = $choice.Trim()
        if ($choice -in @("0", "1", "2", "3", "4", "5")) {
            break
        }
        Write-Host "  [!] 输入有误，请输入 0 ~ 5 之间的编号。" -ForegroundColor Yellow
    }

    switch ($choice) {
        "1" {
            Start-LocalConfigServer
        }
        "2" {
            Write-Host ""
            $anyFound = $false
            foreach ($s in $slots) {
                if ($s.Found) {
                    $anyFound = $true
                    Install-ProxyToSlot $s | Out-Null
                }
            }
            if (-not $anyFound) {
                Write-Host "  [!] 未检测到任何已安装的软件。" -ForegroundColor Yellow
            } else {
                Install-CliProxy -Slots $slots
            }
            Wait-ForReturn "操作完成，按回车返回..."
        }
        "3" {
            Invoke-InstallUninstalledSlots -Slots $slots
            Wait-ForReturn "操作完成，按回车返回..."
        }
        "4" {
            Invoke-UninstallSubMenu
        }
        "5" {
            Invoke-CheckUpdate
            Wait-ForReturn "操作完成，按回车返回..."
        }
        "0" {
            exit 0
        }
    }
}
