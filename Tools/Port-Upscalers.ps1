<#
.SYNOPSIS
Builds the installed Unreal Engine 5.8 DLSS and FSR plugins for Unreal Engine 5.9.
.DESCRIPTION
NVIDIA and AMD have no release plugins for Unreal 5.9 yet. This takes the ones Install-NvidiaDlss.ps1 and
Install-AmdFsr.ps1 put into a 5.8 engine, makes the few source changes 5.9 needs, compiles them and installs them into
the 5.9 engine. The vendors' runtime libraries are copied unchanged. Use the official plugins once they exist.

The source changes:
  - 5.9 checks format strings when it compiles: enum values printed with %d and %u are cast, 64-bit ones use %lld.
  - FSR reads private members through copies of two engine classes, one copy per engine version. The 5.9 copies are
    generated from the 5.9 engine's own headers. The plugin checks at compile time that their sizes match the engine's.
Every change must match the source exactly as often as expected, else the script stops.
.EXAMPLE
./Tools/Port-Upscalers.ps1 -From F:/UE_5.8 -EngineRoot F:/UE_5.9
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$From,
    [Parameter(Mandatory)][string]$EngineRoot
)

$ErrorActionPreference = 'Stop'
$names = @('StreamlineNGXCommon', 'StreamlineCore', 'StreamlineReflex', 'StreamlineDLSSG', 'DLSS', 'FSR')
function Get-Engine([string]$Root, [int]$Minor) {
    $path = (Get-Item -LiteralPath $Root).FullName.TrimEnd('\', '/')
    $version = Get-Content -Raw -LiteralPath (Join-Path $path 'Engine/Build/Build.version') | ConvertFrom-Json
    if ($version.MajorVersion -ne 5 -or $version.MinorVersion -ne $Minor) { throw "$path is not Unreal Engine 5.$Minor." }
    return $path
}
$old = Get-Engine $From 8
$engine = Get-Engine $EngineRoot 9
$engineId = (Get-Content -Raw -LiteralPath (Join-Path $engine 'Engine/Binaries/Win64/UnrealEditor.modules') | ConvertFrom-Json).BuildId
$source = Join-Path $old 'Engine/Plugins/Marketplace'
$marketplace = Join-Path $engine 'Engine/Plugins/Marketplace'
foreach ($name in $names) {
    if (!(Test-Path -LiteralPath (Join-Path $source "$name/$name.uplugin"))) { throw "Unreal 5.8 has no $name plugin. Run its install script first." }
    if (Test-Path -LiteralPath (Join-Path $marketplace $name)) { throw "$name is already installed in $marketplace. Move it away first." }
}

# Same volume as the engine, so finished plugins can be moved into place. Outside its plugin search path.
$scratch = Join-Path $engine ('.scct-upscalers-' + [Guid]::NewGuid().ToString('N'))
$plugins = Join-Path $scratch 'Plugins'
[IO.Directory]::CreateDirectory($plugins) | Out-Null

function Edit-Source([string]$File, [string]$Find, [string]$Replace, [int]$Count = 1) {
    $path = Join-Path $plugins $File
    $text = [IO.File]::ReadAllText($path)
    $found = ($text.Length - $text.Replace($Find, '').Length) / $Find.Length
    if ($found -ne $Count) { throw "$File has '$Find' $found times, not $Count." }
    [IO.File]::WriteAllText($path, $text.Replace($Find, $Replace))
}

function Get-EngineClass([string]$Header, [string]$Name) {
    $text = [IO.File]::ReadAllText((Join-Path $engine "Engine/Source/Runtime/$Header")).Replace("`r`n", "`n")
    $start = $text.IndexOf("class $Name`n")
    $end = $text.IndexOf("`n};", $start)
    if ($start -lt 0 -or $end -lt 0) { throw "No class $Name in $Header." }
    return $text.Substring($start, $end + 4 - $start)
}

# FSR's own guard for functions that the copied class cannot compile: they reach into other classes.
function Disable-Block([string]$Text, [string]$First, [string]$Last) {
    $start = $Text.IndexOf($First)
    $end = $Text.IndexOf($Last, [Math]::Max($start, 0))
    if ($start -lt 0 -or $end -lt 0) { throw "The engine class has no block from '$First' to '$Last'." }
    return $Text.Substring(0, $start) + "#ifdef FFXRDGBUILDER_DELETE`n" + $Text.Substring($start, $end - $start) +
        "#endif`n" + $Text.Substring($end)
}

# A plugin and the ones of this set it depends on. The rest stay out of the project while it builds: 5.9 also builds
# disabled project plugins, and those may not use the plugin given to -Plugin.
function Get-Needed([string]$Name) {
    $Name
    $descriptor = Get-Content -Raw -LiteralPath (Join-Path $source "$Name/$Name.uplugin") | ConvertFrom-Json
    foreach ($other in $descriptor.Plugins.Name | Where-Object { $_ -in $names }) { Get-Needed $other }
}

try {
    foreach ($name in $names) {
        & robocopy (Join-Path $source $name) (Join-Path $plugins $name) /E /XD Intermediate /XF *.pdb UnrealEditor*.dll UnrealEditor.modules .openscct-fsr-build.json /NFL /NDL /NJH /NJS /NP | Out-Null
        if ($LASTEXITCODE -ge 8) { throw "Could not copy $name." }
        $descriptor = Join-Path $plugins "$name/$name.uplugin"
        $text = [IO.File]::ReadAllText($descriptor)
        $text = $text -replace '("EngineVersion"\s*:\s*)"5\.8\.0"', '$1"5.9.0"' -replace '("Installed"\s*:\s*)true', '$1false'
        [IO.File]::WriteAllText($descriptor, $text)
    }

    $library = 'DLSS/Source/DLSSBlueprint/Private/DLSSLibrary.cpp'
    Edit-Source $library 'enum value (%d)' 'enum value (%lld)' 2
    Edit-Source $library 'from the higher level code"), InDLSSQualityMode);' 'from the higher level code"), int32(InDLSSQualityMode));'
    Edit-Source $library 'QueryDLSSSRSupport() %u "), DLSSModule->QueryDLSSSRSupport());' 'QueryDLSSSRSupport() %u "), uint32(DLSSModule->QueryDLSSSRSupport()));'
    $upscaler = 'DLSS/Source/DLSS/Private/DLSSUpscaler.cpp'
    Edit-Source $upscaler 'TEXT("%u is not a valid Quality mode"), DLSSQualityMode)' 'TEXT("%u is not a valid Quality mode"), uint32(DLSSQualityMode))'
    Edit-Source $upscaler 'TEXT("%u is not a valid Quality mode"), Quality)' 'TEXT("%u is not a valid Quality mode"), uint32(Quality))' 4
    Edit-Source $upscaler 'GetMaxUpsampleResolutionFraction(), DLSSQualityMode);' 'GetMaxUpsampleResolutionFraction(), int32(DLSSQualityMode));'
    $library = 'StreamlineCore/Source/StreamlineBlueprint/Public/StreamlineLibrary.h'
    Edit-Source $library 'enum value (%d)' 'enum value (%lld)'
    Edit-Source $library 'enum bitflags (%d)' 'enum bitflags (%lld)'
    Edit-Source 'StreamlineCore/Source/StreamlineCore/Private/StreamlineDLSSG.cpp' 'ANSI_TO_TCHAR(sl::getDLSSGStatusAsStr(State.status)), State.status);' 'ANSI_TO_TCHAR(sl::getDLSSGStatusAsStr(State.status)), int32(State.status));'
    Edit-Source 'StreamlineCore/Source/StreamlineRHI/Private/StreamlineAPI.cpp' 'ANSI_TO_TCHAR(sl::getFeatureAsStr(Feature)), SupportedResult,' 'ANSI_TO_TCHAR(sl::getFeatureAsStr(Feature)), int32(SupportedResult),'
    Edit-Source 'StreamlineCore/Source/StreamlineRHI/Private/StreamlineAPI.cpp' 'c_str()), VersionResult, ' 'c_str()), int32(VersionResult), '
    Edit-Source 'StreamlineCore/Source/StreamlineRHI/Private/StreamlineAPI.cpp' 'ANSI_TO_TCHAR(sl::getFeatureAsStr(Feature)), RequirementsResult,' 'ANSI_TO_TCHAR(sl::getFeatureAsStr(Feature)), int32(RequirementsResult),'
    $rhi = 'StreamlineCore/Source/StreamlineRHI/Private/StreamlineRHI.cpp'
    Edit-Source $rhi 'Failed to initialize Streamline (%d, %s)"), Result,' 'Failed to initialize Streamline (%d, %s)"), int32(Result),'
    Edit-Source $rhi 'command line switches"), Preferences.logLevel);' 'command line switches"), uint32(Preferences.logLevel));'
    Edit-Source $rhi 'flags       = 0x%x %s"), Preferences.flags,' 'flags       = 0x%llx %s"), uint64(Preferences.flags),'
    Edit-Source 'StreamlineCore/Source/StreamlineD3D11RHI/Private/StreamlineD3D11RHI.cpp' 'NativeSwapchain, Result, ANSI_TO_TCHAR' 'NativeSwapchain, int32(Result), ANSI_TO_TCHAR'
    Edit-Source 'StreamlineCore/Source/StreamlineD3D12RHI/Private/StreamlineD3D12RHI.cpp' 'NativeSwapchain,  Result, ANSI_TO_TCHAR' 'NativeSwapchain, int32(Result), ANSI_TO_TCHAR'

    # Install-AmdFsr.ps1's fix for windows without a swapchain is already in the 5.8 sources.
    if (!(Select-String -LiteralPath (Join-Path $plugins 'FSR/Source/FFXFrameInterpolation/Private/FFXFrameInterpolation.cpp') -SimpleMatch 'Texture-backed and offscreen viewports')) {
        throw 'The 5.8 FSR plugin lacks the viewport fix. Run Install-AmdFsr.ps1 on that engine again.'
    }
    $shared = 'FSR/Source/FFXShared/Public'
    $graph = Get-EngineClass 'RenderCore/Public/RenderGraphBuilder.h' 'FRDGBuilder'
    $graph = Disable-Block $graph "`tFRDGPassHandle GetEpilogueBarrierPassHandle(" "`n`t//////////////////////////////////////////////////////////////////////////////`n`t// Async Setup Queue"
    $graph = Disable-Block $graph "`tFRDGBufferReservedCommitHandle AcquireReservedCommitHandle(" "`tuint64 GetReservedCommitSize("
    [IO.File]::WriteAllText((Join-Path $plugins "$shared/FRDGBuilderVersions/FRDGBuilder_5_9_0.h"), "$graph`n")
    $slate = Get-EngineClass 'Slate/Public/Framework/Application/SlateApplication.h' 'FSlateApplication'
    [IO.File]::WriteAllText((Join-Path $plugins "$shared/FSlateApplicationVersions/FSlateApplication_5_9_0.h"), "$slate`n")
    Edit-Source "$shared/FFXRDGBuilderBase.h" 'UE_VERSION_AT_LEAST(5, 9, 0)' 'UE_VERSION_AT_LEAST(5, 10, 0)'
    Edit-Source "$shared/FFXSlateApplicationBase.h" 'UE_VERSION_AT_LEAST(5, 9, 0)' 'UE_VERSION_AT_LEAST(5, 10, 0)'

    $project = Join-Path $scratch 'Host.uproject'
    $waiting = Join-Path $scratch 'Waiting'
    New-Item -ItemType Directory -Path $waiting | Out-Null
    foreach ($build in @('UnrealEditor Development', 'UnrealGame Development', 'UnrealGame Shipping')) {
        $kind, $config = $build.Split(' ')
        # UnrealBuildTool only writes the precompiled records of the one plugin it is given. 5.9 ignores -NoUBTMakefiles
        # and would repeat the previous plugin's build, so its saved makefile has to go first.
        foreach ($name in $names) {
            $wanted = @(Get-Needed $name | Select-Object -Unique)
            foreach ($other in $names) {
                $here, $there = if ($other -in $wanted) { $waiting, $plugins } else { $plugins, $waiting }
                if (Test-Path -LiteralPath (Join-Path $here $other)) { Move-Item -LiteralPath (Join-Path $here $other) -Destination $there }
            }
            [IO.File]::WriteAllText($project, (@{ FileVersion = 3; Plugins = @($wanted | ForEach-Object { @{ Name = $_; Enabled = $true } }) } | ConvertTo-Json -Depth 4))
            Get-ChildItem -LiteralPath $scratch -Recurse -File -Filter 'Makefile*' | Where-Object { $_.FullName -like '*\Intermediate\Build\*' } | Remove-Item -Force
            & (Join-Path $engine 'Engine/Build/BatchFiles/Build.bat') $kind Win64 $config "-Project=$project" "-Plugin=$plugins/$name/$name.uplugin" -NoHotReload -WaitMutex
            if ($LASTEXITCODE -ne 0) { throw "Failed to compile $name for $build." }
        }
    }
    Get-ChildItem -LiteralPath $waiting | Move-Item -Destination $plugins

    foreach ($name in $names) {
        $folder = Join-Path $plugins $name
        $modules = Get-Content -Raw -LiteralPath (Join-Path $folder 'Binaries/Win64/UnrealEditor.modules') | ConvertFrom-Json
        if ($modules.BuildId -ne $engineId) { throw "$name was built for engine BuildId $($modules.BuildId), not $engineId." }
        foreach ($config in 'Development', 'Shipping') {
            $records = Get-ChildItem -LiteralPath (Join-Path $folder 'Intermediate') -Recurse -Filter '*.precompiled'
            if (!($records | Where-Object { $_.FullName -like "*\UnrealGame\$config\*" })) { throw "$name has no precompiled $config modules." }
        }
        Get-ChildItem -LiteralPath $folder -Recurse -File -Include '*.pdb', '*.pch' | Remove-Item -Force
        $descriptor = Join-Path $folder "$name.uplugin"
        [IO.File]::WriteAllText($descriptor, ([IO.File]::ReadAllText($descriptor) -replace '("Installed"\s*:\s*)false', '$1true'))
    }
    [IO.Directory]::CreateDirectory($marketplace) | Out-Null
    foreach ($name in $names) { [IO.Directory]::Move((Join-Path $plugins $name), (Join-Path $marketplace $name)) }
} finally {
    if ([IO.Path]::GetDirectoryName($scratch) -eq $engine -and [IO.Path]::GetFileName($scratch) -match '^\.scct-upscalers-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $scratch -Recurse -Force
    }
}
Write-Output "Built and installed $($names -join ', ') in $marketplace."
