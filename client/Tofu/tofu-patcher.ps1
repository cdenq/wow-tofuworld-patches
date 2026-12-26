# Tofu WoW patcher for Windows. "Tofu WoW (Windows).bat" runs it with -Launch.
# It reads the newest manifest.txt from the GitHub release of cdenq/wow-tofuworld-patches and makes this client match it: Tofu patches in Data, the HD patch keep list, the Tofu addon pack, and realmlist.wtf. Then it starts WoW.
# -Source <folder> reads manifest.txt and every file from that folder instead of GitHub (used by publish.sh on the host).
param(
  [string]$WowDir = '',
  [string]$Source = '',
  [switch]$Launch,
  [switch]$Restarted
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$ManifestUrl = 'https://github.com/cdenq/wow-tofuworld-patches/releases/latest/download/manifest.txt'
$Me = 'tofu-patcher.ps1'
$Blizzard = @('patch.mpq', 'patch-2.mpq', 'patch-3.mpq')

if (-not $WowDir) { $WowDir = Split-Path -Parent $PSScriptRoot }
$WowDir = (Resolve-Path -LiteralPath $WowDir).Path
$Tofu = Join-Path $WowDir 'Tofu'
$Data = Join-Path $WowDir 'Data'
$Temp = Join-Path $Tofu 'downloads'
$HashFile = Join-Path $Tofu 'hashes.txt'
$AddonFolders = Join-Path $Tofu 'addon-folders.txt'
$AddonSha = Join-Path $Tofu 'addon-pack.txt'
$script:Warnings = 0
$script:Changed = $false

function Say($m) { Write-Host $m }
function Warn($m) { Write-Host "  WARNING: $m" -ForegroundColor Yellow; $script:Warnings++ }
function Stop-With($m) {
  Write-Host ''
  Write-Host $m -ForegroundColor Red
  Write-Host 'If this keeps happening, send Chris a screenshot of this window.'
  exit 1
}
function Start-Wow {
  if (-not $Launch) { return }
  if ($script:Warnings -gt 0) { Read-Host 'There were warnings above. Press Enter to start WoW anyway' | Out-Null }
  Say 'Starting WoW...'
  Start-Process -FilePath (Join-Path $WowDir 'Wow.exe') -WorkingDirectory $WowDir
  Start-Sleep -Seconds 2
}

# Hashes are cached by size and modified time, so large patches are not re-hashed on every launch.
$script:Cache = @{}
if (Test-Path -LiteralPath $HashFile) {
  foreach ($l in Get-Content -LiteralPath $HashFile) {
    $p = $l -split "`t"
    if ($p.Count -eq 4) { $script:Cache[$p[0]] = $p }
  }
}
function Get-Sha1([string]$path) {
  $f = Get-Item -LiteralPath $path
  $key = $f.FullName.ToLower()
  $size = [string]$f.Length
  $stamp = [string]$f.LastWriteTimeUtc.Ticks
  $c = $script:Cache[$key]
  if ($c -and $c[1] -eq $size -and $c[2] -eq $stamp) { return $c[3] }
  $h = (Get-FileHash -LiteralPath $path -Algorithm SHA1).Hash.ToLower()
  $script:Cache[$key] = @($key, $size, $stamp, $h)
  return $h
}
function Save-Hashes {
  $lines = foreach ($v in $script:Cache.Values) { $v -join "`t" }
  Set-Content -LiteralPath $HashFile -Value $lines -Encoding ASCII
}

# Gets one file into $dest: copied from -Source, or downloaded from $url.
function Get-TofuFile([string]$name, [string]$url, [string]$dest) {
  if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Force }
  if ($Source) {
    Copy-Item -LiteralPath (Join-Path $Source $name) -Destination $dest -Force
    return
  }
  if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
    & curl.exe -L --fail --retry 3 --show-error --progress-bar -o $dest $url
    if ($LASTEXITCODE -ne 0) { throw "download of $name failed (curl exit code $LASTEXITCODE)" }
  } else {
    Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing
  }
}

# Gets a file, checks its SHA-1, and only then moves it into place, so a failed download never leaves a broken file.
function Install-TofuFile($entry, [string]$dest) {
  $tmp = Join-Path $Temp ($entry.Name + '.part')
  Get-TofuFile $entry.Name $entry.Url $tmp
  $got = (Get-FileHash -LiteralPath $tmp -Algorithm SHA1).Hash.ToLower()
  if ($got -ne $entry.Sha1) {
    Remove-Item -LiteralPath $tmp -Force
    throw "$($entry.Name) did not match its checksum after downloading"
  }
  if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Force }
  Move-Item -LiteralPath $tmp -Destination $dest
}

function Read-Manifest([string]$path) {
  $m = @{ Version = ''; Realmlist = ''; Keep = @(); Standard = @(); Scripts = @(); Data = @(); Addons = $null }
  foreach ($raw in Get-Content -LiteralPath $path) {
    $l = $raw.TrimEnd("`r")
    if (-not $l -or $l.StartsWith('#')) { continue }
    $p = $l -split "`t"
    $rest = @()
    if ($p.Count -gt 1) { $rest = @($p[1..($p.Count - 1)]) }
    switch ($p[0]) {
      'version' { $m.Version = $p[1] }
      'realmlist' { $m.Realmlist = $p[1] }
      'keep' { $m.Keep = @($rest | ForEach-Object { $_.ToLower() }) }
      'standard' { $m.Standard = $rest }
      default {
        if ($p[0] -in @('script', 'data', 'addons')) {
          $e = [pscustomobject]@{ Name = $p[1]; Sha1 = $p[2].ToLower(); Size = [int64]$p[3]; Url = $p[4]; Folders = @() }
          if ($p[0] -eq 'addons' -and $p.Count -gt 5) { $e.Folders = @($p[5] -split '\|' | Where-Object { $_ }) }
          if ($p[0] -eq 'script') { $m.Scripts += $e }
          elseif ($p[0] -eq 'data') { $m.Data += $e }
          else { $m.Addons = $e }
        }
      }
    }
  }
  if (-not $m.Version) { throw 'the manifest has no version line' }
  return $m
}

# ---- checks ----
if (-not (Test-Path -LiteralPath (Join-Path $WowDir 'Wow.exe'))) {
  Stop-With "Could not find Wow.exe in $WowDir. Keep the Tofu folder and the Tofu WoW launchers in your WoW folder, next to Wow.exe."
}
if (Get-Process -Name 'Wow' -ErrorAction SilentlyContinue) {
  Stop-With 'WoW is already running. Close the game, then run Tofu WoW again.'
}
New-Item -ItemType Directory -Force -Path $Temp | Out-Null
if (-not $Restarted) {
  # Files unzipped from a download carry Windows' "from the internet" mark; clear it on our own files.
  Get-ChildItem -LiteralPath $Tofu -File | Unblock-File -ErrorAction SilentlyContinue
  Get-ChildItem -LiteralPath $WowDir -Filter 'Tofu WoW*' -File | Unblock-File -ErrorAction SilentlyContinue
}

Say 'Tofu WoW: checking for updates...'
$manifestPath = Join-Path $Temp 'manifest.txt'
try {
  Get-TofuFile 'manifest.txt' $ManifestUrl $manifestPath
  $M = Read-Manifest $manifestPath
} catch {
  Write-Host "  Could not reach the update server ($($_.Exception.Message))." -ForegroundColor Yellow
  if ($Launch) { $cache = Join-Path $WowDir 'Cache'; if (Test-Path -LiteralPath $cache) { Remove-Item -LiteralPath $cache -Recurse -Force -ErrorAction SilentlyContinue }; Say '  Starting WoW without updating.'; $script:Warnings = 0; Start-Wow; exit 0 }
  exit 1
}

try {
  # ---- 1. the patcher scripts (this one restarts itself when it changes) ----
  $restart = $false
  foreach ($s in $M.Scripts) {
    $dest = Join-Path $Tofu $s.Name
    if ((Test-Path -LiteralPath $dest) -and (Get-Sha1 $dest) -eq $s.Sha1) { continue }
    Install-TofuFile $s $dest
    Say "  updated $($s.Name)"
    if ($s.Name -eq $Me) { $restart = $true }
  }
  Save-Hashes
  if ($restart -and -not $Restarted) {
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-WowDir', $WowDir, '-Restarted')
    if ($Source) { $a += @('-Source', $Source) }
    if ($Launch) { $a += '-Launch' }
    & powershell.exe @a
    exit $LASTEXITCODE
  }

  Say "  newest version: $($M.Version)"

  # ---- 2. move out every patch that is not Blizzard's, a kept HD patch, or a Tofu patch ----
  $allowed = @($Blizzard) + @($M.Keep) + @($M.Data | ForEach-Object { $_.Name.ToLower() })
  $moved = Join-Path $Data 'Removed Patches'
  foreach ($f in Get-ChildItem -LiteralPath $Data -Filter 'patch-*.mpq' -File) {
    if ($allowed -contains $f.Name.ToLower()) { continue }
    $official = $M.Data | Where-Object { $_.Name -ieq $f.Name }
    if ($official) { continue }
    New-Item -ItemType Directory -Force -Path $moved | Out-Null
    $target = Join-Path $moved $f.Name
    if (Test-Path -LiteralPath $target) { $target = Join-Path $moved ("{0}.{1}{2}" -f $f.BaseName, (Get-Date -Format 'yyyyMMddHHmmss'), $f.Extension) }
    Move-Item -LiteralPath $f.FullName -Destination $target
    Say "  moved $($f.Name) to Data\Removed Patches"
    $script:Changed = $true
  }

  # ---- 3. HD patches every player needs: copy from Data\OPTIONAL PATCHES when missing ----
  $opt = Join-Path $Data 'OPTIONAL PATCHES'
  foreach ($p in $M.Standard) {
    if (Test-Path -LiteralPath (Join-Path $Data $p)) { continue }
    if (Test-Path -LiteralPath (Join-Path $opt $p)) {
      Copy-Item -LiteralPath (Join-Path $opt $p) -Destination (Join-Path $Data $p)
      Say "  added $p from OPTIONAL PATCHES"
      $script:Changed = $true
    } else {
      Warn "$p is missing and is not in Data\OPTIONAL PATCHES. Ask Chris for it."
    }
  }

  # ---- 4. Tofu patches ----
  foreach ($d in $M.Data) {
    $dest = Join-Path $Data $d.Name
    $have = ''
    if (Test-Path -LiteralPath $dest) { $have = Get-Sha1 $dest }
    if ($have -eq $d.Sha1) { continue }
    if ($d.Url -eq 'bundled' -and -not ($Source -and (Test-Path -LiteralPath (Join-Path $Source $d.Name)))) {
      Warn "$($d.Name) is missing or out of date, and it is too large to download here. Ask Chris for the current client."
      continue
    }
    Say ("  downloading {0} ({1:N0} MB)" -f $d.Name, ($d.Size / 1MB))
    Install-TofuFile $d $dest
    $script:Changed = $true
  }
  Save-Hashes

  # ---- 5. Tofu addon pack: replaces only the folders Tofu manages ----
  if ($M.Addons) {
    $haveSha = ''
    if (Test-Path -LiteralPath $AddonSha) { $haveSha = (Get-Content -LiteralPath $AddonSha | Select-Object -First 1) }
    $addonDir = Join-Path $WowDir 'Interface\AddOns'
    $missing = @($M.Addons.Folders | Where-Object { -not (Test-Path -LiteralPath (Join-Path $addonDir $_)) })
    if ($haveSha -ne $M.Addons.Sha1 -or $missing.Count -gt 0) {
      Say ("  downloading addons ({0:N0} MB)" -f ($M.Addons.Size / 1MB))
      $zip = Join-Path $Temp $M.Addons.Name
      Install-TofuFile $M.Addons $zip
      New-Item -ItemType Directory -Force -Path $addonDir | Out-Null
      $old = @()
      if (Test-Path -LiteralPath $AddonFolders) { $old = @(Get-Content -LiteralPath $AddonFolders) }
      foreach ($name in (@($old) + @($M.Addons.Folders) | Sort-Object -Unique)) {
        if (-not $name -or $name -like 'Blizzard_*' -or $name -match '[\\/:]' -or $name -match '\.\.') { continue }
        $path = Join-Path $addonDir $name
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force }
      }
      Expand-Archive -LiteralPath $zip -DestinationPath $addonDir -Force
      Remove-Item -LiteralPath $zip -Force
      Set-Content -LiteralPath $AddonFolders -Value $M.Addons.Folders -Encoding UTF8
      Set-Content -LiteralPath $AddonSha -Value $M.Addons.Sha1 -Encoding ASCII
      Say "  installed $($M.Addons.Folders.Count) addon folders"
      $script:Changed = $true
    }
  }

  # ---- 5a. addons renamed by Tofu ----
  # Postal is now TofuMail and Sushi Sort is now TofuSort. WoW names a settings file after its addon folder, so each old settings file moves to the new name (with its variable renamed) before the game starts; a new file that already exists is never replaced. The old folders are deleted even when they came with the client zip, because two copies of one addon would both act on the mailbox and the bags. Runs only when the pack holds the new addon.
  if ($M.Addons) {
    $renamed = @(@('Postal', 'TofuMail', 'Postal3DB', 'TofuMailDB'), @('SushiSort', 'TofuSort', 'SOCD', 'TofuSortDB'))
    foreach ($r in $renamed) {
      if ($M.Addons.Folders -notcontains $r[1]) { continue }
      try {
        $oldDir = Join-Path $WowDir ('Interface\AddOns\' + $r[0])
        if (Test-Path -LiteralPath $oldDir) { Remove-Item -LiteralPath $oldDir -Recurse -Force }
        $accounts = Join-Path $WowDir 'WTF\Account'
        if (-not (Test-Path -LiteralPath $accounts)) { continue }
        foreach ($f in @(Get-ChildItem -LiteralPath $accounts -Recurse -File -Filter ($r[0] + '.lua') | Where-Object { $_.Directory.Name -eq 'SavedVariables' })) {
          $new = Join-Path $f.DirectoryName ($r[1] + '.lua')
          if (Test-Path -LiteralPath $new) { continue }
          $utf8 = New-Object System.Text.UTF8Encoding($false)
          $text = [IO.File]::ReadAllText($f.FullName, $utf8)
          $text = [regex]::Replace($text, '(?m)^' + $r[2] + '(?= = )', $r[3])
          [IO.File]::WriteAllText("$new.part", $text, $utf8)
          Move-Item -LiteralPath "$new.part" -Destination $new
          Remove-Item -LiteralPath $f.FullName -Force
        }
      } catch { Warn "could not move the $($r[0]) settings to $($r[1]): $($_.Exception.Message)" }
    }
  }

  # ---- 5b. client ID ----
  # A small addon that tells the server which WoW install this is, so the patch notes pop up once per client and not once per account (addons can only save settings per account). The ID is a hash of Windows' own machine ID and this folder, worked out again at every launch, so a copied client never shares one. Without it the game counts by account, so a failure here only prints a note.
  try {
    $machine = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Cryptography' -Name MachineGuid).MachineGuid
    $sha = [Security.Cryptography.SHA1]::Create()
    $clientId = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes("$machine|$($WowDir.ToLower())"))).Replace('-', '').ToLower()
    $idDir = Join-Path $WowDir 'Interface\AddOns\TofuClientId'
    New-Item -ItemType Directory -Force -Path $idDir | Out-Null
    Set-Content -LiteralPath (Join-Path $idDir 'TofuClientId.toc') -Value @('## Interface: 30300', '## Title: Tofu Client ID', '## Notes: Lets patch notes show once per PC. Written by the Tofu launcher.', 'TofuClientId.lua') -Encoding ASCII
    Set-Content -LiteralPath (Join-Path $idDir 'TofuClientId.lua') -Value "TOFU_CLIENT_ID = `"$clientId`"" -Encoding ASCII
  } catch {
    Say "  note: could not write the client ID ($($_.Exception.Message)), so patch notes may pop up once per account."
  }

  # ---- 6. realmlist ----
  if ($M.Realmlist) {
    $want = "set realmlist $($M.Realmlist)"
    $files = @(Get-ChildItem -LiteralPath $Data -Directory | ForEach-Object { Join-Path $_.FullName 'realmlist.wtf' } | Where-Object { Test-Path -LiteralPath $_ })
    if ($files.Count -eq 0) { Warn 'Could not find realmlist.wtf in any Data language folder.' }
    foreach ($r in $files) {
      $now = (Get-Content -LiteralPath $r -Raw)
      if ($now -eq $null -or $now.Trim() -ne $want) {
        Set-Content -LiteralPath $r -Value $want -Encoding ASCII
        Say "  set the realmlist to $($M.Realmlist)"
      }
    }
  }

  # ---- 6b. Wow.exe name check ----
  # The stock 3.3.5a client (build 12340) checks character names itself (ValidateName, file offset 0x2B0390) and refuses digits, three letters in a row, and reserved names before the server sees them. Tofu Worldview lets the server decide, so that function is made to return CHAR_NAME_SUCCESS (0x57) at once: 55 8B EC 8B 45 08 becomes B8 57 00 00 00 C3 (mov eax, 0x57; ret), the same change mod-two-names documents. Only a Wow.exe with exactly the stock or the patched bytes there is touched, and the first change saves the original as Tofu\Wow.exe.original.
  $exe = Join-Path $WowDir 'Wow.exe'
  $nameOff = 0x2B0390
  $nameStock = [byte[]](0x55, 0x8B, 0xEC, 0x8B, 0x45, 0x08)
  $namePatched = [byte[]](0xB8, 0x57, 0x00, 0x00, 0x00, 0xC3)
  try {
    $bytes = [IO.File]::ReadAllBytes($exe)
    $now = [byte[]]::new(6)
    if ($bytes.Length -ge $nameOff + 6) { [Array]::Copy($bytes, $nameOff, $now, 0, 6) }
    $ver = (Get-Item -LiteralPath $exe).VersionInfo
    if ([Linq.Enumerable]::SequenceEqual($now, $namePatched)) {
      # already patched
    } elseif (-not [Linq.Enumerable]::SequenceEqual($now, $nameStock) -or ($ver.FileMajorPart -eq 3 -and $ver.FilePrivatePart -ne 12340)) {
      Say '  note: this Wow.exe is not the standard 3.3.5a build, so its name check was left alone (character names may be limited to letters).'
    } else {
      $orig = Join-Path $Tofu 'Wow.exe.original'
      if (-not (Test-Path -LiteralPath $orig)) { Copy-Item -LiteralPath $exe -Destination $orig }
      $fs = [IO.File]::Open($exe, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::None)
      try { $fs.Position = $nameOff; $fs.Write($namePatched, 0, 6) } finally { $fs.Close() }
      Say '  allowed numbers, repeated letters, and more in character names (Wow.exe updated; the original is in Tofu\Wow.exe.original)'
      $script:Changed = $true
    }
  } catch {
    Warn "Could not update Wow.exe to allow numbers in character names ($($_.Exception.Message)). Everything else works."
  }

  # ---- 6c. Wow.exe raid level check ----
  # The stock 3.3.5a client (build 12340) refuses to send the convert-to-raid request when the player is below level 10: Script_ConvertToRaid at 0x574A00 does cmp dword ptr [ecx+0xC0], 0xA then jl (file offset 0x173E59, 83 B9 C0 00 00 00 0A 7C 3E). Tofu Worldview sets the raid level limit in worldserver.conf (Group.Raid.LevelRestriction), so the limit in the client is lowered to 1: the 0A becomes 01 and the check can never fail. Only a Wow.exe with exactly the stock or the patched bytes there is touched, and the first change saves the original as Tofu\Wow.exe.original. The matching button check in the UI is handled by the TofuRaidFix addon.
  $raidOff = 0x173E59
  $raidStock = [byte[]](0x83, 0xB9, 0xC0, 0x00, 0x00, 0x00, 0x0A, 0x7C, 0x3E)
  $raidPatched = [byte[]](0x83, 0xB9, 0xC0, 0x00, 0x00, 0x00, 0x01, 0x7C, 0x3E)
  try {
    $bytes = [IO.File]::ReadAllBytes($exe)
    $now = [byte[]]::new(9)
    if ($bytes.Length -ge $raidOff + 9) { [Array]::Copy($bytes, $raidOff, $now, 0, 9) }
    $ver = (Get-Item -LiteralPath $exe).VersionInfo
    if ([Linq.Enumerable]::SequenceEqual($now, $raidPatched)) {
      # already patched
    } elseif (-not [Linq.Enumerable]::SequenceEqual($now, $raidStock) -or ($ver.FileMajorPart -eq 3 -and $ver.FilePrivatePart -ne 12340)) {
      Say '  note: this Wow.exe is not the standard 3.3.5a build, so its raid level check was left alone (raid groups may need level 10).'
    } else {
      $orig = Join-Path $Tofu 'Wow.exe.original'
      if (-not (Test-Path -LiteralPath $orig)) { Copy-Item -LiteralPath $exe -Destination $orig }
      $fs = [IO.File]::Open($exe, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::None)
      try { $fs.Position = $raidOff; $fs.Write($raidPatched, 0, 9) } finally { $fs.Close() }
      Say '  allowed players below level 10 to convert a group to a raid (Wow.exe updated; the original is in Tofu\Wow.exe.original)'
      $script:Changed = $true
    }
  } catch {
    Warn "Could not update Wow.exe to allow low-level raid groups ($($_.Exception.Message)). Everything else works."
  }

  # ---- 6d. Wow.exe memory limit (Large Address Aware) ----
  # The stock 3.3.5a client (build 12340) is a 32-bit program without the IMAGE_FILE_LARGE_ADDRESS_AWARE flag, so Windows gives it 2 GB of address space; Tofu's retail models (patch-m), HD characters, playerbots, and addons fill that and the client crashes with "Not enough memory resources are available to process this command" (M2Shared.cpp). The flag is bit 0x0020 of the PE header's Characteristics field at file offset 0x126 (e_lfanew 0x110 + 0x16): stock 03 01 (0x0103) becomes 23 01 (0x0123), which gives the client 4 GB on 64-bit Windows. No code changes, and the header checksum is not checked for programs. Only a Wow.exe with exactly the stock or the patched bytes there is touched, and the first change saves the original as Tofu\Wow.exe.original.
  $laaOff = 0x126
  $laaStock = [byte[]](0x03, 0x01)
  $laaPatched = [byte[]](0x23, 0x01)
  try {
    $bytes = [IO.File]::ReadAllBytes($exe)
    $now = [byte[]]::new(2)
    $isPE = $bytes.Length -ge 0x128 -and [BitConverter]::ToInt32($bytes, 0x3C) -eq 0x110
    if ($isPE) { [Array]::Copy($bytes, $laaOff, $now, 0, 2) }
    $ver = (Get-Item -LiteralPath $exe).VersionInfo
    if ($isPE -and [Linq.Enumerable]::SequenceEqual($now, $laaPatched)) {
      # already patched
    } elseif (-not $isPE -or -not [Linq.Enumerable]::SequenceEqual($now, $laaStock) -or ($ver.FileMajorPart -eq 3 -and $ver.FilePrivatePart -ne 12340)) {
      Say '  note: this Wow.exe is not the standard 3.3.5a build, so its memory limit was left alone (it may crash when it runs out of memory).'
    } else {
      $orig = Join-Path $Tofu 'Wow.exe.original'
      if (-not (Test-Path -LiteralPath $orig)) { Copy-Item -LiteralPath $exe -Destination $orig }
      $fs = [IO.File]::Open($exe, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::None)
      try { $fs.Position = $laaOff; $fs.Write($laaPatched, 0, 2) } finally { $fs.Close() }
      $check = [IO.File]::ReadAllBytes($exe)
      if ($check[$laaOff] -ne 0x23 -or $check[$laaOff + 1] -ne 0x01) { throw 'the new bytes did not stick' }
      Say '  let WoW use up to 4 GB of memory, so it runs out of memory less often (Wow.exe updated; the original is in Tofu\Wow.exe.original)'
      $script:Changed = $true
    }
  } catch {
    Warn "Could not update Wow.exe to use more memory ($($_.Exception.Message)). Everything else works."
  }

  # ---- 6e. Wow.exe inspecting enemy players ----
  # The stock 3.3.5a client (build 12340) refuses to inspect a player you can attack: CanInspect (0x522710) and the check it shares with NotifyInspect (0x520410) both ask whether you can attack the player and give up when you can. Tofu Worldview allows it, so the jump after each of the two questions is taken out: at file offset 0x11F85F 75 4D becomes 90 90, and at 0x121BAA 75 4F becomes 90 90. The range check and the check that it is a player stay. Only a Wow.exe with exactly the stock or the patched bytes at both places is touched, and the first change saves the original as Tofu\Wow.exe.original. The server answers through mod-forever-journal, and the Journal addon puts Inspect into the menu.
  $inspectAt = @(0x11F85D, 0x121BA8)
  $inspectStock = @('84C0754D8B16', '84C0754F8B17')
  $inspectPatched = @('84C090908B16', '84C090908B17')
  try {
    $bytes = [IO.File]::ReadAllBytes($exe)
    $now = @('', '')
    foreach ($i in 0, 1) { if ($bytes.Length -ge $inspectAt[$i] + 6) { $now[$i] = [BitConverter]::ToString($bytes, $inspectAt[$i], 6).Replace('-', '') } }
    $known = ($now[0] -eq $inspectStock[0] -or $now[0] -eq $inspectPatched[0]) -and ($now[1] -eq $inspectStock[1] -or $now[1] -eq $inspectPatched[1])
    $ver = (Get-Item -LiteralPath $exe).VersionInfo
    if ($now[0] -eq $inspectPatched[0] -and $now[1] -eq $inspectPatched[1]) {
      # already patched
    } elseif (-not $known -or ($ver.FileMajorPart -eq 3 -and $ver.FilePrivatePart -ne 12340)) {
      Say '  note: this Wow.exe is not the standard 3.3.5a build, so its inspect check was left alone (enemy players cannot be inspected).'
    } else {
      $orig = Join-Path $Tofu 'Wow.exe.original'
      if (-not (Test-Path -LiteralPath $orig)) { Copy-Item -LiteralPath $exe -Destination $orig }
      $fs = [IO.File]::Open($exe, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::None)
      try { foreach ($at in $inspectAt) { $fs.Position = $at + 2; $fs.Write([byte[]](0x90, 0x90), 0, 2) } } finally { $fs.Close() }
      $check = [IO.File]::ReadAllBytes($exe)
      foreach ($i in 0, 1) { if ([BitConverter]::ToString($check, $inspectAt[$i], 6).Replace('-', '') -ne $inspectPatched[$i]) { throw 'the new bytes did not stick' } }
      Say '  allowed inspecting enemy players (Wow.exe updated; the original is in Tofu\Wow.exe.original)'
      $script:Changed = $true
    }
  } catch {
    Warn "Could not update Wow.exe to inspect enemy players ($($_.Exception.Message)). Everything else works."
  }

  # ---- 7. clean up ----
  $legacy = Join-Path $WowDir 'Tofu Patches'
  if (Test-Path -LiteralPath $legacy) { Remove-Item -LiteralPath $legacy -Recurse -Force; Say '  removed the old Tofu Patches folder' }
  # Cache holds the item, creature, and quest data the server sends. It is cleared only when the release version changes (Chris, 2026-12-20), so a server-side change the client must see (custom SQL with no new patch) ships with a publish.
  $cache = Join-Path $WowDir 'Cache'
  $versionFile = Join-Path $Tofu 'version.txt'
  $oldVersion = ''
  if (Test-Path -LiteralPath $versionFile) { $oldVersion = ([string](Get-Content -LiteralPath $versionFile -TotalCount 1)).Trim() }
  if ($oldVersion -ne $M.Version) {
    if (Test-Path -LiteralPath $cache) { Remove-Item -LiteralPath $cache -Recurse -Force; Say '  cleared the Cache folder (new release)' }
  } else {
    Say '  kept the Cache folder (same release)'
  }
  Set-Content -LiteralPath (Join-Path $Data 'Tofu Patch Version.txt') -Value "Tofu Worldview patches, version $($M.Version)" -Encoding ASCII
  Set-Content -LiteralPath (Join-Path $Tofu 'version.txt') -Value $M.Version -Encoding ASCII
} catch {
  Save-Hashes
  Stop-With "Update failed: $($_.Exception.Message). Make sure WoW is closed and you are online, then try again."
}

if ($script:Changed) { Say "Updated to Tofu Worldview $($M.Version)." } else { Say "Up to date ($($M.Version))." }
Start-Wow
exit 0
