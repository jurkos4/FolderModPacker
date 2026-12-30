# Packs a Brick Rigs mod the way the editor does, then puts every non-cooked
# file from the mod folder into the same pak. Share the whole PackMod folder.
param(
    [switch]$test,
    [switch]$dry,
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
    Remove-Item -LiteralPath $root -Recurse -Force
    Write-Output "test ok $($entries.Count) files"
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
$form.Size = New-Object System.Drawing.Size(760, 560)
$form.StartPosition = "CenterScreen"
$form.Font = New-Object System.Drawing.Font("Segoe UI", 9)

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

Add-Label "Mod folder (the one with the .uplugin)" 12 14 | Out-Null
$modBox = Add-Box $settings.mod 12 36 620
$modBrowse = Add-Button "Browse" 640 34 90

Add-Label "ModKit project (.uproject). Filled in when the mod sits inside the kit." 12 68 | Out-Null
$projBox = Add-Box $settings.project 12 90 620
$projBrowse = Add-Button "Browse" 640 88 90

Add-Label "Game Mods folder, optional. The packed mod is copied here when this is set." 12 122 | Out-Null
$gameBox = Add-Box $settings.game 12 144 620
$gameBrowse = Add-Button "Browse" 640 142 90

$cookBox = New-Object System.Windows.Forms.CheckBox
$cookBox.Text = "Cook first (same cook as the editor). Uncheck to only repack the last cook plus every loose file."
$cookBox.Location = New-Object System.Drawing.Point(12, 176)
$cookBox.AutoSize = $true
$cookBox.Checked = [bool]$settings.cook
$form.Controls.Add($cookBox)

$packBtn = Add-Button "Pack" 12 206 100
$status = Add-Label "Idle" 124 210

$log = New-Object System.Windows.Forms.TextBox
$log.Multiline = $true
$log.ReadOnly = $true
$log.ScrollBars = "Both"
$log.WordWrap = $false
$log.Font = New-Object System.Drawing.Font("Consolas", 9)
$log.Location = New-Object System.Drawing.Point(12, 240)
$log.Size = New-Object System.Drawing.Size(720, 270)
$form.Controls.Add($log)

$script:run = $null
$script:stepExit = $null
$script:waiting = $false
$script:closing = $false
$script:phase = ""
$script:busy = $false

function Write-Log([string]$line) {
    $log.AppendText($line + "`r`n")
    $log.SelectionStart = $log.TextLength
    $log.ScrollToCaret()
}

function Browse-Dir([System.Windows.Forms.TextBox]$box, [string]$title) {
    $d = New-Object System.Windows.Forms.FolderBrowserDialog
    $d.Description = $title
    if ($box.Text -and (Test-Path -LiteralPath $box.Text)) { $d.SelectedPath = $box.Text }
    if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $box.Text = $d.SelectedPath }
}

$modBrowse.Add_Click({
    Browse-Dir $modBox "Select the mod folder"
    if ($modBox.Text -and -not $projBox.Text) {
        $found = Find-Project $modBox.Text
        if ($found) { $projBox.Text = $found }
    }
})
$projBrowse.Add_Click({ Browse-Dir $projBox "Select the folder that contains the .uproject" })
$gameBrowse.Add_Click({ Browse-Dir $gameBox "Select the game's BrickRigs\Mods folder" })

function Save-Settings {
    $obj = [pscustomobject]@{
        mod = $modBox.Text
        project = $projBox.Text
        game = $gameBox.Text
        cook = [bool]$cookBox.Checked
    }
    $obj | ConvertTo-Json | Set-Content -LiteralPath $settingsPath -Encoding ASCII
}

function Start-EditorStep([string]$exe, [string]$argLine, [string]$phaseName, [scriptblock]$onExit) {
    $script:phase = $phaseName
    $status.Text = $phaseName
    Write-Log ""
    Write-Log ("--- " + $phaseName + " ---")
    Write-Log ($exe + " " + $argLine)
    $script:stepExit = $onExit
    $script:waiting = $true
    $script:run = New-Object PackRun
    $work = Split-Path $projBox.Text -Parent
    $script:run.Start($exe, $argLine, $work)
}

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 200
$timer.Add_Tick({
    if ($script:closing -or -not $script:run) { return }
    $lines = $script:run.Take()
    if ($lines.Length -gt 0) { Write-Log ($lines -join "`r`n") }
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
    $modDir = $modBox.Text.Trim()
    $projectFile = $projBox.Text.Trim()
    if (-not $modDir -or -not (Test-Path -LiteralPath $modDir)) {
        [System.Windows.Forms.MessageBox]::Show("Pick the mod folder.", "Pack Mod") | Out-Null
        return
    }
    $plugin = Get-PluginName $modDir
    if (-not $plugin) {
        [System.Windows.Forms.MessageBox]::Show("That folder needs exactly one .uplugin in it, not in a subfolder.", "Pack Mod") | Out-Null
        return
    }
    if (-not $projectFile) { $projectFile = Find-Project $modDir; if ($projectFile) { $projBox.Text = $projectFile } }
    if ($projectFile -and (Test-Path -LiteralPath $projectFile) -and -not $projectFile.ToLower().EndsWith(".uproject")) {
        $hit = @(Get-ChildItem -LiteralPath $projectFile -File -Filter "*.uproject" -ErrorAction SilentlyContinue)
        if ($hit.Count -ge 1) { $projectFile = $hit[0].FullName; $projBox.Text = $projectFile }
    }
    if (-not $projectFile -or -not (Test-Path -LiteralPath $projectFile)) {
        [System.Windows.Forms.MessageBox]::Show("Pick the ModKit project (.uproject). It is usually BrickRigs.uproject next to the Mods folder.", "Pack Mod") | Out-Null
        return
    }
    $exe = Get-Editor $projectFile
    if (-not $exe) {
        [System.Windows.Forms.MessageBox]::Show("No ModKit commandlet exe was found in that project's Binaries\Win64 folder.", "Pack Mod") | Out-Null
        return
    }
    Save-Settings
    $log.Clear()
    Write-Log ("Mod: " + $plugin)
    Write-Log ("Editor: " + $exe)
    $script:busy = $true
    $packBtn.Enabled = $false

    if ($cookBox.Checked) {
        $running = @(Get-Process -Name "BrickRigsModKitSteam" -ErrorAction SilentlyContinue)
        if ($running.Count -gt 0) {
            $script:busy = $false
            $packBtn.Enabled = $true
            [System.Windows.Forms.MessageBox]::Show("Close the ModKit editor first. A cook cannot run while it has the project open.", "Pack Mod") | Out-Null
            return
        }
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

[void]$form.ShowDialog()
