# 构建 Windows 7 可用的社区版：v143 工具集 + /MT + 无驱动默认。
#
# 为什么是 v143：VS2026 自带的 v145（14.52）CRT 要求 Win10；v143（14.44）编出来的
# exe 只依赖 Win7 已有的系统 DLL。SDK 用 10.0.28000 的头没问题，关键是 _WIN32_WINNT。
#
# 驱动不参与：驱动用了 ExAllocatePool2（Win10 2004 起才有），Win7 上跑不起来，
# 包内默认写 DisableDriver=TRUE，只提供用户态功能。
#
# 用法：
#   powershell -File scripts\Build-Win7.ps1
#   powershell -File scripts\Build-Win7.ps1 -TeacherGui D:\path\JiYuTeacherGui.exe -Zip

[CmdletBinding()]
param(
    [string]$TeacherGui = '',
    [string]$OutputDir = '',
    [string]$BoostIncludeDir = 'D:\deps\boost_1_86_0',
    [switch]$Zip,
    [switch]$SkipBuild
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
try {
    if (-not $OutputDir) { $OutputDir = Join-Path $root 'dist\bundle-win7' }

    $msbuild = $null
    foreach ($candidate in @(
        (Join-Path $env:ProgramFiles 'Microsoft Visual Studio\2022\BuildTools\MSBuild\Current\Bin\MSBuild.exe'),
        (Join-Path $env:ProgramFiles 'Microsoft Visual Studio\2022\Community\MSBuild\Current\Bin\MSBuild.exe'),
        (Join-Path $env:ProgramFiles 'Microsoft Visual Studio\2022\Professional\MSBuild\Current\Bin\MSBuild.exe'),
        'E:\vs product\MSBuild\Current\Bin\MSBuild.exe'
    )) {
        if (Test-Path -LiteralPath $candidate) { $msbuild = $candidate; break }
    }
    if (-not $msbuild) { throw '找不到 MSBuild.exe' }

    # v143 必须真的存在，否则编出来的还是有 Win10 依赖的 v145 产物
    # MSBuild 在 <VS>\MSBuild\Current\Bin 下，向上三级才是 VS 根目录；
    # 不同安装位置都试一遍，避免只认一个盘。
    $toolsetRoots = @(
        (Join-Path (Split-Path (Split-Path (Split-Path (Split-Path $msbuild)))) 'VC\Tools\MSVC'),
        (Join-Path $env:ProgramFiles 'Microsoft Visual Studio\2022\BuildTools\VC\Tools\MSVC'),
        (Join-Path $env:ProgramFiles 'Microsoft Visual Studio\2022\Community\VC\Tools\MSVC')
    ) | Where-Object { Test-Path -LiteralPath $_ }
    $toolsets = foreach ($dir in $toolsetRoots) {
        Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name
    }
    if (-not ($toolsets | Where-Object { $_ -like '14.4*' })) {
        throw "没有找到 v143 工具集（14.4x）。当前：$($toolsets -join ', ')"
    }

    if (-not $SkipBuild) {
        Write-Host '== 编译 UI（v143）' -ForegroundColor Cyan
        & $msbuild 'DzjsTrainerUI\DzjsTrainerUI.vcxproj' /p:Configuration=Release /p:Platform=Win32 `
            /p:PlatformToolset=v143 /p:BoostIncludeDir=$BoostIncludeDir /p:OutDir="$root\Release\\" /m /v:minimal
        if ($LASTEXITCODE -ne 0) { throw 'UI 编译失败' }

        Write-Host '== 编译 Hook（v143，x86/x64）' -ForegroundColor Cyan
        foreach ($item in @(
            @{ Platform = 'Win32'; Out = 'Release' },
            @{ Platform = 'x64'; Out = 'x64\Release' }
        )) {
            & $msbuild 'DzjsTrainerHooks\DzjsTrainerHooks.vcxproj' /p:Configuration=Release `
                /p:Platform=$($item['Platform']) /p:PlatformToolset=v143 /p:OutDir="$root\$($item['Out'])\\" /m /v:minimal
            if ($LASTEXITCODE -ne 0) { throw "Hook 编译失败（$($item['Platform'])）" }
        }

        Write-Host '== 编译更新器（v143）' -ForegroundColor Cyan
        & $msbuild 'DzjsTrainerUpdater\DzjsTrainerUpdaterExe.vcxproj' /p:Configuration=Release /p:Platform=Win32 `
            /p:PlatformToolset=v143 /p:OutDir="$root\Release\\" /m /v:minimal
        if ($LASTEXITCODE -ne 0) { throw '更新器编译失败' }

        Write-Host '== 编译注入助手（v143，x64）' -ForegroundColor Cyan
        New-Item -ItemType Directory -Path (Join-Path $root 'x64\Release') -Force | Out-Null
        $vcvars = Join-Path $env:ProgramFiles 'Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvarsall.bat'
        if (-not (Test-Path -LiteralPath $vcvars)) {
            $vcvars = 'E:\vs product\VC\Auxiliary\Build\vcvarsall.bat'
        }
        cmd /c "call `"$vcvars`" x64 -vcvars_ver=14.44 >nul && cl /nologo /O2 /EHsc /MT /DUNICODE /D_UNICODE DzjsTrainerInjector64\DzjsTrainerInjector64.cpp /Fe:x64\Release\DzjsTrainerInjector64.exe /Fo:x64\Release\DzjsTrainerInjector64.obj"
        if ($LASTEXITCODE -ne 0) { throw '注入助手编译失败' }

        Write-Host '== 编译主程序（v143）' -ForegroundColor Cyan
        & $msbuild 'DzjsTrainer\DzjsTrainer.vcxproj' /p:Configuration=Release /p:Platform=Win32 `
            /p:PlatformToolset=v143 /p:BuildProjectReferences=false /p:OutDir="$root\Release\\" `
            /p:IntDir="$root\Release\obj-main-Win32\\" /m /v:minimal
        if ($LASTEXITCODE -ne 0) { throw '主程序编译失败' }
    }

    # 导入检查：这些 API 在 Win7 上不存在，出现任何一个就说明工具集没换对
    $blacklist = 'CreateFile2', 'GetSystemTimePreciseAsFileTime', 'SetThreadDescription',
        'WaitOnAddress', 'GetDpiForWindow', 'SetProcessDpiAwarenessContext', 'DiscardVirtualMemory'
    $dumpbin = Get-Command dumpbin.exe -ErrorAction SilentlyContinue
    if ($dumpbin) {
        $imports = & $dumpbin.Source /imports (Join-Path $root 'Release\DzjsTrainer.exe') 2>$null
        $bad = $blacklist | Where-Object { $imports -match [regex]::Escape($_) }
        if ($bad) { throw "主程序仍导入 Win8+ API：$($bad -join ', ')" }
        Write-Host '导入检查通过：没有 Win8+ API' -ForegroundColor Green
    }
    else {
        Write-Warning 'PATH 里没有 dumpbin，跳过导入检查'
    }

    Write-Host '== 打包' -ForegroundColor Cyan
    $bundleArgs = @{ OutputDir = $OutputDir; Zip = $Zip; Edition = 'win7' }
    if ($TeacherGui) { $bundleArgs.TeacherGui = $TeacherGui }
    & (Join-Path $PSScriptRoot '..\tools\Build-PortableBundle.ps1') @bundleArgs

    # Win7 上驱动不可用，默认关掉，省得每次启动记一条失败
    $ini = Join-Path $OutputDir 'DzjsTrainer.ini'
    if (Test-Path -LiteralPath $ini) {
        $text = Get-Content -LiteralPath $ini -Raw
        if ($text -notmatch 'DisableDriver') {
            $text = $text.TrimEnd() + "`r`nDisableDriver=TRUE`r`n"
            [IO.File]::WriteAllText($ini, $text, (New-Object System.Text.UTF8Encoding($false)))
        }
    }
    Write-Host "完成：$OutputDir" -ForegroundColor Green
}
finally {
    Pop-Location
}
