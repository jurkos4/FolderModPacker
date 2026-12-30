# Packs a Brick Rigs mod the way the editor does, then puts every non-cooked
# file from the mod folder into the same pak. Share the whole PackMod folder.
param(
    [switch]$test,
    [switch]$dry,
    [switch]$scan,
    [string]$mod = ""
)

$ErrorActionPreference = "Stop"
$script:SkipDirs = @("Saved", "Intermediate", "Binaries", "DerivedDataCache", ".git", ".vs")

function Get-PluginName([string]$modDir) {
    $files = @(Get-ChildItem -LiteralPath $modDir -File -Filter "*.uplugin" -ErrorAction SilentlyContinue)
    if ($files.Count -ne 1) { return $null }
    return [IO.Path]::GetFileNameWithoutExtension($files[0].Name)
}

function Find-Project([string]$start) {
    $dir = $start
    while ($dir) {
        $found = @(Get-ChildItem -LiteralPath $dir -File -Filter "*.uproject" -ErrorAction SilentlyContinue)
        if ($found.Count -ge 1) { return $found[0].FullName }
        $parent = Split-Path $dir -Parent
        if (-not $parent -or $parent -eq $dir) { return $null }
        $dir = $parent
    }
    return $null
}

function Get-Editor([string]$projectFile) {
    $bin = Join-Path (Split-Path $projectFile -Parent) "Binaries\Win64"
    $cmd = Get-ChildItem -LiteralPath $bin -Filter "*-Cmd.exe" -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match "ModKit" } |
        Select-Object -First 1
    if ($cmd) { return $cmd.FullName }
    $any = Get-ChildItem -LiteralPath $bin -Filter "*-Cmd.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($any) { return $any.FullName }
    return $null
}

function Find-CookedMod([string]$projectFile, [string]$modDir, [string]$plugin) {
    $proj = [IO.Path]::GetFileNameWithoutExtension($projectFile)
    $roots = @((Split-Path $projectFile -Parent), $modDir)
    $hits = @()
    foreach ($root in $roots) {
        foreach ($kind in @("Mods", "Plugins")) {
            $dir = Join-Path $root "Saved\Cooked\WindowsNoEditor\$proj\$kind\$plugin"
            $bin = Join-Path $dir "AssetRegistry.bin"
            if (Test-Path -LiteralPath $bin) { $hits += Get-Item -LiteralPath $bin }
        }
    }
    if ($hits.Count -eq 0) { return $null }
    return ($hits | Sort-Object LastWriteTime -Descending | Select-Object -First 1).Directory.FullName
}

function Get-Rel([string]$full, [string]$root) {
    $full = [IO.Path]::GetFullPath($full)
    $root = [IO.Path]::GetFullPath($root)
    if (-not $root.EndsWith("\")) { $root = $root + "\" }
    if (-not $full.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { return $null }
    return $full.Substring($root.Length)
}

function Get-PackEntries([string]$modDir, [string]$cookedRoot, [string]$projectName, [string]$plugin) {
    $mount = "../../../$projectName/Mods/$plugin/"
    $entries = New-Object System.Collections.Generic.List[object]
    $taken = New-Object System.Collections.Generic.HashSet[string]

    if ($cookedRoot -and (Test-Path -LiteralPath $cookedRoot)) {
        Get-ChildItem -LiteralPath $cookedRoot -Recurse -File | ForEach-Object {
            $rel = (Get-Rel $_.FullName $cookedRoot) -replace "\\", "/"
            $dest = $mount + $rel
            if ($taken.Add($dest)) {
                $entries.Add([pscustomobject]@{ Src = $_.FullName; Dest = $dest; Loose = $false })
            }
        }
    }

    $stack = New-Object System.Collections.Stack
    $stack.Push($modDir)
    while ($stack.Count -gt 0) {
        $dir = [string]$stack.Pop()
        foreach ($sub in @(Get-ChildItem -LiteralPath $dir -Directory -Force -ErrorAction SilentlyContinue)) {
            if ($script:SkipDirs -contains $sub.Name) { continue }
            $stack.Push($sub.FullName)
        }
        foreach ($file in @(Get-ChildItem -LiteralPath $dir -File -Force -ErrorAction SilentlyContinue)) {
            $ext = $file.Extension.ToLowerInvariant()
            # shortcut: uncooked uasset/umap cannot load in the game, the cook output is the one that ships
            if ($ext -eq ".uasset" -or $ext -eq ".umap" -or $ext -eq ".uplugin") { continue }
            $rel = (Get-Rel $file.FullName $modDir) -replace "\\", "/"
            if (-not $rel) { continue }
            $dest = $mount + $rel
            if ($taken.Add($dest)) {
                $entries.Add([pscustomobject]@{ Src = $file.FullName; Dest = $dest; Loose = $true })
            }
        }
    }
    return ,$entries
}

function Write-Response([object]$entries, [string]$path) {
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($e in $entries) {
        $src = $e.Src -replace "\\", "/"
        $lines.Add(('"{0}" "{1}"' -f $src, $e.Dest))
    }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [IO.File]::WriteAllLines($path, $lines.ToArray(), $utf8)
}

function Quote-Arg([string]$s) {
    return '"' + ($s -replace '"', '\"') + '"'
}

# Cook lines look like "Cooked packages 5000 Packages Remain 5000 Total 10000".
# Pak lines look like "Collected 4 files" then one "Added ... file" per file.
# Cook uses 0-90 when a pak follows. Pak uses 90-100 after a cook, or 0-100 alone.
# shortcut: the bar only moves when those log lines appear, a ModKit that rewords them leaves the bar scrolling until the end
function Read-Progress([string]$line) {
    if ($script:progressPhase -eq "cook" -and $line -match 'Cooked packages (\d+) Packages Remain (\d+) Total (\d+)') {
        $total = [int]$Matches[3]
        if ($total -le 0) { return $null }
        $frac = [double]$Matches[1] / $total
        if ($frac -gt 1) { $frac = 1 }
        $span = 100
        if ($script:hadCook) { $span = 90 }
        return [int][Math]::Floor($frac * $span)
    }
    if ($script:progressPhase -eq "pak" -and $line -match 'Collected (\d+) files') {
        $script:pakTotal = [int]$Matches[1]
        $script:pakDone = 0
        return $null
    }
    if ($script:progressPhase -eq "pak" -and ($line -match 'Added compressed file' -or $line -match 'Display: Added file "')) {
        $script:pakDone++
        if ($script:pakTotal -le 0) { return $null }
        $frac = [double]$script:pakDone / $script:pakTotal
        if ($frac -gt 1) { $frac = 1 }
        $base = 0
        $span = 100
        if ($script:hadCook) { $base = 90; $span = 10 }
        return [int][Math]::Floor($base + ($frac * $span))
    }
    return $null
}

function Same-Path([string]$a, [string]$b) {
    if (-not $a -or -not $b) { return $false }
    $aa = [IO.Path]::GetFullPath($a).TrimEnd('\')
    $bb = [IO.Path]::GetFullPath($b).TrimEnd('\')
    return $aa.Equals($bb, [StringComparison]::OrdinalIgnoreCase)
}

function Version-Key([string]$text) {
    $v = [version]"0.0.0"
    if ($text -and [version]::TryParse($text, [ref]$v)) { return $v }
    return [version]"0.0.0"
}

function Get-SteamLibraries {
    $list = New-Object System.Collections.Generic.List[string]
    $reg = $null
    try { $reg = (Get-ItemProperty "HKCU:\Software\Valve\Steam" -ErrorAction SilentlyContinue).SteamPath } catch { }
    if ($reg) { [void]$list.Add($reg) }
    if ($reg) {
        $vdf = Join-Path $reg "steamapps\libraryfolders.vdf"
        if (Test-Path -LiteralPath $vdf) {
            foreach ($line in [IO.File]::ReadAllLines($vdf)) {
                if ($line -match '"path"\s+"([^"]+)"') {
                    [void]$list.Add(($Matches[1] -replace '\\\\', '\'))
                }
            }
        }
    }
    return $list.ToArray()
}

# shortcut: fixed disks and Steam libraries only, a kit on a network drive needs Browse
function Get-ScanRoots {
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($drive in [IO.DriveInfo]::GetDrives()) {
        if ($drive.DriveType.ToString() -ne "Fixed" -or -not $drive.IsReady) { continue }
        foreach ($rel in @("Modding", "Modding\BRMK", "Modding\Brick Rigs Mod Kit", "BRMK", "Games", "SteamLibrary\steamapps\common")) {
            [void]$list.Add((Join-Path $drive.Name $rel))
        }
    }
    foreach ($lib in @(Get-SteamLibraries)) {
        if ($lib) { [void]$list.Add((Join-Path $lib "steamapps\common")) }
    }
    return $list.ToArray()
}

function Test-Kit([string]$dir) {
    if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { return $null }
    $project = Join-Path $dir "BrickRigs\BrickRigs.uproject"
    if (-not (Test-Path -LiteralPath $project)) { return $null }
    $editor = Get-Editor $project
    if (-not $editor) { return $null }
    $tmp = New-Object System.Collections.Generic.List[object]
    $modsDir = Join-Path $dir "BrickRigs\Mods"
    if (Test-Path -LiteralPath $modsDir) {
        foreach ($sub in @(Get-ChildItem -LiteralPath $modsDir -Directory -ErrorAction SilentlyContinue)) {
            $plugin = Get-PluginName $sub.FullName
            if ($plugin) { [void]$tmp.Add([pscustomobject]@{ Name = $plugin; Path = $sub.FullName }) }
        }
    }
    $ver = [IO.Path]::GetFileName($dir.TrimEnd('\'))
    if ($ver -match '(\d+\.\d+\.\d+)') { $ver = $Matches[1] }
    return [pscustomobject]@{
        Root = $dir
        Project = $project
        Editor = $editor
        Version = $ver
        Mods = $tmp.ToArray()
    }
}

function Resolve-Kit([string]$dir) {
    $d = $dir
    for ($i = 0; $i -lt 6 -and $d; $i++) {
        $kit = Test-Kit $d
        if ($kit) { return $kit }
        $parent = Split-Path $d -Parent
        if (-not $parent -or $parent -eq $d) { break }
        $d = $parent
    }
    return $null
}

function Add-KitTree([string]$dir, $kits, $seen, [int]$depth) {
    if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { return }
    $kit = Test-Kit $dir
    if ($kit) {
        if ($seen.Add($kit.Project.ToLowerInvariant())) { [void]$kits.Add($kit) }
        return
    }
    if ($depth -ge 2) { return }
    $name = [IO.Path]::GetFileName($dir.TrimEnd('\'))
    if ($depth -ge 1 -and $name -notmatch 'BRMK|Brick Rigs|Modding') { return }
    foreach ($sub in @(Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue)) {
        Add-KitTree $sub.FullName $kits $seen ($depth + 1)
    }
}

function Find-Kits {
    param([string[]]$roots, [string[]]$extra)
    if ($null -eq $roots -or @($roots).Count -eq 0) { $roots = @(Get-ScanRoots) }
    $seen = New-Object "System.Collections.Generic.HashSet[string]"
    $kits = New-Object System.Collections.Generic.List[object]
    foreach ($root in @($roots)) { Add-KitTree $root $kits $seen 0 }
    foreach ($dir in @($extra)) {
        if (-not $dir) { continue }
        $kit = Resolve-Kit $dir
        if ($kit -and $seen.Add($kit.Project.ToLowerInvariant())) { [void]$kits.Add($kit) }
    }
    $sorted = @($kits.ToArray() | Sort-Object @{ Expression = { Version-Key $_.Version }; Descending = $true }, @{ Expression = { $_.Root } })
    return ,$sorted
}

function Find-GameMods {
    param([string[]]$libs)
    $own = $false
    if ($null -eq $libs -or @($libs).Count -eq 0) { $libs = @(Get-SteamLibraries); $own = $true }
    foreach ($lib in @($libs)) {
        if (-not $lib) { continue }
        $mods = Join-Path $lib "steamapps\common\Brick Rigs\BrickRigs\Mods"
        if (Test-Path -LiteralPath $mods) { return (Get-Item -LiteralPath $mods).FullName }
    }
    if (-not $own) { return $null }
    $keys = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*"
    )
    foreach ($key in $keys) {
        foreach ($item in @(Get-ItemProperty $key -ErrorAction SilentlyContinue)) {
            if ($item.DisplayName -eq "Brick Rigs" -and $item.InstallLocation) {
                $mods = Join-Path $item.InstallLocation "BrickRigs\Mods"
                if (Test-Path -LiteralPath $mods) { return (Get-Item -LiteralPath $mods).FullName }
            }
        }
    }
    return $null
}

function As-KitArray($x) {
    if ($null -eq $x) { return @() }
    if ($x -is [System.Array]) { return $x }
    return @($x)
}

if ($test) {
    $root = Join-Path $env:TEMP ("packmod-test-" + [guid]::NewGuid().ToString("N"))
    $modDir = Join-Path $root "Mods\Demo"
    $cooked = Join-Path $modDir "Saved\Cooked\WindowsNoEditor\BrickRigs\Mods\Demo"
    New-Item -ItemType Directory -Force -Path (Join-Path $modDir "Content\Vehicles\X") | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $cooked "Content") | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $modDir "Saved\junk") | Out-Null
    Set-Content -LiteralPath (Join-Path $modDir "Demo.uplugin") -Value "{}" -Encoding ASCII
    Set-Content -LiteralPath (Join-Path $modDir "Content\A.uasset") -Value "raw" -Encoding ASCII
    Set-Content -LiteralPath (Join-Path $modDir "Content\Vehicles\X\Vehicle.brv") -Value "brv" -Encoding ASCII
    Set-Content -LiteralPath (Join-Path $modDir "Content\Vehicles\X\Preview.png") -Value "png" -Encoding ASCII
    Set-Content -LiteralPath (Join-Path $modDir "Notes.txt") -Value "hi" -Encoding ASCII
    Set-Content -LiteralPath (Join-Path $modDir "Saved\junk\nope.txt") -Value "no" -Encoding ASCII
    Set-Content -LiteralPath (Join-Path $cooked "AssetRegistry.bin") -Value "bin" -Encoding ASCII
    Set-Content -LiteralPath (Join-Path $cooked "Content\A.uasset") -Value "cooked" -Encoding ASCII
    Set-Content -LiteralPath (Join-Path $cooked "Content\A.uexp") -Value "exp" -Encoding ASCII

    $name = Get-PluginName $modDir
    if ($name -ne "Demo") { throw "plugin name was $name" }
    $entries = Get-PackEntries $modDir $cooked "BrickRigs" "Demo"
    $dests = @($entries | ForEach-Object { $_.Dest })
    $loose = @($entries | Where-Object { $_.Loose } | ForEach-Object { $_.Dest })
    $brv = "../../../BrickRigs/Mods/Demo/Content/Vehicles/X/Vehicle.brv"
    $png = "../../../BrickRigs/Mods/Demo/Content/Vehicles/X/Preview.png"
    $note = "../../../BrickRigs/Mods/Demo/Notes.txt"
    $asset = "../../../BrickRigs/Mods/Demo/Content/A.uasset"
    if ($dests -notcontains $brv) { throw "brv missing" }
    if ($dests -notcontains $png) { throw "png missing" }
    if ($dests -notcontains $note) { throw "loose note missing" }
    if (($dests | Where-Object { $_ -eq $asset }).Count -ne 1) { throw "cooked uasset was not kept once" }
    if ($loose -contains $asset) { throw "raw uasset was packed" }
    if ($dests | Where-Object { $_ -match "Saved/junk" }) { throw "Saved was packed" }
    if ($dests | Where-Object { $_ -match "uplugin" }) { throw "uplugin was packed" }
    $bad = @($dests | Where-Object { -not $_.StartsWith("../../../BrickRigs/Mods/Demo/") })
    if ($bad.Count -ne 0) { throw "mount point drifted" }

    $scanRoot = Join-Path $root "scan\Modding"
    foreach ($spec in @("2.0.0|Alpha", "1.0.0|Beta")) {
        $ver, $modName = $spec.Split("|")
        $kit = Join-Path $scanRoot "BRMK\BRMK-Windows-$ver"
        $bin = Join-Path $kit "BrickRigs\Binaries\Win64"
        $modDir = Join-Path $kit "BrickRigs\Mods\$modName"
        New-Item -ItemType Directory -Force -Path $bin, $modDir | Out-Null
        Set-Content -LiteralPath (Join-Path $kit "BrickRigs\BrickRigs.uproject") -Value "{}" -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $bin "BrickRigsModKitSteam-Cmd.exe") -Value "" -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $modDir "$modName.uplugin") -Value "{}" -Encoding ASCII
    }
    New-Item -ItemType Directory -Force -Path (Join-Path $scanRoot "noise\nope") | Out-Null
    $kits = As-KitArray (Find-Kits -roots @($scanRoot))
    if ($kits.Count -ne 2) { throw "kit count $($kits.Count)" }
    if ($kits[0].Version -ne "2.0.0") { throw "newest was $($kits[0].Version)" }
    if ("$($kits[0].Mods.Name)" -ne "Alpha") { throw "alpha mod missing" }
    if ("$($kits[1].Mods.Name)" -ne "Beta") { throw "beta mod missing" }
    $fromMod = Resolve-Kit (Join-Path $scanRoot "BRMK\BRMK-Windows-2.0.0\BrickRigs\Mods\Alpha")
    if (-not $fromMod -or $fromMod.Version -ne "2.0.0") { throw "resolve failed" }
    $gameRoot = Join-Path $root "scan\Steam"
    $gameMods = Join-Path $gameRoot "steamapps\common\Brick Rigs\BrickRigs\Mods"
    New-Item -ItemType Directory -Force -Path $gameMods | Out-Null
    $foundGame = Find-GameMods -libs @($gameRoot)
    if (-not (Same-Path $foundGame $gameMods)) { throw "game mods $foundGame" }

    $script:progressPhase = "cook"
    $script:hadCook = $true
    $script:pakDone = 0
    $script:pakTotal = 0
    $pct = Read-Progress "LogCook: Display: Cooked packages 5000 Packages Remain 5000 Total 10000"
    if ($pct -ne 45) { throw "cook pct $pct" }
    if ($null -ne (Read-Progress "noise")) { throw "noise moved the bar" }
    $script:progressPhase = "pak"
    $null = Read-Progress "LogPakFile: Display: Collected 4 files in 0.01s."
    $pct = Read-Progress 'LogPakFile: Added compressed file "A.uasset", 10% of original size.'
    if ($pct -ne 92) { throw "pak pct $pct" }
    $pct = Read-Progress 'LogPakFile: Display: Added file "B.txt", 10 bytes'
    if ($pct -ne 95) { throw "pak file pct $pct" }
    $script:hadCook = $false
    $script:pakDone = 0
    $null = Read-Progress "Collected 2 files"
    $pct = Read-Progress 'Added compressed file "Z"'
    if ($pct -ne 50) { throw "pak only pct $pct" }

    Remove-Item -LiteralPath $root -Recurse -Force
    Write-Output "test ok $($entries.Count) files"
    exit 0
}

if ($scan) {
    $kits = As-KitArray (Find-Kits)
    foreach ($k in $kits) {
        $names = @()
        foreach ($m in $k.Mods) { if ($m) { $names += $m.Name } }
        Write-Output ("kit " + $k.Version + " " + $k.Root + " mods " + ($names -join ","))
    }
    if ($kits.Count -eq 0) { Write-Output "no kits" }
    Write-Output ("game " + (Find-GameMods))
    exit 0
}

if ($dry) {
    if (-not $mod) { throw "pass -mod" }
    $plugin = Get-PluginName $mod
    $project = Find-Project $mod
    if (-not $plugin) { throw "need exactly one .uplugin in $mod" }
    if (-not $project) { throw "no .uproject above $mod" }
    $proj = [IO.Path]::GetFileNameWithoutExtension($project)
    $cooked = Find-CookedMod $project $mod $plugin
    $entries = Get-PackEntries $mod $cooked $proj $plugin
    $loose = @($entries | Where-Object { $_.Loose })
    Write-Output ("plugin " + $plugin)
    Write-Output ("project " + $project)
    Write-Output ("cooked " + $cooked)
    Write-Output ("files " + $entries.Count + " loose " + $loose.Count)
    $loose | ForEach-Object { Write-Output $_.Dest }
    exit 0
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# Cooker output and the exit signal stay in C#. A PowerShell handler on those
# threads deadlocks once the window is pumping messages.
Add-Type -TypeDefinition @"
using System;
using System.Collections;
using System.Diagnostics;
using System.Runtime.InteropServices;
public class PackRun {
  public readonly ArrayList Lines = ArrayList.Synchronized(new ArrayList());
  public int Code;
  public volatile bool Done;
  Process proc;
  public void Start(string exe, string args, string work) {
    Done = false;
    Code = -1;
    Lines.Clear();
    proc = new Process();
    proc.StartInfo.FileName = exe;
    proc.StartInfo.Arguments = args;
    proc.StartInfo.WorkingDirectory = work;
    proc.StartInfo.UseShellExecute = false;
    proc.StartInfo.RedirectStandardOutput = true;
    proc.StartInfo.RedirectStandardError = true;
    proc.StartInfo.CreateNoWindow = true;
    proc.OutputDataReceived += new DataReceivedEventHandler(OnOut);
    proc.ErrorDataReceived += new DataReceivedEventHandler(OnOut);
    proc.Start();
    proc.BeginOutputReadLine();
    proc.BeginErrorReadLine();
  }
  void OnOut(object sender, DataReceivedEventArgs e) {
    if (e.Data != null) Lines.Add(e.Data);
  }
  public bool Poll() {
    if (Done) return true;
    if (proc == null) return false;
    try { if (!proc.HasExited) return false; } catch (Exception) { return false; }
    try { proc.WaitForExit(1000); } catch (Exception) {}
    try { Code = proc.ExitCode; } catch (Exception) {}
    Done = true;
    return true;
  }
  public string[] Take() {
    lock (Lines.SyncRoot) {
      var a = new string[Lines.Count];
      Lines.CopyTo(a);
      Lines.Clear();
      return a;
    }
  }
  public void Kill() {
    try { if (proc != null && !proc.HasExited) proc.Kill(); } catch (Exception) {}
  }
}

[ComImport, Guid("DC1C5A9C-E88A-4dde-A5A1-60F82A20AEF7")]
class FileOpenDialogRCW {}

[ComImport, Guid("42f85136-db7e-439c-85f1-e4075d135fc8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IFileDialog {
  [PreserveSig] int Show(IntPtr parent);
  void SetFileTypes(uint cFileTypes, IntPtr rgFilterSpec);
  void SetFileTypeIndex(uint iFileType);
  void GetFileTypeIndex(out uint piFileType);
  void Advise(IntPtr pfde, out uint pdwCookie);
  void Unadvise(uint dwCookie);
  void SetOptions(uint fos);
  void GetOptions(out uint pfos);
  void SetDefaultFolder(IShellItem psi);
  void SetFolder(IShellItem psi);
  void GetFolder(out IShellItem ppsi);
  void GetCurrentSelection(out IShellItem ppsi);
  void SetFileName([MarshalAs(UnmanagedType.LPWStr)] string pszName);
  void GetFileName([MarshalAs(UnmanagedType.LPWStr)] out string pszName);
  void SetTitle([MarshalAs(UnmanagedType.LPWStr)] string pszTitle);
  void SetOkButtonLabel([MarshalAs(UnmanagedType.LPWStr)] string pszText);
  void SetFileNameLabel([MarshalAs(UnmanagedType.LPWStr)] string pszLabel);
  void GetResult(out IShellItem ppsi);
  void AddPlace(IShellItem psi, int fdap);
  void SetDefaultExtension([MarshalAs(UnmanagedType.LPWStr)] string pszDefaultExtension);
  void Close(int hr);
  void SetClientGuid(ref Guid guid);
  void ClearClientData();
  void SetFilter(IntPtr pFilter);
}

[ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IShellItem {
  void BindToHandler(IntPtr pbc, ref Guid bhid, ref Guid riid, out IntPtr ppv);
  void GetParent(out IShellItem ppsi);
  void GetDisplayName(uint sigdnName, out IntPtr ppszName);
  void GetAttributes(uint sfgaoMask, out uint psfgaoAttribs);
  void Compare(IShellItem psi, uint hint, out int piOrder);
}

public static class FolderPick {
  [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
  static extern void SHCreateItemFromParsingName(string pszPath, IntPtr pbc, ref Guid riid, out IShellItem ppv);

  public static string Show(IntPtr owner, string title, string initial) {
    IFileDialog dialog = (IFileDialog)new FileOpenDialogRCW();
    uint opts;
    dialog.GetOptions(out opts);
    dialog.SetOptions(opts | 0x20u | 0x40u | 0x800u);
    if (!string.IsNullOrEmpty(title)) dialog.SetTitle(title);
    if (!string.IsNullOrEmpty(initial)) {
      try {
        Guid iid = typeof(IShellItem).GUID;
        IShellItem start;
        SHCreateItemFromParsingName(initial, IntPtr.Zero, ref iid, out start);
        dialog.SetFolder(start);
      } catch (Exception) {}
    }
    if (dialog.Show(owner) != 0) return null;
    IShellItem result;
    dialog.GetResult(out result);
    IntPtr psz;
    result.GetDisplayName(0x80058000, out psz);
    if (psz == IntPtr.Zero) return null;
    string path = Marshal.PtrToStringUni(psz);
    Marshal.FreeCoTaskMem(psz);
    return path;
  }
}
"@

$settingsPath = Join-Path $PSScriptRoot "PackMod.settings.json"
$settings = @{ mod = ""; project = ""; game = ""; cook = $true }
if (Test-Path -LiteralPath $settingsPath) {
    try {
        $loaded = Get-Content -LiteralPath $settingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($loaded.mod) { $settings.mod = [string]$loaded.mod }
        if ($loaded.project) { $settings.project = [string]$loaded.project }
        if ($loaded.game) { $settings.game = [string]$loaded.game }
        if ($null -ne $loaded.cook) { $settings.cook = [bool]$loaded.cook }
    } catch { }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = "Pack Mod"
$form.Font = New-Object System.Drawing.Font("Segoe UI", 9)
$form.ClientSize = New-Object System.Drawing.Size(860, 560)
$form.MinimumSize = New-Object System.Drawing.Size(820, 500)
$form.StartPosition = "CenterScreen"

function Add-Label([string]$text, [int]$x, [int]$y) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text
    $l.Location = New-Object System.Drawing.Point($x, $y)
    $l.AutoSize = $true
    $form.Controls.Add($l)
    return $l
}
function Add-Box([string]$text, [int]$x, [int]$y, [int]$w) {
    $b = New-Object System.Windows.Forms.TextBox
    $b.Text = $text
    $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.Width = $w
    $form.Controls.Add($b)
    return $b
}
function Add-Button([string]$text, [int]$x, [int]$y, [int]$w) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.Width = $w
    $form.Controls.Add($b)
    return $b
}

Add-Label "ModKit. Every installed version is listed." 12 12 | Out-Null
$kitBox = New-Object System.Windows.Forms.ComboBox
$kitBox.DropDownStyle = "DropDownList"
$kitBox.Location = New-Object System.Drawing.Point(12, 34)
$kitBox.Width = 740
$kitBox.DropDownWidth = 980
$kitBox.MaxDropDownItems = 12
$kitBox.Anchor = "Top,Left,Right"
$form.Controls.Add($kitBox)
$kitBrowse = Add-Button "Browse" 760 32 88
$kitBrowse.Anchor = "Top,Right"

Add-Label "Mod. Mods in the selected ModKit are listed." 12 68 | Out-Null
$modBox = New-Object System.Windows.Forms.ComboBox
$modBox.DropDownStyle = "DropDownList"
$modBox.Location = New-Object System.Drawing.Point(12, 90)
$modBox.Width = 740
$modBox.DropDownWidth = 980
$modBox.MaxDropDownItems = 16
$modBox.Anchor = "Top,Left,Right"
$form.Controls.Add($modBox)
$modBrowse = Add-Button "Browse" 760 88 88
$modBrowse.Anchor = "Top,Right"

Add-Label "Game Mods folder. Filled in when Brick Rigs is on Steam. Clear it to skip the copy." 12 124 | Out-Null
$gameBox = Add-Box "" 12 146 740
$gameBox.Anchor = "Top,Left,Right"
$gameBrowse = Add-Button "Browse" 760 144 88
$gameBrowse.Anchor = "Top,Right"

$cookBox = New-Object System.Windows.Forms.CheckBox
$cookBox.Text = "Cook first (same cook as the editor). Uncheck to only repack the last cook plus every loose file."
$cookBox.Location = New-Object System.Drawing.Point(12, 180)
$cookBox.AutoSize = $true
$cookBox.Checked = [bool]$settings.cook
$form.Controls.Add($cookBox)

$packBtn = Add-Button "Pack" 12 210 100
$status = Add-Label "Looking for ModKits..." 124 214

$bar = New-Object System.Windows.Forms.ProgressBar
$bar.Location = New-Object System.Drawing.Point(12, 240)
$bar.Size = New-Object System.Drawing.Size(836, 18)
$bar.Anchor = "Top,Left,Right"
$bar.Minimum = 0
$bar.Maximum = 100
$bar.Value = 0
$form.Controls.Add($bar)

$log = New-Object System.Windows.Forms.TextBox
$log.Multiline = $true
$log.ReadOnly = $true
$log.ScrollBars = "Both"
$log.WordWrap = $false
$log.Font = New-Object System.Drawing.Font("Consolas", 9)
$log.Location = New-Object System.Drawing.Point(12, 266)
$log.Size = New-Object System.Drawing.Size(836, 282)
$log.Anchor = "Top,Bottom,Left,Right"
$form.Controls.Add($log)

$script:run = $null
$script:stepExit = $null
$script:waiting = $false
$script:closing = $false
$script:phase = ""
$script:busy = $false
$script:filling = $false
$script:kitList = @()
$script:modList = New-Object System.Collections.Generic.List[object]
$script:preferMod = [string]$settings.mod
$script:projectFile = ""
$script:progressPhase = "idle"
$script:hadCook = $false
$script:pakDone = 0
$script:pakTotal = 0
$script:lastPct = -1

function Write-Log([string]$line) {
    $log.AppendText($line + "`r`n")
    $log.SelectionStart = $log.TextLength
    $log.ScrollToCaret()
}

function Current-Kit {
    $i = $kitBox.SelectedIndex
    if ($i -lt 0 -or $i -ge @($script:kitList).Count) { return $null }
    return $script:kitList[$i]
}

function Current-ModPath {
    $i = $modBox.SelectedIndex
    if ($i -lt 0 -or $i -ge $script:modList.Count) { return $null }
    return [string]$script:modList[$i].Path
}

function Update-Status {
    if ($script:busy) { return }
    $nk = @($script:kitList).Count
    $kit = Current-Kit
    if ($nk -eq 0) { $status.Text = "No ModKit found. Browse to the folder you extracted."; return }
    if (-not $kit) { $status.Text = "$nk ModKits found. Pick a version."; return }
    if ($script:modList.Count -eq 0) { $status.Text = "No mods in this ModKit. Browse to one."; return }
    if ($modBox.SelectedIndex -lt 0) { $status.Text = "$($script:modList.Count) mods. Pick one."; return }
    if ($nk -gt 1) { $status.Text = "$nk ModKits. $($kit.Version) is selected."; return }
    $status.Text = "Ready"
}

function Update-Mods([string]$prefer) {
    $script:filling = $true
    $script:modList = New-Object System.Collections.Generic.List[object]
    $modBox.Items.Clear()
    $kit = Current-Kit
    if ($kit) {
        foreach ($m in $kit.Mods) {
            if (-not $m) { continue }
            [void]$script:modList.Add($m)
            [void]$modBox.Items.Add($m.Name)
        }
    }
    if ($prefer -and (Test-Path -LiteralPath $prefer)) {
        $name = Get-PluginName $prefer
        $have = $false
        for ($i = 0; $i -lt $script:modList.Count; $i++) {
            if (Same-Path $script:modList[$i].Path $prefer) { $have = $true; break }
        }
        # A mod that lives outside every ModKit stays on the list. A mod from another version does not.
        $kitHome = Resolve-Kit $prefer
        if ($name -and -not $have -and -not $home) {
            [void]$script:modList.Add([pscustomobject]@{ Name = $name; Path = $prefer })
            [void]$modBox.Items.Add($name)
        }
    }
    $sel = -1
    for ($i = 0; $i -lt $script:modList.Count; $i++) {
        if ($prefer -and (Same-Path $script:modList[$i].Path $prefer)) { $sel = $i }
    }
    if ($sel -lt 0 -and $script:modList.Count -eq 1) { $sel = 0 }
    if ($sel -ge 0) { $modBox.SelectedIndex = $sel }
    $script:filling = $false
}

function Refresh-KitBox([string]$selectProject) {
    $script:filling = $true
    $kitBox.Items.Clear()
    $sel = -1
    for ($i = 0; $i -lt @($script:kitList).Count; $i++) {
        $k = $script:kitList[$i]
        [void]$kitBox.Items.Add(("{0}    |    {1}" -f $k.Version, $k.Root))
        if ($selectProject -and ((Same-Path $k.Project $selectProject) -or (Same-Path $k.Root $selectProject))) { $sel = $i }
    }
    if ($sel -lt 0 -and $kitBox.Items.Count -gt 0 -and $selectProject) { $sel = 0 }
    if ($sel -lt 0 -and $kitBox.Items.Count -gt 0 -and -not $selectProject) { $sel = 0 }
    $kitBox.SelectedIndex = $sel
    $script:filling = $false
    Update-Mods $script:preferMod
    Update-Status
}

function Merge-Kits($incoming, [string]$selectProject) {
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($old in @($script:kitList)) { if ($old) { [void]$list.Add($old) } }
    foreach ($k in @($incoming)) {
        if (-not $k) { continue }
        $replaced = $false
        for ($i = 0; $i -lt $list.Count; $i++) {
            if (Same-Path $list[$i].Project $k.Project) { $list[$i] = $k; $replaced = $true; break }
        }
        if (-not $replaced) { [void]$list.Add($k) }
    }
    $script:kitList = @($list.ToArray() | Sort-Object @{ Expression = { Version-Key $_.Version }; Descending = $true }, @{ Expression = { $_.Root } })
    Refresh-KitBox $selectProject
}

function Browse-Dir([string]$title, [string]$start) {
    if ($start -and -not (Test-Path -LiteralPath $start)) {
        $parent = Split-Path $start -Parent
        if ($parent -and (Test-Path -LiteralPath $parent)) { $start = $parent } else { $start = "" }
    }
    try {
        return [FolderPick]::Show($form.Handle, $title, $start)
    } catch {
        $d = New-Object System.Windows.Forms.FolderBrowserDialog
        $d.Description = $title
        if ($start -and (Test-Path -LiteralPath $start)) { $d.SelectedPath = $start }
        if ($d.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) { return $d.SelectedPath }
        return $null
    }
}

$kitBox.Add_SelectedIndexChanged({
    if ($script:filling) { return }
    $script:preferMod = Current-ModPath
    Update-Mods $script:preferMod
    Update-Status
})

$kitBrowse.Add_Click({
    $start = ""
    $cur = Current-Kit
    if ($cur) { $start = $cur.Root }
    $picked = Browse-Dir "Select the ModKit folder" $start
    if (-not $picked) { return }
    $found = As-KitArray (Find-Kits -roots @($picked))
    if ($found.Count -eq 0) {
        $one = Resolve-Kit $picked
        if ($one) { $found = @($one) }
    }
    if ($found.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show("That folder is not a ModKit. Pick the version folder, or the folder that contains the versions.", "Pack Mod") | Out-Null
        return
    }
    $script:preferMod = Current-ModPath
    Merge-Kits $found $found[0].Project
})

$modBrowse.Add_Click({
    $start = ""
    $cur = Current-Kit
    if ($cur) { $start = Join-Path $cur.Root "BrickRigs\Mods" }
    $picked = Browse-Dir "Select the mod folder" $start
    if (-not $picked) { return }
    $plugin = Get-PluginName $picked
    if (-not $plugin) {
        [System.Windows.Forms.MessageBox]::Show("Pick the mod folder, the one with the .uplugin file.", "Pack Mod") | Out-Null
        return
    }
    $home = Resolve-Kit $picked
    if ($home) {
        $script:preferMod = $picked
        Merge-Kits @($home) $home.Project
        return
    }
    $have = $false
    for ($i = 0; $i -lt $script:modList.Count; $i++) {
        if (Same-Path $script:modList[$i].Path $picked) { $modBox.SelectedIndex = $i; $have = $true; break }
    }
    if (-not $have) {
        [void]$script:modList.Add([pscustomobject]@{ Name = $plugin; Path = $picked })
        [void]$modBox.Items.Add($plugin)
        $modBox.SelectedIndex = $modBox.Items.Count - 1
    }
    Update-Status
})

$gameBrowse.Add_Click({
    $picked = Browse-Dir "Select the game's BrickRigs\Mods folder" $gameBox.Text
    if ($picked) { $gameBox.Text = $picked }
})

function Save-Settings {
    $proj = ""
    $kit = Current-Kit
    if ($kit) { $proj = $kit.Project }
    $modPath = Current-ModPath
    if (-not $modPath) { $modPath = "" }
    $obj = [pscustomobject]@{
        mod = $modPath
        project = $proj
        game = $gameBox.Text
        cook = [bool]$cookBox.Checked
    }
    $obj | ConvertTo-Json | Set-Content -LiteralPath $settingsPath -Encoding ASCII
}

function Reset-Bar {
    $script:progressPhase = "idle"
    $script:hadCook = $false
    $script:pakDone = 0
    $script:pakTotal = 0
    $script:lastPct = -1
    $bar.Style = "Continuous"
    $bar.Value = 0
}

function Show-Bar([int]$pct) {
    if ($pct -lt 0) { $pct = 0 }
    if ($pct -gt 100) { $pct = 100 }
    if ($pct -eq $script:lastPct) { return }
    $script:lastPct = $pct
    if ($bar.Style -ne "Continuous") { $bar.Style = "Continuous" }
    $bar.Value = $pct
    if ($script:progressPhase -eq "cook") { $status.Text = "Cooking $pct%" }
    elseif ($script:progressPhase -eq "pak") { $status.Text = "Packing $pct%" }
}

function Start-EditorStep([string]$exe, [string]$argLine, [string]$phaseName, [scriptblock]$onExit) {
    $script:phase = $phaseName
    $status.Text = $phaseName
    if ($phaseName -eq "Cooking") {
        $script:progressPhase = "cook"
        $script:hadCook = $true
        $script:lastPct = -1
        $bar.Style = "Marquee"
        $bar.MarqueeAnimationSpeed = 30
    } elseif ($phaseName -eq "Packing") {
        $script:progressPhase = "pak"
        $script:pakDone = 0
        $script:pakTotal = 0
        $script:lastPct = -1
        if (-not $script:hadCook) {
            $bar.Value = 0
            $bar.Style = "Marquee"
            $bar.MarqueeAnimationSpeed = 30
        }
    }
    Write-Log ""
    Write-Log ("--- " + $phaseName + " ---")
    Write-Log ($exe + " " + $argLine)
    $script:stepExit = $onExit
    $script:waiting = $true
    $script:run = New-Object PackRun
    $work = Split-Path $script:projectFile -Parent
    $script:run.Start($exe, $argLine, $work)
}

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 200
$timer.Add_Tick({
    if ($script:closing -or -not $script:run) { return }
    $lines = $script:run.Take()
    if ($lines.Length -gt 0) {
        foreach ($line in $lines) {
            $pct = Read-Progress $line
            if ($null -ne $pct) { Show-Bar $pct }
        }
        Write-Log ($lines -join "`r`n")
    }
    if ($script:waiting -and $script:run.Poll()) {
        $script:waiting = $false
        $code = $script:run.Code
        $next = $script:stepExit
        & $next $code
    }
})
$timer.Start()

$form.Add_FormClosing({
    $script:closing = $true
    if ($script:run) { $script:run.Kill() }
})

function Finish-Ok([string]$outDir) {
    $script:busy = $false
    $packBtn.Enabled = $true
    $bar.Style = "Continuous"
    $bar.Value = 100
    $status.Text = "Done"
    $game = $gameBox.Text.Trim()
    if ($game) {
        $dest = Join-Path $game (Split-Path $outDir -Leaf)
        Write-Log ("Copying to " + $dest)
        New-Item -ItemType Directory -Force -Path $dest | Out-Null
        & robocopy $outDir $dest /E /NFL /NDL /NJH /NJS /nc /ns /np | Out-Null
        if ($LASTEXITCODE -ge 8) {
            Write-Log ("Copy failed, robocopy code " + $LASTEXITCODE)
            [System.Windows.Forms.MessageBox]::Show("Packed, but copying into the game folder failed.", "Pack Mod") | Out-Null
            return
        }
        Write-Log "Copied."
    }
    $msg = "Packed.`r`n`r`n$outDir`r`n`r`nCopy that folder into the game's BrickRigs\Mods folder if you did not set one above. Restart the game before testing."
    [System.Windows.Forms.MessageBox]::Show($msg, "Pack Mod") | Out-Null
}

function Finish-Bad([string]$why) {
    $script:busy = $false
    $packBtn.Enabled = $true
    if ($bar.Style -eq "Marquee") { $bar.Style = "Continuous" }
    $status.Text = "Failed"
    Write-Log $why
    [System.Windows.Forms.MessageBox]::Show($why, "Pack Mod") | Out-Null
}

function Start-Pak([string]$exe, [string]$projectFile, [string]$modDir, [string]$plugin) {
    $proj = [IO.Path]::GetFileNameWithoutExtension($projectFile)
    $cooked = Find-CookedMod $projectFile $modDir $plugin
    if (-not $cooked) {
        Finish-Bad "Cook finished but the cooked mod folder was not found. The log above has the reason."
        return
    }
    Write-Log ("Cooked files from " + $cooked)
    $entries = Get-PackEntries $modDir $cooked $proj $plugin
    $loose = @($entries | Where-Object { $_.Loose })
    Write-Log ("Pak files: " + $entries.Count + ", loose files added: " + $loose.Count)
    $loose | ForEach-Object { Write-Log ("  + " + ($_.Dest -replace ".*/Mods/$plugin/", "")) }

    $stage = Join-Path $modDir "Saved\StagedBuilds\$plugin"
    $pakDir = Join-Path $stage "Content\Paks\WindowsNoEditor"
    New-Item -ItemType Directory -Force -Path $pakDir | Out-Null
    Copy-Item -LiteralPath (Join-Path $modDir "$plugin.uplugin") -Destination (Join-Path $stage "$plugin.uplugin") -Force
    $pak = Join-Path $pakDir ($plugin + $proj + "-WindowsNoEditor.pak")
    $list = Join-Path $env:TEMP ("PackMod-" + [guid]::NewGuid().ToString("N") + ".txt")
    Write-Response $entries $list

    $arg = @(
        (Quote-Arg $projectFile),
        "-run=UnrealPak",
        (Quote-Arg $pak),
        ("-create=" + (Quote-Arg $list)),
        "-compress"
    ) -join " "
    Start-EditorStep $exe $arg "Packing" {
        param($code)
        Remove-Item -LiteralPath $list -Force -ErrorAction SilentlyContinue
        if ($code -ne 0 -or -not (Test-Path -LiteralPath $pak)) {
            Finish-Bad ("UnrealPak failed with code " + $code)
            return
        }
        Finish-Ok $stage
    }.GetNewClosure()
}

$packBtn.Add_Click({
    if ($script:busy) { return }
    $modDir = Current-ModPath
    $kit = Current-Kit
    if (-not $kit -and $modDir) { $kit = Resolve-Kit $modDir }
    if (-not $modDir -or -not (Test-Path -LiteralPath $modDir)) {
        [System.Windows.Forms.MessageBox]::Show("Pick the mod.", "Pack Mod") | Out-Null
        return
    }
    $plugin = Get-PluginName $modDir
    if (-not $plugin) {
        [System.Windows.Forms.MessageBox]::Show("That folder needs exactly one .uplugin in it, not in a subfolder.", "Pack Mod") | Out-Null
        return
    }
    if (-not $kit) {
        [System.Windows.Forms.MessageBox]::Show("Pick a ModKit version.", "Pack Mod") | Out-Null
        return
    }
    $projectFile = $kit.Project
    $script:projectFile = $projectFile
    $exe = $kit.Editor
    if (-not $exe) { $exe = Get-Editor $projectFile }
    if (-not $exe) {
        [System.Windows.Forms.MessageBox]::Show("No ModKit commandlet exe was found in that project's Binaries\Win64 folder.", "Pack Mod") | Out-Null
        return
    }
    Save-Settings
    if ($cookBox.Checked) {
        $running = @(Get-Process -Name "BrickRigsModKitSteam" -ErrorAction SilentlyContinue)
        if ($running.Count -gt 0) {
            [System.Windows.Forms.MessageBox]::Show("Close the ModKit editor first. A cook cannot run while it has the project open.", "Pack Mod") | Out-Null
            return
        }
    }
    Reset-Bar
    $log.Clear()
    Write-Log ("Mod: " + $plugin)
    Write-Log ("Editor: " + $exe)
    $script:busy = $true
    $packBtn.Enabled = $false

    if ($cookBox.Checked) {
        $arg = @(
            (Quote-Arg $projectFile),
            "-run=Cook",
            ('-DLCName="{0}"' -f $plugin),
            "-TargetPlatform=WindowsNoEditor",
            "-Unversioned",
            "-BasedOnReleaseVersion=Latest",
            "-Stdout",
            "-Unattended"
        ) -join " "
        Start-EditorStep $exe $arg "Cooking" {
            param($code)
            if ($code -ne 0) {
                Finish-Bad ("Cook failed with code " + $code + ". See the log.")
                return
            }
            Start-Pak $exe $projectFile $modDir $plugin
        }.GetNewClosure()
    } else {
        Start-Pak $exe $projectFile $modDir $plugin
    }
})

$extra = @()
if ($settings.project) { $extra = @([string]$settings.project) }
$found = As-KitArray (Find-Kits -extra $extra)
$select = ""
foreach ($k in $found) {
    if ($settings.project -and ((Same-Path $k.Project $settings.project) -or (Same-Path $k.Root $settings.project))) {
        $select = $k.Project
    }
}
if (-not $select -and $found.Count -gt 0) { $select = $found[0].Project }
Merge-Kits $found $select
if ($settings.game) { $gameBox.Text = [string]$settings.game }
if (-not $gameBox.Text.Trim()) {
    $detectedGame = Find-GameMods
    if ($detectedGame) { $gameBox.Text = $detectedGame }
}

[void]$form.ShowDialog()
